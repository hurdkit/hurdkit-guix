{-# LANGUAGE ForeignFunctionInterface #-}

-- | forkProcess while four capabilities run threads which allocate and make
-- safe calls.  Each child starts threads, waits on MVars and a timer, runs
-- transactions and collects, and exits with a code that says its results
-- were right; the parent's threads go on.  The mutant's children wait for a
-- thread that only the parent has.
module Main (main) where

import Control.Concurrent
import Control.Concurrent.STM
import Control.Exception
import Control.Monad
import Data.IORef
import Foreign.C.Types
import System.Exit
import System.IO
import System.Mem
import System.Posix.Process
import System.Timeout
import Rc

foreign import ccall safe "unistd.h usleep" usleep :: CUInt -> IO CInt

child :: Bool -> MVar Int -> IO ()
child broken fromParent = do
  boxes <- forM [1 .. 8] $ \k -> do
    box <- newEmptyMVar
    _ <- forkIO (threadDelay 1000 >> evaluate (added [1 .. k * 100]) >>= putMVar box)
    pure box
  total <- sum <$> mapM takeMVar boxes
  var <- newTVarIO (0 :: Int)
  replicateM_ 100 (atomically (modifyTVar' var (+ 1)))
  performGC
  count <- readTVarIO var
  extra <- if broken then timeout 500000 (takeMVar fromParent) else pure (Just 1)
  let right = total == sum [ k * 100 * (k * 100 + 1) `div` 2 | k <- [1 .. 8] ]
              && count == 100 && extra == Just 1
  exitImmediately (ExitFailure (if right then 42 else 43))

forking :: Ctx -> IO String
forking ctx = do
  let rounds = 30
  caps <- getNumCapabilities
  counter <- newIORef (0 :: Int)
  stop <- newIORef False
  workers <- forM [0 .. 2 * caps - 1] $ \i -> do
    done <- newEmptyMVar
    let loop n total = do
          halt <- readIORef stop
          if halt
            then putMVar done (n, total)
            else do
              total' <- evaluate (total + added [1 .. 200])
              atomicModifyIORef' counter (\c -> (c + 1, ()))
              when (i >= caps) (() <$ usleep 200)
              loop (n + 1 :: Int) total'
    _ <- forkOn i (loop 0 (0 :: Int))
    pure done
  fromParent <- newEmptyMVar
  forM_ [1 .. rounds] $ \r -> do
    at ctx ("child " ++ show r)
    before <- readIORef counter
    when (mutant ctx) $
      () <$ forkIO (threadDelay 100000 >> putMVar fromParent 1)
    hFlush stdout
    pid <- forkProcess (child (mutant ctx) fromParent)
    status <- getProcessStatus True False pid
    same ("child " ++ show r) (Just (Exited (ExitFailure 42))) status
    let progressed = do
          now <- readIORef counter
          unless (now > before) (threadDelay 1000 >> progressed)
    progressed
  writeIORef stop True
  results <- mapM takeMVar workers
  forM_ results $ \(n, total) -> same "a parent thread's sum" (n * 20100) total
  readIORef counter >>= same "the parent's counter" (sum (map fst results))
  pure ("children=" ++ show rounds ++ " capabilities=" ++ show caps)

main :: IO ()
main = runChecks [Check "fork-process" 180 forking] []
