{-# LANGUAGE ForeignFunctionInterface #-}

-- | A thread stops all capabilities while the program ends, or while it forks.
-- It waits for one capability after the other, and keeps those it has.  The
-- moment is short, so each check tries it many times:
--
--   end-caps    the program ends while a thread sets the number of capabilities
--   end-fork    the program ends while a thread forks children, which end like
--               a program themselves
--   end-pause   the program ends while a C thread pauses the runtime
--   end-flush   the program ends while the ticker flushes the event log
--   fork-pause  children of forkProcess, without the C thread that was about to
--               pause the runtime, collect and end
--
-- With "mutant" a thread never gives its capability back.
module Main (main) where

import Control.Concurrent
import Control.Monad
import Foreign.ForeignPtr
import Foreign.Ptr
import Foreign.StablePtr
import Rc
import System.Exit
import System.Mem
import System.Posix.IO (fdWrite, stdOutput)
import System.Posix.Process
import System.Posix.Signals

foreign import ccall unsafe "rc_pause_again" pauseAgain :: IO ()
foreign import ccall safe "rc_pause_no_more" pauseNoMore :: IO ()
foreign import ccall unsafe "&rc_pause_finalizer" pauseFinalizer :: FunPtr (Ptr () -> IO ())
foreign import ccall unsafe "rc_keep_for_ever" keepForEver :: IO ()
foreign import ccall unsafe "rc_watch_children" watchChildren :: IO ()

end :: [String] -> IO ()
end args = do
  _ <- scheduleAlarm 20
  case args of
    ["caps"] -> forkIO_ (mapM_ setNumCapabilities (cycle [1 .. 4]))
    ["fork"] -> do
      watchChildren
      forkIO_ (forever (forkProcess (lastWords (pure ()))
                          >>= getProcessStatus True False))
    ["pause"] -> do
      -- Nothing collects what a stable pointer stands for.
      _ <- newForeignPtr pauseFinalizer nullPtr >>= newStablePtr
      pauseAgain
    ["flush"] -> pure ()
    _ -> forkIO_ keepForEver
  threadDelay 20000
  -- Not with putStrLn: a child that is forked while this thread writes, with
  -- the lock of stdout, waits for that lock when it ends.
  void (fdWrite stdOutput "end\n")
  where forkIO_ = void . forkIO

ends :: String -> [String] -> Ctx -> IO String
ends other options ctx = do
  let rounds = 40 :: Int
  forM_ [1 .. rounds] $ \n -> do
    at ctx ("waiting for the end of program " ++ show n)
    out <- runSelf ["end", if mutant ctx then "keep" else other] ("-N4" : options)
    withoutChildren out >>= same "output" "end\n"
  pure ("programs=" ++ show rounds)

forks :: [String] -> IO ()
forks args = do
  _ <- scheduleAlarm 60
  watchChildren
  pauseAgain
  forM_ [1 .. 40 :: Int] $ \n -> do
    pid <- forkProcess (if args == ["keep"] then keepForEver else performMajorGC)
    status <- getProcessStatus True False pid
    when (status /= Just (Exited ExitSuccess)) $
      putStrLn ("child " ++ show n ++ ": " ++ show status) >> exitFailure
  pauseNoMore
  putStrLn "end"

forked :: Ctx -> IO String
forked ctx = do
  at ctx "waiting for the children"
  out <- runSelf ["forks", if mutant ctx then "keep" else "collect"] ["-N4"]
  same "output" "end\n" out
  pure "children=40"

main :: IO ()
main = runChecks
  [ Check "end-caps" 120 (ends "caps" [])
  , Check "end-fork" 120 (ends "fork" [])
  , Check "end-pause" 120 (ends "pause" [])
  , Check "end-flush" 120 (ends "flush"
      ["-V0.001", "-l", "-ol/dev/null", "--eventlog-flush-interval=0.001"])
  , Check "fork-pause" 90 forked
  ]
  [("end", end), ("forks", forks)]
