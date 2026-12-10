{-# LANGUAGE GHC2021 #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Runtime probe for a threaded Haskell program on GNU/Hurd.
--
-- Each check runs under its own timeout and prints exactly one line
--   PROBE <name> PASS|FAIL <detail>
-- The process exits non-zero if any check fails or times out.
--
-- Checks: threads under +RTS -N2 exchanging through MVar;
-- threadDelay and a registerDelay timeout; STM atomically/retry between two
-- threads; threadWaitRead on a socketpair through the I/O manager; a child
-- process with pipes and an exit code, and several children waited on at
-- once; a signal handler via installHandler/raiseSignal; monotonic time; an
-- fcntl record lock taken by one process and refused to a second; allocation
-- of a few hundred MB across two capabilities with major GCs.
--
-- Boot libraries only (base, bytestring, containers, directory, unix,
-- process, stm, time) plus a three-function C helper (socketpair,
-- monotonic clock, record locks) in probe.c.  The lock check runs
-- the probe itself (argv "locktry")
-- as the second process, so no helper binary is needed.

module Main (main) where

import Control.Concurrent
  ( forkIO
  , newEmptyMVar
  , putMVar
  , takeMVar
  , threadDelay
  , threadWaitRead
  )
import Control.Concurrent.STM
  ( atomically
  , newTVarIO
  , readTVar
  , registerDelay
  , retry
  , writeTVar
  )
import Control.Exception (SomeException, bracket, try)
import Control.Monad (forM_, when)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Time.Clock (diffUTCTime, getCurrentTime)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..), CLong (..))
import Foreign.Marshal.Array (allocaArray)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peekElemOff)
import System.Environment (getArgs, getExecutablePath)
import System.Exit (ExitCode (..), exitWith)
import System.IO (hFlush, stdout)
import System.Directory (getTemporaryDirectory)
import System.Posix.IO.ByteString (closeFd, fdRead, fdWrite)
import System.Posix.Process (getProcessID)
import System.Posix.Signals (Handler (..), installHandler, raiseSignal, sigUSR1)
import System.Posix.Types (Fd (..))
import qualified Data.ByteString.Char8 as C8
import System.Process (readProcessWithExitCode)
import System.Mem (performMajorGC)
import qualified Data.ByteString as B

-- | C helpers in probe.c.
foreign import ccall unsafe "probe_socketpair" c_socketpair :: Ptr CInt -> IO CInt
foreign import ccall unsafe "probe_monotonic_ns" c_monotonic :: IO CLong
foreign import ccall unsafe "probe_lock_try" c_lockTry :: CString -> IO CInt
foreign import ccall unsafe "probe_lock_hold" c_lockHold :: CString -> IO CInt

data Verdict = Pass String | Fail String deriving (Show)

isPass :: Verdict -> Bool
isPass (Pass _) = True
isPass (Fail _) = False

report :: String -> Verdict -> IO Bool
report name verdict = do
  case verdict of
    Pass detail -> putStrLn ("PROBE " ++ name ++ " PASS " ++ detail)
    Fail detail -> putStrLn ("PROBE " ++ name ++ " FAIL " ++ detail)
  hFlush stdout
  pure (isPass verdict)

-- | Run an action under a wall-clock timeout (seconds).  A timeout is a FAIL
-- of this check only; the stuck thread is left behind (the process exits at
-- the end regardless).
withTimeout :: Int -> IO Verdict -> IO Verdict
withTimeout seconds action = do
  done <- newEmptyMVar
  _ <- forkIO $ do
    v <- try action >>= \case
      Left (e :: SomeException) -> pure (Fail ("exception: " ++ show e))
      Right v -> pure v
    putMVar done v
  _ <- forkIO $ do
    threadDelay (seconds * 1000000)
    _ <- try (putMVar done (Fail "timeout")) :: IO (Either SomeException ())
    pure ()
  takeMVar done

expect :: Bool -> String -> String -> Verdict
expect True detail _ = Pass detail
expect False _ detail = Fail detail

