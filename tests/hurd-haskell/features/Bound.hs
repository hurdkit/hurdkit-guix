{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}

module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Foreign.C.Types
import GHC.Conc.Sync (fromThreadId, labelThread, threadLabel)
import Rc
import System.Mem (performBlockingMajorGC)

foreign import ccall unsafe "rc_set_slot" setSlot :: CInt -> IO ()
foreign import ccall safe "rc_get_slot" getSlot :: IO CInt

slots :: Ctx -> IO String
slots ctx = do
  caps <- getNumCapabilities
  let count = caps + 1
  ready <- newEmptyMVar
  proceed <- newEmptyMVar
  at ctx "starting bound threads"
  results <- forM [1 .. count] $ \i -> do
    result <- newEmptyMVar
    _ <- forkOS $ do
      setSlot (fromIntegral i)
      putMVar ready ()
      readMVar proceed
      try (do
        runInUnboundThread $ do
          isCurrentThreadBound >>= same "inside runInUnboundThread" False
          runInBoundThread $ do
            isCurrentThreadBound >>= same "nested runInBoundThread" True
            setSlot 0
            yield
            getSlot >>= same "temporary bound thread" 0
        when (mutant ctx) (setSlot 0)
        yield
        getSlot >>= same "original native thread slot" (fromIntegral i))
        >>= putMVar result
    pure result
  replicateM_ count (takeMVar ready)
  at ctx "restoring bindings after collection"
  performBlockingMajorGC
  putMVar proceed ()
  forM_ results $ takeMVar >=> either (\(e :: SomeException) -> throwIO e) pure
  pure ("independent native slots=" ++ show count)

inherit :: Ctx -> IO String
inherit ctx = do
  caps <- getNumCapabilities
  forM_ [0 .. caps] $ \i -> do
    let bound = i == caps
        name = "worker " ++ show i
    result <- newEmptyMVar
    start <- newEmptyMVar
    let launch :: ((forall a. IO a -> IO a) -> IO ()) -> IO ThreadId
        launch = if bound then forkOSWithUnmask else forkOnWithUnmask i
    tid <- mask_ $ launch $ \unmask -> do
      takeMVar start
      mine <- myThreadId
      before <- getMaskingState
      inside <- if mutant ctx then getMaskingState else unmask getMaskingState
      after <- getMaskingState
      label <- threadLabel mine
      b <- isCurrentThreadBound
      putMVar result (fromThreadId mine, label, b, before, inside, after)
    labelThread tid name
    putMVar start ()
    takeMVar result >>= same ("identity and masks of " ++ name)
      (fromThreadId tid, Just name, bound, MaskedInterruptible, Unmasked, MaskedInterruptible)
  pure ("pinned=" ++ show caps ++ " bound=1")

main :: IO ()
main = runChecks [Check "bound-slots" 30 slots, Check "fork-unmask" 30 inherit] []
