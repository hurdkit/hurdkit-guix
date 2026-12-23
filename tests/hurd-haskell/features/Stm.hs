{-# LANGUAGE BangPatterns #-}

-- | STM with contention from four capabilities.
--
--   stm-accounts  transfers between accounts; every audit of all accounts in
--                 one transaction sees the same total
--   stm-retry     bounded queues, producers which retry when full and
--                 consumers which wait on four queues with orElse: every
--                 item arrives once, nobody sleeps on
module Main (main) where

import Control.Concurrent
import Control.Concurrent.STM
import Control.Monad
import Data.IORef
import Data.List (sort)
import qualified Data.Sequence as S
import Data.Sequence (Seq ((:<|)), (|>))
import Rc

-- | The mutant takes money from one account and gives it to the other in a
-- second transaction, with an audit in between.
accounts :: Ctx -> IO String
accounts ctx = do
  let count = 32
      start = 1000
      total = count * start
      movers = 8
      moves = 3000
  cells <- replicateM count (newTVarIO start)
  audits <- newTVarIO (0 :: Int)
  wrong <- newTVarIO (0 :: Int)
  stop <- newIORef False
  let audit = do
        halt <- readIORef stop
        unless halt $ do
          atomically $ do
            seen <- sum <$> mapM readTVar cells
            when (seen /= total) (modifyTVar' wrong (+ 1))
            modifyTVar' audits (+ 1)
          audit
      awaitAudits n =
        atomically (readTVar audits >>= \a -> when (a < n) retry)
      next x = (x * 1103515245 + 12345) `mod` 2147483648
      move w !k !x
        | k > moves = pure ()
        | otherwise = do
            let from = cells !! ((x `div` 65536) `mod` count)
                x' = next x
                to = cells !! ((x' `div` 65536) `mod` count)
                amount = 1 + (x' `div` 256) `mod` 10
            if mutant ctx && w == 0 && k == 100
              then do
                before <- atomically $ do
                  modifyTVar' from (subtract amount)
                  readTVar audits
                awaitAudits (before + 1)
                atomically (modifyTVar' to (+ amount))
              else atomically $ do
                have <- readTVar from
                when (have >= amount) $ do
                  writeTVar from (have - amount)
                  modifyTVar' to (+ amount)
            when (k `mod` 100 == 0) $ do
              -- audits have to fall between the transfers
              when (w == 0) (at ctx ("transfer " ++ show k))
              awaitAudits (k `div` 100)
            move w (k + 1) (next x')
  auditors <- forM [1, 2] $ \i -> do
    done <- newEmptyMVar
    _ <- forkOn i (audit >> putMVar done ())
    pure done
  _ <- onCaps [ move w 1 (w * 7919 + 1) | w <- [0 .. movers - 1] ]
  writeIORef stop True
  mapM_ takeMVar auditors
  bad <- readTVarIO wrong
  seen <- readTVarIO audits
  same "audits which saw another total" 0 bad
  final <- sum <$> mapM readTVarIO cells
  same "total at the end" total final
  require (seen >= moves `div` 100) ("audits: " ++ show seen)
  pure ("transfers=" ++ show (movers * moves) ++ " audits=" ++ show seen)

-- | The mutant drops one item.
retrying :: Ctx -> IO String
retrying ctx = do
  let producers = 4
      consumers = 8
      each = 2000
      room = 4
  queues <- replicateM 4 (newTVarIO S.empty)
  taken <- newIORef (0 :: Int)
  let push q item = atomically $ do
        s <- readTVar q
        when (S.length s >= room) retry
        writeTVar q (s |> item)
      pop q = do
        s <- readTVar q
        case s of
          item :<| rest -> writeTVar q rest >> pure item
          _ -> retry
      consume c !got = do
        let order = [ queues !! ((c + j) `mod` 4) | j <- [0 .. 3] ]
        item <- atomically (foldr1 orElse (map pop order))
        if item < 0
          then pure got
          else do
            n <- atomicModifyIORef' taken (\n -> (n + 1, n + 1))
            when (n `mod` 500 == 0) (at ctx ("items consumed " ++ show n))
            consume c (item : got)
  boxes <- forM [0 .. consumers - 1] $ \c -> do
    box <- newEmptyMVar
    _ <- forkOn c (consume c [] >>= putMVar box)
    pure box
  _ <- onCaps
    [ forM_ [1 .. each] $ \k ->
        unless (mutant ctx && p == 0 && k == 7) $
          push (queues !! ((p + k) `mod` 4)) (p * 10000 + k)
    | p <- [0 .. producers - 1] ]
  atomically $ forM_ queues $ \q -> readTVar q >>= \s -> unless (S.null s) retry
  forM_ [0 .. consumers - 1] $ \c -> push (queues !! (c `mod` 4)) (-1)
  got <- sort . concat <$> mapM takeMVar boxes
  same "number of items" (producers * each) (length got)
  require (got == [ p * 10000 + k | p <- [0 .. producers - 1], k <- [1 .. each] ])
    "the items are not the ones produced"
  pure ("items=" ++ show (length got))

main :: IO ()
main = runChecks
  [ Check "stm-accounts" 120 accounts, Check "stm-retry" 120 retrying ]
  []
