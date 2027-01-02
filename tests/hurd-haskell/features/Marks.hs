{-# LANGUAGE ForeignFunctionInterface #-}

-- | The concurrent marks of the non-moving collector, beside something else
-- which has to stop all capabilities.  Each check runs this program again with
-- --nonmoving-gc.  The first three hold the collector's thread at one place
-- (marks.c):
--
--   mark-start  the program ends before the thread has begun to run
--   mark-exit   the thread has looked whether the program is ending, and then
--               the program begins to end before the thread stops all
--               capabilities
--   mark-sync   the thread is about to wait until the last collection has
--               stopped all capabilities, and that is over before it waits
--   mark-fork   children of forkProcess, which do not have that thread, collect
--               a value of the old generation, and end
--   mark-pause  a C function pauses the runtime while two threads collect
--   mark-last   the program begins to end during a mark, which is given up then,
--               while another thread waits to fork: a child that comes to be
--               then has to be able to collect
--   mark-copy   each thread of the collector begins with a reference to the same
--               bound thread, so that several of them copy it at the same time.
--               It ends right after that, and the collections go on
--
-- With "mutant" the thread is held for longer than the program may take, the
-- children keep the value or leave early, the runtime is not resumed, or one of
-- the references is missing.
module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.IORef
import qualified Data.Map.Strict as M
import Foreign.C
import GHC.Conc.Sync (labelThread)
import Rc
import System.Environment
import System.Exit
import System.IO
import System.Mem
import System.Posix.Process
import System.Posix.Signals
import System.Timeout

foreign import ccall unsafe "rc_hold_collector" holdCollector :: CInt -> CInt -> IO ()
foreign import ccall unsafe "rc_hold_mark" holdMark :: CInt -> IO ()
foreign import ccall safe "rc_collector_held" collectorHeld :: IO CInt
foreign import ccall unsafe "rc_keep_capability" keepCapability :: CInt -> IO ()
foreign import ccall safe "rc_capability_kept" capabilityKept :: IO CInt
foreign import ccall safe "rc_pause_often" pauseOften :: CInt -> CInt -> IO CInt

-- | Collect until the value is gone, for five seconds at most.
collected :: MVar () -> IO Bool
collected gone = maybe False (const True) <$> timeout 5000000 again
  where
    again = performMajorGC >> timeout 50000 (takeMVar gone) >>= maybe again pure

start :: [String] -> IO ()
start _ = scheduleAlarm 20 >> putStrLn "end"

started :: Ctx -> IO String
started ctx = do
  let ms = if mutant ctx then "60000" else "300"
  at ctx "waiting for the end of the program"
  setEnv "RC_HOLD_START" ms
  out <- runSelf ["start"] ["--nonmoving-gc", "-N4"]
  same "output" "end\n" out
  pure ("held=" ++ ms)

-- | Milliseconds: how long the collector's thread is held when it has read the
-- clock and before it waits, and how long another thread keeps a capability.
end :: [String] -> IO ()
end args = case map read args of
  [clock, wait, keep] -> do
    cell <- newIORef (M.fromList [ (k, k) | k <- [1 .. 20000 :: Int] ])
    threadDelay 50000
    holdCollector (fromInteger clock) (fromInteger wait)
    untilHeld 100
    when (keep > 0) $ do
      (here, _) <- myThreadId >>= threadCapability
      _ <- forkOn (here + 1) (keepCapability (fromInteger keep))
      kept <- capabilityKept
      when (kept == 0) $ putStrLn "no capability is kept" >> exitFailure
    m <- readIORef cell
    print (M.foldl' (+) 0 m)
  _ -> exitFailure

-- | A collection begins no mark while another one is in progress.
untilHeld :: Int -> IO ()
untilHeld 0 = putStrLn "the collector's thread did not come" >> exitFailure
untilHeld n = do
  performMajorGC
  came <- collectorHeld
  when (came == 0) $ untilHeld (n - 1)

ends :: [Int] -> Ctx -> IO String
ends times ctx = do
  let times' = if mutant ctx then 60000 : drop 1 times else times
  at ctx "waiting for the end of the program"
  out <- runSelf ("end" : map show times')
           ["--nonmoving-gc", "-N4", "-qg", "-V0"]
  same "sum" "200010000\n" out
  pure ("held=" ++ unwords (map show times'))

-- | The parent's collector marks again and again meanwhile.
forks :: [String] -> IO ()
forks args = do
  cell <- newIORef (M.fromList [ (k, k) | k <- [1 .. 20000 :: Int] ])
  _ <- forkOn 1 (forever (performMajorGC >> threadDelay 1000))
  forM_ [1 .. 10 :: Int] $ \n -> do
    gone <- newEmptyMVar
    value <- newIORef n
    _ <- mkWeakIORef value (putMVar gone ())
    box <- newMVar value
    replicateM_ 3 (performMajorGC >> threadDelay 2000)
    pid <- forkProcess $ do
      _ <- scheduleAlarm 20
      when (args == ["drop"]) (() <$ takeMVar box)
      ok <- collected gone
      unless ok $ do
        hPutStrLn stderr "the value is not collected"
        exitWith (ExitFailure 3)
    status <- getProcessStatus True False pid
    readMVar box >>= readIORef >>= same "value" n
    when (status /= Just (Exited ExitSuccess)) $
      putStrLn ("child " ++ show n ++ ": " ++ show status) >> exitFailure
  m <- readIORef cell
  print (M.foldl' (+) 0 m)

forked :: Ctx -> IO String
forked ctx = do
  at ctx "waiting for the children"
  out <- runSelf ["forks", if mutant ctx then "keep" else "drop"]
           ["--nonmoving-gc", "-N4"]
  same "sum" "200010000\n" out
  pure "children=10"

pauses :: [String] -> IO ()
pauses args = do
  _ <- scheduleAlarm 20
  cell <- newIORef (M.fromList [ (k, k) | k <- [1 .. 20000 :: Int] ])
  forM_ [1, 2] $ \cap -> forkOn cap (forever (performMajorGC >> yield))
  n <- pauseOften 300 (if args == ["resume"] then 1 else 0)
  when (n /= 300) $ putStrLn ("paused " ++ show n ++ " times") >> exitFailure
  m <- readIORef cell
  print (M.foldl' (+) 0 m)

paused :: Ctx -> IO String
paused ctx = do
  at ctx "pausing"
  out <- runSelf ["pauses", if mutant ctx then "stay" else "resume"]
           ["--nonmoving-gc", "-N4"]
  same "sum" "200010000\n" out
  pure "pauses=300"

-- | The mark takes long enough for the program to begin to end.  Then either
-- that or the fork gets the capabilities first.
late :: [String] -> IO ()
late args = do
  _ <- scheduleAlarm 20
  replicateM_ 3 (performMajorGC >> threadDelay 2000)
  holdMark 100
  untilHeld 100
  _ <- forkIO (void (forkProcess child) `catch` tooLate)
  threadDelay 20000
  putStrLn "end"
  where
    child = lastWords $ do
      _ <- scheduleAlarm 20
      when (args == ["leave"]) $ exitImmediately ExitSuccess
      replicateM_ 10 (performMajorGC >> threadDelay 2000)
    tooLate :: IOException -> IO ()
    tooLate _ = pure ()

lates :: Ctx -> IO String
lates ctx = do
  let rounds = 20 :: Int
  forM_ [1 .. rounds] $ \n -> do
    at ctx ("waiting for the end of program " ++ show n)
    out <- runSelf ["late", if mutant ctx then "leave" else "collect"]
             ["--nonmoving-gc", "-N4"]
    withoutChildren out >>= same "output" "end\n"
  pure ("programs=" ++ show rounds)

-- | Each reference is in the old generation and was written on a capability of
-- its own.  The label is younger than the thread: an old object that points to a
-- younger one is looked at again in the next collection.
copies :: [String] -> IO ()
copies args = do
  _ <- scheduleAlarm 50
  cell <- newIORef (M.fromList [ (k, k) | k <- [1 .. 20000 :: Int] ])
  me <- myThreadId
  caps <- getNumCapabilities
  refs <- replicateM caps (newIORef me)
  replicateM_ 2 performMajorGC
  writers <- forM (zip [0 ..] refs) $ \(cap, ref) -> do
    get <- newEmptyMVar
    put <- newEmptyMVar
    _ <- forkOn cap (forever (takeMVar get >>= writeIORef ref >> putMVar put ()))
    pure (get, put)
  let used = if args == ["some"] then drop 1 writers else writers
  forM_ [1 .. 200 :: Int] $ \n -> do
    done <- newEmptyMVar
    _ <- forkOS $ do
      self <- myThreadId
      forM_ used $ \(get, _) -> putMVar get self
      forM_ used $ \(_, put) -> takeMVar put
      held <- mapM readIORef refs
      performMinorGC
      labelThread self ("thread " ++ show n)
      performMajorGC
      putMVar done (all (== self) held)
    ok <- takeMVar done
    unless ok $ putStrLn "a reference has another thread" >> exitFailure
    threadDelay 2000
    performMajorGC
    threadDelay 2000
  m <- readIORef cell
  print (M.foldl' (+) 0 m)

copied :: Ctx -> IO String
copied ctx = do
  at ctx "waiting for the end of the program"
  out <- runSelf ["copies", if mutant ctx then "some" else "all"]
           ["--nonmoving-gc", "-N4"]
  same "sum" "200010000\n" out
  pure "threads=200"

main :: IO ()
main = runChecks
  [ Check "mark-start" 60 started
  , Check "mark-exit" 60 (ends [400, 0, 0])
  , Check "mark-sync" 60 (ends [400, 900, 800])
  , Check "mark-fork" 120 forked
  , Check "mark-pause" 60 paused
  , Check "mark-last" 120 lates
  , Check "mark-copy" 60 copied
  ]
  [ ("start", start), ("end", end), ("forks", forks), ("pauses", pauses)
  , ("late", late), ("copies", copies) ]
