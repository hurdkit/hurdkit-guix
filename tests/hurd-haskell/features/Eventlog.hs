{-# LANGUAGE ScopedTypeVariables #-}

-- | The eventlog of a threaded program under load: it reads from the first
-- byte to the last, and holds every marker the program wrote exactly once.
--
--   eventlog-form  the file is well formed (the mutant cuts its last byte)
--   eventlog       the events are all there (the mutant leaves a marker out)
module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C
import Data.List (sort)
import Debug.Trace
import System.Mem
import EventlogReader
import Rc

threads, steps :: Int
threads = 8
steps = 200

marker :: Int -> Int -> String
marker t i = "rc " ++ show t ++ " " ++ show i

work :: [String] -> IO ()
work args = do
  let skipped = if args == ["mutant"] then Just (marker 3 17) else Nothing
  _ <- onCaps
    [ forM_ [1 .. steps] $ \i -> do
        unless (skipped == Just (marker t i)) (traceMarkerIO (marker t i))
        _ <- evaluate (added [1 .. 2000 + i])
        when (i `mod` 50 == 0) performGC
        when (i `mod` 7 == 0) yield
    | t <- [0 .. threads - 1] ]
  pure ()

logged :: Ctx -> [String] -> IO FilePath
logged ctx workArgs = do
  let file = "load.eventlog"
  forget file
  at ctx "running the work"
  _ <- runSelf ("work" : workArgs) ["-N4", "-A64k", "-l", "-ol" ++ file]
  pure file

readWhole :: FilePath -> IO [Event]
readWhole file = readEvents file >>= either (failed . ("eventlog: " ++)) pure

form :: Ctx -> IO String
form ctx = do
  file <- logged ctx []
  when (mutant ctx) $ do
    bytes <- B.readFile file
    B.writeFile file (B.take (B.length bytes - 1) bytes)
  es <- readWhole file
  require (length es > threads * steps) ("only " ++ show (length es) ++ " events")
  pure ("events=" ++ show (length es))

content :: Ctx -> IO String
content ctx = do
  file <- logged ctx ["mutant" | mutant ctx]
  es <- readWhole file
  let count kind = length (filter ((== kind) . eventType) es)
      written = sort [ C.unpack (eventData e) | e <- es, eventType e == 58
                     , C.pack "rc " `B.isPrefixOf` eventData e ]
      wanted = sort [ marker t i | t <- [0 .. threads - 1], i <- [1 .. steps] ]
  require (written == wanted)
    ("markers: " ++ show (length written) ++ " of " ++ show (length wanted))
  require (count 0 >= threads) ("threads created: " ++ show (count 0))
  require (count 9 > 0 && count 9 == count 10)
    ("collections begun " ++ show (count 9) ++ ", ended " ++ show (count 10))
  pure (unwords [ "markers=" ++ show (length written)
                , "threads=" ++ show (count 0), "gcs=" ++ show (count 9) ])

main :: IO ()
main = runChecks
  [ Check "eventlog-form" 120 form, Check "eventlog" 120 content ]
  [ ("work", work) ]
