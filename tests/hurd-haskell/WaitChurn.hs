{-# LANGUAGE ForeignFunctionInterface #-}

-- | Threads that block on each other while the memory map changes, for as
-- long as asked: pairs of bound threads handing over through MVars, a ring
-- of bound and unbound threads passing tokens through STM, safe foreign
-- calls, and on every capability large objects that are allocated,
-- collected and allocated again, beside memory mapped and unmapped.  A
-- thread outside the runtime says every ten seconds how far each kind got,
-- and ends the program when one of them stops for a minute.
--
--   wait-churn SECONDS [BALLAST-MiB] +RTS -N2
module Main (main) where

import Control.Concurrent
import Control.Concurrent.STM
import Control.Monad
import Data.IORef
import Foreign
import Foreign.C
import System.Environment
import System.Exit
import System.IO
import System.Mem (performMajorGC)
import System.Timeout

foreign import ccall unsafe "wc_count" count :: CInt -> IO ()
foreign import ccall unsafe "wc_total" total :: CInt -> IO CLong
foreign import ccall safe "wc_nap" nap :: CInt -> IO ()
foreign import ccall unsafe "wc_remap" remap :: CSize -> IO CInt
foreign import ccall unsafe "wc_ballast" holdBallast :: CSize -> IO CInt
foreign import ccall unsafe "wc_watch" watch :: CInt -> IO CInt
foreign import ccall unsafe "wc_finish" finish :: IO ()
foreign import ccall unsafe "wc_free_mib" freeMiB :: IO CLong

mvarKind, stmKind, callKind, largeKind, mapKind, gcKind :: CInt
mvarKind = 0
stmKind = 1
callKind = 2
largeKind = 3
mapKind = 4
gcKind = 5

mib :: Int
mib = 1024 * 1024

-- | Fork with the given fork and return a box filled when the thread ends.
spawn :: (IO () -> IO ThreadId) -> IO () -> IO (MVar ())
spawn fork act = do
  box <- newEmptyMVar
  _ <- fork (act >> putMVar box ())
  pure box

until_ :: IORef Bool -> IO () -> IO ()
until_ stop act = do
  act
  end <- readIORef stop
  unless end (until_ stop act)

-- | Two bound threads handing over: each handover wakes the other's OS
-- thread.
pingPong :: IORef Bool -> IO [MVar ()]
pingPong stop = do
  request <- newEmptyMVar
  reply <- newEmptyMVar
  let answer = do
        more <- takeMVar request
        putMVar reply ()
        when more answer
      ask = do
        end <- readIORef stop
        putMVar request (not end)
        takeMVar reply
        count mvarKind
        unless end ask
  mapM (spawn forkOS) [answer, ask]

ring :: TVar Bool -> Int -> Int -> Int -> IO [MVar ()]
ring stop caps size tokens = do
  boxes <- forM [0 .. size - 1] $ \i ->
    newTVarIO (if i < tokens then Just i else Nothing)
  let pass mine next = do
        more <- atomically $ do
          end <- readTVar stop
          if end then pure False else do
            held <- readTVar mine >>= maybe retry pure
            readTVar next >>= maybe (pure ()) (const retry)
            writeTVar mine Nothing
            writeTVar next (Just held)
            pure True
        when more (count stmKind >> pass mine next)
  forM (zip [0 ..] (zip boxes (drop 1 (cycle boxes)))) $ \(i, (mine, next)) ->
    spawn (if even (i :: Int) then forkOS else forkOn (i `mod` caps))
          (pass mine next)

-- | Large objects: a few kept alive, the rest garbage at once.
large :: IORef Bool -> IO ()
large stop = go (0 :: Int) []
  where
    sizes = [64 * 1024, mib, 3 * mib, 256 * 1024, 8 * mib]
    go n kept = do
      let bytes = sizes !! (n `mod` length sizes)
      object <- mallocForeignPtrBytes bytes :: IO (ForeignPtr Word8)
      withForeignPtr object $ \p ->
        forM_ [0, 4096 .. bytes - 1] $ \i -> pokeByteOff p i (1 :: Word8)
      count largeKind
      -- leave the others some of the time between collections
      threadDelay 2000
      end <- readIORef stop
      unless end $ go (n + 1) (take 3 (object : kept))

-- | Much memory at once, then none: the runtime gives blocks back and takes
-- them again.
burst :: IORef Bool -> IO ()
burst stop = until_ stop $ do
  objects <- replicateM 48 (mallocForeignPtrBytes (2 * mib) :: IO (ForeignPtr Word8))
  forM_ objects $ \o -> withForeignPtr o $ \p -> poke p 1
  mapM_ touchForeignPtr objects
  performMajorGC
  performMajorGC
  count gcKind
  threadDelay 100000

mapping :: IORef Bool -> IO ()
mapping stop = do
  turn <- newIORef (0 :: Int)
  until_ stop $ do
    n <- readIORef turn
    writeIORef turn (n + 1)
    err <- remap (fromIntegral ((1 + n `mod` 4) * mib))
    unless (err == 0) $ fail ("mmap: " ++ show err)
    count mapKind
    yield

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  (seconds, ballast) <- case map reads args of
    [[(s, "")]] -> pure (s, 0)
    [[(s, "")], [(b, "")]] -> pure (s, b :: Int)
    _ -> do
      hPutStrLn stderr "usage: wait-churn SECONDS [BALLAST-MiB]"
      exitWith (ExitFailure 2)
  unless rtsSupportsBoundThreads $ do
    hPutStrLn stderr "wait-churn needs the threaded runtime"
    exitWith (ExitFailure 2)
  caps <- getNumCapabilities
  held <- holdBallast (fromIntegral ballast)
  unless (held == 0) $ fail ("ballast: " ++ show held)
  started <- watch 60
  unless (started == 0) $ fail ("pthread_create: " ++ show started)
  stop <- newIORef False
  stopSTM <- newTVarIO False
  pairs <- replicateM (2 * caps) (pingPong stop)
  passing <- ring stopSTM caps (6 * caps) (2 * caps)
  calls <- forM [0 .. 3 * caps - 1] $ \i ->
    spawn (if even i then forkOS else forkOn (i `mod` caps)) $
      until_ stop (nap 1 >> count callKind)
  churn <- forM [0 .. caps - 1] $ \i -> spawn (forkOn i) (large stop)
  others <- mapM (spawn forkOS) [burst stop, mapping stop]
  threadDelay (seconds * 1000000)
  writeIORef stop True
  atomically (writeTVar stopSTM True)
  ended <- timeout 30000000 $
    mapM_ takeMVar (concat pairs ++ passing ++ calls ++ churn ++ others)
  finish
  totals <- mapM total [mvarKind .. gcKind]
  left <- freeMiB
  let ok = ended /= Nothing && all (> 0) totals
  putStrLn . unwords $
    [ "RTS threaded wait-churn", if ok then "PASS" else "FAIL"
    , "capabilities=" ++ show caps, "seconds=" ++ show seconds
    , "ballast-mib=" ++ show ballast ]
    ++ zipWith (\name n -> name ++ "=" ++ show n)
               ["mvar", "stm", "call", "large", "map", "gc"] totals
    ++ ["free-mib=" ++ show left]
    ++ ["threads-did-not-end" | ended == Nothing]
  unless ok (exitWith (ExitFailure 1))
