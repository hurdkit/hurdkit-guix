#!/usr/bin/env bash
# The test programs of the unix and process libraries, built without cabal
# and without anything outside the compiler's own packages (shim/ stands in
# for tasty), so they run natively and cross-built alike.
#
#   lib-suites.sh build GHC LIBRARIES OUTDIR   LIBRARIES is libraries/ of the
#                                              compiler's source release
#   lib-suites.sh run OUTDIR                   on the system they are for
#
# run prints "SUITE <library> <program> PASS|FAIL" for each and exits non-zero
# if one fails.  unix's Test.hsc is not built: it needs tasty-quickcheck.
# The test modules it runs that have their own entry point are built alone.
set -uo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

die() { echo "lib-suites: $*" >&2; exit 2; }

build() {
    local ghc=$1 libs=$2 out=$3 name
    mkdir -p "$out/bin" "$out/src/Test" || die "cannot create $out"
    out=$(CDPATH= cd -- "$out" && pwd)
    libs=$(CDPATH= cd -- "$libs" && pwd) || die "no libraries at $2"
    [ -d "$libs/unix/tests" ] && [ -d "$libs/process/test" ] || die "no test sources under $libs"
    cp -r "$libs/unix/tests" "$out/src/unix" || die 'cannot copy the unix tests'
    cp -r "$libs/process/test" "$out/src/process" || die 'cannot copy the process tests'
    cp -r "$here/shim" "$out/src/shim" || die 'cannot copy the shim'
    cp "$here/lib-suites.sh" "$out/" || die 'cannot copy the script'
    : > "$out/list"

    # one NAME SOURCE [GHC-ARG...], with the options of unix.cabal
    one() {
        local name=$1 source=$2
        shift 2
        "$ghc" -rtsopts -outputdir "$out/o/$name" -i"$out/src/shim" -i"$out/src/unix" \
            "$@" -o "$out/bin/$name" "$source" > "$out/$name.build.log" 2>&1 \
            || { echo "SUITE unix $name FAIL does not build"; tail -n 15 "$out/$name.build.log"; : > "$out/$name.unbuilt"; }
        echo "unix $name" >> "$out/list"
    }
    cd "$out/src/unix" || die 'no unix tests'
    for name in ForkProcess01 Posix004 Posix014 Signals002 Signals004 T8108 Semaphore001 \
                ResourceLimit Terminal T13660; do
        one "$name" "$name.hs"
    done
    for name in FdReadBuf001 Semaphore002 SemaphoreInterrupt; do
        one "$name" "$name.hs" -threaded
    done
    one Posix009 Posix009.hs -with-rtsopts=-V0
    one PutEnv001 PutEnv001.hs -O0 -with-rtsopts=-V0
    for name in FileStatus FileExtendedStatus FileStatusByteString Signals001; do
        one "$name" "$name.hs" -main-is "$name"
    done
    printf 'module Main (main) where\nimport ReadDirStream\nmain :: IO ()\nmain = emptyDirStream >> nonEmptyDirStream\n' \
        > ReadDirStreamMain.hs
    one ReadDirStream ReadDirStreamMain.hs

    # process: its test program and the helper it starts
    cd "$out/src/process" || die 'no process tests'
    mkdir -p Test
    printf 'module Test.Paths where\nprocessInternalExes :: [(String, FilePath)]\nprocessInternalExes = [("cli-child", "cli-child")]\n' \
        > Test/Paths.hs
    if ! { "$ghc" -threaded -rtsopts -outputdir "$out/o/cli-child" -o "$out/bin/cli-child" cli-child/main.hs \
           && "$ghc" -threaded -rtsopts -with-rtsopts=-N -outputdir "$out/o/process" -o "$out/bin/process-test" main.hs
         } > "$out/process.build.log" 2>&1; then
        echo 'SUITE process test FAIL does not build'
        tail -n 15 "$out/process.build.log"
        : > "$out/process-test.unbuilt"
    fi
    echo 'process process-test' >> "$out/list"
}

run() {
    local out library name work rc status=0
    out=$(CDPATH= cd -- "$1" && pwd) || die "no $1"
    export PATH="$out/bin:$PATH"
    while read -r library name; do
        work=$(mktemp -d "$out/run.XXXXXX") || die 'no work directory'
        rc=0
        if [ -e "$out/$name.unbuilt" ]; then
            rc=unbuilt
        else
            (cd "$work" && exec timeout --kill-after=5 120 "$out/bin/$name") > "$out/$name.log" 2>&1 < /dev/null || rc=$?
        fi
        rm -rf "$work" 2>/dev/null
        if [ "$rc" = 0 ]; then
            echo "SUITE $library $name PASS"
        else
            status=1
            echo "SUITE $library $name FAIL exit=$rc"
            [ "$rc" = unbuilt ] || tail -n 15 "$out/$name.log" | sed 's/^/    /'
        fi
    done < "$out/list"
    if [ "$status" = 0 ]; then echo 'SUITES PASS'; else echo 'SUITES FAIL'; fi
    return "$status"
}

case ${1:-} in
    build) [ $# = 4 ] || die 'usage: lib-suites.sh build GHC LIBRARIES OUTDIR'; build "$2" "$3" "$4" ;;
    run) [ $# = 2 ] || die 'usage: lib-suites.sh run OUTDIR'; run "$2" ;;
    *) die 'usage: lib-suites.sh build GHC LIBRARIES OUTDIR | run OUTDIR' ;;
esac
