module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import qualified Data.ByteString as B
import Data.IORef
import Foreign.Ptr
import Foreign.StablePtr
import GHC.Compact
import GHC.Compact.Serialized
import GHC.Stats
import Rc
import System.CPUTime
import System.Mem
import System.Mem.Weak
import qualified System.Posix.Process as P

-- Keep the source alive during import so that the importer must fix up
-- pointers to a different block. Only import bytes from this process.
regions :: Ctx -> IO String
regions ctx = do
  caps <- getNumCapabilities
  arena <- compactSized 4096 True [caps]
  compactResize arena 8192
  at ctx "concurrent additions"
  let chunk i = [1000 * i .. 1000 * i + 999]
  parts <- onCaps [compactAdd arena (chunk i) | i <- [1 .. caps]]
  let roots = map getCompact parts
  forM_ roots $ \xs -> inCompact arena xs >>= same "region membership" True
  final <- compactAddWithSharing arena (if mutant ctx then drop 1 roots else roots)
  bytes <- compactSize final
  at ctx "copying compact blocks"
  copy <- withSerializedCompact final $ \info -> do
    let blocks = serializedCompactBlockList info
    require (length blocks > 1) ("expected multiple blocks, got " ++ show (length blocks))
    strings <- forM blocks $ \(ptr,len) -> B.packCStringLen (castPtr ptr, fromIntegral len)
    importCompactByteStrings info strings >>= maybe (failed "expected a valid import, got Nothing") pure
  performBlockingMajorGC
  let value = getCompact copy
  same "imported list count" caps (length value)
  isCompact value >>= same "imported data is compact" True
  inCompact arena value >>= same "imported root belongs to source" False
  same "imported lists" (map chunk [1 .. caps]) value
  pure ("bytes=" ++ show bytes ++ " lists=" ++ show caps)

-- Make the key live across both collections independently of the weak
-- pointer. Racing explicit finalizers must run its action exactly once.
lifetime :: Ctx -> IO String
lifetime ctx = do
  caps <- getNumCapabilities
  key <- newMVar caps
  calls <- newIORef (0 :: Int)
  let record = atomicModifyIORef' calls (\n -> (n+1, ()))
  bracket (newStablePtr key) freeStablePtr $ \root -> do
    weak <- mkWeakMVar key record
    performBlockingMajorGC
    alive <- deRefWeak weak
    same "live weak key" True (alive == Just key)
    at ctx "concurrent finalization"
    void $ onCaps (replicate (caps+1) (finalize weak))
    when (mutant ctx) record
    performBlockingMajorGC
    deRefStablePtr (castPtrToStablePtr (castStablePtrToPtr root))
      >>= readMVar >>= same "stable key after collection" caps
    dead <- deRefWeak weak
    same "explicitly finalized key" True (dead == Nothing)
    readIORef calls >>= same "number of finalizers" 1
    pure ("finalize callers=" ++ show (caps+1))

-- Exercise large pinned objects in each nursery. Keep the references
-- across a minor and a blocking major collection before reading them.
accounting :: Ctx -> IO String
accounting ctx = do
  enabled <- getRTSStatsEnabled
  require enabled "expected enabled statistics, got disabled"
  caps <- getNumCapabilities
  performBlockingMajorGC
  old <- getRTSStats
  let size = 1024 * 1024
      alloc i = evaluate (B.replicate (if mutant ctx then 1 else size) (fromIntegral i))
  bufs <- onCaps [alloc i | i <- [1 .. caps]]
  performMinorGC
  performBlockingMajorGC
  new <- getRTSStats
  let actual = allocated_bytes new - allocated_bytes old
      need = fromIntegral (size * caps)
  require (actual >= need)
    ("expected at least " ++ show need ++ " allocated bytes, got " ++ show actual)
  require (major_gcs new > major_gcs old)
    ("expected a major collection, got counts " ++ show (major_gcs old, major_gcs new))
  forM_ (zip [1 .. caps] bufs) $ \(i,buf) ->
    same "pinned bytes after collection" size (B.count (fromIntegral i) buf)
  pure ("allocated=" ++ show actual ++ " payload=" ++ show need)

cpu :: Ctx -> IO String
cpu ctx = do
  at ctx "waiting for a charged process tick"
  initial <- P.getProcessTimes
  let charge i = do
        void (evaluate (added [i .. i+100000]))
        ts <- P.getProcessTimes
        if P.userTime ts > P.userTime initial then pure ts else charge (i+1)
  ts <- charge 1
  ps <- getCPUTime
  -- Force this potentially failing query inside the check, including
  -- when the broken counter would short-circuit the comparison.
  precision <- evaluate cpuTimePrecision
  stats <- getRTSStats
  let time = if mutant ctx then P.childUserTime ts else P.userTime ts + P.systemTime ts
      measured = show (time,ps,precision,cpu_ns stats,elapsed_ns stats)
  require (time > 0 && ps > 0 && precision > 0 && cpu_ns stats > 0 && elapsed_ns stats > 0)
          ("expected positive process ticks, ps, precision and RTS times, got " ++ measured)
  pure measured

main :: IO ()
main = runChecks
  [ Check "compact-copy" 30 regions
  , Check "weak-once" 30 lifetime
  , Check "pinned-gc" 30 accounting
  , Check "cpu-accounting" 30 cpu
  ] []
