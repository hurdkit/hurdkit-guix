{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | What the feature checks share.  A program of them is run as
--
--   PROGRAM CHECK [mutant]
--
-- from the directory it is in, and prints
-- "RTS threaded CHECK PASS|FAIL|SKIP detail", exiting non-zero on FAIL.
-- With "mutant" the check breaks, in the program itself, the property it
-- looks at, and has to say FAIL.  A check without a result after its guard
-- time says "FAIL STUCK" and how far it got.  RC_GUARD_SCALE multiplies the
-- guard times, for a slow machine; no verdict depends on them otherwise.
module Rc
  ( Check (..)
  , Ctx (..)
  , runChecks
  , failed
  , skip
  , require
  , same
  , together
  , onCaps
  , busyWhile
  , spin
  , added
  , awaitStatus
  , settled
  , runSelf
  , lastWords
  , withoutChildren
  , forget
  ) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.IORef
import Data.List (find, foldl', partition, (\\))
import Data.Maybe (isNothing)
import GHC.Conc
import System.Environment
import System.Exit
import System.IO
import System.Posix.Files (removeLink)
import System.Posix.IO (fdWrite, stdOutput)
import System.Posix.Process (exitImmediately, getProcessID)
import System.Process
import System.Timeout

data Ctx = Ctx
  { mutant :: Bool
  , at :: String -> IO ()       -- ^ how far the check got, for the guard
  }

data Check = Check
  { checkName :: String
  , guardSeconds :: Int
  , checkRun :: Ctx -> IO String  -- ^ returns what a pass measured
  }

newtype Failed = Failed String deriving Show
instance Exception Failed

newtype Skipped = Skipped String deriving Show
instance Exception Skipped

failed :: String -> IO a
failed = throwIO . Failed

skip :: String -> IO a
skip = throwIO . Skipped

require :: Bool -> String -> IO ()
require ok why = unless ok (failed why)

same :: (Eq a, Show a) => String -> a -> a -> IO ()
same what want got =
  require (want == got)
    (what ++ ": got " ++ take 120 (show got) ++ ", expected " ++ take 120 (show want))

-- | The checks, and the modes the program runs itself in.
runChecks :: [Check] -> [(String, [String] -> IO ())] -> IO ()
runChecks checks children = do
  hSetBuffering stdout LineBuffering
  unless rtsSupportsBoundThreads $ die "build with -threaded"
  args <- getArgs
  let named n = find ((== n) . checkName) checks
  case args of
    name : rest | Just child <- lookup name children -> child rest
    [name] | Just c <- named name -> runOne c False
    [name, "mutant"] | Just c <- named name -> runOne c True
    _ -> die ("usage: CHECK [mutant], with CHECK one of: "
              ++ unwords (map checkName checks))

runOne :: Check -> Bool -> IO ()
runOne check broken = do
  progress <- newIORef "start"
  scale <- maybe 1 read <$> lookupEnv "RC_GUARD_SCALE"
  let limit = scale * guardSeconds check
  let verdict word detail =
        putStrLn (unwords ["RTS", "threaded", checkName check, word, detail])
  over <- newEmptyMVar
  _ <- forkIO $ do
    done <- timeout (limit * 1000000) (readMVar over)
    when (isNothing done) $ do
      reached <- readIORef progress
      verdict "FAIL" ("STUCK after " ++ show limit ++ " s at: " ++ reached)
      hFlush stdout
      exitImmediately (ExitFailure 3)
  result <- try (checkRun check (Ctx broken (writeIORef progress)))
  putMVar over ()
  case result of
    Right detail -> verdict "PASS" detail
    Left (e :: SomeException)
      | Just (Skipped why) <- fromException e -> verdict "SKIP" why
      | otherwise -> do
          verdict "FAIL" $ case fromException e of
            Just (Failed why) -> why
            Nothing -> unwords (lines (show e))
          exitWith (ExitFailure 1)

collect :: (IO () -> Int -> IO ThreadId) -> [IO a] -> IO [a]
collect fork actions = do
  boxes <- forM (zip [0 ..] actions) $ \(i, act) -> do
    box <- newEmptyMVar
    _ <- fork (try act >>= putMVar box) i
    pure box
  forM boxes (takeMVar >=> either (\(e :: SomeException) -> throwIO e) pure)

-- | Run each action in a thread of its own and collect the results.
together :: [IO a] -> IO [a]
together = collect (\act _ -> forkIO act)

-- | The same, with thread i on capability i.
onCaps :: [IO a] -> IO [a]
onCaps = collect (\act i -> forkOn i act)

-- | Allocate for ever.
spin :: Int -> IO a
spin !n = do
  cell <- newIORef n
  readIORef cell >>= spin . (+ 1)

-- | Keep an allocating thread on every capability while the action runs.
busyWhile :: IO a -> IO a
busyWhile act = do
  caps <- getNumCapabilities
  -- bracket's acquire is masked and a fork inherits that: unmask, or
  -- killThread waits for ever for a thread that never blocks.
  let start i = forkOnWithUnmask i $ \unmask -> unmask (spin 0)
  bracket (mapM start [0 .. caps - 1]) (mapM_ killThread) (const act)

-- | A sum which has to build and walk its list.
added :: [Int] -> Int
added = foldl' (+) 0
{-# NOINLINE added #-}

-- | Wait until the thread is blocked as said.
awaitStatus :: ThreadId -> BlockReason -> IO ()
awaitStatus thread reason = do
  status <- threadStatus thread
  case status of
    ThreadBlocked r | r == reason -> pure ()
    ThreadFinished -> failed ("a thread finished which should be " ++ show reason)
    ThreadDied -> failed ("a thread died which should be " ++ show reason)
    _ -> threadDelay 1000 >> awaitStatus thread reason

-- | Wait until a capability has taken in everything that was sent to it so
-- far.  It does that before it runs another thread.  A thread that throws to
-- another capability is 'BlockedOnException' as soon as it has sent the
-- exception.
settled :: Int -> IO ()
settled cap = do
  passed <- newEmptyMVar
  _ <- forkOn cap (putMVar passed ())
  takeMVar passed

-- | Run this program again with these arguments and runtime options; it has
-- to exit 0.
runSelf :: [String] -> [String] -> IO String
runSelf args rts = do
  name <- getProgName
  (code, out, err) <-
    readProcessWithExitCode ("./" ++ name) (args ++ ["+RTS"] ++ rts ++ ["-RTS"]) ""
  require (code == ExitSuccess)
    (unwords (args ++ rts) ++ ": " ++ show code ++ " "
     ++ unwords (take 5 (lines err ++ lines out)))
  pure out

-- | In a child of forkProcess: say that it has begun, and last that it ends.
-- That stays in the buffer of stdout, which the end of the runtime flushes.
lastWords :: IO () -> IO ()
lastWords act = do
  me <- show <$> getProcessID
  _ <- fdWrite stdOutput ("begun " ++ me ++ "\n")
  hSetBuffering stdout (BlockBuffering Nothing)
  act
  putStrLn ("ends " ++ me)

-- | What a program wrote besides its children, all of which have to have come
-- to their last words.
withoutChildren :: String -> IO String
withoutChildren out = do
  let (kids, own) = partition ((== 2) . length . words) (lines out)
      those word = [ pid | [what, pid] <- map words kids, what == word ]
      lost = those "begun" \\ those "ends"
  require (null lost)
    (show (length lost) ++ " of " ++ show (length (those "begun"))
     ++ " children did not come to their last words: " ++ unwords (take 9 lost))
  pure (unlines own)

-- | Remove a file a child is about to write, if it is there.
forget :: FilePath -> IO ()
forget path = removeLink path `catch` \(_ :: IOException) -> pure ()
