#!/usr/bin/env bash
# Run one group of GHC's testsuite with upstream runtests.py.
#   run-driver.sh GHC CROSS(0|1) GROUP OUTDIR
set -uo pipefail
GHC_IN=${1:?usage: run-driver.sh GHC CROSS GROUP OUTDIR}
CROSS=${2:?}
GROUP=${3:?}
OUT=${4:?}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
mkdir -p "$OUT/scratch"
rm -f "$OUT/summary.txt" "$OUT/results.tsv" "$OUT/incomplete" "$OUT/driver.log"

GHC=$(command -v "$GHC_IN") || { echo "run-driver: no ghc $GHC_IN" >&2; exit 2; }
PY=${GHC_SUITE_PYTHON:-python3}
# LD_LIBRARY_PATH (host libffi/gmp for the native compiler) is preserved.

# A writable testsuite TOP: boilerplate.mk and test.mk write under $(TOP)
# (ghcconfig.mk, timeout/install-inplace), and TESTS_ROOT lives in the
# read-only store.  Copy only the small support trees (real files, not
# store symlinks) and symlink tests/, libraries/ and rts/ to the source.
SRC_GHC_ROOT=""
if [ -n "${TESTS_ROOT:-}" ]; then
    SRC_GHC_ROOT=$(ls -d "$TESTS_ROOT"/ghc-* 2>/dev/null | head -n 1 || true)
fi
[ -n "$SRC_GHC_ROOT" ] && [ -f "$SRC_GHC_ROOT/testsuite/driver/runtests.py" ] || {
    echo "run-driver: no testsuite/driver/runtests.py under ${TESTS_ROOT:-TESTS_ROOT unset}" >&2
    printf 'no testsuite tree\n' > "$OUT/incomplete"
    exit 2
}
TOP="$OUT/scratch/top"
rm -rf "$TOP"
mkdir -p "$TOP"
for d in mk config driver timeout ghc-config; do
    cp -r --no-preserve=mode "$SRC_GHC_ROOT/testsuite/$d" "$TOP/$d"
