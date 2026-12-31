#!/usr/bin/env bash
# Build and run the runtime checks: TickerEintr, RtsChecks, the
# shared-library program, a profiled build, decommit_check.c,
# map_fixed_race.c, HeapCommit, WaitChurn, FdModes and ExePath.
#
#   rts-check.sh [GHC]              build and run here
#   rts-check.sh build GHC OUTDIR   GHC may be a cross compiler
#   rts-check.sh run OUTDIR         on the system the programs are for
#
# run prints one verdict line per check and exits non-zero if any check
# fails, times out or gives no verdict; a check which measures that it does
# not apply here says SKIP, and the last line names it.  RC_CAPS is the number of
# capabilities of the threaded runs (default 2).  READELF names the readelf
# that lists a cross compiler's shared libraries (default: readelf).
# RC_CHURN_SECONDS is how long each WaitChurn run lasts (default 20).
set -uo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

die() { echo "rts-check: $*" >&2; exit 2; }

build() {
    local ghc=$1 out=$2 variant flag
    mkdir -p "$out" || die "cannot create $out"
    out=$(CDPATH= cd -- "$out" && pwd)
    cp "$here/TickerEintr.hs" "$here/RtsChecks.hs" "$here/RtsLib.hs" \
       "$here/rts_checks.c" "$here/rts_libmain.c" "$here/decommit_check.c" \
       "$here/map_fixed_race.c" "$here/WaitChurn.hs" "$here/wait_churn.c" \
       "$here/HeapCommit.hs" "$here/heap_commit.c" "$here/FdModes.hs" \
       "$here/ExePath.hs" "$here/exe_path.c" \
       "$out/" || die 'cannot copy sources'
    cp "$here/rts-check.sh" "$out/" || die 'cannot copy the script'
    cd "$out" || die "cannot enter $out"
    for variant in threaded single; do
        flag=()
        [ "$variant" = threaded ] && flag=(-threaded)
        "$ghc" ${flag[@]+"${flag[@]}"} -O2 -fno-omit-yields -rtsopts -outputdir "o-ticker-$variant" \
            -o "ticker-$variant" TickerEintr.hs rts_checks.c -optl-pthread || die "ticker-$variant does not build"
        "$ghc" ${flag[@]+"${flag[@]}"} -O2 -fno-omit-yields -rtsopts -outputdir "o-rts-$variant" \
            -o "rts-$variant" RtsChecks.hs rts_checks.c -optl-pthread || die "rts-$variant does not build"
    done
    "$ghc" -no-hs-main -outputdir o-decommit -o decommit decommit_check.c || die 'decommit does not build'
    "$ghc" -no-hs-main -outputdir o-race -o map-fixed-race map_fixed_race.c -optl-pthread \
        || die 'map-fixed-race does not build'
    "$ghc" -threaded -O2 -fno-omit-yields -rtsopts -outputdir o-heap -o heap-commit \
        HeapCommit.hs heap_commit.c -optl-pthread || die 'heap-commit does not build'
    "$ghc" -threaded -O2 -fno-omit-yields -rtsopts -outputdir o-churn -o wait-churn \
        WaitChurn.hs wait_churn.c -optl-pthread || die 'wait-churn does not build'
    "$ghc" -outputdir o-modes -o fd-modes FdModes.hs || die 'fd-modes does not build'
    "$ghc" -outputdir o-exe -o exe-path ExePath.hs exe_path.c || die 'exe-path does not build'
    # profiling needs the compiler's profiling libraries
    rm -f no-profiling
    "$ghc" -prof -fprof-auto -threaded -O2 -fno-omit-yields -rtsopts -outputdir o-prof \
        -o rts-prof RtsChecks.hs rts_checks.c -optl-pthread > prof-build.log 2>&1 || : > no-profiling
    rm -f no-shared
    { "$ghc" -threaded -dynamic -shared -fPIC -flink-rts -O2 -outputdir o-lib -stubdir stubs \
          -o librtslib.so RtsLib.hs \
      && "$ghc" -threaded -dynamic -no-hs-main -O2 -outputdir o-main -Istubs -optc-Istubs \
          -o libmain rts_libmain.c -L. -lrtslib -optl-pthread '-optl-Wl,-rpath,$ORIGIN' \
      && copy_libs "$ghc" "$out"
    } > shared-build.log 2>&1 || : > no-shared
}

