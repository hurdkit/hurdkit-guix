{-# LANGUAGE ScopedTypeVariables #-}

-- | Threads which can never be woken are told so, and only those.
--
--   blocked-mvar       a ring of ten threads across the capabilities
--   blocked-stm        transactions on variables nobody else holds
--   blocked-bound      a forkOS thread, and the main thread
--   blocked-finalizer  a finalizer holds the only other reference: nothing
--                      is raised while its key lives; after that the thread
--                      is told, and the finalizer then runs
--
-- The mutant of each keeps a way to wake the thread.  A held ThreadId keeps a
-- thread alive, so none is kept here.
module Main (main) where

import Control.Concurrent
import Control.Concurrent.STM
import Control.Exception
import Control.Monad
import Data.IORef
import System.Mem
import Rc

-- | Collect until the value is there.
collected :: Ctx -> String -> MVar a -> IO a
collected ctx what box = go (1 :: Int)
  where
    go k = do
      at ctx (what ++ ", collection " ++ show k)
      performMajorGC
      threadDelay 10000
      tryTakeMVar box >>= maybe (go (k + 1)) pure

outcome :: IO () -> IO String
outcome act =
  (act >> pure "woken") `catches`
    [ Handler (\BlockedIndefinitelyOnMVar -> pure "deadlock on an MVar")
    , Handler (\BlockedIndefinitelyOnSTM -> pure "deadlock in STM") ]

blockedMVar :: Ctx -> IO String
blockedMVar ctx = do
  let n = 10
  forM_ [1 .. 20 :: Int] $ \r -> do
    boxes <- replicateM n (newEmptyMVar :: IO (MVar ()))
    reports <- forM (zip3 [0 ..] boxes (tail boxes ++ [head boxes])) $
      \(i, mine, nextOne) -> do
        report <- newEmptyMVar
        _ <- forkOn i $
          outcome (takeMVar mine >> putMVar nextOne ()) >>= putMVar report
        pure report
    when (mutant ctx) (putMVar (head boxes) ())
    forM_ (zip [0 :: Int ..] reports) $ \(i, report) ->
      collected ctx ("round " ++ show r ++ " thread " ++ show i) report
        >>= same ("thread " ++ show i) "deadlock on an MVar"
  pure "told=200"

blockedSTM :: Ctx -> IO String
blockedSTM ctx = do
  let until' v = atomically (readTVar v >>= \x -> unless x retry)
  forM_ [1 .. 20 :: Int] $ \r -> do
    a <- newTVarIO False
    b <- newTVarIO False
    c <- newTVarIO False
    reports <- forM [ until' a >> atomically (writeTVar b True)
                    , until' b >> atomically (writeTVar a True)
                    , until' c ] $ \act -> do
      report <- newEmptyMVar
      _ <- forkOn 1 (outcome act >>= putMVar report)
      pure report
    when (mutant ctx) $ atomically (writeTVar a True >> writeTVar c True)
    forM_ (zip [0 :: Int ..] reports) $ \(i, report) ->
      collected ctx ("round " ++ show r ++ " thread " ++ show i) report
        >>= same ("thread " ++ show i) "deadlock in STM"
  pure "told=60"

blockedBound :: Ctx -> IO String
blockedBound ctx = do
  forM_ [1 .. 20 :: Int] $ \r -> do
    box <- newEmptyMVar
    report <- newEmptyMVar
    _ <- forkOS $ do
      bound <- isCurrentThreadBound
      said <- outcome (takeMVar box)
      putMVar report (bound, said)
    when (mutant ctx) (putMVar box ())
    collected ctx ("forkOS thread, round " ++ show r) report
      >>= same "forkOS thread" (True, "deadlock on an MVar")
  at ctx "main thread"
  isCurrentThreadBound >>= same "main is bound" True
  mine <- newEmptyMVar
  when (mutant ctx) (() <$ forkIO (threadDelay 100000 >> putMVar mine ()))
  outcome (takeMVar mine) >>= same "main thread" "deadlock on an MVar"
  pure "told=21"

blockedFinalizer :: Ctx -> IO String
blockedFinalizer ctx = do
  forM_ [1 .. 20 :: Int] $ \r -> do
    -- the only reference to the key: a variable used later would hold it too
    holder <- newIORef Nothing
    report <- newEmptyMVar
    do box <- newEmptyMVar
       key <- newIORef r
       _ <- mkWeakIORef key (putMVar box r)
       writeIORef holder (Just key)
       _ <- forkOn 1 $ do
         first <- outcome (takeMVar box >>= putMVar box)
         -- the finalizer has put its value or will
         value <- if first == "woken" then readMVar box else takeMVar box
         putMVar report (first, value)
       pure ()
    forM_ [1 .. 3 :: Int] $ \_ -> performMajorGC >> threadDelay 10000
    early <- tryTakeMVar report
    same "report while the key lives" Nothing early
    readIORef holder >>= mapM readIORef >>= same "key" (Just r)
    unless (mutant ctx) (writeIORef holder Nothing)
    let wait k
          | k > (50 :: Int) = failed ("round " ++ show r ++ ": nothing raised")
          | otherwise = do
              at ctx ("round " ++ show r ++ ", collection " ++ show k)
              performMajorGC
              threadDelay 10000
              tryTakeMVar report >>= maybe (wait (k + 1)) pure
    said <- wait 1
    readIORef holder >>= mapM_ readIORef
    same "thread" ("deadlock on an MVar", r) said
  pure "rounds=20"

main :: IO ()
main = runChecks
  [ Check "blocked-mvar" 60 blockedMVar
  , Check "blocked-stm" 60 blockedSTM
  , Check "blocked-bound" 60 blockedBound
  , Check "blocked-finalizer" 60 blockedFinalizer
  ]
  []
