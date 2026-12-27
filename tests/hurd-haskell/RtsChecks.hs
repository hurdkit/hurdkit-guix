{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Checks of the GHC runtime that GHC's testsuite does not make, the same
-- source on Linux and GNU/Hurd.  One check per run, named by the argument:
--
--   spread          a thread on every capability runs at the same time (not
--                   applicable where as many plain threads cannot either)
--   safe-load       blocking safe calls while every capability is busy
--   signals         signal handlers run while every capability is busy
--   timers          thousands of threadDelay timers, none early
--   register-delay  thousands of registerDelay timers (threaded runtime)
--   fds-small       descriptor waits on 100 pipes
--   fds             descriptor waits on 400 pipes, past descriptor 256
--   fd-closed       the exception for a descriptor closed under a wait
--                   (non-threaded runtime)
--   fd-states       waits on descriptors past 256: for writing, for the end
--                   of a pipe, and (non-threaded runtime) on a descriptor
--                   closed before the runtime looks at it
--   fd-beside       waits end beside a descriptor which is ready every time
--                   and beside one closed under its wait, a wait for a number
--                   which is no descriptor is refused, and the program is not
--                   busy afterwards (threaded runtime)
--   fd-cancelled    descriptors still wake threads after many cancelled waits
--   idle-gc         an idle program collects and runs finalizers
--                   (threaded runtime, run with +RTS -I0.3)
--   no-idle-gc      it does not with +RTS -I0, so idle-gc measures the
--                   idle collection
--   idle-gc-short-tick
--                   idle-gc with the tick of the profiled runtime (+RTS
--                   -I0.3 -V0.001): the idle delay is counted in ticks, so
--                   a ticker which falls behind its interval makes it late
--   time-slice      two computing threads on one capability take turns about
--                   as often as the time slice of 20 ms says
--   time-slice-short-tick
--                   the same with +RTS -V0.001, the profiled runtime's tick
--   idle-cpu        a program that only waits takes little processor time
--   thread-ids      the number the runtime has for an OS thread is its own,
--                   stays the same and is never 0
--
-- It prints "RTS <runtime> <check> PASS|FAIL|SKIP <detail>" and exits
-- non-zero on FAIL.  Build with rts_checks.c and -fno-omit-yields, once with
-- -threaded and once without.
module Main (main) where

import Control.Concurrent
import Control.Concurrent.STM
import Control.Exception
import Control.Monad
import Data.IORef
import Data.List (nub)
import Data.Word (Word64, Word8)
import Foreign hiding (void)
import Foreign.C
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Conc (getNumProcessors)
import GHC.Event (Lifetime (..), evtRead, getSystemEventManager, registerFd,
                  unregisterFd)
import GHC.IO.Exception (IOException (..))
import System.Environment
import System.Exit
import System.IO
import System.Posix.IO
import System.Posix.Signals
import System.Posix.Types (Fd)
import System.Timeout

foreign import ccall safe "rc_spin_barrier"
  spinBarrier :: CInt -> CInt -> CLong -> CInt -> IO CLong

foreign import ccall safe "rc_plain_barrier"
  plainBarrier :: CInt -> CLong -> CInt -> IO CLong

foreign import ccall safe "rc_sleep_once"
  sleepSafe :: CInt -> CInt -> Ptr CLong -> IO CInt

-- the runtime's own, which the eventlog records for each task
foreign import ccall unsafe "kernelThreadId" kernelThreadId :: IO Word64

foreign import ccall unsafe "rc_cpu_us" cpuMicros :: IO CLong
foreign import ccall unsafe "rc_set_flag" setFlag :: IO ()
foreign import ccall safe "rc_wait_flag" waitFlag :: CInt -> IO CInt
foreign import ccall unsafe "rc_ack" ack :: IO ()
foreign import ccall unsafe "rc_start_pinger"
  startPinger :: CInt -> CInt -> CInt -> IO CInt
foreign import ccall unsafe "rc_pinger_result" pingerResult :: IO CInt
foreign import ccall unsafe "rc_poll_reports_closed"
  pollReportsClosed :: IO CInt

-- | A verdict and what was measured.
type Verdict = (Bool, String)

-- | What a check throws when the machine cannot show what it looks for, as
-- the check has measured itself.
newtype NotApplicable = NotApplicable String deriving Show

instance Exception NotApplicable

microseconds :: IO Int
microseconds = fromIntegral . (`div` 1000) <$> getMonotonicTimeNSec

-- | Run the actions in threads of their own and collect the results.
together :: [IO a] -> IO [a]
together actions = do
  boxes <- forM actions $ \act -> do
    box <- newEmptyMVar
    _ <- forkIO (try act >>= putMVar box)
    pure box
  forM boxes $ takeMVar >=> either (\(e :: SomeException) -> throwIO e) pure

-- | Keep twice as many threads allocating as there are capabilities while
-- the action runs.
whileBusy :: IO a -> IO a
whileBusy act = do
  caps <- getNumCapabilities
  let spin !n = do
        cell <- newIORef (n :: Int)
        readIORef cell >>= spin . (+ 1)
  -- bracket's acquire is masked and a fork inherits that: unmask, or
  -- killThread waits for ever for a thread that never blocks.
  let busy = forkIOWithUnmask $ \unmask -> unmask (spin 0)
  bracket (replicateM (2 * caps) busy)
          (mapM_ killThread)
          (const act)

spread :: IO Verdict
spread = do
  caps <- getNumCapabilities
  processors <- getNumProcessors
  let rounds = 2000
      enough done us = done == rounds && us < 2000000
      timed act = do
        start <- microseconds
        r <- act
        us <- subtract start <$> microseconds
        pure (r, us)
      plain n = timed (plainBarrier n rounds 2000)
      runtime deadline = timed $ do
        boxes <- forM [0 .. caps - 1] $ \i -> do
          box <- newEmptyMVar
          _ <- forkOn i $
            spinBarrier (fromIntegral i) (fromIntegral caps) rounds deadline
              >>= putMVar box
          pure box
        minimum <$> mapM takeMVar boxes
      count done = show done ++ "/" ++ show rounds
  if caps < 2
    then pure (False, "needs -N2 or more, got " ++ show caps)
    else do
      -- first what as many plain threads can do: with fewer processors than
      -- threads every turn waits for the kernel to preempt a spinner
      (done, us) <- plain (fromIntegral caps)
      when (done < 0) $ fail "cannot start the plain threads"
      let measured = [ "capabilities=" ++ show caps
                     , "processors=" ++ show processors ]
      if enough done us
        then do
          (ran, ranUs) <- runtime 10000
          pure ( enough ran ranUs
               , unwords (measured ++ [ "rounds=" ++ count ran
                                      , "us=" ++ show ranUs ]) )
        else do
          (two, twoUs) <- if caps == 2 then pure (done, us) else plain 2
          (ran, ranUs) <- runtime 2000
          throwIO . NotApplicable . unwords $
            [ "not applicable:"
            , if enough two twoUs then "fewer CPUs than capabilities;"
              else "one CPU;" ]
            ++ measured
            ++ [ "plain-threads-rounds=" ++ count done, "us=" ++ show us
               , "runtime-rounds=" ++ count ran, "us=" ++ show ranUs ]

safeLoad :: IO Verdict
safeLoad = whileBusy $ do
  let callers = 8
      calls = 10
  worst <- fmap maximum . together . replicate callers . alloca $ \out ->
    fmap maximum . replicateM calls $ do
      start <- microseconds
      _ <- sleepSafe 0 20 out
      subtract start <$> microseconds
  -- A call that only ends when another Haskell thread has run.  Without
  -- -threaded a foreign call stops every Haskell thread, on any system.
  flagged <-
    if rtsSupportsBoundThreads
      then do
        box <- newEmptyMVar
        _ <- forkIO (waitFlag 5000 >>= putMVar box)
        threadDelay 100000
        setFlag
        (== 1) <$> takeMVar box
      else pure True
  pure ( worst < 1000000 && flagged
       , unwords [ "worst-20ms-call-us=" ++ show worst
                 , "waiting-call="
                     ++ if not rtsSupportsBoundThreads then "not-threaded"
                        else if flagged then "woken" else "stuck" ] )

signals :: IO Verdict
signals = whileBusy $ do
  let count = 50
  _ <- installHandler sigUSR1 (Catch ack) Nothing
  err <- startPinger sigUSR1 count 2000
  unless (err == 0) $ fail ("pthread_create: " ++ show err)
  let wait = do
        r <- pingerResult
        if r < 0 then threadDelay 10000 >> wait else pure r
  start <- microseconds
  answered <- wait
  us <- subtract start <$> microseconds
  pure ( answered == count
       , "handled=" ++ show answered ++ "/" ++ show count ++ " us=" ++ show us )

-- | How late each of n timers fired, in microseconds; negative is early.
lateness :: Int -> (Int -> IO ()) -> IO Verdict
lateness n wait = do
  lates <- together
    [ do let us = 1000 * (1 + (i * 37) `mod` 1000)
         start <- microseconds
         wait us
         end <- microseconds
         pure (end - start - us)
    | i <- [0 .. n - 1] ]
  let early = length (filter (< 0) lates)
  pure ( early == 0 && maximum lates < 2000000
       , unwords [ "timers=" ++ show n, "early=" ++ show early
                 , "earliest-us=" ++ show (minimum lates)
                 , "latest-us=" ++ show (maximum lates) ] )

timers :: IO Verdict
timers = lateness 5000 threadDelay

registerDelays :: IO Verdict
registerDelays = lateness 2000 $ \us -> do
  expired <- registerDelay us
  atomically $ readTVar expired >>= check

descriptors :: Int -> IO Verdict
descriptors n = do
  pipes <- replicateM n createPipe
  woken <- newIORef (0 :: Int)
  boxes <- forM (zip [0 ..] pipes) $ \(i :: Int, (readEnd, _)) -> do
    box <- newEmptyMVar
    _ <- forkIO $ do
      r <- try . alloca $ \buf -> do
        threadWaitRead readEnd
        got <- fdReadBuf readEnd buf 1
        byte <- peek buf
        unless (got == 1 && byte == fromIntegral i) $
          fail ("pipe " ++ show i ++ ": wrong byte")
        atomicModifyIORef' woken (\k -> (k + 1, ()))
      putMVar box (r :: Either SomeException ())
    pure box
  -- let every thread reach its wait, then wake them out of order
  threadDelay 100000
  let writeEnds = map snd pipes
  forM_ [0 .. n - 1] $ \k -> do
    let i = (k * 7919) `mod` n
    put (writeEnds !! i) (fromIntegral i)
  results <- timeout 10000000 (mapM takeMVar boxes)
  count <- readIORef woken
  let failures = maybe [] (\rs -> [show e | Left e <- rs]) results
  pure ( count == n
       , unwords $ [ "pipes=" ++ show n
                   , "highest-fd=" ++ show (maximum writeEnds)
                   , "woken=" ++ show count ]
                   ++ take 1 failures )
  where
    put :: Fd -> Word8 -> IO ()
    put fd byte = with byte $ \buf -> void (fdWriteBuf fd buf 1)

-- | A pipe whose ends are moved to the descriptors N and N + 1.
pipeAt :: Fd -> IO (Fd, Fd)
pipeAt n = do
  (r, w) <- createPipe
  r' <- dupTo r n
  w' <- dupTo w (n + 1)
  closeFd r >> closeFd w
  pure (r', w')

-- | Start a wait and give it time to begin.  The action returned gives how
-- it ended, or Nothing if it has not after five seconds.
waiting :: IO () -> IO (IO (Maybe (Either SomeException ())))
waiting = waitingIn forkIO

-- | The same with the thread made by the given function.
waitingIn :: (IO () -> IO ThreadId) -> IO ()
          -> IO (IO (Maybe (Either SomeException ())))
waitingIn fork act = do
  box <- newEmptyMVar
  _ <- fork (try act >>= putMVar box)
  threadDelay 100000
  pure (timeout 5000000 (takeMVar box))

-- | A thread waits on the descriptor AT and another on a good one, and the
-- program closes the first.  Its thread must get awaitEvent's IOError for
-- EBADF, and the other wait must go on.  Only the non-threaded runtime
-- notices such a descriptor.
refusedAt :: Fd -> IO Verdict
refusedAt at = do
  (good, feed) <- pipeAt (at + 2)
  (bad, _) <- pipeAt at
  other <- waiting (threadWaitRead good)
  failing <- waiting (threadWaitRead bad)
  closeFd bad
  refusal <- failing
  _ <- with (1 :: Word8) $ \byte -> fdWriteBuf feed byte 1
  went <- other
  let Errno badDescriptor = eBADF
      refused = case refusal of
        Just (Left e) | Just io <- fromException e ->
          ioe_errno io == Just badDescriptor
            && ioe_location io == "awaitEvent"
        _ -> False
      woken = maybe False (either (const False) (const True)) went
      said = case refusal of
        Nothing -> "nothing"
        Just (Right ()) -> "woken"
        Just (Left e) -> show e
  pure ( refused && woken
       , unwords [ "closed-got=" ++ show said
                 , "other-woken=" ++ show woken ] )

descriptorClosed :: IO Verdict
descriptorClosed
  | rtsSupportsBoundThreads = throwIO . NotApplicable $
      "not applicable: the threaded runtime does not notice a closed descriptor"
  | otherwise = refusedAt 100

descriptorStates :: IO Verdict
descriptorStates = do
  (readEnd, writeEnd) <- pipeAt 300
  writable <- timeout 5000000 (threadWaitWrite writeEnd)
  ending <- waiting (threadWaitRead readEnd)
  closeFd writeEnd
  ended <- ending
  -- The threaded runtime does not notice a descriptor closed this way, on
  -- any system.
  (refused, closed) <-
    if rtsSupportsBoundThreads
      then pure (True, "closed=not-tried")
      else refusedAt 310
  let woken = maybe False (either (const False) (const True)) ended
  pure ( writable == Just () && woken && refused
       , unwords [ "writable=" ++ show (writable == Just ())
                 , "woken-at-end=" ++ show woken
                 , closed ] )

-- | Two pipes are waited for beside a descriptor which poll reports each
-- time it is asked: one whose callback leaves its byte unread, and one which
-- is closed under its wait with a plain close.  base tells programs to use
-- closeFdWith, so that the first waiter hears of it, but the others must not
-- suffer from it.  The second is tried only where poll itself reports such a
-- number, for the I/O manager cannot know otherwise.  Each capability has an
-- I/O manager of its own, so everything stays on one.
descriptorBeside :: IO Verdict
descriptorBeside = do
  box <- newEmptyMVar
  _ <- forkOn 0 (try beside >>= putMVar box)
  takeMVar box >>= either (\(e :: SomeException) -> throwIO e) pure
  where
    beside = do
      -- every pipe now, so that the closed number is not given out again
      (ready, fill) <- createPipe
      (first, feedFirst) <- createPipe
      (closing, _) <- createPipe
      (second, feedSecond) <- createPipe
      manager <- getSystemEventManager >>= maybe (fail "no I/O manager") pure
      calls <- newIORef (0 :: Int)
      feed fill
      key <- registerFd manager
               (\_ _ -> atomicModifyIORef' calls (\n -> (n + 1, ())))
               ready evtRead MultiShot
      besideReady <- endsAfter first (feed feedFirst)
      unregisterFd manager key
      called <- readIORef calls
      reported <- pollReportsClosed
      (closedToo, closed) <-
        if reported == 0
          then pure (True, "beside-closed=not-tried")
          else do
            _ <- waitingIn (forkOn 0) (threadWaitRead closing)
            closeFd closing
            besideClosed <- endsAfter second (feed feedSecond)
            noDescriptor <-
              join (waitingIn (forkOn 0) (threadWaitRead closing))
            before <- cpuMicros
            threadDelay 1000000
            used <- subtract before <$> cpuMicros
            let Errno badDescriptor = eBADF
                refused = case noDescriptor of
                  Just (Left e) | Just io <- fromException e ->
                    ioe_errno io == Just badDescriptor
                  _ -> False
            pure ( besideClosed && refused && used < 250000
                 , unwords [ "beside-closed=" ++ show besideClosed
                           , "no-descriptor-refused=" ++ show refused
                           , "cpu-ms-in-1s=" ++ show (used `div` 1000) ] )
      pure ( called > 0 && besideReady && closedToo
           , unwords [ "beside-ready=" ++ show besideReady
                     , "callbacks=" ++ show called
                     , closed ] )
    feed :: Fd -> IO ()
    feed fd = with (1 :: Word8) $ \byte -> void (fdWriteBuf fd byte 1)
    -- a wait for the descriptor which ends once the action has run
    endsAfter :: Fd -> IO () -> IO Bool
    endsAfter fd act = do
      ended <- waitingIn (forkOn 0) (threadWaitRead fd)
      act
      maybe False (either (const False) (const True)) <$> ended

-- | Threads which wait for pipes are cancelled for two seconds, as fast as it
-- goes.  Afterwards every pipe must still wake a thread, on each capability:
-- each has an I/O manager of its own, and a wait which it has registered but
-- does not ask for is never woken, nor are later ones for that descriptor.
descriptorCancelled :: IO Verdict
descriptorCancelled = do
  pipes <- replicateM 8 createPipe
  caps <- getNumCapabilities
  stop <- newIORef False
  cancelled <- newIORef (0 :: Int)
  ends <- forM (zip [0 ..] pipes) $ \(i, (readEnd, _)) -> do
    end <- newEmptyMVar
    let cancelling = do
          stopped <- readIORef stop
          unless stopped $ do
            waiter <- forkIO (threadWaitRead readEnd)
            yield
            killThread waiter
            atomicModifyIORef' cancelled (\n -> (n + 1, ()))
            cancelling
    _ <- forkOn i (cancelling `finally` putMVar end ())
    pure end
  threadDelay 2000000
  writeIORef stop True
  mapM_ takeMVar ends
  waits <- forM [(cap, readEnd) | cap <- [0 .. caps - 1], (readEnd, _) <- pipes] $
    \(cap, readEnd) -> do
      box <- newEmptyMVar
      _ <- forkOn cap (threadWaitRead readEnd >> putMVar box ())
      pure box
  threadDelay 100000
  forM_ pipes $ \(_, writeEnd) ->
    with (1 :: Word8) $ \byte -> void (fdWriteBuf writeEnd byte 1)
  _ <- timeout 5000000 (mapM_ readMVar waits)
  asleep <- length . filter id <$> mapM isEmptyMVar waits
  count <- readIORef cancelled
  pure ( count > 0 && asleep == 0
       , unwords [ "cancelled=" ++ show count
                 , "waits-afterwards=" ++ show (length waits)
                 , "not-woken=" ++ show asleep ] )

-- | Whether a finalizer ran while the program only waited.
ranWhileIdle :: IO Bool
ranWhileIdle = do
  ran <- newEmptyMVar
  dropped ran
  threadDelay 2000000
  maybe False (const True) <$> tryReadMVar ran

dropped :: MVar () -> IO ()
dropped ran = do
  cell <- newIORef (0 :: Int)
  _ <- mkWeakIORef cell (putMVar ran ())
  modifyIORef' cell (+ 1)
{-# NOINLINE dropped #-}

idleGC :: Bool -> IO Verdict
idleGC expected = do
  ran <- ranWhileIdle
  pure (ran == expected, "finalizer-ran-while-idle=" ++ show ran)

-- | How often the running one of two computing threads changes in two seconds
-- on one capability.  At a time slice of 20 ms that is a hundred times; three
-- quarters of it are asked for.
timeSlice :: IO Verdict
timeSlice = do
  owner <- newIORef (0 :: Int)
  changes <- newIORef (0 :: Int)
  start <- microseconds
  let compute me = do
        now <- microseconds
        running <- readIORef owner
        when (running /= me) $ do
          writeIORef owner me
          atomicModifyIORef' changes (\n -> (n + 1, ()))
        when (now - start < 2000000) (compute me)
  _ <- together [compute 1, compute 2]
  n <- readIORef changes
  capabilities <- getNumCapabilities
  pure ( capabilities == 1 && n >= 75
       , "changes-in-2s=" ++ show n ++ " capabilities=" ++ show capabilities )

-- | Processor time of the whole process over ten seconds of waiting.  A
-- timer thread that spins between ticks shows here; the bound is a
-- twentieth of one processor.
idleCPU :: IO Verdict
idleCPU = do
  let seconds = 10
  -- the counter must see a busy half second, or a quiet result means nothing
  start <- microseconds
  c0 <- cpuMicros
  let burn = do
        now <- microseconds
        when (now - start < 500000) burn
  burn
  busy <- subtract c0 <$> cpuMicros
  before <- cpuMicros
  threadDelay (seconds * 1000000)
  used <- subtract before <$> cpuMicros
  pure ( busy >= 200000 && used < 500000
       , unwords [ "cpu-ms=" ++ show (used `div` 1000)
                 , "waiting-s=" ++ show seconds
                 , "cpu-ms-of-500ms-busy=" ++ show (busy `div` 1000) ] )

-- | Ask on eight bound threads that are all alive, twice on each, and on
-- the main thread, which is bound too.  Without -threaded there is one OS
-- thread.
threadIds :: IO Verdict
threadIds = do
  mine <- kernelThreadId
  let others = if rtsSupportsBoundThreads then 8 else 0
  arrived <- newEmptyMVar
  go <- newEmptyMVar
  boxes <- forM [1 .. others :: Int] $ \_ -> do
    box <- newEmptyMVar
    _ <- forkOS $ do
      first <- kernelThreadId
      putMVar arrived ()
      readMVar go
      second <- kernelThreadId
      putMVar box (first, second)
    pure box
  replicateM_ others (takeMVar arrived)
  putMVar go ()
  theirs <- mapM takeMVar boxes
  threadDelay 10000
  again <- kernelThreadId
  let pairs = (mine, again) : theirs
      ids = map fst pairs
      zeros = length (filter (== 0) ids)
      changed = length (filter (uncurry (/=)) pairs)
      distinct = length (nub ids)
  pure ( zeros == 0 && changed == 0 && distinct == length ids
       , unwords [ "threads=" ++ show (length ids), "zero=" ++ show zeros
                 , "changed=" ++ show changed
                 , "distinct=" ++ show distinct ] )

checks :: [(String, IO Verdict)]
checks =
  [ ("spread", spread)
  , ("safe-load", safeLoad)
  , ("signals", signals)
  , ("timers", timers)
  , ("register-delay", registerDelays)
  , ("fds-small", descriptors 100)
  , ("fds", descriptors 400)
  , ("fd-closed", descriptorClosed)
  , ("fd-states", descriptorStates)
  , ("fd-beside", descriptorBeside)
  , ("fd-cancelled", descriptorCancelled)
  , ("idle-gc", idleGC True)
  , ("no-idle-gc", idleGC False)
  , ("idle-gc-short-tick", idleGC True)
  , ("time-slice", timeSlice)
  , ("time-slice-short-tick", timeSlice)
  , ("idle-cpu", idleCPU)
  , ("thread-ids", threadIds)
  ]

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  (name, act) <- case args of
    [name] | Just act <- lookup name checks -> pure (name, act)
    _ -> do
      hPutStrLn stderr ("usage: RtsChecks " ++ unwords (map fst checks))
      exitWith (ExitFailure 2)
  result <- try act
  let (word, detail) = case result of
        Right (ok, measured) -> (if ok then "PASS" else "FAIL", measured)
        Left (e :: SomeException)
          | Just (NotApplicable why) <- fromException e -> ("SKIP", why)
          | otherwise -> ("FAIL", unwords (lines (show e)))
      runtime = if rtsSupportsBoundThreads then "threaded" else "non-threaded"
  putStrLn (unwords ["RTS", runtime, name, word, detail])
  when (word == "FAIL") (exitWith (ExitFailure 1))
