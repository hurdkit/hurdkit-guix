{-# LANGUAGE ForeignFunctionInterface #-}

module Main (main) where

import Control.Concurrent
import Control.Monad
import Data.List (isInfixOf)
import GHC.Profiling
import Rc
import System.IO
import System.Mem

foreign import ccall unsafe "setUserEra" setEra :: Word -> IO ()
foreign import ccall unsafe "getUserEra" getEra :: IO Word
foreign import ccall unsafe "incrementUserEra" incrementEra :: Word -> IO Word

work :: [String] -> IO ()
work args = do
  caps <- getNumCapabilities
  setEra 73
  startProfTimer
  unless (args == ["same"]) (void (incrementEra 1))
  before <- getEra
  cells <- onCaps [mapM newMVar [i..i+1023] | i <- [1..caps]]
  stopProfTimer
  requestHeapCensus
  performBlockingMajorGC
  after <- getEra
  forM_ (zip [1..] cells) $ \(i,refs) ->
    mapM readMVar refs >>= same "profiled allocations" [i..i+1023]
  print (before,after)

eras :: Ctx -> IO String
eras ctx = do
  caps <- getNumCapabilities
  (stem,h) <- openBinaryTempFile "." "rc-era"
  hClose h
  out <- runSelf ("work" : ["same" | mutant ctx])
        ["-N" ++ show caps, "-pj", "-he", "-po" ++ stem, "-A8m",
         "--no-automatic-time-samples", "--no-automatic-heap-samples",
         "--automatic-era-increment"]
  same "manual and automatic era increments" "(74,75)\n" out
  hp <- readFile' (stem ++ ".hp")
  let totals = [read bytes :: Integer | line <- lines hp, ["74",bytes] <- [words line]]
  require (sum totals > 0) ("expected live data in era 74, got " ++ take 240 hp)
  report <- readFile' (stem ++ ".prof")
  forM_ ["\"cost_centres\"", "\"profile\"", "\"work\""] $ \field ->
    require (field `isInfixOf` report)
      ("expected " ++ field ++ " in profile, got " ++ take 120 report)
  pure ("profiled bytes in era 74=" ++ show (sum totals))

main :: IO ()
main = runChecks [Check "profile-era" 30 eras] [("work",work)]
