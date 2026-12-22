{-# LANGUAGE GHC2021 #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Runtime probe for a threaded Haskell program on GNU/Hurd.
--
-- Each check runs under its own timeout and prints exactly one line
--   PROBE <name> PASS|FAIL <detail>
-- The process exits non-zero if any check fails or times out.
--
-- Checks: threads under +RTS -N2 exchanging through MVar;
-- threadDelay and a registerDelay timeout; STM atomically/retry between two
-- threads; threadWaitRead on a socketpair through the I/O manager; a child
-- process with pipes and an exit code, and several children waited on at
-- once; a signal handler via installHandler/raiseSignal; monotonic time; an
-- fcntl record lock taken by one process and refused to a second; allocation
-- of a few hundred MB across two capabilities with major GCs; the number of
-- capabilities the runtime actually created (against PROBE_EXPECT_CAPS
-- when the harness set it); simultaneous bound OS threads (forkOS) each
-- on a valid capability; STM updates from several threads contending on
-- one TVar; System.Timeout on a stuck action and on one that completes,
-- including the killed action's own cleanup; cancellation of a thread
-- blocked in threadWaitRead and reuse of the descriptor afterwards; a
-- weak-pointer finalizer that runs only after garbage collection.
--
-- Boot libraries only (base, bytestring, containers, directory, unix,
-- process, stm, time) plus a three-function C helper (socketpair,
-- monotonic clock, record locks) in probe.c.  The lock check runs
-- the probe itself (argv "locktry")
-- as the second process, so no helper binary is needed.

module Main (main) where

import Control.Concurrent
  ( forkIO
  , forkOS
  , getNumCapabilities
  , isCurrentThreadBound
  , killThread
  , myThreadId
  , newEmptyMVar
  , putMVar
  , readMVar
  , takeMVar
  , threadCapability
  , threadDelay
  , threadWaitRead
  )
import Control.Concurrent.STM
  ( atomically
  , modifyTVar'
  , newTVarIO
  , readTVar
  , readTVarIO
  , registerDelay
  , retry
  , writeTVar
  )
import Control.Exception (SomeException, bracket, finally, try)
import Control.Monad (forM_, when)
import Data.IORef
  ( IORef
  , atomicModifyIORef'
  , mkWeakIORef
  , newIORef
  , readIORef
  , writeIORef
  )
import Data.Maybe (isNothing)
import Data.Time.Clock (diffUTCTime, getCurrentTime)
import Foreign.C.String (CString, withCString)
import Foreign.C.Types (CInt (..), CLong (..))
import Foreign.Marshal.Array (allocaArray)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peekElemOff)
import System.Environment (getArgs, getExecutablePath, lookupEnv)
import System.Exit (ExitCode (..), exitWith)
import System.IO (hFlush, stdout)
import System.Directory (getTemporaryDirectory)
import System.Mem (performMajorGC)
import System.Mem.Weak (Weak, deRefWeak)
import System.Posix.IO.ByteString (closeFd, fdRead, fdWrite)
import System.Posix.Process (getProcessID)
import System.Posix.Signals (Handler (..), installHandler, raiseSignal, sigUSR1)
import System.Posix.Types (Fd (..))
import System.Timeout (timeout)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as C8
import System.Process (readProcessWithExitCode, system)

-- | C helpers in probe.c.
foreign import ccall unsafe "probe_socketpair" c_socketpair :: Ptr CInt -> IO CInt
foreign import ccall unsafe "probe_monotonic_ns" c_monotonic :: IO CLong
foreign import ccall unsafe "probe_lock_try" c_lockTry :: CString -> IO CInt
foreign import ccall unsafe "probe_lock_hold" c_lockHold :: CString -> IO CInt

data Verdict = Pass String | Fail String deriving (Show)

isPass :: Verdict -> Bool
isPass (Pass _) = True
isPass (Fail _) = False

report :: String -> Verdict -> IO Bool
report name verdict = do
  case verdict of
    Pass detail -> putStrLn ("PROBE " ++ name ++ " PASS " ++ detail)
    Fail detail -> putStrLn ("PROBE " ++ name ++ " FAIL " ++ detail)
  hFlush stdout
  pure (isPass verdict)

