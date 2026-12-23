{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE ForeignFunctionInterface #-}

-- | setNumCapabilities while threads run: the number goes 1, 2, 3, 4, 3, 2,
-- over and over, while threads allocate, meet in STM, sit in safe foreign
-- calls and sleep.  After every change the runtime has to report the number
-- asked for and the threads have to make progress; every thread's sum and
-- the shared counter have to be exact; and a thread pinned to capability i
-- has to run on capability i modulo the number of them.
--
-- Every thread blocks or yields now and then.
module Main (main) where

import Control.Concurrent
import Control.Concurrent.STM
import Control.Exception
import Control.Monad
import Data.IORef
import Foreign.C.Types
import Rc

foreign import ccall safe "unistd.h usleep" usleep :: CUInt -> IO CInt

-- | Steps until told to stop, at least 200 of them; step n adds the sum of
-- 200 numbers from n + 1 on.
worker :: TVar Int -> IORef Bool -> Int -> IO (Int, Int)
worker counter stop kind = go 0 0
  where
    go !n !total = do
      halt <- readIORef stop
      if halt && n >= 200
        then pure (n, total)
        else do
          total' <- evaluate (total + added [n + 1 .. n + 200])
          atomically (modifyTVar' counter (+ 1))
          case kind of
            1 -> () <$ usleep 100
            2 -> threadDelay 100
            3 -> yield
            _ -> when (n `mod` 10 == 0) yield
          go (n + 1) total'

expected :: Int -> Int
expected n = 200 * (n * (n - 1) `div` 2) + 20100 * n

pinned :: Int -> IO (Int, Bool)
pinned i = do
  box <- newEmptyMVar
  _ <- forkOn i (myThreadId >>= threadCapability >>= putMVar box)
  takeMVar box

resize :: Ctx -> IO String
resize ctx = do
  let set n = unless (mutant ctx) (setNumCapabilities n)
  counter <- newTVarIO 0
  stop <- newIORef False
  boxes <- forM [0 .. 19 :: Int] $ \i -> do
    box <- newEmptyMVar
    let fork = if i < 16 then forkIO else forkOn (i - 16)
    _ <- fork (worker counter stop (i `mod` 4) >>= putMVar box)
    pure box
  let wanted = take 60 (cycle [1, 2, 3, 4, 3, 2])
  forM_ (zip [1 :: Int ..] wanted) $ \(k, n) -> do
    at ctx ("change " ++ show k ++ " to " ++ show n)
    set n
    getNumCapabilities >>= same ("capabilities after change " ++ show k) n
    before <- readTVarIO counter
    atomically (readTVar counter >>= \now -> when (now < before + 40) retry)
  at ctx "pinned threads"
  forM_ [1, 4, 2, 4] $ \n -> do
    set n
    forM_ [0 .. 3] $ \i ->
      pinned i >>= same ("forkOn " ++ show i ++ " with " ++ show n) (i `mod` n, True)
  writeIORef stop True
  at ctx "collecting the workers"
  results <- mapM takeMVar boxes
  forM_ (zip [0 :: Int ..] results) $ \(i, (n, total)) ->
    same ("sum of worker " ++ show i) (expected n) total
  steps <- readTVarIO counter
  same "shared counter" (sum (map fst results)) steps
  pure ("changes=" ++ show (length wanted + 4) ++ " steps=" ++ show steps)

main :: IO ()
main = runChecks
  [ Check "resize" 120 resize
  ]
  []
