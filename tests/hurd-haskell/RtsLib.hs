{-# LANGUAGE ForeignFunctionInterface #-}

-- | The Haskell half of the shared-library check (rts_libmain.c).
module RtsLib () where

import Control.Concurrent
import Control.Monad
import Foreign.C.Types

-- | 1 + ... + n, each term from a thread of its own after a short timer.
sumThreads :: CInt -> IO CInt
sumThreads n = do
  boxes <- forM [1 .. n] $ \i -> do
    box <- newEmptyMVar
    _ <- forkIO $ do
      threadDelay (1000 * fromIntegral (i `mod` 5))
      putMVar box i
    pure box
  sum <$> mapM takeMVar boxes

foreign export ccall "rc_lib_sum" sumThreads :: CInt -> IO CInt