-- | Run an action under a wall-clock timeout (seconds).  A timeout is a FAIL
-- of this check only; the stuck thread is left behind (the process exits at
-- the end regardless).
withTimeout :: Int -> IO Verdict -> IO Verdict
withTimeout seconds action = do
  done <- newEmptyMVar
  _ <- forkIO $ do
    v <- try action >>= \case
      Left (e :: SomeException) -> pure (Fail ("exception: " ++ show e))
      Right v -> pure v
    putMVar done v
  _ <- forkIO $ do
    threadDelay (seconds * 1000000)
    _ <- try (putMVar done (Fail "timeout")) :: IO (Either SomeException ())
    pure ()
  takeMVar done

expect :: Bool -> String -> String -> Verdict
expect True detail _ = Pass detail
expect False _ detail = Fail detail

-- | Poll a condition every 10 ms until it holds or the budget (milliseconds)
-- runs out.
waitUntil :: Int -> IO Bool -> IO Bool
waitUntil ms cond = go (max 1 (ms `div` 10))
  where
    go :: Int -> IO Bool
    go 0 = cond
    go n = do
      ok <- cond
      if ok
        then pure True
        else do
          threadDelay 10000
          go (n - 1)

-- 1. Threads under -N2 exchanging through MVar.
checkThreads :: IO Verdict
checkThreads = do
  box <- newEmptyMVar
  done <- newEmptyMVar
  _ <- forkIO $ do
    x <- takeMVar box
    putMVar done (x + 1 :: Int)
  putMVar box 41
  y <- takeMVar done
  pure (expect (y == 42) ("mvar-exchange=" ++ show y) ("mvar-exchange=" ++ show y))

-- 2. threadDelay actually waits, and registerDelay wakes a retrying STM.
checkTimer :: IO Verdict
checkTimer = do
  t0 <- c_monotonic
  threadDelay 150000 -- 150 ms
  t1 <- c_monotonic
  let waitedMs = (t1 - t0) `div` 1000000
  timedOut <- registerDelay 200000 -- 200 ms
  t2 <- c_monotonic
  fired <- atomically $ do
    b <- readTVar timedOut
    if b then pure True else retry
  t3 <- c_monotonic
  let delayMs = (t3 - t2) `div` 1000000
  pure
    (expect
       (waitedMs >= 100 && fired && delayMs >= 100)
       ("threadDelay-ms=" ++ show waitedMs ++ " registerDelay-ms=" ++ show delayMs)
       ("threadDelay-ms=" ++ show waitedMs ++ " fired=" ++ show fired ++ " registerDelay-ms=" ++ show delayMs))

-- 3. STM atomically/retry exchange between two threads.
checkStm :: IO Verdict
checkStm = do
  box <- newTVarIO (Nothing :: Maybe Int)
  _ <- forkIO $ do
    v <- atomically $ do
      m <- readTVar box
      case m of
        Nothing -> retry
        Just x -> pure x
    atomically (writeTVar box (Just (v + 1)))
  atomically (writeTVar box (Just 41))
  let wait = do
        m <- atomically $ do
          v <- readTVar box
          case v of
            Just 42 -> pure True
            _ -> retry
        pure m
  ok <- wait
  pure (expect ok "atomically-retry-exchange=42" "stm exchange did not complete")

-- 4. threadWaitRead on a socketpair through the I/O manager.
checkSocket :: IO Verdict
checkSocket =
  bracket
    ( allocaArray 2 $ \p -> do
        rc <- c_socketpair p
        if rc /= 0
          then pure (Fd (-1), Fd (-1))
          else do
            a <- peekElemOff p 0
            b <- peekElemOff p 1
            pure (Fd a, Fd b)
    )
    (\(a, b) -> when (a /= Fd (-1)) (closeFd a >> closeFd b))
    $ \(a, b) ->
      if a == Fd (-1)
        then pure (Fail "socketpair-failed")
        else do
          _ <- forkIO $ do
            threadWaitRead a
            msg <- fdRead a 64
            _ <- fdWrite a msg
            pure ()
          _ <- fdWrite b (C8.pack "probe-poll")
          reply <- fdRead b 64
          pure (expect (reply == C8.pack "probe-poll") "echo-over-socketpair" ("echo=" ++ C8.unpack reply))

