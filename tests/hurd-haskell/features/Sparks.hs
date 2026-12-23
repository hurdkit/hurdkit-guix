-- | par and pseq: the sum is right, every par is counted once in the
-- runtime's statistics, at least one spark was run by a spark thread, and no
-- spark is counted twice.  The program runs itself to get the statistics.
module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.List (isPrefixOf)
import GHC.Conc (par, pseq)
import System.Exit
import System.IO.Unsafe
import Rc

sparks :: Int
sparks = 5000

term :: Int -> Int
term i = added [1 .. 200 + i `mod` 7]
{-# NOINLINE term #-}

sparkAll :: [Int] -> ()
sparkAll [] = ()
sparkAll (x : xs) = x `par` sparkAll xs

-- | One par whose value only a spark thread can compute first, then one par
-- for each term; the mutant leaves the last one out.
work :: [String] -> IO ()
work args = do
  ran <- newEmptyMVar
  let first = unsafePerformIO (putMVar ran () >> evaluate (term 0))
      terms = map term [1 .. sparks]
      wanted = sum [ m * (m + 1) `div` 2
                   | i <- [1 .. sparks], let m = 200 + i `mod` 7 ]
      sparked = if args == ["mutant"] then init terms else terms
  _ <- evaluate (first `par` ())
  takeMVar ran
  total <- evaluate (sparkAll sparked `pseq` sum terms)
  one <- evaluate first
  unless (total == wanted && one == term 0) $ do
    putStrLn ("wrong sum " ++ show total ++ " expected " ++ show wanted)
    exitFailure

check :: Ctx -> IO String
check ctx = do
  let file = "sparks.stats"
  forget file
  at ctx "running the work"
  _ <- runSelf ("work" : ["mutant" | mutant ctx])
               ["-N4", "-t" ++ file, "--machine-readable"]
  text <- readFile file
  let pairs = read (dropWhile (/= '[') text) :: [(String, String)]
      stat name = case lookup name [ (filter (/= ' ') k, v) | (k, v) <- pairs ] of
        Just v -> pure (read v :: Int)
        Nothing -> failed ("no " ++ name ++ " in the statistics")
  counted <- stat "sparks_count"
  converted <- stat "sparks_converted"
  overflowed <- stat "sparks_overflowed"
  dud <- stat "sparks_dud"
  gcd' <- stat "sparks_gcd"
  fizzled <- stat "sparks_fizzled"
  let detail = unwords
        [ "count=" ++ show counted, "converted=" ++ show converted
        , "overflowed=" ++ show overflowed, "dud=" ++ show dud
        , "gcd=" ++ show gcd', "fizzled=" ++ show fizzled ]
  require (counted == sparks + 1) ("one spark for each par expected: " ++ detail)
  require (converted >= 1) ("no spark was run: " ++ detail)
  require (converted + gcd' + fizzled <= counted - overflowed - dud)
          ("more sparks ended than were created: " ++ detail)
  pure detail

main :: IO ()
main = runChecks [Check "sparks" 120 check] [("work", work)]
