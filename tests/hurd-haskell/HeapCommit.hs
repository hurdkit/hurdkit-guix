{-# LANGUAGE ForeignFunctionInterface #-}

-- | Does the runtime's reuse of freed heap memory hold up?
--
-- Both modes fill the heap with objects of a megablock each, drop them,
-- collect, and fill it again, so that the runtime commits blocks it has used
-- before.
--
-- "reuse": the objects are written to, and the machine's free memory must not
-- keep falling.  New memory mapped over part of a region leaves the old pages
-- allocated on GNU Mach.
--
-- "race [SECONDS]": C threads map and unmap a megabyte at a time meanwhile.
-- None of their mappings may land in the runtime's heap; a runtime which
-- commits by unmapping first and mapping second loses such a range to them
-- and dies with "Unable to commit".
--
-- One verdict line, "RTS threaded heap-<mode> PASS|FAIL ..."; the exit status
-- is non-zero unless it says PASS.  Build with -threaded, together with
-- heap_commit.c.
module Main (main) where

import Control.Monad
import Foreign
import Foreign.C
import GHC.Clock (getMonotonicTime)
import GHC.ForeignPtr (mallocPlainForeignPtrBytes)
import System.Environment
import System.Exit
import System.IO
import System.Mem (performMajorGC)

foreign import ccall unsafe "hc_free_mib" freeMiB :: IO CLong
foreign import ccall unsafe "hc_note_cpu" noteCpu :: IO ()
foreign import ccall unsafe "hc_cpus_seen" cpusSeen :: IO CInt
foreign import ccall unsafe "hc_fill_below_heap" fillBelowHeap :: IO CInt
foreign import ccall unsafe "hc_start_mappers" startMappers :: CInt -> IO CInt
foreign import ccall safe "hc_stop_mappers" stopMappers :: Ptr CLong -> IO CLong

-- | A large object which takes a megablock of its own.
objectBytes :: Int
objectBytes = 1000000

-- | Allocate that many objects, hold them all at once, then free them.
cycleHeap :: Bool -> Int -> IO ()
cycleHeap write count = do
  objects <- replicateM count $ do
    object <- mallocPlainForeignPtrBytes objectBytes :: IO (ForeignPtr Word8)
    when write $ withForeignPtr object $ \p -> fillBytes p 1 objectBytes
    pure object
  mapM_ touchForeignPtr objects
  -- collected, the megablocks go back to the runtime's free list
  replicateM_ 2 performMajorGC

reuse :: IO Bool
reuse = do
  let count = 256
  cycleHeap True count
  before <- freeMiB
  replicateM_ 3 (cycleHeap True count)
  after <- freeMiB
  let lost = before - after
      ok = before > 0 && after > 0 && lost < fromIntegral count `div` 2
  putStrLn $ "RTS threaded heap-reuse " ++ verdict ok
    ++ " lost-mib=" ++ show lost ++ " part-mib=" ++ show count
  pure ok

race :: Double -> IO Bool
race seconds = do
  filled <- fillBelowHeap
  when (filled < 0) $ die "cannot fill the free ranges below the heap"
  started <- startMappers 3
  unless (started == 3) $ die "cannot start the mapping threads"
  start <- getMonotonicTime
  let loop n = do
        noteCpu
        cycleHeap False 64
        now <- getMonotonicTime
        if now - start < seconds then loop (n + 1) else pure (n + 1 :: Int)
  cycles <- loop 0
  alloca $ \mappings -> do
    intruded <- stopMappers mappings
    mapped <- peek mappings
    processors <- cpusSeen
    let ok = intruded == 0 && mapped > 0
    putStrLn $ "RTS threaded heap-race " ++ verdict ok
      ++ " cycles=" ++ show cycles ++ " others-mapped=" ++ show mapped
      ++ " intruded=" ++ show intruded ++ " filled=" ++ show filled
      ++ " processors-seen=" ++ show processors
    pure ok

verdict :: Bool -> String
verdict ok = if ok then "PASS" else "FAIL"

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  ok <- case args of
    ["reuse"] -> reuse
    ["race"] -> race 60
    ["race", s] -> race (read s)
    _ -> die "usage: heap-commit reuse|race [SECONDS]"
  unless ok exitFailure
