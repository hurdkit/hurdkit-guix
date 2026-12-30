module Main (main) where

import Control.Concurrent
import Control.Concurrent.STM
import Control.Exception
import Control.Monad
import qualified Data.ByteString.Char8 as B
import Rc
import System.Environment
import System.Exit
import System.IO
import qualified System.Posix.Env as Env
import qualified System.Posix.IO as P
import qualified System.Posix.IO.ByteString as Bytes
import qualified System.Posix.Process as Proc
import qualified System.Posix.Signals as S
import System.Process

-- Only this native thread changes its mask. No signal is sent.
signalMask :: Ctx -> IO String
signalMask ctx = runInBoundThread $ bracket S.getSignalMask S.setSignalMask $ \_ -> do
  let sig = S.sigUSR2
      set = S.addSignal sig S.emptySignalSet
      blocked = S.inSignalSet sig <$> S.getSignalMask
  S.blockSignals set
  yield
  blocked >>= same "after block" True
  unless (mutant ctx) (S.unblockSignals set)
  blocked >>= same "after unblock" False
  pure "blocked, yielded and unblocked on one native thread"

afterExec :: [String] -> IO ()
afterExec [parent] = do
  pid <- Proc.getProcessID
  group <- Proc.getProcessGroupID
  ppid <- Proc.getParentProcessID
  tag <- Env.getEnv "RC_EXEC"
  let result
        | pid /= group = 31
        | show ppid /= parent = 32
        | tag /= Just "inherited" = 33
        | otherwise = 34
  Proc.exitImmediately (ExitFailure result)
afterExec _ = fail "expected parent process ID"

-- After fork the runtime has discarded the parent's other native
-- threads. Let every capability dispatch a fresh I/O event before exec
-- can tear the new workers down.
readyAfterFork :: Int -> IO ()
readyAfterFork caps = do
  getNumCapabilities >>= same "capabilities after fork" caps
  void $ onCaps $ replicate caps $ do
    (r,w) <- P.createPipe
    (ready,_) <- threadWaitReadSTM r
    P.fdWrite w "r" >>= same "fork pipe write" 1
    atomically ready
    Bytes.fdRead r 1 >>= same "fork pipe reply" (B.pack "r")
    P.closeFd r
    P.closeFd w

-- The byte is an acknowledgement that setsid succeeded. The new group
-- can be waited on from then until the child's exit status is collected.
session :: Ctx -> IO String
session ctx = do
  name <- getProgName
  parent <- Proc.getProcessID
  env0 <- getEnvironment
  caps <- getNumCapabilities
  let tag = if mutant ctx then "wrong" else "inherited"
      vars = ("RC_EXEC",tag) : filter ((/= "RC_EXEC") . fst) env0
  (r,w) <- P.createPipe
  at ctx "forking a session leader"
  pid <- mask_ $ Proc.forkProcessWithUnmask $ \unmask -> unmask $ do
    P.closeFd r
    readyAfterFork caps
    _ <- Proc.createSession
    P.fdWrite w "1" >>= same "acknowledgement" 1
    P.closeFd w
    Proc.executeFile ("./" ++ name) False ["after-exec",show parent] (Just vars)
  P.closeFd w
  result <- Bytes.fdRead r 1 `finally` P.closeFd r
  same "session ready" (B.pack "1") result
  at ctx "waiting for session leader by process group"
  status <- Proc.getGroupProcessStatus True False pid
  same "exec exit code (31 group, 32 parent, 33 environment)"
       (Just (pid,Proc.Exited (ExitFailure 34))) status
  pure "new session, environment and group status"

handler :: [String] -> IO ()
handler args = do
  done <- newEmptyMVar
  _ <- S.installHandler S.sigTERM (S.Catch (putMVar done ())) Nothing
  putStrLn "ready"
  hFlush stdout
  takeMVar done
  exitWith (if args == ["wrong"] then ExitSuccess else ExitFailure 42)

terminate :: Ctx -> IO String
terminate ctx = do
  name <- getProgName
  let config = (proc ("./" ++ name) ("handler" : ["wrong" | mutant ctx])) {std_out=CreatePipe}
  withCreateProcess config $ \_ output _ ph -> do
    out <- maybe (failed "expected a pipe, got no handle") pure output
    hGetLine out >>= same "handler installed" "ready"
    at ctx "terminating child"
    terminateProcess ph
    status <- waitForProcess ph
    same "child caught TERM" (ExitFailure 42) status
    pure "child caught TERM and returned its own status"

main :: IO ()
main = runChecks
  [ Check "signal-mask" 30 signalMask
  , Check "exec-session" 30 session
  , Check "child-term" 30 terminate
  ] [("after-exec",afterExec), ("handler",handler)]
