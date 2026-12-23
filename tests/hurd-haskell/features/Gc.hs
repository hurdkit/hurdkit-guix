-- | The collector with several capabilities and different settings.  Each
-- check is run with the runtime options it names; the result of the work has
-- to be exact and the statistics have to show that the setting was in force.
--
--   gc-parallel  -N4 -T         the last major GC had a thread per capability
--   gc-threads   -N4 -qn2 -T    the same, with two of them collecting
--   gc-serial    -N4 -qg -T     it had one thread
--   gc-nursery   -N4 -A64k -T   hundreds of collections
--   gc-idle      -N4 -I0.01 -A64m -T  major GCs which only idleness asks for
--   nonmoving    (runs itself with --nonmoving-gc and reads the eventlog)
--
-- The number of threads that -qn leaves idle is not in the statistics:
-- gc-threads shows that the program runs right with it.
module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.IORef
import qualified Data.Map.Strict as M
import GHC.Stats
import System.Exit
import System.Mem
import EventlogReader
import Rc

keys, threads :: Int
keys = 2000
threads = 8

-- | Round r builds a map, keeps its even keys and holds the last three such
-- maps, so that old cells come to point at young data.
churn :: Ctx -> Int -> IO ()
churn ctx rounds = do
  _ <- onCaps
    [ do cell <- newIORef []
         forM_ [1 .. rounds] $ \r -> do
           when (t == 0) (at ctx ("round " ++ show r))
           let m = M.fromList [ (k, k + r) | k <- [1 .. keys] ]
               kept = M.filterWithKey (\k _ -> even k) m
           _ <- evaluate kept
           modifyIORef' cell (take 3 . ((r, kept) :))
           held <- readIORef cell
           forM_ held $ \(r', m') ->
             same ("sum of round " ++ show r') (wanted r') (added (M.elems m'))
    | t <- [0 .. threads - 1] ]
  pure ()
  where
    half = keys `div` 2
    wanted r = half * (half + 1) + r * half

stats :: IO RTSStats
stats = do
  on <- getRTSStatsEnabled
  require on "run with +RTS -T"
  getRTSStats

lastThreads :: Ctx -> (Int -> Int) -> IO String
lastThreads ctx wanted = do
  caps <- getNumCapabilities
  when (caps < 2) (skip "one capability")
  churn ctx 60
  performMajorGC
  s <- stats
  let used = fromIntegral (gcdetails_threads (gc s))
  same "threads of the last major GC" (wanted caps) used
  pure ("gc-threads=" ++ show used ++ " gcs=" ++ show (gcs s))

nursery :: Ctx -> IO String
nursery ctx = do
  churn ctx 60
  s <- stats
  require (gcs s >= 500) ("only " ++ show (gcs s) ++ " collections")
  pure ("gcs=" ++ show (gcs s) ++ " major=" ++ show (major_gcs s))

idle :: Ctx -> IO String
idle ctx = do
  forM_ [1 .. 20 :: Int] $ \i -> do
    at ctx ("pause " ++ show i)
    totals <- onCaps [ evaluate (added [1 .. i * 100 + t]) | t <- [0 .. 3] ]
    same "sums" [ n * (n + 1) `div` 2 | t <- [0 .. 3], let n = i * 100 + t ] totals
    threadDelay 50000
  s <- stats
  require (major_gcs s >= 5) ("major GCs while idle: " ++ show (major_gcs s))
  pure ("major=" ++ show (major_gcs s))

-- | Maps which live through many major collections and are changed all the
-- while; the main thread asks for the collections.
mutate :: [String] -> IO ()
mutate _ = do
  let size = 20000
      updates = 40000
  done <- newEmptyMVar
  forM_ [0 .. 3] $ \t -> forkOn t $ do
    cell <- newIORef (M.fromList [ (k, t) | k <- [0 .. size - 1] ])
    forM_ [0 .. updates - 1] $ \u -> do
      modifyIORef' cell (M.adjust (+ 1) (u `mod` size))
      when (u `mod` 100 == 0) $ evaluate (added [1 .. 1000 + u `mod` 7]) >> pure ()
    m <- readIORef cell
    putMVar done (m == M.fromList [ (k, t + updates `div` size) | k <- [0 .. size - 1] ])
  forM_ [1 .. 20 :: Int] $ \_ -> performMajorGC >> yield
  right <- replicateM 4 (takeMVar done)
  unless (and right) $ putStrLn "a map is wrong" >> exitFailure

nonmoving :: Ctx -> IO String
nonmoving ctx = do
  let file = "nonmoving.eventlog"
  forget file
  at ctx "running the work"
  _ <- runSelf ["mutate"]
         (["--nonmoving-gc" | not (mutant ctx)]
          ++ ["-N4", "-A256k", "-lsgun", "-ol" ++ file])
  es <- readEvents file >>= either (failed . ("eventlog: " ++)) pure
  let count kind = length (filter ((== kind) . eventType) es)
      (begun, ended) = (count 200, count 201)
  require (ended >= 3 && begun >= ended)
    ("concurrent marks begun " ++ show begun ++ ", ended " ++ show ended)
  pure ("marks-begun=" ++ show begun ++ " ended=" ++ show ended)

main :: IO ()
main = runChecks
  [ Check "gc-parallel" 120 (\c -> lastThreads c id)
  , Check "gc-threads" 120 (\c -> lastThreads c id)
  , Check "gc-serial" 120 (\c -> lastThreads c (const 1))
  , Check "gc-nursery" 120 nursery
  , Check "gc-idle" 60 idle
  , Check "nonmoving" 120 nonmoving
  ]
  [ ("mutate", mutate) ]
