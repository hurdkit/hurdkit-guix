{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE InterruptibleFFI #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Asynchronous exceptions across capabilities: into running and blocked
-- threads, into safe and interruptible foreign calls, against mask and
-- uninterruptibleMask, timeout under load, and many of them with none lost
-- and none delivered twice.  Run with -N4.
module Main (main) where

import Control.Concurrent
import Control.Concurrent.STM
import Control.Exception
import Control.Monad
import Data.IORef
import Data.Maybe (isNothing)
import Foreign.C.Types
import GHC.Conc
import System.Posix.IO
import System.Posix.Types (Fd (..))
import System.Timeout
import Rc

foreign import ccall safe "rc_block_read" safeRead :: CInt -> IO CInt
foreign import ccall interruptible "rc_block_read" cuttableRead :: CInt -> IO CInt
foreign import ccall safe "rc_block_sleep" safeSleep :: CInt -> IO CInt
foreign import ccall interruptible "rc_block_sleep" cuttableSleep :: CInt -> IO CInt
foreign import ccall unsafe "rc_last_outcome" lastOutcome :: IO CInt
foreign import ccall unsafe "rc_reset_outcome" resetOutcome :: IO ()

newtype Token = Token Int deriving (Eq, Show)
instance Exception Token

-- | Spinning threads on every capability, each thrown its own token.  The
-- mutant gives two threads each other's.
throwtoCaps :: Ctx -> IO String
throwtoCaps ctx = do
  let rounds = 200
      n = 8
  forM_ [1 .. rounds] $ \r -> do
    at ctx ("round " ++ show r)
    targets <- forM [0 .. n - 1] $ \i -> do
      ready <- newEmptyMVar
      got <- newEmptyMVar
      t <- forkOn i $ mask $ \restore ->
        try (restore (putMVar ready () >> spin 0)) >>= putMVar got
      pure (t, ready, got)
    forM_ targets $ \(_, ready, _) -> takeMVar ready
    let token i = Token (r * 100 + if mutant ctx && i < 2 then 1 - i else i)
    forM_ (zip [0 ..] targets) $ \(i, (t, _, _)) -> throwTo t (token i)
    forM_ (zip [0 ..] targets) $ \(i, (_, _, got)) -> do
      result <- takeMVar got :: IO (Either Token ())
      same ("thread " ++ show i) (Left (Token (r * 100 + i))) result
  pure ("delivered=" ++ show (rounds * n))

data Msg = Msg !Int !Int | Stop deriving (Eq, Show)
instance Exception Msg

-- | Four throwers send numbered exceptions to four threads which compute or
-- wait on an MVar or in STM.  Every thread gets every number sent to it,
-- once, in the order its thrower sent them.  The mutant forgets one.
throwtoRounds :: Ctx -> IO String
throwtoRounds ctx = do
  let each = 500
      lost = Msg 0 8
  never <- newEmptyMVar
  closed <- newTVarIO False
  targets <- forM [0 .. 3] $ \i -> do
    ready <- newEmptyMVar
    got <- newEmptyMVar
    t <- forkOn i $ mask $ \restore -> do
      let wait k = case k `mod` 3 of
            0 -> () <$ evaluate (added [1 .. 100 + k `mod` 50])
            1 -> takeMVar never
            _ -> atomically (readTVar closed >>= \o -> unless o retry)
          loop seen k = do
            r <- try (restore (wait (k :: Int)))
            case r of
              Left Stop -> pure (reverse seen)
              Left m | mutant ctx && m == lost -> loop seen (k + 1)
                     | otherwise -> loop (m : seen) (k + 1)
              Right () -> loop seen (k + 1)
      putMVar ready ()
      loop [] i >>= putMVar got
    takeMVar ready
    pure (t, got)
  at ctx "throwing"
  _ <- onCaps
    [ forM_ [1 .. each] $ \k ->
        throwTo (fst (targets !! ((j + k) `mod` 4))) (Msg j k)
    | j <- [0 .. 3] ]
  forM_ targets $ \(t, _) -> throwTo t Stop
  at ctx "collecting"
  forM_ (zip [0 ..] targets) $ \(i, (_, got)) -> do
    seen <- takeMVar got
    forM_ [0 .. 3] $ \j ->
      same ("what thread " ++ show i ++ " got from thrower " ++ show j)
        [ k | k <- [1 .. each], (j + k) `mod` 4 == i ]
        [ k | Msg j' k <- seen, j' == j ]
  -- the two are still there for a thread that waits on them
  putMVar never ()
  atomically (writeTVar closed True)
  pure ("delivered=" ++ show (4 * each))

-- | Into a thread blocked in takeMVar or putMVar; the MVar works afterwards.
-- The mutant serves the wait before it throws.
throwtoMVar :: Ctx -> IO String
throwtoMVar ctx = do
  let rounds = 200
  forM_ [1 .. rounds] $ \r -> do
    at ctx ("round " ++ show r)
    box <- newEmptyMVar
    got <- newEmptyMVar
    let putting = even r
    when putting (putMVar box 1)
    t <- forkOn 1 $
      try (if putting then putMVar box 2 >> pure 2 else takeMVar box)
        >>= putMVar got
    awaitStatus t BlockedOnMVar
    when (mutant ctx) $
      if putting then takeMVar box >> pure () else putMVar box 5
    throwTo t (Token r)
    result <- takeMVar got :: IO (Either Token Int)
    same "blocked thread" (Left (Token r)) result
    left <- tryTakeMVar box
    same "left in the MVar" (if putting then Just 1 else Nothing) left
    later <- newEmptyMVar
    _ <- forkOn 0 (takeMVar box >>= putMVar later)
    putMVar box 7
    takeMVar later >>= same "value for a later taker" 7
    tryTakeMVar box >>= same "left after it" Nothing
  pure ("rounds=" ++ show rounds)

-- | Into a transaction which retries and into one which runs: neither leaves
-- a write behind.  The mutant lets the first one commit before it throws.
throwtoSTM :: Ctx -> IO String
throwtoSTM ctx = do
  let rounds = 100
  forM_ [1 .. rounds] $ \r -> do
    at ctx ("round " ++ show r)
    gate <- newTVarIO False
    written <- newTVarIO (0 :: Int)
    got <- newEmptyMVar
    let guarded = do
          modifyTVar' written (+ 1)
          open <- readTVar gate
          unless open retry
    t <- forkOn 1 (try (atomically guarded) >>= putMVar got)
    awaitStatus t BlockedOnSTM
    when (mutant ctx) $ do
      atomically (writeTVar gate True)
      readMVar got >> pure ()
    throwTo t (Token r)
    result <- takeMVar got :: IO (Either Token ())
    same "waiting transaction" (Left (Token r)) result
    readTVarIO written >>= same "written by the aborted transaction" 0
    atomically (writeTVar gate True)
    atomically guarded
    readTVarIO written >>= same "written by a later one" 1
    -- one that never ends
    ready <- newEmptyMVar
    ran <- newEmptyMVar
    t2 <- forkOn 2 $ mask $ \restore ->
      try (restore (putMVar ready () >> atomically (forever (modifyTVar' written (+ 1)))))
        >>= putMVar ran
    takeMVar ready
    throwTo t2 (Token r)
    endless <- takeMVar ran :: IO (Either Token ())
    same "running transaction" (Left (Token r)) endless
    readTVarIO written >>= same "written by the running one" 1
  pure ("rounds=" ++ show rounds)

-- | A thread in a safe call gets the exception when the call returns, not
-- before.  The mutant makes the call interruptible.
throwtoSafe :: Ctx -> IO String
throwtoSafe ctx = do
  (Fd rd, wr) <- createPipe
  got <- newEmptyMVar
  resetOutcome
  t <- forkOn 1 $
    try ((if mutant ctx then cuttableRead else safeRead) rd) >>= putMVar got
  awaitStatus t BlockedOnForeignCall
  threadDelay 100000
  thrown <- newEmptyMVar
  th <- forkOn 2 (throwTo t (Token 3) >> putMVar thrown ())
  threadDelay 200000
  early <- tryReadMVar thrown
  require (isNothing early) "the exception was delivered while the thread was in a safe call"
  awaitStatus th BlockedOnException
  lastOutcome >>= same "the call before it was served" (-1)
  _ <- fdWrite wr "x"
  takeMVar thrown
  result <- takeMVar got :: IO (Either Token CInt)
  same "thread" (Left (Token 3)) result
  lastOutcome >>= same "how the call ended" 0
  pure "delivered after the call returned"

-- | A thread in an interruptible call is brought out of it, from read and
-- from nanosleep.  The mutant makes the calls safe.
throwtoInterruptible :: Ctx -> IO String
throwtoInterruptible ctx = do
  forM_ [1 .. 20] $ \r -> do
    at ctx ("round " ++ show r)
    let reading = even r
    (Fd rd, wr) <- createPipe
    got <- newEmptyMVar
    resetOutcome
    let call
          | reading = (if mutant ctx then safeRead else cuttableRead) rd
          | otherwise = (if mutant ctx then safeSleep else cuttableSleep)
                          (if mutant ctx then 1 else 30)
    t <- forkOn 1 (try call >>= putMVar got)
    awaitStatus t BlockedOnForeignCall
    -- the signal is sent once: give the thread time to get into the call
    threadDelay 50000
    when (mutant ctx && reading) $
      () <$ forkIO (threadDelay 500000 >> fdWrite wr "x" >> pure ())
    throwTo t (Token r)
    result <- takeMVar got :: IO (Either Token CInt)
    same "thread" (Left (Token r)) result
    lastOutcome >>= same ("how " ++ (if reading then "read" else "nanosleep")
                          ++ " ended (1 = cut short)") 1
    closeFd (Fd rd)
    closeFd wr
  pure "interrupted=20"

-- | mask keeps the exception out while the thread computes and not while it
-- blocks.  The mutant does not mask.
maskCheck :: Ctx -> IO String
maskCheck ctx = do
  let rounds = 50
      masked act = if mutant ctx then act else mask_ act
  forM_ [1 .. rounds] $ \r -> do
    at ctx ("round " ++ show r)
    go <- newIORef False
    done <- newIORef False
    ready <- newEmptyMVar
    got <- newEmptyMVar
    let wait = do
          open <- readIORef go
          unless open (evaluate (added [1 .. 100]) >> wait)
    t <- forkOn 1 $
      try (masked (putMVar ready () >> wait >> writeIORef done True))
        >>= putMVar got
    takeMVar ready
    th <- forkOn 2 (throwTo t (Token r))
    awaitStatus th BlockedOnException
    settled 1
    writeIORef go True
    result <- takeMVar got :: IO (Either Token ())
    same "masked thread" (Left (Token r)) result
    readIORef done >>= same "the masked part ran to its end" True
    never <- newEmptyMVar
    blocked <- newEmptyMVar
    t2 <- forkOn 1 (try (mask_ (takeMVar never)) >>= putMVar blocked)
    awaitStatus t2 BlockedOnMVar
    throwTo t2 (Token r)
    interrupted <- takeMVar blocked :: IO (Either Token ())
    same "blocked under mask" (Left (Token r)) interrupted
    putMVar never ()
  pure ("rounds=" ++ show rounds)

-- | uninterruptibleMask keeps it out of a blocking takeMVar too.  The mutant
-- uses mask.
uninterruptibleCheck :: Ctx -> IO String
uninterruptibleCheck ctx = do
  let rounds = 50
      masked act = if mutant ctx then mask_ act else uninterruptibleMask_ act
  forM_ [1 .. rounds] $ \r -> do
    at ctx ("round " ++ show r)
    box <- newEmptyMVar
    took <- newIORef Nothing
    got <- newEmptyMVar
    t <- forkOn 1 $
      try (masked (takeMVar box >>= writeIORef took . Just)) >>= putMVar got
    awaitStatus t BlockedOnMVar
    th <- forkOn 2 (throwTo t (Token r))
    awaitStatus th BlockedOnException
    settled 1
    awaitStatus t BlockedOnMVar
    putMVar box r
    result <- takeMVar got :: IO (Either Token ())
    same "thread" (Left (Token r)) result
    readIORef took >>= same "value taken before the exception" (Just r)
  pure ("rounds=" ++ show rounds)

-- | timeout with spinning threads on every capability: what can never finish
-- gives Nothing, what finishes at once its value, also nested.  The mutant
-- lets one of the endless waits finish.
timeoutLoad :: Ctx -> IO String
timeoutLoad ctx = do
  let each = 25
      n = 8
  never <- newEmptyMVar
  full <- newMVar ()
  results <- busyWhile $ together
    [ forM [1 .. each] $ \k -> do
        when (w == 0) (at ctx ("round " ++ show k))
        a <- timeout 1000 (takeMVar (if mutant ctx && w == 1 && k == 3 then full else never))
        b <- timeout 100000000 (evaluate (added [1 .. k + 100]))
        c <- timeout 100000000 (timeout 2000 (readMVar never))
        pure (a, b, c)
    | w <- [1 .. n :: Int] ]
  forM_ (zip [1 :: Int ..] results) $ \(w, rs) ->
    same ("thread " ++ show w)
      [ (Nothing, Just ((k + 100) * (k + 101) `div` 2), Just Nothing) | k <- [1 .. each] ]
      rs
  putMVar never ()
  pure ("timeouts=" ++ show (2 * each * n) ++ " completed=" ++ show (each * n))

main :: IO ()
main = runChecks
  [ Check "throwto-caps" 120 throwtoCaps
  , Check "throwto-rounds" 120 throwtoRounds
  , Check "throwto-mvar" 60 throwtoMVar
  , Check "throwto-stm" 60 throwtoSTM
  , Check "throwto-safe" 30 throwtoSafe
  , Check "throwto-interruptible" 90 throwtoInterruptible
  , Check "mask" 60 maskCheck
  , Check "uninterruptible-mask" 60 uninterruptibleCheck
  , Check "timeout-load" 120 timeoutLoad
  ]
  []