-- 1. Threads under -N2 exchanging through MVar.
checkThreads :: IO Verdict
checkThreads = do
  box <- newEmptyMVar
  done <- newEmptyMVar
  _ <- forkIO $ do
    x <- takeMVar box
    putMVar done (x + 1 :: Int)
  putMVar box 41
  y <- takeMVar done
  pure (expect (y == 42) ("mvar-exchange=" ++ show y) ("mvar-exchange=" ++ show y))

-- 2. threadDelay actually waits, and registerDelay wakes a retrying STM.
checkTimer :: IO Verdict
checkTimer = do
  t0 <- c_monotonic
  threadDelay 150000 -- 150 ms
  t1 <- c_monotonic
  let waitedMs = (t1 - t0) `div` 1000000
  timedOut <- registerDelay 200000 -- 200 ms
  t2 <- c_monotonic
  fired <- atomically $ do
    b <- readTVar timedOut
    if b then pure True else retry
  t3 <- c_monotonic
  let delayMs = (t3 - t2) `div` 1000000
  pure
    (expect
       (waitedMs >= 100 && fired && delayMs >= 100)
       ("threadDelay-ms=" ++ show waitedMs ++ " registerDelay-ms=" ++ show delayMs)
       ("threadDelay-ms=" ++ show waitedMs ++ " fired=" ++ show fired ++ " registerDelay-ms=" ++ show delayMs))

-- 3. STM atomically/retry exchange between two threads.
checkStm :: IO Verdict
checkStm = do
  box <- newTVarIO (Nothing :: Maybe Int)
  _ <- forkIO $ do
    v <- atomically $ do
      m <- readTVar box
      case m of
        Nothing -> retry
        Just x -> pure x
    atomically (writeTVar box (Just (v + 1)))
  atomically (writeTVar box (Just 41))
  let wait = do
        m <- atomically $ do
          v <- readTVar box
          case v of
            Just 42 -> pure True
            _ -> retry
        pure m
  ok <- wait
  pure (expect ok "atomically-retry-exchange=42" "stm exchange did not complete")

-- 4. threadWaitRead on a socketpair through the I/O manager.
checkSocket :: IO Verdict
checkSocket =
  bracket
    ( allocaArray 2 $ \p -> do
        rc <- c_socketpair p
        if rc /= 0
          then pure (Fd (-1), Fd (-1))
          else do
            a <- peekElemOff p 0
            b <- peekElemOff p 1
            pure (Fd a, Fd b)
    )
    (\(a, b) -> when (a /= Fd (-1)) (closeFd a >> closeFd b))
    $ \(a, b) ->
      if a == Fd (-1)
        then pure (Fail "socketpair-failed")
        else do
          _ <- forkIO $ do
            threadWaitRead a
            msg <- fdRead a 64
            _ <- fdWrite a msg
            pure ()
          _ <- fdWrite b (C8.pack "probe-poll")
          reply <- fdRead b 64
          pure (expect (reply == C8.pack "probe-poll") "echo-over-socketpair" ("echo=" ++ C8.unpack reply))

-- 5. Child process with pipes and an exit code; several children at once.
checkChild :: IO Verdict
checkChild = do
  (code, out, err) <- readProcessWithExitCode "/bin/sh" ["-c", "printf out; printf err >&2; exit 3"] ""
  let oneOk = code == ExitFailure 3 && out == "out" && err == "err"
  boxes <- mapM (\i -> do
                    box <- newEmptyMVar
                    _ <- forkIO $ do
                      (c, o, _) <- readProcessWithExitCode "/bin/sh"
                                     ["-c", "printf " ++ show i ++ "; exit " ++ show i] ""
                      putMVar box (c, o)
                    pure box) [0 .. 3 :: Int]
  results <- mapM takeMVar boxes
  let manyOk = and [ c == (if i == 0 then ExitSuccess else ExitFailure i) && o == show i
                   | (i, (c, o)) <- zip [0 ..] results ]
  pure
    (expect
       (oneOk && manyOk)
       "exit3-and-4-children"
       ("code=" ++ show code ++ " out=" ++ show out ++ " err=" ++ show err ++ " many=" ++ show results))