# A cross compiler's shared libraries are not on the target: copy those the
# shared-library program needs, except the C library's own.
copy_libs() {
    local ghc=$1 out=$2 ghcpkg readelf=${READELF:-readelf} cc dirs name d
    [ "$("$ghc" --info | sed -n 's/.*("cross compiling","\([A-Z]*\)").*/\1/p')" = YES ] || return 0
    ghcpkg=${ghc%ghc}ghc-pkg
    [ -x "$ghcpkg" ] || { echo "rts-check: no ghc-pkg beside $ghc" >&2; return 1; }
    cc=$("$ghc" --info | sed -n 's/.*("C compiler command","\([^"]*\)").*/\1/p')
    dirs=$("$ghcpkg" field '*' dynamic-library-dirs,library-dirs --simple-output | tr ' ' '\n' | sort -u)
    # the C compiler's own runtime library
    dirs="$dirs $(dirname "$("$cc" -print-file-name=libgcc_s.so.1)")"
    mkdir -p "$out/lib"
    local -a queue=("$out/libmain" "$out/librtslib.so")
    local i=0
    while [ "$i" -lt "${#queue[@]}" ]; do
        for name in $("$readelf" -d "${queue[$i]}" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
            case $name in
                libc.so*|libm.so*|libdl.so*|librt.so*|libpthread.so*|ld*.so*|libmachuser.so*|libhurduser.so*|librtslib.so) continue ;;
            esac
            [ -e "$out/lib/$name" ] && continue
            for d in $dirs; do
                [ -e "$d/$name" ] && { cp -L "$d/$name" "$out/lib/$name"; queue+=("$out/lib/$name"); break; }
            done
            [ -e "$out/lib/$name" ] || { echo "rts-check: $name not found" >&2; return 1; }
        done
        i=$((i + 1))
    done
}

status=0
skipped=
# one VERDICT-PREFIX SECONDS COMMAND...: run a check; its own verdict lines
# start with the prefix.
one() {
    local prefix=$1 limit=$2 out rc=0
    shift 2
    out=$(timeout --kill-after=5 "$limit" "$@" 2>&1) || rc=$?
    printf '%s\n' "$out"
    if [ "$rc" != 0 ]; then
        status=1
        printf '%s\n' "$out" | grep -q "^$prefix.* FAIL" \
            || echo "$prefix FAIL exit=$rc without a verdict: $*"
    elif printf '%s\n' "$out" | grep -q "^$prefix SKIP "; then
        skipped="$skipped ${prefix#RTS }"
    elif ! printf '%s\n' "$out" | grep -q "^$prefix.* PASS"; then
        status=1
        echo "$prefix FAIL no verdict: $*"
    fi
}

# The cross compiler can embed an older libc than the guest's. These two
# checks exercise libc itself. Keep the compiler's other dependencies, but
# give the system loader and its directory precedence even over DT_RPATH.
libc_path() {
    awk '$1 == "libc.so.0.3" && $2 == "=>" && $3 ~ /^\// { print $3 }'
}

