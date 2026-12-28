{-# LANGUAGE CApiFFI #-}

-- | forkProcess while other threads are inside calls which take a lock of the
-- C library.  No thread of the child can release a lock which a thread of the
-- parent held, so the library has to set it free.  Each child makes the same
-- calls, in its first thread and in two more OS threads, and ends by returning.
-- The mutant has one child of which a thread does not come back.
module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.IORef
import Data.Word
import Foreign
import Foreign.C
import GHC.Clock
import System.Exit
import System.IO
import System.Posix.Process
import System.Posix.Signals
import System.Posix.Types
import Rc

foreign import capi safe "fcntl.h open" c_open :: CString -> CInt -> IO CInt
foreign import capi "fcntl.h value O_RDONLY" oRdonly :: CInt
foreign import capi "sys/resource.h value RLIMIT_NOFILE" rlimitNofile :: CInt
foreign import ccall safe "unistd.h read" c_read :: CInt -> Ptr Word8 -> CSize -> IO CSsize
foreign import ccall safe "unistd.h close" c_close :: CInt -> IO CInt
foreign import ccall safe "unistd.h getuid" c_getuid :: IO CUid
foreign import ccall safe "getrlimit" c_getrlimit :: CInt -> Ptr Word8 -> IO CInt
foreign import ccall safe "stdlib.h malloc" c_malloc :: CSize -> IO (Ptr Word8)
foreign import ccall safe "stdlib.h free" c_free :: Ptr Word8 -> IO ()
foreign import ccall safe "unistd.h sleep" c_sleep :: CUInt -> IO CUInt

-- | The calls, once each; True if all of them succeeded.
calls :: CUid -> IO Bool
calls user = withCString "/etc/passwd" $ \path ->
  allocaBytes 64 $ \buffer -> do
    fd <- c_open path oRdonly
    got <- c_read fd buffer 64
    closed <- c_close fd
    uid <- c_getuid
    limit <- c_getrlimit rlimitNofile buffer
    block <- c_malloc (256 * 1024)
    let allocated = block /= nullPtr
    when allocated $ poke block 1 >> c_free block
    pure (fd >= 0 && got > 0 && closed == 0 && uid == user && limit == 0
          && allocated)

child :: Bool -> CUid -> IO ()
child broken user = do
  own <- calls user
  boxes <- forM [1, 2 :: Int] $ \k -> do
    box <- newEmptyMVar
    _ <- forkOS $ do
      right <- calls user
      when (broken && k == 2) $ () <$ c_sleep 100000
      putMVar box right
    pure box
  others <- mapM takeMVar boxes
  unless (and (own : others)) $
    throwIO (userError "a call failed in the child")

-- | The child's end, if it comes before the deadline.
waitFor :: Word64 -> ProcessID -> IO (Maybe ProcessStatus)
waitFor deadline pid = do
  status <- getProcessStatus False False pid
  now <- getMonotonicTimeNSec
  case status of
    Nothing | now < deadline -> threadDelay 10000 >> waitFor deadline pid
    _ -> pure status

forking :: Ctx -> IO String
forking ctx = do
  let rounds = 100
      seconds = 10
      enough = 10               -- with so many hung the answer is clear
  caps <- getNumCapabilities
  user <- c_getuid
  passes <- newIORef (0 :: Int)
  stop <- newIORef False
  workers <- forM [0 .. 2 * caps - 1] $ \i -> do
    done <- newEmptyMVar
    let loop wrong = do
          halt <- readIORef stop
          if halt
            then putMVar done wrong
            else do
              right <- calls user
              atomicModifyIORef' passes (\n -> (n + 1, ()))
              loop (if right then wrong else wrong + 1 :: Int)
    _ <- forkOn i (loop 0)
    pure done
  let forks r hung wrong
        | r > rounds || length hung >= enough =
            pure (r - 1, reverse hung, reverse wrong)
        | otherwise = do
            at ctx ("child " ++ show r ++ ", hung so far " ++ show (length hung))
            before <- readIORef passes
            let await = do
                  now <- readIORef passes
                  unless (now > before + 2 * caps) (threadDelay 1000 >> await)
            await
            hFlush stdout
            pid <- forkProcess (child (mutant ctx && r == 3) user)
            start <- getMonotonicTimeNSec
            end <- waitFor (start + seconds * 1000000000) pid
            case end of
              Nothing -> do
                signalProcess sigKILL pid
                _ <- getProcessStatus True False pid
                forks (r + 1) (r : hung) wrong
              Just (Exited ExitSuccess) -> forks (r + 1) hung wrong
              Just status -> forks (r + 1) hung ((r, status) : wrong)
  (forked, hung, wrong) <- forks (1 :: Int) [] []
  writeIORef stop True
  failures <- sum <$> mapM takeMVar workers
  case hung of
    first : _ -> failed (show (length hung) ++ " of " ++ show forked
                         ++ " children had not ended after " ++ show seconds
                         ++ " s, the first in round " ++ show first
                         ++ "; ended wrongly: " ++ show (length wrong))
    [] -> pure ()
  same "children which ended wrongly" [] (take 3 wrong)
  same "failed calls in the parent" 0 failures
  pure ("children=" ++ show forked ++ " capabilities=" ++ show caps)

main :: IO ()
main = runChecks [Check "fork-locks" 220 forking] []
