module Main (main) where

import Control.Exception
import Control.Monad
import qualified Data.ByteString.Char8 as B
import GHC.IO.Handle (hDuplicate)
import GHC.IO.Handle.Lock
import Rc
import System.IO
import qualified System.Posix.Files as F
import qualified System.Posix.IO as P
import qualified System.Posix.IO.ByteString as Bytes
import qualified System.Posix.Semaphore as S
import qualified System.Posix.SharedMem as M
import qualified System.Posix.Terminal as T
import qualified System.Posix.Unistd as U

-- Each process has its own file in the test output directory.
scratch :: (FilePath -> IO a) -> IO a
scratch action = do
  (name,h) <- openBinaryTempFile "." "rc-file"
  hClose h
  action name

relative :: Ctx -> IO String
relative ctx = scratch $ \name ->
  bracket (P.openFd "." P.ReadOnly P.defaultFileFlags {P.directory=True}) P.closeFd $ \dir -> do
    let flags = P.defaultFileFlags {P.cloexec=True}
    bracket (P.openFdAt (Just dir) name P.ReadWrite flags) P.closeFd $ \fd -> do
      P.queryFdOption fd P.CloseOnExec >>= same "opened close-on-exec" True
      P.fdWrite fd "abcdefgh" >>= same "bytes written" 8
      bracket (P.dup fd) P.closeFd $ \other -> do
        P.queryFdOption other P.CloseOnExec >>= same "duplicate close-on-exec" False
        P.setFdOption other P.CloseOnExec True
        P.queryFdOption other P.CloseOnExec >>= same "set close-on-exec" True
        P.fdSeek other AbsoluteSeek 2 >>= same "duplicate seek" 2
        Bytes.fdRead fd 2 >>= same "shared offset" (B.pack "cd")
        unless (mutant ctx) (F.setFdSize other 4)
      U.fileSynchroniseDataOnly fd
      U.fileSynchronise fd
      F.fileSize <$> F.getFdStatus fd >>= same "size after truncate" 4
      F.setFdTimesHiRes fd 1234 5678
      F.modificationTimeHiRes <$> F.getFileStatus name >>= same "explicit mtime" 5678
      pure "shared offset, separate descriptor flags, length and mtime"

tryReader :: [String] -> IO ()
tryReader [name] = withBinaryFile name ReadMode $ \h -> do
  acquired <- hTryLock h SharedLock
  when acquired (hUnlock h)
  print acquired
tryReader _ = fail "expected a file name"

handleLock :: Ctx -> IO String
handleLock ctx = scratch $ \name ->
  withBinaryFile name ReadWriteMode $ \h -> do
    let reader = runSelf ["reader", name] []
    hLock h (if mutant ctx then SharedLock else ExclusiveLock)
    reader >>= same "reader with writer locked" "False\n"
    bracket (hDuplicate h) hClose hUnlock
    reader >>= same "reader after unlock through duplicate" "True\n"
    pure "duplicate released the writer lock"

terminal :: Ctx -> IO String
terminal ctx = bracket T.openPseudoTerminal (\(m,s) -> P.closeFd s >> P.closeFd m) $ \(m,s) -> do
  T.queryTerminal s >>= same "slave is a terminal" True
  attrs <- T.getTerminalAttributes s
  let raw = T.withTime (T.withMinInput
              (T.withoutMode (T.withoutMode attrs T.ProcessInput) T.EnableEcho) 1) 0
      requested = if mutant ctx then T.withMode raw T.EnableEcho else raw
  T.setTerminalAttributes s requested T.Immediately
  actual <- T.getTerminalAttributes s
  same "canonical, echo, minimum, timeout" (False,False,1,0)
    (T.terminalMode T.ProcessInput actual, T.terminalMode T.EnableEcho actual,
     T.minInput actual, T.inputTime actual)
  P.fdWrite m "q" >>= same "master write" 1
  Bytes.fdRead s 1 >>= same "raw slave input" (B.pack "q")
  T.setTerminalAttributes s attrs T.Immediately
  pure "raw input without newline"

-- Exclusive creation ensures that we never unlink another test's name.
semaphore :: Ctx -> IO String
semaphore ctx = do
  sem <- S.semOpen "/ghc-rc-count" (S.OpenSemFlags True True) 0o600 1
  S.semUnlink "/ghc-rc-count"
  S.semTryWait sem >>= same "first acquisition" True
  S.semTryWait sem >>= same "empty semaphore" False
  S.semPost sem
  when (mutant ctx) (S.semPost sem)
  S.semWait sem
  S.semGetValue sem >>= same "balance after one post and wait" 0
  pure "unlinked semaphore balanced"

shared :: Ctx -> IO String
shared ctx = do
  let create = M.shmOpen "/ghc-rc-memory" (M.ShmOpenFlags True True True False) 0o600
      open = M.shmOpen "/ghc-rc-memory" (M.ShmOpenFlags False False False False) 0o600
  bracket create P.closeFd $ \writer ->
    bracket (open `finally` M.shmUnlink "/ghc-rc-memory") P.closeFd $ \reader -> do
      F.setFdSize writer 4
      P.fdWrite writer (if mutant ctx then "fail" else "data") >>= same "write" 4
      Bytes.fdRead reader 4 >>= same "read after unlink" (B.pack "data")
      pure "two opens, one object"

main :: IO ()
main = runChecks
  [ Check "fd-relative" 30 relative
  , Check "handle-lock" 30 handleLock
  , Check "pty-mode" 30 terminal
  , Check "named-sem" 30 semaphore
  , Check "shared-fd" 30 shared
  ] [("reader", tryReader)]