libc_check() {
    local prefix=$1 program=$2 system linked listed dir search actual
    local -a loader=()
    if [[ $(uname -s) == GNU && -x /run/current-system/profile/bin/true ]]; then
        system=$(timeout 10 env LD_TRACE_LOADED_OBJECTS=1 /run/current-system/profile/bin/true | libc_path) || system=
        listed=$(timeout 10 env LD_TRACE_LOADED_OBJECTS=1 "$program") || listed=
        linked=$(libc_path <<< "$listed")
        if [[ ! -f $system || ! -f $linked ]]; then
            echo "$prefix FAIL cannot identify libc: system=$system linked=$linked"
            status=1
            return
        fi
        actual=$linked
        if [[ ! $linked -ef $system ]]; then
            dir=${system%/*}
            search=$(awk '$2 == "=>" && $3 ~ /^\// {sub(/\/[^/]+$/, "", $3); if (!seen[$3]++) printf ":%s", $3}' <<< "$listed")
            loader=("$dir/ld-x86-64.so.1" --inhibit-rpath '' --library-path "$dir$search")
            actual=$(timeout 10 "${loader[@]}" --list "$program" | libc_path) || actual=
            if [[ ! $actual -ef $system ]]; then
                echo "$prefix FAIL selected libc=$actual expected=$system linked=$linked"
                status=1
                return
            fi
        fi
        echo "$program linked libc=$linked using libc=$actual"
    fi
    one "$prefix" 60 "${loader[@]}" "$program"
}

run() {
    local out=$1 caps=${RC_CAPS:-2} variant check
    cd "$out" || die "cannot enter $out"
    one 'TICKER-ALL' 120 ./ticker-threaded
    one 'TICKER-ALL' 120 ./ticker-threaded +RTS "-N$caps" -RTS
    one 'TICKER-ALL' 120 ./ticker-single
    for check in spread safe-load signals timers register-delay fds-small fds fd-states \
            fd-beside fd-cancelled idle-cpu thread-ids; do
        one "RTS threaded $check" 60 ./rts-threaded "$check" +RTS "-N$caps" -RTS
    done
    one 'RTS threaded idle-gc' 60 ./rts-threaded idle-gc +RTS "-N$caps" -I0.3 -RTS
    one 'RTS threaded no-idle-gc' 60 ./rts-threaded no-idle-gc +RTS "-N$caps" -I0 -RTS
    one 'RTS threaded idle-gc-short-tick' 60 ./rts-threaded idle-gc-short-tick \
        +RTS "-N$caps" -I0.3 -V0.001 -RTS
    # one capability: two threads have to share it
    one 'RTS threaded time-slice' 60 ./rts-threaded time-slice
    one 'RTS threaded time-slice-short-tick' 60 ./rts-threaded time-slice-short-tick \
        +RTS -V0.001 -RTS
    one 'RTS non-threaded time-slice' 60 ./rts-single time-slice
    for check in safe-load signals timers fds-small fds fd-closed fd-states \
            fd-cancelled idle-cpu thread-ids; do
        one "RTS non-threaded $check" 60 ./rts-single "$check"
    done
    local churn=${RC_CHURN_SECONDS:-20} n
    for n in 2 4; do
        one 'RTS threaded wait-churn' $((churn + 100)) ./wait-churn "$churn" +RTS "-N$n" -RTS
    done
    if [ -e no-profiling ]; then
        status=1
        echo 'RTS threaded profiled FAIL does not build (prof-build.log)'
    else
        rm -f rts-prof.prof
        if timeout --kill-after=5 60 ./rts-prof timers +RTS "-N$caps" -p -ports-prof -RTS > prof-run.log 2>&1 \
            && [ -s rts-prof.prof ]; then
            echo 'RTS threaded profiled PASS'
        else
            status=1
            echo "RTS threaded profiled FAIL $(tail -n 1 prof-run.log)"
        fi
    fi
    one 'RTS fd-modes' 60 ./fd-modes
    one 'RTS executable-path' 60 ./exe-path "$PWD/exe-path"
    libc_check 'RTS c memory-return' ./decommit
    one 'RTS c partial-release' 60 ./decommit partial
    one 'RTS c recommit' 60 ./decommit recommit
    libc_check 'RTS c map-fixed-race' ./map-fixed-race
    one 'RTS threaded heap-reuse' 120 ./heap-commit reuse +RTS "-N$caps" -RTS
    one 'RTS threaded heap-race' 200 ./heap-commit race 60 +RTS "-N$caps" -RTS
    if [ -e no-shared ]; then
        status=1
        echo "RTS threaded shared-library FAIL does not build: $(tail -n 3 shared-build.log | tr '\n' ' ')"
    elif [ -d lib ]; then
        one 'RTS threaded shared-library' 60 env "LD_LIBRARY_PATH=$PWD/lib" ./libmain +RTS "-N$caps" -RTS
    else
        one 'RTS threaded shared-library' 60 ./libmain +RTS "-N$caps" -RTS
    fi
    local verdict=PASS
    [ "$status" = 0 ] || verdict=FAIL
    echo "RTS-CHECK $verdict${skipped:+, skipped:$skipped}"
    return "$status"
}

case ${1:-} in
    build) [ $# = 3 ] || die 'usage: rts-check.sh build GHC OUTDIR'; build "$2" "$3" ;;
    run) [ $# = 2 ] || die 'usage: rts-check.sh run OUTDIR'; run "$2" ;;
    *)
        work=$(mktemp -d "${TMPDIR:-/tmp}/rts-check.XXXXXX") || die 'no work directory'
        trap 'rm -rf "$work"' EXIT
        (build "${1:-ghc}" "$work") || exit 2
        run "$work"
        ;;
esac
