{-# LANGUAGE ScopedTypeVariables #-}

module Main (main) where

import Control.Concurrent
import Control.Concurrent.STM
import Control.Exception
import Control.Monad
import qualified Data.ByteString.Char8 as B
import Foreign.C.Error
import Foreign.Marshal.Alloc (allocaBytes)
import qualified GHC.Conc.IO as C
import GHC.IO.Encoding
import GHC.IO.Exception (ioe_errno)
import Rc
import System.IO
import qualified System.Posix.Directory as D
import qualified System.Posix.Files as F
import qualified System.Posix.IO as P
import qualified System.Posix.IO.ByteString as Bytes
import qualified System.Posix.Process as Proc
import qualified System.Posix.Temp as Temp

-- Replace the descriptor in the close action itself so there is no
-- interval in which the runtime can take its number for a different use.
reuse :: Ctx -> IO String
reuse ctx = do
  caps <- getNumCapabilities
  let release (r,w) = C.closeFdWith P.closeFd r >> P.closeFd w
  bracket P.createPipe release $ \(r,_) ->
    bracket P.createPipe release $ \(other,writer) -> do
      let watches = onCaps (replicate caps (fst <$> threadWaitReadSTM r))
      stale <- watches
      at ctx "replacing a watched descriptor"
      C.closeFdWith (\fd -> P.dupTo other fd >>= same "replacement" fd) r
      forM_ stale $ \old -> do
        result <- try (atomically old)
        case result of
          Left (e :: IOException) | fmap Errno (ioe_errno e) == Just eBADF -> pure ()
          _ -> failed ("expected EBADF for old wait, got " ++ show result)
      current <- watches
      forM_ current $ \live -> atomically ((live >> pure True) `orElse` pure False)
                                 >>= same "fresh wait before write" False
      at ctx "waiting for all managers on replacement"
      P.fdWrite writer (if mutant ctx then "x" else "y") >>= same "write" 1
      atomically (sequence_ current)
      Bytes.fdRead r 1 >>= same "byte on replacement" (B.pack "y")
      pure ("old and new waits=" ++ show caps)

-- Nothing can arrive before the first read. Closing the writer after
-- flushing establishes EOF independently of scheduler or pipe latency.
buffers :: Ctx -> IO String
buffers ctx = do
  (r,w) <- P.createPipe
  bracket (P.fdToHandle r) hClose $ \reader -> do
    hSetBinaryMode reader True
    hSetBuffering reader (BlockBuffering (Just 16))
    allocaBytes 16 $ \p -> hGetBufNonBlocking reader p 16 >>= same "empty pipe" 0
    bracket (P.fdToHandle w) hClose $ \writer -> do
      hSetBinaryMode writer True
      hSetBuffering writer (BlockBuffering (Just 16))
      B.hPutStr writer (B.pack (if mutant ctx then "B" else "AB"))
      hFlush writer
      hLookAhead reader >>= same "lookahead" 'A'
      hReady reader >>= same "buffered input" True
    B.hGet reader 2 >>= same "after lookahead" (B.pack "AB")
    hIsEOF reader >>= same "EOF after writer close" True
    pure "empty read, buffered data and end of stream"

inspect :: [String] -> IO ()
inspect [file] = bracket (P.openFd file P.ReadWrite P.defaultFileFlags) P.closeFd $ \fd ->
  P.getLock fd (P.ReadLock,AbsoluteSeek,0,8) >>= \result -> case result of
    Nothing -> putStrLn "free"
    Just (owner,(P.WriteLock,AbsoluteSeek,start,len)) -> print (owner,start,len)
    Just _ -> putStrLn "unexpected conflict"
inspect _ = fail "expected a file name"

recordLock :: Ctx -> IO String
recordLock ctx = do
  (file,h) <- openBinaryTempFileWithDefaultPermissions "." "rc-range"
  hSetFileSize h 8
  bracket (P.handleToFd h) P.closeFd $ \fd -> do
    pid <- Proc.getProcessID
    let range mode = (mode,AbsoluteSeek,2,4)
        probe = runSelf ["inspect",file] []
    P.waitToSetLock fd (range (if mutant ctx then P.ReadLock else P.WriteLock))
    probe >>= same "conflicting owner and range" (show (pid,2 :: Int,4 :: Int) ++ "\n")
    P.setLock fd (range P.Unlock)
    probe >>= same "no conflict after unlock" "free\n"
    pure "read lock conflicts with writer only"

directory :: Ctx -> IO String
directory ctx = do
  original <- getFileSystemEncoding
  bracket_ (setFileSystemEncoding utf8) (setFileSystemEncoding original) $ do
    dir <- Temp.mkdtemp "./rc-tree"
    let leaf = "item-\955"
        path = dir ++ "/" ++ leaf
        alias = dir ++ "/alias"
    writeFile (dir ++ "/entry") "payload"
    F.rename (dir ++ "/entry") path
    F.createSymbolicLink (if mutant ctx then "entry" else leaf) alias
    F.readSymbolicLink alias >>= same "relative link" leaf
    F.fileID <$> F.getFileStatus alias >>= \inode ->
      F.fileID <$> F.getFileStatus path >>= same "link target" inode
    bracket (D.openDirStream dir) D.closeDirStream $ \stream -> do
      let entries = do
            name <- D.readDirStream stream
            if null name then pure [] else (name:) <$> entries
      names <- entries
      same "expected leaves after rename" (True,True,False)
        (leaf `elem` names,"alias" `elem` names,"entry" `elem` names)
      D.rewindDirStream stream
      first <- D.readDirStream stream
      same "first entry" (take 1 names) [first]
      pos <- D.tellDirStream stream
      rest <- entries
      D.seekDirStream stream pos
      entries >>= same "entries after seek" rest
    readFile' alias >>= same "contents through link" "payload"
    pure "encoded names, link, rewind and seek"

main :: IO ()
main = runChecks
  [ Check "fd-reuse" 30 reuse
  , Check "pipe-buffer" 30 buffers
  , Check "record-lock" 30 recordLock
  , Check "dir-stream" 30 directory
  ] [("inspect",inspect)]
