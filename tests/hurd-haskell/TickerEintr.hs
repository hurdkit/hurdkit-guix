{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE ForeignFunctionInterface #-}

-- | Does the runtime's timer tick interrupt foreign code?
--
-- A C function sleeps in nanosleep(2) or poll(2) and reports errno and the
-- time it really slept.  It is called through unsafe and safe imports, from
-- the main thread, a forkIO thread and, with the threaded runtime, a forkOS
-- thread.  A runtime that ticks with a signal makes these calls fail with
-- EINTR; on Linux the runtime ticks from a thread of its own and they sleep
-- the whole time.  A last check shows that the tick still preempts.
--
-- One line per case, "TICKER <import> <call> <thread> PASS|FAIL ...", then
-- "PREEMPT PASS|FAIL", then "TICKER-ALL PASS|FAIL"; the exit status is
-- non-zero unless every line says PASS.
--
-- Build with -fno-omit-yields (the preemption check needs it), once with
-- -threaded and once without, together with rts_checks.c.
module Main (main) where

import Control.Concurrent
import Control.Monad
import Data.IORef
import Data.List (nub)
import Foreign
import Foreign.C
import GHC.Clock (getMonotonicTimeNSec)
import System.Exit
import System.IO

foreign import ccall unsafe "rc_sleep_once"
  sleepUnsafe :: CInt -> CInt -> Ptr CLong -> IO CInt

foreign import ccall safe "rc_sleep_once"
  sleepSafe :: CInt -> CInt -> Ptr CLong -> IO CInt

type Sleep = CInt -> CInt -> Ptr CLong -> IO CInt

sleepMs, reps :: Int
sleepMs = 100
reps = 5

inThread :: String -> IO a -> IO a
inThread "main" act = act
inThread kind act = do
  box <- newEmptyMVar
  _ <- (if kind == "forkOS" then forkOS else forkIO) (act >>= putMVar box)
  takeMVar box

oneCase :: (String, Sleep) -> (String, CInt) -> String -> IO Bool
oneCase (importName, call) (callName, kind) thread = do
  results <- inThread thread . alloca $ \out ->
    replicateM reps $ do
      rc <- call kind (fromIntegral sleepMs) out
      us <- peek out
      pure (rc, fromIntegral us :: Int)
  let failed = [rc | (rc, _) <- results, rc /= 0]
      early = [us | (_, us) <- results, us < sleepMs * 1000]
      ok = null failed && null early
  putStrLn . unwords $
    [ "TICKER", importName, callName, thread
    , if ok then "PASS" else "FAIL"
    , "errors=" ++ show (length failed) ++ "/" ++ show reps
    , "errno=" ++ show (nub failed)
    , "early=" ++ show (length early) ++ "/" ++ show reps
    , "min-slept-us=" ++ show (minimum (map snd results))
    , "asked-us=" ++ show (sleepMs * 1000)
    ]
  pure ok

-- | Another thread counts while this one watches the count.  With one
-- capability the watcher sees it move only when the timer tick switches
-- between the two, so ten moves show a tick that keeps firing.  (Forking
-- alone switches once; +RTS -C10 makes this check fail.)
preempt :: IO Bool
preempt = do
  count <- newIORef (0 :: Int)
  other <- forkIO . forever $ atomicModifyIORef' count (\n -> (n + 1, ()))
  start <- getMonotonicTimeNSec
  let loop !seen !moves = do
        n <- readIORef count
        now <- getMonotonicTimeNSec
        let moves' = if n /= seen then moves + 1 else moves
        if moves' >= (10 :: Int) || now - start > 5000000000
          then pure moves'
          else loop n moves'
  moves <- loop 0 0
  caps <- getNumCapabilities
  ms <- (\now -> (now - start) `div` 1000000) <$> getMonotonicTimeNSec
  killThread other
  let ok = moves >= 10
  putStrLn . unwords $
    [ "PREEMPT", if ok then "PASS" else "FAIL", "moves=" ++ show moves
    , "capabilities=" ++ show caps, "after-ms=" ++ show ms ]
  pure ok

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  -- Before the sleeps: a signal tick that never fires must not pass them.
  ticking <- preempt
  let threads = ["main", "forkIO"] ++ ["forkOS" | rtsSupportsBoundThreads]
  cases <- sequence
    [ oneCase imported call thread
    | imported <- [("unsafe", sleepUnsafe), ("safe", sleepSafe)]
    , call <- [("nanosleep", 0), ("poll", 1)]
    , thread <- threads
    ]
  unless rtsSupportsBoundThreads $
    putStrLn "TICKER forkOS cases skipped: the runtime is not threaded"
  caps <- getNumCapabilities
  let ok = ticking && and cases
  putStrLn . unwords $
    [ "TICKER-ALL", if ok then "PASS" else "FAIL"
    , if rtsSupportsBoundThreads then "rts=threaded" else "rts=non-threaded"
    , "capabilities=" ++ show caps ]
  unless ok (exitWith (ExitFailure 1))