-- 6. Signal handler via installHandler/raiseSignal.
checkSignal :: IO Verdict
checkSignal = do
  got <- newIORef False
  _old <- installHandler sigUSR1 (Catch (writeIORef got True)) Nothing
  raiseSignal sigUSR1
  threadDelay 100000 -- 100 ms for delivery
  ok <- readIORef got
  pure (expect ok "sigusr1-handler-ran" "sigusr1-handler-did-not-run")

-- 7. Monotonic time advances (C helper) and agrees roughly with wall clock.
checkMonotonic :: IO Verdict
checkMonotonic = do
  a <- c_monotonic
  threadDelay 50000
  b <- c_monotonic
  w0 <- getCurrentTime
  c <- c_monotonic
  threadDelay 50000
  w1 <- getCurrentTime
  let monoMs = (c - a) `div` 1000000
      wallMs = round (diffUTCTime w1 w0 * 1000) :: Integer
  pure
    (expect
       (monoMs >= 40 && b > a && wallMs >= 40)
       ("monotonic-ms=" ++ show monoMs ++ " wall-ms=" ++ show wallMs)
       ("monotonic-ms=" ++ show monoMs ++ " wall-ms=" ++ show wallMs))

-- 8. fcntl record lock: this process holds it; the probe itself in
--    "locktry" mode (a second process) must be refused.
checkLock :: IO Verdict
checkLock = do
  exe <- getExecutablePath
  tmp <- getTemporaryDirectory
  pid <- getProcessID
  let lockPath = tmp ++ "/hurd-haskell-probe-lock-" ++ show pid
  held <- withCString lockPath c_lockHold
  if held /= 0
    then pure (Fail "could-not-take-lock-in-probe-process")
    else do
      (_code, out, _err) <- readProcessWithExitCode exe ["locktry", lockPath] ""
      pure (expect (out == "refused\n") "second-process-refused" ("child-out=" ++ show out))

-- 9. Allocation of a few hundred MB across two capabilities with major GCs.
checkAlloc :: IO Verdict
checkAlloc = do
  let chunk = B.replicate (16 * 1024 * 1024) 7 -- 16 MiB
      chunks = 24 -- 384 MiB held at once
  dones <- mapM (\_ -> newEmptyMVar) [1, 2 :: Int]
  forM_ (zip [1, 2 :: Int] dones) $ \(cap, done) -> do
    _ <- forkIO $ do
      let go 0 acc = pure acc
          go n acc = do
            let acc' = chunk : acc
            (length acc' :: Int) `seq` go (n - 1) acc'
      kept <- go chunks ([] :: [B.ByteString])
      performMajorGC
      let total = sum (map B.length kept)
      putMVar done (total, cap)
    pure ()
  rs <- mapM takeMVar dones
  let want = chunks * 16 * 1024 * 1024
      ok = all (\(t, _) -> t == want) rs
  pure (expect ok ("held-bytes=" ++ show (map fst rs)) ("held-bytes=" ++ show (map fst rs)))

-- locktry mode: try to take the lock nonblocking; print "refused" or "got".
lockTryMain :: String -> IO ()
lockTryMain path = do
  rc <- withCString path c_lockTry
  putStrLn (if rc == 1 then "refused" else "got")
  hFlush stdout

main :: IO ()
main = do
  args <- getArgs
  case args of
    "locktry" : path : _ -> lockTryMain path
    _ -> do
      putStrLn "PROBE-BEGIN"
      hFlush stdout
      results <- mapM runCheck checks
      let allPass = all id results
      putStrLn (if allPass then "PROBE-ALL PASS" else "PROBE-ALL FAIL")
      hFlush stdout
      exitWith (if allPass then ExitSuccess else ExitFailure 1)
  where
    runCheck (name, secs, action) = do
      v <- withTimeout secs action
      report name v
    checks =
      [ ("threads", 10, checkThreads)
      , ("timer", 10, checkTimer)
      , ("stm", 10, checkStm)
      , ("socketpoll", 10, checkSocket)
      , ("child", 15, checkChild)
      , ("signal", 10, checkSignal)
      , ("monotonic", 10, checkMonotonic)
      , ("lock", 15, checkLock)
      , ("alloc", 30, checkAlloc)
      ]
