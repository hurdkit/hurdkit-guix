{-# LANGUAGE ForeignFunctionInterface #-}

-- | The Haskell half of init_main.c.
module InitLib () where

import Control.Concurrent
import Control.Monad
import Foreign.C.Types
import Foreign.Ptr

foreign import ccall safe "dynamic" callC :: FunPtr (CInt -> IO CInt) -> CInt -> IO CInt

-- | 1 + ... + n, each term from a thread of its own.
rcThreads :: CInt -> IO CInt
rcThreads n = do
  boxes <- forM [1 .. n] $ \i -> do
    box <- newEmptyMVar
    _ <- forkIO $ do
      when (i `mod` 7 == 0) (threadDelay 100)
      putMVar box i
    pure box
  sum <$> mapM takeMVar boxes

-- | n more than what C says for n; C asks Haskell again.
rcThroughC :: CInt -> FunPtr (CInt -> IO CInt) -> IO CInt
rcThroughC n f = (+ n) <$> callC f n

foreign export ccall "rc_threads" rcThreads :: CInt -> IO CInt
foreign export ccall "rc_through_c" rcThroughC :: CInt -> FunPtr (CInt -> IO CInt) -> IO CInt
