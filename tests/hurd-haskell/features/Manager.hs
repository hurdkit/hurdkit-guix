{-# LANGUAGE ScopedTypeVariables #-}

-- The old and new waits are installed before either can become ready.
-- Close callbacks and later events delimit the observation of a cancelled wait.
module Main (main) where

import Control.Concurrent
import Control.Concurrent.STM
import Control.Exception
import Control.Monad
import Data.IORef
import Foreign.C.Error
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Marshal.Utils (fillBytes)
import qualified GHC.Conc.IO as C
import qualified GHC.Event as E
import GHC.IO.Exception (ioe_errno)
import Rc
import qualified System.Posix.IO as P
import System.Posix.Types (Fd)

close :: Fd -> IO ()
close = C.closeFdWith P.closeFd

-- Fill both the large-write and the single-byte paths. A short write
-- alone is no proof that a one-byte write would block.
fill :: Fd -> IO Int
fill fd = allocaBytes 4096 $ \buf -> do
  fillBytes buf 65 4096
  P.setFdOption fd P.NonBlockingRead True
  let loop size total = do
        result <- try (P.fdWriteBuf fd buf size)
        case result of
          Right n | n > 0 -> loop size (total + fromIntegral n)
                  | otherwise -> failed "full pipe expected EAGAIN, got a zero write"
          Left (e :: IOException)
            | maybe False ((\x -> x == eAGAIN || x == eWOULDBLOCK) . Errno)
                          (ioe_errno e) ->
                if size == 1 then pure total else loop 1 total
            | otherwise -> throwIO e
  loop 4096 0

writeWait :: Ctx -> IO String
writeWait ctx = do
  [report] <- onCaps [writeOnOne ctx]
  pure report

writeOnOne :: Ctx -> IO String
writeOnOne ctx = bracket P.createPipe (\(r,w) -> close w >> close r) $ \(r,w) -> do
  at ctx "filling the pipe"
  bytes <- fill w
  require (bytes > 0) ("expected a nonempty pipe, got bytes=" ++ show bytes)
  let ready action = atomically ((action >> pure True) `orElse` pure False)
  (old, cancel) <- threadWaitWriteSTM w
  ready old >>= same "writable before drain" False
  unless (mutant ctx) cancel
  (current, _) <- threadWaitWriteSTM w
  at ctx "draining the pipe"
  allocaBytes 4096 $ \buf -> do
    let drain 0 = pure ()
        drain k = do
          n <- P.fdReadBuf r buf (fromIntegral (min 4096 k))
          require (n > 0) ("expected " ++ show k ++ " more bytes, got EOF")
          drain (k - fromIntegral n)
    drain bytes
  at ctx "waiting for space"
  atomically current
  -- All registrations are on capability zero. A later callback on that
  -- manager cannot overtake the notifications for the first event.
  mgr <- E.getSystemEventManager >>= maybe (failed "no event manager") pure
  done <- newEmptyMVar
  _ <- E.registerFd mgr (\key _ -> void (tryPutMVar done (E.keyFd key)))
                      w E.evtWrite E.OneShot
  takeMVar done >>= same "write callback descriptor" w
  ready old >>= same "cancelled write wait after drain" False
  pure ("drained=" ++ show bytes)

closeWait :: Ctx -> IO String
closeWait ctx = do
  caps <- getNumCapabilities
  (r,w) <- P.createPipe
  at ctx "registering on each capability"
  pairs <- onCaps $ replicate caps $ do
    C.ensureIOManagerIsRunning
    (stale, cancel) <- threadWaitReadSTM r
    unless (mutant ctx) cancel
    (live, _) <- threadWaitReadSTM r
    pure (stale, live)
  at ctx "closing with live and cancelled reads"
  close r
  close w
  forM_ pairs $ \(stale, live) -> do
    result <- try (atomically live)
    case result of
      Left (e :: IOException) ->
        require (fmap Errno (ioe_errno e) == Just eBADF)
                ("expected EBADF after close, got " ++ show e)
      Right () -> failed "expected EBADF after close, got readable"
    state <- try (atomically ((stale >> pure True) `orElse` pure False))
    case state of
      Left (e :: IOException) -> failed ("expected cancelled read to retry, got " ++ show e)
      Right b -> same "cancelled read fired" False b
  pure ("EBADF on " ++ show caps ++ " capabilities")

callbacks :: Ctx -> IO String
callbacks ctx = do
  mgr <- E.new
  (r,w) <- P.createPipe
  seen <- newIORef []
  let register n = E.registerFd mgr
        (\key _ -> modifyIORef' seen ((n :: Int, E.keyFd key):)) r E.evtRead E.MultiShot
  first <- register 1
  _ <- register 2
  -- This private manager has no loop. Only close can invoke a callback.
  unless (mutant ctx) (void (E.unregisterFd_ mgr first))
  E.closeFd mgr P.closeFd r
  P.closeFd w
  readIORef seen >>= same "callbacks after removing the first key" [(2,r)]
  pure "one live callback at close"

deadlines :: Ctx -> IO String
deadlines ctx = do
  mgr <- E.getSystemTimerManager
  seen <- newIORef []
  let mark n = atomicModifyIORef' seen (\ns -> (n:ns, ()))
      parked = 1000000000
  cancelled <- E.registerTimeout mgr parked (mark (1 :: Int))
  hit <- newEmptyMVar
  active <- E.registerTimeout mgr parked (mark 2 >> putMVar hit ())
  unless (mutant ctx) (E.unregisterTimeout mgr cancelled)
  at ctx "advancing a cancelled and a live timeout"
  E.updateTimeout mgr cancelled 0
  E.updateTimeout mgr active 0
  takeMVar hit
  -- An expired key cannot be brought back either. A later callback on
  -- the same timer manager is the barrier, regardless of tick frequency.
  E.updateTimeout mgr active 0
  over <- newEmptyMVar
  _ <- E.registerTimeout mgr 1 (mark 3 >> putMVar over ())
  takeMVar over
  readIORef seen >>= same "timer callbacks, newest first" [3,2]
  pure "updated once, cancelled and expired keys stayed absent"

main :: IO ()
main = runChecks
  [ Check "write-stm" 30 writeWait
  , Check "close-stm" 30 closeWait
  , Check "close-callback" 30 callbacks
  , Check "timer-update" 30 deadlines
  ] []
