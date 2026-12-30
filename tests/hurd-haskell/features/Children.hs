module Main (main) where

import Control.Concurrent
import Control.Exception (bracket)
import Control.Monad
import Rc
import System.Environment (getProgName)
import System.Exit
import System.IO
import qualified System.Posix.Process as P
import qualified System.Posix.Signals as S
import System.Process

-- Only interrupt our own child, after it has installed the handler and
-- both ends agree it is the leader of a fresh process group.
child :: [String] -> IO ()
child _ = do
  received <- newEmptyMVar
  _ <- S.installHandler S.sigINT (S.Catch (putMVar received ())) Nothing
  pid <- P.getProcessID
  parent <- P.getParentProcessID
  group <- P.getProcessGroupID
  print (pid, parent, group)
  hFlush stdout
  takeMVar received
  exitWith (ExitFailure 23)

processGroup :: Ctx -> IO String
processGroup ctx = do
  name <- getProgName
  parent <- P.getProcessID
  let config = (proc ("./" ++ name) ["child"])
        { std_out = CreatePipe, create_group = not (mutant ctx) }
  withCreateProcess config $ \_ output _ ph -> do
    out <- maybe (failed "expected a pipe from the child, got no handle") pure output
    at ctx "waiting for child group and signal handler"
    pid <- getPid ph >>= maybe (failed "expected live child, got no pid") pure
    hGetLine out >>= same "child, parent and group IDs" (show (pid, parent, pid))
    P.getProcessGroupIDOf pid >>= same "child's group" pid
    getProcessExitCode ph >>= same "status before interrupt" Nothing
    at ctx "interrupting child group"
    interruptProcessGroupOf ph
    caps <- getNumCapabilities
    at ctx "reaping child"
    codes <- onCaps (replicate (caps + 1) (waitForProcess ph))
    same "all waiters must see the child's exit code"
      (replicate (caps + 1) (ExitFailure 23)) codes
    getProcessExitCode ph >>= same "cached child status" (Just (ExitFailure 23))
    pure ("waiters=" ++ show (caps + 1))

handlers :: Ctx -> IO String
handlers ctx = do
  pid <- P.getProcessID
  replies <- newEmptyMVar
  let sig = S.sigUSR1
      handler n = S.CatchInfo (\info -> putMVar replies (n :: Int, S.siginfoSignal info))
      install action = S.installHandler sig action Nothing
      ask n = do
        at ctx ("signal handler " ++ show n)
        S.signalProcess sig pid
        takeMVar replies >>= same "which handler and signal" (n,sig)
  bracket (install (handler 1)) install $ \_ -> do
    ask 1
    old <- install (handler 2)
    ask 2
    unless (mutant ctx) (void (install old))
    ask 1
  pure "original handler restored"

main :: IO ()
main = runChecks [Check "child-group" 30 processGroup, Check "signal-info" 30 handlers]
                 [("child", child)]