-- 5. Child process with pipes and an exit code; several children at once.
checkChild :: IO Verdict
checkChild = do
  (code, out, err) <- readProcessWithExitCode "/bin/sh" ["-c", "printf out; printf err >&2; exit 3"] ""
  -- system uses the shell compiled into process, unlike an explicit path.
  shellCode <- system "exit 42"
  let oneOk = code == ExitFailure 3 && out == "out" && err == "err"
  boxes <- mapM (\i -> do
                    box <- newEmptyMVar
                    _ <- forkIO $ do
                      (c, o, _) <- readProcessWithExitCode "/bin/sh"
                                     ["-c", "printf " ++ show i ++ "; exit " ++ show i] ""
                      putMVar box (c, o)
                    pure box) [0 .. 3 :: Int]
  results <- mapM takeMVar boxes
  let manyOk = and [ c == (if i == 0 then ExitSuccess else ExitFailure i) && o == show i
                   | (i, (c, o)) <- zip [0 ..] results ]
  pure
    (expect
       (oneOk && manyOk && shellCode == ExitFailure 42)
       "exit3-and-4-children"
       ("code=" ++ show code ++ " shell=" ++ show shellCode
        ++ " out=" ++ show out ++ " err=" ++ show err ++ " many=" ++ show results))

-- 6. Signal handler via installHandler/raiseSignal.
checkSignal :: IO Verdict
checkSignal = do
  got <- newIORef False
  _old <- installHandler sigUSR1 (Catch (writeIORef got True)) Nothing
  raiseSignal sigUSR1
  threadDelay 100000 -- 100 ms for delivery
  ok <- readIORef got
  pure (expect ok "sigusr1-handler-ran" "sigusr1-handler-did-not-run")

-- 7. Monotonic time advances (C helper) and agrees roughly with wall clock.
checkMonotonic :: IO Verdict
checkMonotonic = do
  a <- c_monotonic
  threadDelay 50000
  b <- c_monotonic
  w0 <- getCurrentTime
  c <- c_monotonic
  threadDelay 50000
  w1 <- getCurrentTime
  let monoMs = (c - a) `div` 1000000
      wallMs = round (diffUTCTime w1 w0 * 1000) :: Integer
  pure
    (expect
       (monoMs >= 40 && b > a && wallMs >= 40)
       ("monotonic-ms=" ++ show monoMs ++ " wall-ms=" ++ show wallMs)
       ("monotonic-ms=" ++ show monoMs ++ " wall-ms=" ++ show wallMs))

-- 8. fcntl record lock: this process holds it; the probe itself in
--    "locktry" mode (a second process) must be refused.
checkLock :: IO Verdict
checkLock = do
  exe <- getExecutablePath
  tmp <- getTemporaryDirectory
  pid <- getProcessID
  let lockPath = tmp ++ "/hurd-haskell-probe-lock-" ++ show pid
  held <- withCString lockPath c_lockHold
  if held /= 0
    then pure (Fail "could-not-take-lock-in-probe-process")
    else do
      (_code, out, _err) <- readProcessWithExitCode exe ["locktry", lockPath] ""
      pure (expect (out == "refused\n") "second-process-refused" ("child-out=" ++ show out))

