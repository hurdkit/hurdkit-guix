-- The mode GHC gives a Handle made from a descriptor: files opened each
-- way, and the two ends of a pipe.
--
-- One "RTS fd-modes PASS|FAIL" line each; the exit status is non-zero if any
-- fails.
import Control.Exception (IOException, try)
import Control.Monad (unless)
import Data.IORef
import System.Exit
import System.IO
import System.Posix.IO

main :: IO ()
main = do
  bad <- newIORef (0 :: Int)
  let verdict what ok got = do
        putStrLn ("RTS fd-modes " ++ (if ok then "PASS " else "FAIL ")
                  ++ what ++ ": " ++ got)
        unless ok (modifyIORef bad (+ 1))
      modes h = do
        r <- hIsReadable h
        w <- hIsWritable h
        pure (r, w, "readable=" ++ show r ++ " writable=" ++ show w)
      file what mode want = do
        h <- openFd "fd-modes.tmp" mode defaultFileFlags >>= fdToHandle
        (r, w, got) <- modes h
        verdict what ((r, w) == want) got
        hClose h
  writeFile "fd-modes.tmp" "line\n"
  file "file opened read-only" ReadOnly (True, False)
  file "file opened write-only" WriteOnly (False, True)
  file "file opened read-write" ReadWrite (True, True)
  (rfd, wfd) <- createPipe
  r <- fdToHandle rfd
  w <- fdToHandle wfd
  (rr, _, gotR) <- modes r
  verdict "read end of a pipe is readable" rr gotR
  (_, ww, gotW) <- modes w
  verdict "write end of a pipe is writable" ww gotW
  trip <- try (hPutStrLn w "through" >> hFlush w >> hGetLine r)
  case trip :: Either IOException String of
    Right s -> verdict "a line through the pipe" (s == "through") (show s)
    Left e -> verdict "a line through the pipe" False (show e)
  n <- readIORef bad
  if n == 0 then exitSuccess else exitFailure
