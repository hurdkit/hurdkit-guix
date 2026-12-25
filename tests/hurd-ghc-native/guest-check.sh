#!/bin/sh
# Does the GHC on this system work?  Compiles and runs hello world and a
# threaded program with several threads, evaluates in GHCi, builds a small
# package with Cabal's Setup, compiles a Template Haskell splice, runs
# splices in the external interpreter, builds a foreign library with Cabal
# for a C program to load, processes a file with hsc2hs, links a program
# with -rdynamic which looks up a symbol of its own, and loads a C object which
# calls atexit with the runtime's linker.  Run it inside a guest, as any user,
# with ghc and a C toolchain on PATH.
#
# GHC also evaluates, interprets and runs splices with no C toolchain: the
# steps eval, interpret, threadsi, splicei and float need none.
#
# Every step runs even after another has failed.  Exit status 0 if all pass.
# GHC_CHECK_STEPS, if set, names the steps to run.
dir=$(mktemp -d /tmp/ghc-check.XXXXXX) || exit 2
cd "$dir" || exit 2
export HOME="$dir" LANG=C.UTF-8 LC_ALL=C.UTF-8
failed=
limit=${GHC_CHECK_LIMIT:-900}

# step NAME FUNCTION: run FUNCTION in a shell of its own, under a time limit
step() {
    name=$1
    case " ${GHC_CHECK_STEPS:-$name} " in
        *" $name "*) ;;
        *) return 0 ;;
    esac
    start=$(date +%s)
    timeout --kill-after=10 "$limit" sh -c ". ./steps; set -e; $2" >"$name.log" 2>&1
    rc=$?
    took=$(($(date +%s) - start))
    if [ "$rc" = 0 ]; then
        echo "ok   $name (${took} s)"
    else
        echo "FAIL $name (status $rc, ${took} s)"
        failed="$failed $name"
    fi
    tail -n 25 "$name.log" | sed 's/^/     /'
}

cat >hello.hs <<'HS'
main :: IO ()
main = putStrLn "hello"
HS

# 200 light threads, then 8 bound threads which all sit in a safe foreign
# call at once
cat >threads.hs <<'HS'
import Control.Concurrent
import Control.Monad
import Foreign.C.Types

foreign import ccall safe "unistd.h usleep" c_usleep :: CUInt -> IO CInt

main :: IO ()
main = do
  unless rtsSupportsBoundThreads $ error "not the threaded run-time system"
  caps <- getNumCapabilities
  results <- newChan
  forM_ [1 .. 200 :: Int] $ \i -> forkIO $ writeChan results (sum [1 .. i])
  total <- sum <$> replicateM 200 (readChan results)
  dones <- forM [1 .. 8 :: Int] $ \i -> do
    done <- newEmptyMVar
    _ <- forkOS $ c_usleep 200000 >> putMVar done i
    pure done
  ids <- mapM takeMVar dones
  putStrLn $ unwords
    ["capabilities", show caps, "total", show total, "bound", show (sum ids)]
HS

