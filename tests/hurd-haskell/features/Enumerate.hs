{-# LANGUAGE ForeignFunctionInterface #-}

module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.Word
import Foreign.C.Types
import Foreign.Ptr
import Foreign.StablePtr
import GHC.Conc.Sync (fromThreadId)
import Rc
import System.Mem
import System.Posix.DynamicLinker

foreign import ccall safe "rc_census"
  census :: Word64 -> StablePtr (MVar ()) -> CInt -> IO CInt

foreign import ccall safe "rc_exchange" exchange :: CInt -> IO CInt

type Operation = CInt -> IO CInt
foreign import ccall safe "dynamic" invoke :: FunPtr Operation -> Operation

loaded :: Ctx -> IO String
loaded ctx = do
  let open = withDL "./rc-loaded.so" [RTLD_NOW, RTLD_LOCAL]
  open $ \outer -> do
    inspect <- invoke <$> dlsym outer "rc_read"
    inspect 0 >>= same "initial value" 0
    runInBoundThread $ open $ \inner -> do
      add <- invoke <$> dlsym inner (if mutant ctx then "rc_read" else "rc_add")
      void (add 37)
    performBlockingMajorGC
    inspect 0 >>= same "value after closing the second handle" 37
  pure "value survived peer close"

roots :: Ctx -> IO String
roots ctx = do
  caps <- getNumCapabilities
  stop <- newEmptyMVar
  ready <- newEmptyMVar
  workers <- forM [0..caps-1] $ \i ->
    forkOn i (putMVar ready () >> readMVar stop)
  replicateM_ caps (takeMVar ready)
  bracket (newStablePtr stop) freeStablePtr $ \ref -> do
    performBlockingMajorGC
    forM_ workers $ \tid -> do
      at ctx ("pausing for " ++ show tid)
      result <- census (fromThreadId tid) ref (if mutant ctx then 1 else 0)
      same "enumeration bits (thread=1, stable root=2)" 3 result
  putMVar stop ()
  pure ("threads=" ++ show caps ++ " stable root found")

attached :: Ctx -> IO String
attached ctx = do
  caps <- getNumCapabilities
  results <- onCaps (replicate caps (exchange (if mutant ctx then 1 else 0)))
  same "create, exchange and join with separate local values" (replicate caps 0) results
  pure ("attached threads=" ++ show caps)

main :: IO ()
main = runChecks
  [ Check "pause-roots" 30 roots
  , Check "attached-threads" 30 attached
  , Check "loaded-code" 30 loaded
  ] []
