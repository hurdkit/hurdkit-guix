{-# LANGUAGE ForeignFunctionInterface #-}

module Main (main) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Foreign.C
import Foreign.Marshal.Alloc (alloca,free)
import Foreign.Ptr
import Foreign.Storable
import Rc
import System.Directory (doesFileExist)
import System.Environment
import System.Exit
import System.Mem
import qualified System.Posix.Temp as Temp
import System.Process
import Trace.Hpc.Tix

type Fn = CInt -> IO CInt
foreign import ccall safe "initLinker" initialise :: IO ()
foreign import ccall safe "loadNativeObj" load :: CString -> Ptr CString -> IO (Ptr ())
foreign import ccall safe "unloadNativeObj" unload :: Ptr () -> IO Int
foreign import ccall safe "lookupSymbolInNativeObj" lookupFn :: Ptr () -> CString -> IO (FunPtr Fn)
foreign import ccall safe "dynamic" invoke :: FunPtr Fn -> Fn

native :: Ctx -> IO String
native ctx = do
  initialise
  let acquire = withCString "./rc-loaded.so" $ \file -> alloca $ \err -> do
        poke err nullPtr
        obj <- load file err
        when (obj == nullPtr) $ do
          message <- peek err
          detail <- if message == nullPtr then pure "no details"
                    else peekCString message `finally` free message
          failed ("expected native object, got " ++ detail)
        pure obj
      release obj = unload obj >>= same "unload request" 1
  bracket acquire release $ \obj -> do
    ptr <- withCString (if mutant ctx then "rc_read" else "rc_add") (lookupFn obj)
    require (ptr /= nullFunPtr) "expected a resolved function, got null"
    performBlockingMajorGC
    invoke ptr 41 >>= same "native symbol after collection" 41
  performBlockingMajorGC
  pure "symbol called and object marked for unloading"

-- The first child leaves no file, the second writes counters, the third
-- reads them at startup and must add to them at shutdown.
coverage :: Ctx -> IO String
coverage ctx = do
  dir <- Temp.mkdtemp "./rc-ticks"
  name <- getProgName
  caps <- getNumCapabilities
  vars <- getEnvironment
  let file = dir ++ "/run.tix"
      child mode = do
        let config = (proc ("./" ++ name) ["work","+RTS","-N" ++ show caps,
                       "--write-tix-file=" ++ mode,"-RTS"])
                     { env = Just (("HPCTIXFILE",file) : filter ((/= "HPCTIXFILE") . fst) vars) }
        (code,_,err) <- readCreateProcessWithExitCode config ""
        same ("coverage child " ++ err) ExitSuccess code
      count = do
        tix <- readTix file
        case tix of
          Just (Tix modules) ->
            pure (sum [sum ticks | TixModule "Main" _ _ ticks <- modules])
          _ -> failed "expected readable counters, got no Tix"
  child "no"
  doesFileExist file >>= same "file written with output disabled" False
  child "yes"
  first <- count
  require (first > 0) ("expected nonzero counters, got " ++ show first)
  child (if mutant ctx then "no" else "yes")
  second <- count
  require (second > first) ("expected more counters than " ++ show first ++ ", got " ++ show second)
  pure ("counter totals=" ++ show (first,second))

work :: [String] -> IO ()
work _ = do
  caps <- getNumCapabilities
  void (onCaps [evaluate (added [1..i]) | i <- [1..caps]])

main :: IO ()
main = runChecks [Check "rts-loader" 30 native, Check "coverage-file" 30 coverage] [("work",work)]