cat >splice.hs <<'HS'
{-# LANGUAGE TemplateHaskell #-}
import Language.Haskell.TH

main :: IO ()
main = print $(litE (integerL (product [1 .. 5])))
HS

cat >Th.hs <<'HS'
{-# LANGUAGE TemplateHaskell #-}
module Th (factorial) where

import Language.Haskell.TH

factorial :: Integer -> Q Exp
factorial n = litE (integerL (product [1 .. n]))
HS
cat >uses.hs <<'HS'
{-# LANGUAGE TemplateHaskell #-}
import Th

main :: IO ()
main = print $(factorial 5)
HS

mkdir -p small/src small/app
cat >small/small.cabal <<'CABAL'
cabal-version: 2.4
name: small
version: 1
build-type: Simple

library
  exposed-modules: Small
  build-depends: base, containers
  hs-source-dirs: src
  default-language: Haskell2010

executable small
  main-is: Main.hs
  hs-source-dirs: app
  build-depends: base, small
  ghc-options: -threaded
  default-language: Haskell2010
CABAL
cat >small/src/Small.hs <<'HS'
module Small (answer) where

import qualified Data.Map as Map

answer :: Int
answer = sum (Map.elems (Map.fromList [(k, k) | k <- [1 .. 10]]))
HS
cat >small/app/Main.hs <<'HS'
import Small

main :: IO ()
main = print answer
HS
cat >small/Setup.hs <<'HS'
import Distribution.Simple

main :: IO ()
main = defaultMain
HS

# A foreign library of a few lines, versioned so that its SONAME and links are
# made.  The C program loads it with dlopen, starts the run-time system with
# four capabilities and is called back from Haskell.
mkdir flib
cat >flib/flibdemo.cabal <<'CABAL'
cabal-version: 3.0
name: flibdemo
version: 1
build-type: Simple

foreign-library flibdemo
    type: native-shared
    lib-version-info: 3:0:1
    other-modules: FlibDemo
    build-depends: base
    default-language: Haskell2010
    ghc-options: -threaded
CABAL
cat >flib/FlibDemo.hs <<'HS'
{-# LANGUAGE ForeignFunctionInterface #-}
module FlibDemo () where

import Control.Concurrent
import Control.Monad
import Foreign.C.Types
import Foreign.Ptr

type Report = CInt -> IO ()

foreign import ccall "dynamic" callReport :: FunPtr Report -> Report

-- | Sum 1..n in one thread per capability, then report the sum and the number
-- of capabilities to the caller.
demo :: CInt -> FunPtr Report -> IO ()
demo n report = do
  caps <- getNumCapabilities
  boxes <- forM [1 .. caps] $ \i -> do
    box <- newEmptyMVar
    _ <- forkOn i (putMVar box $! sum [i, i + caps .. fromIntegral n])
    return box
  total <- sum <$> mapM takeMVar boxes
  callReport report (fromIntegral total)
  callReport report (fromIntegral caps)

foreign export ccall demo :: CInt -> FunPtr Report -> IO ()
HS
cat >flib/Setup.hs <<'HS'
import Distribution.Simple

main :: IO ()
main = defaultMain
HS
cat >flib/load.c <<'C'
#include <dlfcn.h>
#include <stdio.h>

typedef void report_fn(int);

static void report(int x) { printf("%d ", x); }

static void *sym(void *library, const char *name)
{
    void *p = dlsym(library, name);
    if (!p)
        fprintf(stderr, "%s\n", dlerror());
    return p;
}

int main(int argc, char **argv)
{
    char *args[] = {"load", "+RTS", "-N4", "-RTS", 0};
    char **arguments = args;
    int count = 4;
    void *library = dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL);

    if (!library) {
        fprintf(stderr, "%s\n", dlerror());
        return 1;
    }
    void (*init)(int *, char ***) = sym(library, "hs_init_with_rtsopts");
    void (*demo)(int, report_fn *) = sym(library, "demo");
    void (*done)(void) = sym(library, "hs_exit");
    if (!init || !demo || !done)
        return 1;
    init(&count, &arguments);
    demo(1000, report);
    done();
    puts("done");
    return 0;
}
C

# hsc2hs finds its template beside its own program
cat >own.hsc <<'HS'
#include <unistd.h>
main :: IO ()
main = print (#{const STDOUT_FILENO} :: Int)
HS

cat >rdynamic.hs <<'HS'
{-# LANGUAGE ForeignFunctionInterface #-}
import Foreign.C.Types
import Foreign.Ptr
import System.Posix.DynamicLinker

answer :: IO CInt
answer = pure 42

foreign export ccall "rdynamic_answer" answer :: IO CInt

foreign import ccall "dynamic" call :: FunPtr (IO CInt) -> IO CInt

main :: IO ()
main = dlsym Default "rdynamic_answer" >>= call >>= print
HS

cat >object.c <<'C'
#include <stdio.h>
#include <stdlib.h>

static void bye(void) { puts("handler ran"); }

int probe(void) { return atexit(bye); }
C

cat >load-object.c <<'C'
#include <stdio.h>
#include "Rts.h"

int main(int argc, char *argv[])
{
    RtsConfig conf = defaultRtsConfig;
    hs_init_ghc(&argc, &argv, conf);
    initLinker_(0);
    if (!loadObj("object.o") || !resolveObjs()) return 1;
    int (*probe)(void) = lookupSymbol("probe");
    if (!probe) return 1;
    printf("probe() = %d\n", probe());
    fflush(stdout);
    hs_exit();
    return 0;
}
C

cat >steps <<'SH'
# expect WANTED COMMAND...: COMMAND prints exactly WANTED
expect() {
    wanted=$1
    shift
    got=$("$@")
    printf '%s\n' "$got"
    [ "$got" = "$wanted" ] || { echo "wanted: $wanted"; return 1; }
}

version_step() {
    ghc --version
    ghc --info | grep -E 'interpreter|cross compiling|RTS ways|C compiler command'
}

# the C toolchain alone, so that its faults are not taken for GHC's
cc_step() {
    gcc --version | head -n 1
    printf '#include <stdio.h>\nint main(void) { puts("c"); return 0; }\n' >c.c
    gcc c.c -o c -lpthread
    expect c ./c
}

hello_step() {
    ghc -v1 hello.hs -o hello
    expect hello ./hello
}

threaded_step() {
    ghc -v0 -threaded -rtsopts threads.hs -o threads
    for run in 1 2 3 4 5 6 7 8 9 10; do
        expect 'capabilities 4 total 1353400 bound 36' ./threads +RTS -N4 -RTS
    done
}

ghci_step() {
    echo 'product [1 .. 10 :: Integer]' >ghci.in
    expect 3628800 sh -c 'ghci -v0 -ignore-dot-ghci <ghci.in'
}

eval_step() {
    expect 3628800 ghc -e 'product [1 .. 10 :: Integer]'
    expect '[(1,2)]' ghc -e 'import qualified Data.Map as M' \
        -e 'M.toList (M.fromList [(1, 2)])'
}

interpret_step() {
    expect hello runghc hello.hs
}

# the threaded program in the interpreter, whose run-time system is GHC's own
threadsi_step() {
    for run in 1 2 3; do
        expect 'capabilities 4 total 1353400 bound 36' \
            ghc -v0 -ignore-dot-ghci -e main threads.hs +RTS -N4 -RTS
    done
}

splicei_step() {
    expect 120 runghc splice.hs
}

# Floating point over many timer signals; every partial sum is exact.
float_step() {
    for run in 1 2 3 4 5; do
        expect 5.0000005e13 ghc -e 'sum (map fromIntegral [1 .. 10000000 :: Int]) :: Double'
    done
}

cabal_step() {
    cd small
    ghc -v0 --make Setup.hs -o setup
    ./setup configure --user --prefix="$HOME/inst"
    ./setup build
    ./setup install
    expect 55 "$HOME/inst/bin/small"
}

splice_step() {
    ghc -v1 splice.hs -o splice
    expect 120 ./splice
}

# the external interpreter, plain, profiled and dynamic: each is a program of
# its own beside the compiler's libraries
iserv_step() {
    expect 3628800 ghc -fexternal-interpreter -e 'product [1 .. 10 :: Integer]'
    for way in '' -prof -dynamic; do
        rm -f uses uses.o uses.hi Th.o Th.hi
        ghc -v1 $way -fexternal-interpreter uses.hs -o uses
        expect 120 ./uses
    done
}

hsc2hs_step() {
    hsc2hs own.hsc
    ghc -v0 own.hs
    expect 1 ./own
}

rdynamic_step() {
    ghc -v0 -rdynamic -package unix rdynamic.hs -o rdynamic
    expect 42 ./rdynamic
}

rtslinker_step() {
    gcc -c -O -fPIC object.c -o object.o
    ghc -v0 -no-hs-main load-object.c -o load-object
    expect 'probe() = 0
handler ran' ./load-object
}

flib_step() {
    cd flib
    ghc -v0 --make Setup.hs -o setup
    ./setup configure --user --prefix="$HOME/flib-inst" --enable-shared
    ./setup build
    ./setup install
    library=$HOME/flib-inst/lib/libflibdemo.so
    expect libflibdemo.so.2.1.0 readlink "$library.2"
    expect libflibdemo.so.2.1.0 readlink "$library"
    readelf -d "$library.2.1.0" | grep -F 'Library soname: [libflibdemo.so.2]'
    gcc -Wall -o load load.c -ldl
    for run in 1 2 3 4 5; do
        expect '500500 4 done' ./load "$library.2"
    done
}
SH

echo "GHC-CHECK in $dir on $(uname -s) $(uname -r), $(nproc) CPU(s)"
step version version_step
step eval eval_step
step interpret interpret_step
step threadsi threadsi_step
step splicei splicei_step
step float float_step
step cc cc_step
step hello hello_step
step threaded threaded_step
step ghci ghci_step
step cabal cabal_step
step splice splice_step
step iserv iserv_step
step flib flib_step
step hsc2hs hsc2hs_step
step rdynamic rdynamic_step
step rtslinker rtslinker_step

if [ -z "$failed" ]; then
    echo "GHC-CHECK PASS"
    rm -rf "${dir:?}"
else
    echo "GHC-CHECK FAIL:$failed"
    exit 1
fi
