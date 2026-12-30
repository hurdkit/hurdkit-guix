module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import qualified Data.ByteString.Char8 as B
import Data.List (sort)
import Debug.Trace
import EventlogReader
import GHC.Conc (getNumProcessors)
import GHC.Profiling
import qualified GHC.RTS.Flags as F
import Rc
import System.Environment
import System.Exit
import System.IO
import System.Mem
import System.Process

flags :: [String] -> IO ()
flags args = do
  f <- F.getRTSFlags
  caps <- getNumCapabilities
  let p = F.parFlags f
  print (args, caps, F.migrate p, F.maxLocalSparks p,
         F.installSignalHandlers (F.miscFlags f), F.parGcNoSyncWithIdle p)

startup :: Ctx -> IO String
startup ctx = do
  name <- getProgName
  caps <- getNumCapabilities
  cpus <- getNumProcessors
  inherited <- getEnvironment
  let environment = ("GHCRTS","-N1 -e41 -qi7") : filter ((/= "GHCRTS") . fst) inherited
      literal = ["+RTS","-e55","-RTS"]
      options = ["+RTS","-maxN" ++ show caps,"-qm","--install-signal-handlers=no"]
                ++ ["-e99" | not (mutant ctx)] ++ ["-RTS"]
  forM_ ["--RTS","--"] $ \end -> do
    let cmd = (proc ("./" ++ name) (["flags"] ++ options ++ [end] ++ literal))
                { env = Just environment }
        remain = [end | end == "--"] ++ literal
    (code,out,err) <- readCreateProcessWithExitCode cmd ""
    same ("option child " ++ err) ExitSuccess code
    same ("argument boundary " ++ end)
         (show (remain, min cpus caps, False, 99 :: Int, False, 7 :: Int) ++ "\n") out
  pure ("processors=" ++ show cpus ++ " limit=" ++ show caps)

collector :: Ctx -> IO String
collector _ = do
  f <- F.getRTSFlags
  let p = F.parFlags f
      g = F.gcFlags f
  same "generation count, squeezing, growth and return factors"
    (3,False,3,2) (F.generations g, F.squeezeUpdFrames g, F.oldGenFactor g, F.returnDecayFactor g)
  same "parallel collection and balancing generations"
    (True,1,True,2) (F.parGcEnabled p,F.parGcGen p,F.parGcLoadBalancingEnabled p,F.parGcLoadBalancingGen p)
  same "immediate return of unused pages" True (F.disableDelayedOsMemoryReturn (F.miscFlags f))
  -- Keep each generation reachable through an older reference.
  caps <- getNumCapabilities
  cells <- replicateM caps newEmptyMVar
  performBlockingMajorGC
  forM_ [1..3 :: Int] $ \i -> do
    void $ onCaps [putMVar cell $! B.replicate (1024*1024) (toEnum (i+64)) | cell <- cells]
    performMinorGC
    performBlockingMajorGC
    forM_ cells $ \cell -> do
      bytes <- takeMVar cell
      same "retained bytes" (1024*1024) (B.count (toEnum (i+64)) bytes)
  pure "three generations and retained buffers"

writeEvents :: [String] -> IO ()
writeEvents [file,mode] = do
  caps <- getNumCapabilities
  void $ onCaps [traceEventIO ("record " ++ show i) | i <- [1..caps]]
  when (mode == "complete") (traceMarkerIO "before flush")
  flushEventLog
  -- Inspect the file before normal RTS shutdown can flush it for us.
  content <- B.readFile file
  print (B.pack "before flush" `B.isInfixOf` content)
  traceMarkerIO "after flush"
writeEvents _ = fail "expected event file and mode"

eventFile :: Ctx -> IO String
eventFile ctx = do
  caps <- getNumCapabilities
  (file,h) <- openBinaryTempFile "." "rc.eventlog"
  hClose h
  out <- runSelf ["write-events",file,if mutant ctx then "missing" else "complete"]
                 ["-N" ++ show caps,"-l-au","-ol" ++ file]
  same "marker visible before shutdown" "True\n" out
  events <- readEvents file >>= either failed pure
  let messages kind = sort [B.unpack (eventData e) | e <- events, eventType e == kind]
  same "user messages" (sort ["record " ++ show i | i <- [1..caps]]) (messages 19)
  same "markers" ["after flush","before flush"] (messages 58)
  pure ("flushed messages=" ++ show caps)

sample :: [String] -> IO ()
sample args = do
  startHeapProfTimer
  stopHeapProfTimer
  forM_ [1..if args == ["short"] then 1 else 3 :: Int] $ \i -> do
    buf <- evaluate (B.replicate (65536+i) 'z')
    requestHeapCensus
    performBlockingMajorGC
    print (B.length buf)

censuses :: Ctx -> IO String
censuses ctx = do
  caps <- getNumCapabilities
  (file,h) <- openBinaryTempFile "." "rc.census"
  hClose h
  _ <- runSelf ("sample" : ["short" | mutant ctx])
        ["-N" ++ show caps, "-hT", "-i60", "--no-automatic-heap-samples",
         "-po" ++ file, "-l", "-ol" ++ file]
  events <- readEvents file >>= either failed pure
  let ids kind = [eventData e | e <- events, eventType e == kind]
  same "requested heap samples" 3 (length (ids 162))
  same "completed census IDs" (ids 162) (ids 165)
  pure "three manual samples"

main :: IO ()
main = runChecks
  [ Check "startup-options" 30 startup
  , Check "gc-options" 30 collector
  , Check "flush-events" 30 eventFile
  , Check "manual-census" 30 censuses
  ] [("flags",flags), ("write-events",writeEvents), ("sample",sample)]
