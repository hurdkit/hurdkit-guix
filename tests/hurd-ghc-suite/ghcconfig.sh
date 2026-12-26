#!/usr/bin/env bash
# Emit testsuite shell config variables (and optional make fragment) for a GHC.
#   ghcconfig.sh GHC CROSS(0|1) [GHC_CONFIG_MK_OUT]
set -eu
GHC=${1:?usage: ghcconfig.sh GHC CROSS [GHC_CONFIG_MK_OUT]}
CROSS=${2:?usage: ghcconfig.sh GHC CROSS [GHC_CONFIG_MK_OUT]}
MK_OUT=${3:-}
unset LD_LIBRARY_PATH
rts=$("$GHC" +RTS --info)
info=$("$GHC" --info)
val() { printf '%s\n' "$1" | sed -n 'H; ${x;s/\n/ /g;p}' | sed -n 's/.*("'"$2"'", *"\([^"]*\)").*/\1/p' | head -n 1; }

LIBDIR=$(val "$info" "LibDir")
fixv() { case "$1" in '$topdir'*) printf '%s%s' "$LIBDIR" "${1#\$topdir}";; *) printf '%s' "$1";; esac; }

HOSTOS=$(val "$rts" "Host OS")
if [ "$CROSS" = 0 ]; then
    WORDSIZE=$(val "$rts" "Word size")
    TARGET_PLATFORM=$(val "$rts" "Target platform")
    TARGET_OS=$(val "$rts" "Target OS")
    [ "$TARGET_OS" != gnu ] || TARGET_OS=hurd
    TARGET_ARCH=$(val "$rts" "Target architecture")
else
    WORDSIZE=$(( $(val "$info" "target word size") * 8 ))
    TARGET_PLATFORM=$(val "$info" "target platform string")
    case "$(val "$info" "target os")" in
        OSHurd) TARGET_OS=hurd;; OSLinux) TARGET_OS=linux;; OSDarwin) TARGET_OS=darwin;;
        OSMinGW32) TARGET_OS=mingw32;; *) TARGET_OS=$(val "$info" "target os");;
    esac
    TARGET_ARCH=$(val "$info" "target arch" | sed 's/^Arch//')
    case "$TARGET_ARCH" in X86_64) TARGET_ARCH=x86_64;; I386) TARGET_ARCH=i386;; AArch64) TARGET_ARCH=aarch64;; esac
fi
STAGE=$(val "$info" "Stage")
DEBUG_ASSERTIONS=$(val "$info" "Debug on"); DEBUG_ASSERTIONS=${DEBUG_ASSERTIONS:-NO}
INTERP=$(val "$info" "Have interpreter")
NCG=$(val "$info" "Have native code generator")
RTS_LINKER=$(val "$info" "target has RTS linker")
UNREGISTERISED=$(val "$info" "Unregisterised")
SMP=$(val "$info" "Support SMP")
RTSWAYS=$(val "$info" "RTS ways")
case " $RTSWAYS " in *" dyn "*) DYN_RTS=YES;; *) DYN_RTS=NO;; esac
case " $RTSWAYS " in *" thr "*) THR_RTS=YES;; *) THR_RTS=NO;; esac
case $(val "$rts" "RTS way") in *debug*) DEBUG_RTS=YES;; *) DEBUG_RTS=NO;; esac
GHC_DYNAMIC=$(val "$info" "GHC Dynamic"); GHC_DYNAMIC=${GHC_DYNAMIC:-NO}
GHC_PROFILED=$(val "$info" "GHC Profiled"); GHC_PROFILED=${GHC_PROFILED:-NO}
LEADING_UNDERSCORE=$(val "$info" "Leading underscore"); LEADING_UNDERSCORE=${LEADING_UNDERSCORE:-NO}
TNTC=$(val "$info" "Tables next to code"); TNTC=${TNTC:-NO}
PKGDB=$(val "$info" "Global Package DB")
PKGCACHE=""
[ -n "$PKGDB" ] && PKGCACHE="$PKGDB/package.cache"
BINDIR=$(dirname "$GHC")
GPKGBIN=$BINDIR/$(basename "$GHC" | sed 's/ghc$/ghc-pkg/'); [ -x "$GPKGBIN" ] || GPKGBIN=$BINDIR/ghc-pkg
FAST_BIGNUM=NO
if [ -x "$GPKGBIN" ] && "$GPKGBIN" field ghc-bignum hidden-modules 2>/dev/null | grep -q GHC.Num.Backend.GMP; then FAST_BIGNUM=YES; fi
CC=$(fixv "$(val "$info" "C compiler command")")
CXX=$(fixv "$(val "$info" "C++ compiler command")")
CCOPT=$(fixv "$(val "$info" "C compiler flags")")
TEST_CC=$CC; TEST_CXX=$CXX; TEST_CC_OPTS=$CCOPT
for v in LIBDIR HOSTOS WORDSIZE TARGET_PLATFORM TARGET_OS TARGET_ARCH RTSWAYS STAGE \
  DEBUG_ASSERTIONS DEBUG_RTS NCG INTERP RTS_LINKER UNREGISTERISED SMP DYN_RTS THR_RTS \
  GHC_DYNAMIC GHC_PROFILED LEADING_UNDERSCORE TNTC FAST_BIGNUM PKGCACHE; do
    eval "printf \"%s='%s'\\n\" \"$v\" \"\$$v\""
done
printf "TEST_CC='%s'\nTEST_CXX='%s'\nTEST_CC_OPTS='%s'\n" "$TEST_CC" "$TEST_CXX" "$TEST_CC_OPTS"
# The make fragment: boilerplate.mk reads TargetOS_CPP (Target OS field of
# ghc --info is OSHurd/OSLinux/OSDarwin; make's TargetOS_CPP is gnu/linux/darwin).
if [ -n "$MK_OUT" ]; then
    mk_os=$(case "$TARGET_OS" in hurd) echo gnu;; *) echo "$TARGET_OS";; esac)
    cat > "$MK_OUT" <<EOF
HostOS=$HOSTOS
WORDSIZE=$WORDSIZE
TARGETPLATFORM=$TARGET_PLATFORM
TargetOS_CPP=$mk_os
TargetARCH_CPP=$TARGET_ARCH
GhcStage=$STAGE
GhcDebugAssertions=$DEBUG_ASSERTIONS
GhcWithNativeCodeGen=$NCG
GhcWithInterpreter=$INTERP
GhcWithRtsLinker=$RTS_LINKER
GhcUnregisterised=$UNREGISTERISED
GhcWithSMP=$SMP
GhcRTSWays=thr$(case " $DYN_RTS " in *YES*) echo " dyn";; esac)
GhcLibdir=$LIBDIR
GhcGlobalPackageDb=$PKGDB
GhcDynamic=$GHC_DYNAMIC
GhcProfiled=$GHC_PROFILED
LeadingUnderscore=$LEADING_UNDERSCORE
GhcTablesNextToCode=$TNTC
EOF
fi
