{-# LANGUAGE ForeignFunctionInterface, ScopedTypeVariables #-}
-- What getExecutablePath and executablePath answer for a program started in
-- several ways: each has to name the file itself, as on Linux, or fail.
--
--   exe-path FILE      FILE is this program's own binary; one verdict line
--   exe-path child REPORT ACTION TARGET     (started by the above)
module Main (main) where

import Control.Exception
import Control.Monad
import Data.List (intercalate, isSuffixOf)
import Foreign
import Foreign.C
import System.Environment
import System.Exit
import System.IO
import System.Posix.Directory
import System.Posix.Files
import System.Posix.Process

foreign import ccall unsafe "exe_path_copy"
  c_copy :: CString -> CString -> IO CInt

foreign import ccall safe "exe_path_run"
  c_run :: CString -> CInt -> CInt -> Ptr CString -> IO CInt

-- | The two answers, one word of what kind each and the path.
answers :: IO [String]
answers = do
  one <- try getExecutablePath
  two <- case executablePath of
    Nothing -> pure "none"
    Just query -> either failed (maybe "gone" ("at " ++)) <$> try query
  pure [either failed ("at " ++) one, two]
  where
    failed (_ :: IOException) = "fails"

child :: FilePath -> String -> FilePath -> IO ()
child report action target = do
  case action of
    "unlinked" -> removeLink target
    "locked" -> setFileMode target nullFileMode
    _ -> pure ()
  got <- answers
  when (action == "locked") $ setFileMode target ownerModes
  writeFile report (unlines got)

-- | Run one case: the program as ARGV0, looked for on PATH when SEARCH, from
-- DIRECTORY, which is removed first when GONE.
run :: FilePath -> FilePath -> Bool -> Bool -> FilePath -> String -> FilePath
    -> IO [String]
run report directory gone search argv0 action target =
  withMany withCString [argv0, "child", report, action, target] $ \argv ->
    withArray0 nullPtr argv $ \vector ->
      withCString directory $ \dir -> do
        writeFile report ""
        status <- c_run dir (fromBool gone) (fromBool search) vector
        if status /= 0
          then pure ["not started: status " ++ show status]
          else do
            got <- lines <$> readFile report
            _ <- evaluate (length (concat got))
            pure got

copy :: FilePath -> FilePath -> IO ()
copy from to = withCString from $ \f -> withCString to $ \t -> do
  status <- c_copy f t
  unless (status == 0) $ ioError (userError ("cannot copy to " ++ to))

check :: FilePath -> IO [String]
check self = do
  here <- getWorkingDirectory
  me <- getProcessID
  -- a name of this run's own: a run which was killed leaves its directory
  let top = here ++ "/exe-path." ++ show me
      bin = top ++ "/bin"
      locked = top ++ "/locked"
      report = top ++ "/report"
      x = bin ++ "/x"
  mapM_ (`createDirectory` ownerModes)
    [top, bin, bin ++ "/sub", locked, top ++ "/from"]
  mapM_ (copy self) [x, bin ++ "/unlinked", locked ++ "/x"]
  createSymbolicLink x (top ++ "/link")
  createSymbolicLink "bin" (top ++ "/dirlink")
  setEnv "PATH" bin
  let both = ["at " ++ x, "at " ++ x]
      exactly name got = [name ++ ": " ++ intercalate ", " got | got /= both]
      plain name directory search argv0 =
        exactly name <$> run report directory False search argv0 "plain" ""
  same <- sequence
    [ plain "absolute" top False x
    , plain "relative" bin False "./x"
    , plain "below" top False "bin/x"
    , plain "PATH" top True "x"
    , plain "symlink" top False (top ++ "/link")
    , plain "linked directory" top False (top ++ "/dirlink/x")
    , plain "dot" top False (bin ++ "/./x")
    , plain "dotdot" top False (bin ++ "/sub/../x")
    , exactly "deleted directory"
        <$> run report (top ++ "/from") True False x "plain" ""
    ]
  -- the file has been removed: executablePath says so, and getExecutablePath
  -- does not answer with the old path as if it were still the program's
  let removed = bin ++ "/unlinked"
  got <- run report top False False removed "unlinked" removed
  let unlinked = case got of
        [one, "gone"] | one == "fails" || " (deleted)" `isSuffixOf` one -> []
        _ -> ["removed file: " ++ intercalate ", " got]
  -- the directory of the program cannot be read: the right path or none
  let guarded = locked ++ "/x"
  got' <- run report top False False guarded "locked" locked
  let unreadable = case got' of
        [one, two]
          | one `elem` ["at " ++ guarded, "fails"]
          , two `elem` ["at " ++ guarded, "fails", "gone"] -> []
        _ -> ["unreadable directory: " ++ intercalate ", " got']
  mapM_ removeLink
    [report, x, locked ++ "/x", top ++ "/link", top ++ "/dirlink"]
  mapM_ removeDirectory [bin ++ "/sub", bin, locked, top]
  pure (concat same ++ unlinked ++ unreadable)

main :: IO ()
main = do
  args <- getArgs
  case args of
    ["child", report, action, target] -> child report action target
    [self] -> do
      result <- try (check self)
      let wrong = case result of
            Right found -> found
            Left (e :: SomeException) -> [unwords (lines (show e))]
      if null wrong
        then putStrLn "RTS executable-path PASS"
        else do
          putStrLn ("RTS executable-path FAIL " ++ intercalate "; " wrong)
          exitWith (ExitFailure 1)
    _ -> do
      hPutStrLn stderr "usage: exe-path FILE"
      exitWith (ExitFailure 2)
