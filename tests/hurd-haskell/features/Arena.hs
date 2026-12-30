{-# LANGUAGE ForeignFunctionInterface #-}

module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import qualified Data.Set as Set
import Foreign.C.Types
import Foreign.Marshal.Array
import Foreign.Ptr
import Foreign.StablePtr
import qualified GHC.Conc as C
import Rc
import System.IO
import System.Mem
import System.Mem.Weak
import qualified System.Posix.IO as P
import System.Posix.Types (Fd(..))

foreign import ccall safe "rc_views" views :: Fd -> CInt -> IO CInt

mapped :: Ctx -> IO String
mapped ctx = do
  (_,h) <- openBinaryTempFile "." "rc-views"
  hSetFileSize h 65536
  bracket (P.handleToFd h) P.closeFd $ \fd ->
    views fd (if mutant ctx then 1 else 0)
      >>= same "two sentinel bytes in second view (negative means errno)" 42
  pure "shared pages across mappings"

-- Hold the workers alive at a gate while enumerating them and checking
-- their weak thread references after a collection.
crowd :: Ctx -> IO String
crowd ctx = do
  caps <- getNumCapabilities
  let count = 512
  ready <- newEmptyMVar
  release <- newEmptyMVar
  jobs <- forM [1 .. count] $ \i -> do
    result <- newEmptyMVar
    tid <- forkOn (i `mod` caps) $ do
      putMVar ready ()
      readMVar release
      putMVar result (if mutant ctx && i == count then 0 else i)
    weak <- C.mkWeakThreadId tid
    pure (tid,weak,result)
  at ctx "waiting for all workers"
  replicateM_ count (takeMVar ready)
  performBlockingMajorGC
  living <- Set.fromList <$> C.listThreads
  let expected = Set.fromList [tid | (tid,_,_) <- jobs]
  same "distinct threads" count (Set.size expected)
  same "workers missing from enumeration" Set.empty (expected `Set.difference` living)
  forM_ jobs $ \(tid,weak,_) -> deRefWeak weak >>= same "live thread" (Just tid)
  at ctx "waking all workers"
  putMVar release ()
  results <- mapM (\(_,_,answer) -> takeMVar answer) jobs
  same "sum of replies" (count*(count+1) `div` 2) (sum results)
  pure ("workers=" ++ show count)

type Action = CInt -> IO CInt
foreign import ccall "wrapper" wrap :: Action -> IO (FunPtr Action)
foreign import ccall safe "dynamic" apply :: FunPtr Action -> Action
foreign import ccall safe "rc_release" releaseBatch :: Ptr (StablePtr Int) -> CInt -> IO ()

callbacks :: Ctx -> IO String
callbacks ctx = do
  caps <- getNumCapabilities
  let task i = do
        let live = [i..i+127]
        refs <- mapM newStablePtr live
        let total n = do
              xs <- mapM deRefStablePtr refs
              pure (n + fromIntegral (sum xs))
        bracket (wrap total) freeHaskellFunPtr $ \fun -> do
          performBlockingMajorGC
          apply fun (if mutant ctx then 0 else 1)
            >>= same "callback over stable pointers" (1 + fromIntegral (sum live))
        withArrayLen refs $ \n p -> releaseBatch p (fromIntegral n)
  at ctx "invoking function pointers and releasing batches"
  void (onCaps [task i | i <- [1..caps]])
  performBlockingMajorGC
  pure ("batches=" ++ show caps)

-- Set a positive allowance, disable enforcement, then exceed it with
-- live allocation. The counter keeps recording even without enforcement.
allowance :: Ctx -> IO String
allowance ctx = do
  caps <- getNumCapabilities
  let work i = do
        C.setAllocationCounter 65536
        C.enableAllocationLimit
        C.disableAllocationLimit
        let xs = [i .. i + if mutant ctx then 1 else 8192]
        cells <- mapM newMVar xs
        n <- C.getAllocationCounter
        performBlockingMajorGC
        mapM readMVar cells >>= same "contents after allocation" xs
        require (n < 0) ("expected a negative remaining allowance, got " ++ show n)
  void $ onCaps [work i | i <- [1..caps]]
  pure "counted past the disabled limit"

main :: IO ()
main = runChecks
  [ Check "mapped-file" 30 mapped
  , Check "many-workers" 30 crowd
  , Check "stable-callback" 30 callbacks
  , Check "allocation-off" 30 allowance
  ] []