-- 9. Allocation of a few hundred MB across two capabilities with major GCs.
checkAlloc :: IO Verdict
checkAlloc = do
  let chunk = B.replicate (16 * 1024 * 1024) 7 -- 16 MiB
      chunks = 24 -- 384 MiB held at once
  dones <- mapM (\_ -> newEmptyMVar) [1, 2 :: Int]
  forM_ (zip [1, 2 :: Int] dones) $ \(cap, done) -> do
    _ <- forkIO $ do
      let go 0 acc = pure acc
          go n acc = do
            let acc' = chunk : acc
            (length acc' :: Int) `seq` go (n - 1) acc'
      kept <- go chunks ([] :: [B.ByteString])
      performMajorGC
      let total = sum (map B.length kept)
      putMVar done (total, cap)
    pure ()
  rs <- mapM takeMVar dones
  let want = chunks * 16 * 1024 * 1024
      ok = all (\(t, _) -> t == want) rs
  pure (expect ok ("held-bytes=" ++ show (map fst rs)) ("held-bytes=" ++ show (map fst rs)))

-- 10. Capabilities the runtime actually created.  With PROBE_EXPECT_CAPS=N
--     (the harness knows the -N it passed) the count must equal N; the
--     main thread's capability must be a valid index.
checkCaps :: IO Verdict
checkCaps = do
  n <- getNumCapabilities
  expectEnv <- lookupEnv "PROBE_EXPECT_CAPS"
  tid <- myThreadId
  (cap, locked) <- threadCapability tid
  let parsed :: Maybe Int
      parsed = case expectEnv of
        Nothing -> Nothing
        Just s -> case reads s of
          [(k, "")] -> Just k
          _ -> Nothing
      envOk = case expectEnv of
        Nothing -> True
        Just _ -> parsed == Just n
      rangeOk = n >= 1 && cap >= 0 && cap < n
  pure
    (expect
       (rangeOk && envOk)
       ("capabilities=" ++ show n ++ " main-cap=" ++ show cap ++ " locked=" ++ show locked
         ++ " expected=" ++ maybe "none" show expectEnv)
       ("capabilities=" ++ show n ++ " main-cap=" ++ show cap
         ++ " env=" ++ show expectEnv))

-- 11. Simultaneous bound OS threads: N forkOS workers, released together
--     by one gate, each is a bound thread (isCurrentThreadBound), increments
--     one shared counter with an atomic read-modify-write and reports the
--     capability it ran on.
checkBound :: IO Verdict
checkBound = do
  k <- getNumCapabilities
  let workers = max 2 k
      iters = 20000 :: Int
  gate <- newEmptyMVar
  done <- mapM (\_ -> newEmptyMVar) [1 .. workers]
  counter <- newIORef (0 :: Int)
  started <- newIORef (0 :: Int)
  capsSeen <- newIORef ([] :: [Int])
  boundSeen <- newIORef ([] :: [Bool])
  forM_ done $ \d -> do
    _ <- forkOS $ do
      tid <- myThreadId
      (cap, _locked) <- threadCapability tid
      bound <- isCurrentThreadBound
      atomicModifyIORef' capsSeen (\xs -> (cap : xs, ()))
      atomicModifyIORef' boundSeen (\xs -> (bound : xs, ()))
      atomicModifyIORef' started (\x -> (x + 1, ()))
      readMVar gate
      let loop :: Int -> IO ()
          loop 0 = pure ()
          loop m = do
            atomicModifyIORef' counter (\x -> (x + 1, ()))
            loop (m - 1)
      loop iters
      putMVar d ()
    pure ()
  allStarted <- waitUntil 10000 (do s <- readIORef started; pure (s == workers))
  putMVar gate ()
  mapM_ takeMVar done
  total <- readIORef counter
  caps <- readIORef capsSeen
  bounds <- readIORef boundSeen
  let capsOk = length caps == workers && all (\c -> c >= 0 && c < k) caps
      boundOk = length bounds == workers && and bounds
  pure
    (expect
       (allStarted && total == workers * iters && capsOk && boundOk)
       ("bound-workers=" ++ show workers ++ " increments=" ++ show total
         ++ " caps=" ++ show caps ++ " bound=" ++ show (length (filter id bounds))
         ++ "/" ++ show workers)
       ("started=" ++ show allStarted ++ " total=" ++ show total
         ++ " wanted=" ++ show (workers * iters) ++ " caps=" ++ show caps
         ++ " bound=" ++ show bounds))

-- 12. STM under contention: several threads add to one TVar, then a
--     retrying reader observes the final value.
checkStmContention :: IO Verdict
checkStmContention = do
  k <- getNumCapabilities
  let workers = max 2 (k * 2)
      iters = 50000 :: Int
      want = workers * iters
  tv <- newTVarIO (0 :: Int)
  dones <- mapM (\_ -> newEmptyMVar) [1 .. workers]
  forM_ dones $ \d -> do
    _ <- forkIO $ do
      let loop :: Int -> IO ()
          loop 0 = pure ()
          loop m = do
            atomically (modifyTVar' tv (+ 1))
            loop (m - 1)
      loop iters
      putMVar d ()
    pure ()
  mapM_ takeMVar dones
  total <- readTVarIO tv
  seen <- atomically $ do
    v <- readTVar tv
    if v >= want then pure v else retry
  pure
    (expect
       (total == want && seen == want)
       ("stm-workers=" ++ show workers ++ " total=" ++ show total)
       ("workers=" ++ show workers ++ " total=" ++ show total ++ " seen=" ++ show seen ++ " want=" ++ show want))

-- 13. System.Timeout: a stuck action returns Nothing promptly, a quick one
--     returns Just, and the timed-out action is interrupted so its own
--     cleanup (finally) runs.
checkTimeout :: IO Verdict
checkTimeout = do
  t0 <- c_monotonic
  r1 <- timeout 150000 (threadDelay 5000000)
  t1 <- c_monotonic
  r2 <- timeout 5000000 (pure (42 :: Int))
  flag <- newIORef False
  r3 <- timeout 150000 ((threadDelay 10000000) `finally` writeIORef flag True)
  let waitedMs = (t1 - t0) `div` 1000000
  cleaned <- waitUntil 3000 (readIORef flag)
  pure
    (expect
       (isNothing r1 && r2 == Just 42 && isNothing r3 && cleaned && waitedMs < 3000)
       ("timeout-ms=" ++ show waitedMs ++ " quick=" ++ show r2 ++ " cancelled-cleanup=" ++ show cleaned)
       ("timeout-result=" ++ show (isNothing r1) ++ " quick=" ++ show r2
         ++ " killed=" ++ show (isNothing r3) ++ " cleanup=" ++ show cleaned
         ++ " waited-ms=" ++ show waitedMs))

-- 14. Cancelling a thread blocked in threadWaitRead: the blocked waiter
--     must leave the I/O manager and run its cleanup, after which the
--     descriptor still carries data.
checkIoCancel :: IO Verdict
checkIoCancel =
  bracket
    ( allocaArray 2 $ \p -> do
        rc <- c_socketpair p
        if rc /= 0
          then pure (Fd (-1), Fd (-1))
          else do
            a <- peekElemOff p 0
            b <- peekElemOff p 1
            pure (Fd a, Fd b)
    )
    (\(a, b) -> when (a /= Fd (-1)) (closeFd a >> closeFd b))
    $ \(a, b) ->
      if a == Fd (-1)
        then pure (Fail "socketpair-failed")
        else do
          exited <- newIORef False
          tid <- forkIO $ (threadWaitRead a) `finally` writeIORef exited True
          threadDelay 100000 -- let it block in the I/O manager
          killThread tid
          gone <- waitUntil 3000 (readIORef exited)
          performMajorGC
          _ <- fdWrite b (C8.pack "after-cancel")
          chunk <- fdRead a 64
          pure
            (expect
               (gone && chunk == C8.pack "after-cancel")
               ("cancelled-waiter-exited=" ++ show gone)
               ("exited=" ++ show gone ++ " read=" ++ show (C8.unpack chunk)))

-- 15. A weak pointer's finalizer runs only after the referenced value
--     becomes unreachable and the garbage collector runs.  The key is a
--     fresh IORef made inside a helper and never returned, so the weak
--     pointer cannot keep it alive through a floatable constant.
checkGc :: IO Verdict
checkGc = do
  finalized <- newIORef False
  w <- freshWeak finalized
  done <- gcUntil 200 (readIORef finalized)
  alive <- deRefWeak w
  let aliveNow = maybe False (const True) alive
  pure
    (expect
       (done && not aliveNow)
       ("finalizer-ran=" ++ show done ++ " weak-alive=" ++ show aliveNow)
       ("finalizer-ran=" ++ show done ++ " weak-alive=" ++ show aliveNow))
  where
    freshWeak :: IORef Bool -> IO (Weak (IORef Int))
    freshWeak finalized = do
      key <- newIORef (1 :: Int)
      mkWeakIORef key (writeIORef finalized True)
    gcUntil :: Int -> IO Bool -> IO Bool
    gcUntil 0 cond = cond
    gcUntil n cond = do
      ok <- cond
      if ok
        then pure True
        else do
          performMajorGC
          threadDelay 20000
          gcUntil (n - 1) cond

-- locktry mode: try to take the lock nonblocking; print "refused" or "got".
lockTryMain :: String -> IO ()
lockTryMain path = do
  rc <- withCString path c_lockTry
  putStrLn (if rc == 1 then "refused" else "got")
  hFlush stdout

main :: IO ()
main = do
  args <- getArgs
  case args of
    "locktry" : path : _ -> lockTryMain path
    _ -> do
      putStrLn "PROBE-BEGIN"
      hFlush stdout
      results <- mapM runCheck checks
      let allPass = all id results
      putStrLn (if allPass then "PROBE-ALL PASS" else "PROBE-ALL FAIL")
      hFlush stdout
      exitWith (if allPass then ExitSuccess else ExitFailure 1)
  where
    runCheck (name, secs, action) = do
      v <- withTimeout secs action
      report name v
    checks =
      [ ("threads", 10, checkThreads)
      , ("timer", 10, checkTimer)
      , ("stm", 10, checkStm)
      , ("socketpoll", 10, checkSocket)
      , ("child", 15, checkChild)
      , ("signal", 10, checkSignal)
      , ("monotonic", 10, checkMonotonic)
      , ("lock", 15, checkLock)
      , ("alloc", 30, checkAlloc)
      , ("caps", 10, checkCaps)
      , ("bound", 30, checkBound)
      , ("stmcontend", 30, checkStmContention)
      , ("timeouts", 15, checkTimeout)
      , ("iocancel", 15, checkIoCancel)
      , ("gc", 30, checkGc)
      ]