done
ln -s "$SRC_GHC_ROOT/testsuite/tests" "$TOP/tests"
mkdir -p "$TOP/libraries"
for lib in "$SRC_GHC_ROOT"/libraries/*; do
    [ -e "$lib" ] || continue
    ln -s "$lib" "$TOP/libraries/$(basename "$lib")"
done
ln -s "$SRC_GHC_ROOT/rts" "$TOP/rts"

CFG="$OUT/scratch/ghcconfig.sh"
export ghc_config_mk="$TOP/mk/ghcconfig-gate.mk"
"$HERE/ghcconfig.sh" "$GHC" "$CROSS" "$ghc_config_mk" > "$CFG" || exit 2
. "$CFG"

export PYTHONUNBUFFERED=1 PYTHON="$PY" MAKE="${MAKE:-make}"
export TEST_HC="$GHC"
GHC_FLAGS=" -dcore-lint -dstg-lint -dcmm-lint -no-user-package-db -fno-dump-with-ways -fprint-error-index-links=never -rtsopts -fno-warn-missed-specialisations -fshow-warning-groups -fdiagnostics-color=never -fno-diagnostics-show-caret -Werror=compat -dno-debug-output"
if [ "$CROSS" = 1 ]; then
    # Cross gcc bakes only its glibc and libgcc dirs into a binary's RUNPATH,
    # so the target libgmp (and libffi when linked dynamically) must be named
    # with an explicit rpath. Resolve them from the compiler's own store
    # references and target libdir, never from hard-coded store paths, and
    # accept only libraries built on the Hurd C library (libc.so.0.3).
    ghc_real=$(readlink -f "$GHC")
    ghc_root=$(dirname "$(dirname "$ghc_real")")
    rpaths=""
    if command -v guix >/dev/null 2>&1; then
        for ref in $(guix gc --references "$ghc_root" 2>/dev/null || true); do
            if [ -e "$ref/lib/libgmp.so.10" ] \
               && readelf -d "$ref/lib/libgmp.so.10" 2>/dev/null | grep -q 'libc\.so\.0\.3'; then
                case ":$rpaths:" in *":$ref/lib:"*) ;; *) rpaths="$rpaths:$ref/lib" ;; esac
            fi
        done
    fi
    for fdir in "$LIBDIR"/* "$LIBDIR"/../*; do
        if [ -e "$fdir/libffi.so.8" ] && readelf -d "$fdir/libffi.so.8" 2>/dev/null | grep -q 'libc\.so\.0\.3'; then
            fd=$(cd "$fdir" && pwd)
            case ":$rpaths:" in *":$fd:"*) ;; *) rpaths="$rpaths:$fd" ;; esac
        fi
    done
    IFS=: read -r -a rpa <<< "$rpaths"
    for rp in ${rpa[@]+"${rpa[@]}"}; do
        [ -n "$rp" ] && GHC_FLAGS="$GHC_FLAGS -optl-Wl,-rpath,$rp"
    done
fi
export TEST_HC_OPTS="$GHC_FLAGS"
export TEST_HC_OPTS_INTERACTIVE="$GHC_FLAGS --interactive -v0 -ignore-dot-ghci -fno-ghci-history -fprint-error-index-links=never"
export TEST_CXX TEST_CC_OPTS
export CC="${GHC_TEST_CC:-$TEST_CC}"
export TEST_CC="${GHC_TEST_CC:-$TEST_CC}"

BINDIR=$(dirname "$GHC"); BASE=$(basename "$GHC"); PREFIX=${BASE%ghc}
tool() { local p=${PREFIX}$1; if [ -x "$BINDIR/$p" ]; then printf '%s' "$BINDIR/$p"; fi; }
GPKG=$(tool ghc-pkg)
HPC_TOOL=$(tool hpc); [ -n "$HPC_TOOL" ] || HPC_TOOL=${HPC:-$(command -v hpc || true)}
HP2PS_TOOL=$(tool hp2ps); [ -n "$HP2PS_TOOL" ] || HP2PS_TOOL=${HP2PS_ABS:-$(command -v hp2ps || true)}
export GHC_PKG="$GPKG" HP2PS_ABS="$HP2PS_TOOL" HPC="$HPC_TOOL"
if [ -z "$HPC_TOOL" ]; then
    # Some Makefiles insist on an executable HPC even when nothing runs it.
    printf '#!/bin/sh\necho "no hpc tool available" >&2\nexit 1\n' > "$OUT/scratch/hpc-stub"
    chmod +x "$OUT/scratch/hpc-stub"
    export HPC="$OUT/scratch/hpc-stub"
fi
if [ -z "$HP2PS_TOOL" ]; then
    printf '#!/bin/sh\nexit 1\n' > "$OUT/scratch/hp2ps-stub"
    chmod +x "$OUT/scratch/hp2ps-stub"
    export HP2PS_ABS="$OUT/scratch/hp2ps-stub"
fi

# Target library search paths (Hurd-side gmp, libffi, ncurses).
if [ "$CROSS" = 1 ]; then
    unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS NIX_BINTOOLS_FLAGS \
          CFLAGS CXXFLAGS CPPFLAGS C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH
    # A cross gcc ignores C_INCLUDE_PATH and CPATH and reads CROSS_* only.
    unset CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH
    # CROSS_C_INCLUDE_PATH comes from the caller's environment (the cross gcc reads it).
    # Cross gcc is on GHC_TEST_CC's directory; put it first on PATH so bare
    # `gcc` in test Makefiles and `-optc` still resolve target headers/libs,
    # while Makefile `$(CC)` gets GHC_TEST_CC explicitly.
    if [ -n "${GHC_TEST_CC:-}" ]; then
        PATH="$(dirname "$GHC_TEST_CC"):$BINDIR:$PATH"
    else
        PATH="$BINDIR:$PATH"
    fi
    export PATH

else
    # Host C toolchain must not see nix develop's NIX_* flags or /nix/store
    # headers: clear them and put C_TOOLCHAIN_OUT (Guix's gcc-toolchain) first.
    unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS NIX_BINTOOLS_FLAGS \
          NIX_BINTOOLS_WRAPPER_TARGET_HOST_X86_64_UNKNOWN_LINUX_GNU_FLAGS \
          CFLAGS CXXFLAGS CPPFLAGS CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH
    clean_path=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v '^/nix/store/' | paste -sd: -)
    if [ -n "${C_TOOLCHAIN_OUT:-}" ]; then
        PATH="$C_TOOLCHAIN_OUT/bin:$BINDIR:$clean_path"
        # Guix's gcc-toolchain does not search linux-libre-headers by default:
        [ -n "${CROSS_LINUX_HEADERS:-}" ] && export CPATH="${CROSS_LINUX_HEADERS}/include${CPATH:+:$CPATH}"
    else
        PATH="$BINDIR:$clean_path"
    fi
    export PATH

fi

TDIR="$TOP/timeout/install-inplace/bin"
mkdir -p "$TDIR"
cp "$SRC_GHC_ROOT/testsuite/timeout/timeout.py" "$TDIR/timeout.py"
printf '#!/bin/sh\nexec %s "%s" "$@"\n' "$PY" "$TDIR/timeout.py" > "$TDIR/timeout"
chmod +x "$TDIR/timeout"

bool() { case "$1" in YES|True|true) echo True;; *) echo False;; esac; }
interp=$(bool "$INTERP")
if [ "$CROSS" = 1 ] || [ "$STAGE" = 1 ]; then interp=False; fi
STAGE=1

if [ "$CROSS" = 1 ]; then
    HSC2HS_PROG=$(tool hsc2hs)
    if [ -z "$HSC2HS_PROG" ]; then HSC2HS_PROG=$(command -v hsc2hs || true); fi
    if [ -n "$HSC2HS_PROG" ]; then
        printf '#!/bin/sh\nexec "%s" --cross-compile "$@"\n' "$HSC2HS_PROG" > "$OUT/scratch/hsc2hs-cross"
        chmod +x "$OUT/scratch/hsc2hs-cross"
        export HSC2HS="$OUT/scratch/hsc2hs-cross"
    fi
elif [ -n "$(tool hsc2hs)" ]; then
    export HSC2HS="$(tool hsc2hs)"
fi
[ -n "$(tool runghc)" ] && export RUNGHC="$(tool runghc)"

WAYS="${GHC_WAYS:-normal threaded1}"
EV=(
  -e "windows=False" -e "darwin=False"
  -e "config.speed=0" -e "config.local=False" -e "config.cleanup=True" -e "config.accept=False"
  -e "config.accept_platform=False" -e "config.accept_os=False" -e "config.exeext=''"
  -e "config.compiler_debugged=$(bool "$DEBUG_ASSERTIONS")"
  -e "config.debug_rts=$(bool "$DEBUG_RTS")"
  -e "ghc_with_native_codegen=$(bool "$NCG")"
  -e "config.have_ncg=$(bool "$NCG")"
  -e "config.have_llvm=False"
  -e "config.compiler_profiled=$(bool "$GHC_PROFILED")"
  -e "config.have_RTS_linker=$(bool "$RTS_LINKER")"
  -e "config.package_conf_cache_file='$PKGCACHE'"
  -e "config.libdir=r'$LIBDIR'"
  -e "config.have_interp=$interp"
  -e "config.unregisterised=$(bool "$UNREGISTERISED")"
  -e "config.tables_next_to_code=$(bool "$TNTC")"
  -e "ghc_compiler_always_flags='$TEST_HC_OPTS'"
  -e "ghc_with_dynamic_rts=$(bool "$DYN_RTS")"
  -e "config.ghc_with_threaded_rts=$(bool "$THR_RTS")"
  -e "config.have_fast_bignum=$(bool "$FAST_BIGNUM")"
  -e "target_with_smp=$(bool "$SMP")"
  -e "config.ghc_dynamic=$(bool "$GHC_DYNAMIC")"
  -e "config.leading_underscore=$(bool "$LEADING_UNDERSCORE")"
  -e "config.wordsize='$WORDSIZE'"
  -e "config.os='$TARGET_OS'"
  -e "config.arch='$TARGET_ARCH'"
  -e "config.platform='$TARGET_PLATFORM'"
  -e "config.stage=$STAGE"
  -e "config.have_gdb=$(command -v gdb >/dev/null 2>&1 && echo True || echo False)"
  -e "config.have_readelf=$(command -v readelf >/dev/null 2>&1 && echo True || echo False)"
  -e "config.in_tree_compiler=False"
)
# Keep HPC and HP2PS paths non-empty in config too (config.hpc, config.hp2ps
# were set from --config above).
CARGS=(
  --top "$TOP" --config-file "$TOP/config/ghc"
  --config "compiler=$GHC" --config "ghc_pkg=$GPKG"
  --config "haddock=" --config "hp2ps=${HP2PS_ABS}" --config "hpc=$HPC" --config "gs="
  --config "timeout_prog=$TDIR/timeout"
  --config "stats_files_dir=$TOP/tests/perf/haddock"
  --threads "${GHC_THREADS:-2}" --skip-perf-tests
  --config-file "$HERE/driver.py"
  --summary-file "$OUT/summary.txt"
  --junit "$OUT/junit.xml"
  --metrics-file "$OUT/metrics.txt"
)
if [ "$WAYS" != all ]; then
    for w in $WAYS; do CARGS+=( --way="$w" ); done
fi
ONLY_ARGS=()
if [ -n "${GHC_ONLY:-}" ]; then
    for item in $GHC_ONLY; do
        case "$item" in
            "$GROUP":*) ONLY_ARGS+=( "--only=${item#*:}" ) ;;
            *) ;;
        esac
    done
    if [ ${#ONLY_ARGS[@]} -eq 0 ]; then
        echo "run-driver: GHC_ONLY has no test for group $GROUP; nothing to run" >&2
        exit 0
    fi
fi
if [ "$CROSS" = 1 ]; then
    CARGS+=( --target-wrapper "${GHC_SUITE_WRAPPER:?CROSS=1 needs GHC_SUITE_WRAPPER}" )
fi

# rootdir under $TOP so test srcdir paths stay inside $TOP and their
# Makefiles (rewritten by the driver into the scratch testdir) use TOP=$TOP.
case "$GROUP" in
    concurrent) RD="$TOP/tests/concurrent" ;;
    stm)        RD="$TOP/libraries/stm/tests" ;;
    ffi)        RD="$TOP/tests/ffi" ;;
    rts)        RD="$TOP/tests/rts" ;;
    base)       RD="$TOP/libraries/base/tests" ;;
    *) printf 'unknown group %s\n' "$GROUP" > "$OUT/incomplete"; exit 2 ;;
esac
[ -d "$RD" ] || { printf 'rootdir %s missing\n' "$RD" > "$OUT/incomplete"; exit 2; }

export GHC_SUITE_RESULTS="$OUT/results.tsv"
export GHC_CAPS="${GHC_CAPS:-}"
# T17414 writes a huge file and runs the guest out of memory: skipped by name
# through the driver's own skip mechanism (counted among skipped tests,
# never as a pass or an unexpected failure), until hurdkit/gnumach#62 is
# mended.  GHC_ONLY=T17414 would then fail ("GHC_ONLY test did not run"),
# which is honest for a test the gate deliberately does not run.
export GHC_SUITE_EXCLUDE="T17414 ${GHC_EXCLUDE_EXTRA:-}"
# Per-way `skip` rows of known-failures.tsv for this group (e.g. IOManager in way
# normal kills pflocal on a guest whose Hurd lacks the pipe_pair_select fix).
# Never applied to the Linux half, which runs IOManager(normal).
export GHC_SUITE_SKIP_WAYS=""
if [ "$CROSS" = 1 ]; then
    kf="${GHC_KNOWN_FAILURES:-$HERE/known-failures.tsv}"
    if [ -f "$kf" ]; then
        GHC_SUITE_SKIP_WAYS=$("$PY" -B -I - "$kf" "$GROUP" <<'PYEOF'
import sys
kf, group = sys.argv[1], sys.argv[2]
words = []
for line in open(kf, encoding='utf-8'):
    line = line.strip()
    if not line or line.startswith('#'):
        continue
    f = line.split('\t')
    if f[0].strip() == 'skip' and len(f) == 5 and f[1].strip() == group:
        words.append('%s=%s' % (f[2].strip(), f[3].strip()))
print(' '.join(words))
PYEOF
)
        export GHC_SUITE_SKIP_WAYS
    fi
fi
if [ "$CROSS" = 1 ]; then
    export GHC_SUITE_STAGE=1
else
    unset GHC_SUITE_STAGE
fi

(cd "$RD" && TMPDIR="$OUT/scratch" TOP="$TOP" timeout --kill-after=30 "${GHC_GROUP_TIMEOUT:-5400}" \
    "$PY" "$TOP/driver/runtests.py" --rootdir . "${CARGS[@]}" "${EV[@]}" ${ONLY_ARGS[@]+"${ONLY_ARGS[@]}"}) \
    > "$OUT/driver.log" 2>&1 < /dev/null
rc=$?
if [ ! -s "$OUT/summary.txt" ]; then
    printf 'driver exit %d without summary.txt\n' "$rc" > "$OUT/incomplete"
    echo "run-driver: $GROUP incomplete (driver exit $rc)" >&2
fi
exit "$rc"
