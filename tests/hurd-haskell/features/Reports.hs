-- | What the runtime writes about a threaded program.
--
--   heap-profile  +RTS -hT: the profile's samples open and close in pairs
--                 and show the data that was alive
--   stats         +RTS -S and -s: a line for each collection asked for, and
--                 the summary with processor times
module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.IORef
import Data.List (isInfixOf, isPrefixOf)
import System.Environment
import System.Exit
import System.Mem
import Rc

data Marker = Marker !Int

cells :: Int
cells = 100000

-- | The mutant lets the list go before the collections.
heapWork :: [String] -> IO ()
heapWork args = do
  kept <- newIORef (map Marker [1 .. cells])
  total <- readIORef kept >>= evaluate . added . map (\(Marker n) -> n)
  when (args == ["mutant"]) (writeIORef kept [])
  _ <- onCaps
    [ replicateM_ 5 (performMajorGC >> evaluate (added [1 .. 1000 + t]) >> yield)
    | t <- [0 .. 3] ]
  left <- readIORef kept >>= evaluate . added . map (\(Marker n) -> n)
  unless (total == cells * (cells + 1) `div` 2
          && (args == ["mutant"] || left == total)) exitFailure

-- | The sample blocks of a heap profile: their entries.
samples :: [String] -> Either String [[(String, Int)]]
samples = outside
  where
    outside [] = Right []
    outside (l : ls)
      | "BEGIN_SAMPLE " `isPrefixOf` l = inside (drop 13 l) [] ls
      | otherwise = outside ls
    inside when' _ [] = Left ("the sample at " ++ when' ++ " is not closed")
    inside when' entries (l : ls)
      | l == "END_SAMPLE " ++ when' = (reverse entries :) <$> outside ls
      | [name, bytes] <- words l, all (`elem` "0123456789") bytes =
          inside when' ((name, read bytes) : entries) ls
      | otherwise = Left ("unexpected line in a sample: " ++ take 80 l)

heapProfile :: Ctx -> IO String
heapProfile ctx = do
  name <- getProgName
  let file = name ++ ".hp"
  forget file
  at ctx "running the work"
  _ <- runSelf ("heap-work" : ["mutant" | mutant ctx]) ["-N4", "-hT", "-i0"]
  text <- readFile file
  require (take 4 text == "JOB ") "the profile does not start with its JOB line"
  blocks <- either failed pure (samples (lines text))
  let shows' block =
        sum [ b | (n, b) <- block, "Marker" `isInfixOf` n ] >= cells * 16
      with = length (filter shows' blocks)
  require (with >= 5)
    ("samples which show the data: " ++ show with ++ " of " ++ show (length blocks))
  pure ("samples=" ++ show (length blocks) ++ " with-the-data=" ++ show with)

burn :: Int -> Int -> Int
burn 0 acc = acc
burn n acc = burn (n - 1) (acc + n `mod` 3)
{-# NOINLINE burn #-}

-- | Ten major collections asked for; the mutant asks for three.
statsWork :: [String] -> IO ()
statsWork args = do
  _ <- onCaps [ evaluate (burn (100000000 + t) 0) | t <- [0 .. 3] ]
  replicateM_ (if args == ["mutant"] then 3 else 10) performMajorGC

stats :: Ctx -> IO String
stats ctx = do
  forget "gc.stats"
  forget "summary.stats"
  at ctx "running with -S"
  _ <- runSelf ("stats-work" : ["mutant" | mutant ctx]) ["-N4", "-A32m", "-Sgc.stats"]
  each <- lines <$> readFile "gc.stats"
  let majors = length (filter ("(Gen:  1)" `isInfixOf`) each)
      line word = case [ words l | l <- each, take 1 (words l) == [word] ] of
        (w : _) -> pure w
        [] -> failed ("no " ++ word ++ " line in the summary")
  require (majors >= 10) ("lines for major collections: " ++ show majors)
  forM_ ["TASKS:", "SPARKS:", "using -N4", "Total   time", "Productivity"] $ \what ->
    require (any (what `isInfixOf`) each) ("no \"" ++ what ++ "\" in the summary")
  mut <- line "MUT"
  seconds <- case mut of
    (_ : _ : s : _) -> pure (read (init s) :: Double)
    _ -> failed "the MUT line has no time"
  require (seconds > 0.02) ("MUT processor time " ++ show seconds ++ " s")
  at ctx "running with -s"
  _ <- runSelf ["stats-work"] ["-N4", "-ssummary.stats"]
  summary <- readFile "summary.stats"
  forM_ ["INIT    time", "GC      time", "Total   time"] $ \what ->
    require (what `isInfixOf` summary) ("-s: no " ++ what)
  pure ("major-lines=" ++ show majors ++ " mut-s=" ++ show seconds)

main :: IO ()
main = runChecks
  [ Check "heap-profile" 180 heapProfile, Check "stats" 180 stats ]
  [ ("heap-work", heapWork), ("stats-work", statsWork) ]
