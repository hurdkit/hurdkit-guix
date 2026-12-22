#!/usr/bin/env bash
# TAP: the generated daemon configuration names the Guix system type
# (x86_64-gnu), not the GNU triplet (x86_64-pc-gnu), which is what the
# daemon compares against a derivation's #:system. The cross toolchain
# stays on the triplet. The daemon package is a native x86_64-linux
# package that emits Hurd binaries: it evaluates without --target.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1
GUIX="${GUIX:-guix}"
if ! "$GUIX" --version 2>/dev/null | head -n 1 | grep -q goonix; then
    echo '1..0 # SKIP needs goonix (nix develop)'
    exit 0
fi
export GUILE_AUTO_COMPILE=0
work="$(mktemp -d "${TMPDIR:-/tmp}/hurdkit-daemon-system.XXXXXX")"
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" XDG_CACHE_HOME="$work/cache"
mkdir -p "$HOME"

number=0
failures=0
check() {
    local description="$1"; shift
    number=$((number + 1))
    if "$@"; then
        echo "ok $number - $description"
    else
        echo "not ok $number - $description"
        failures=$((failures + 1))
    fi
}

drv="$("$GUIX" build -L guix/modules --no-grafts -d goonix-hurd-haskell-daemon \
           2>"$work/err" | tail -n 1)"
check 'goonix-hurd-haskell-daemon evaluates without --target' \
    bash -c '[[ -f "$1" ]]' _ "${drv:-/nonexistent}"
if [[ ! -f "${drv:-}" ]]; then
    sed 's/^/# /' "$work/err" | tail -n 5
    echo "1..$number"
    exit 1
fi

builder="$(grep -o '/gnu/store/[^"]*-builder' "$drv" | head -n 1)"
check 'the builder of the derivation is in the store' \
    bash -c '[[ -n "$1" && -f "$1" ]]' _ "$builder"

# The argument after the locale directory in the make-config.scm call.
check 'make-config.scm is given the Guix system type as Config.systemType' \
    bash -c '[[ -n "$1" ]] && grep -qF "/share/locale\") \"x86_64-gnu\"" "$1"' \
    _ "$builder"
check 'make-config.scm is not given the GNU triplet as the system type' \
    bash -c '[[ -n "$1" ]] && ! grep -qF "/share/locale\") \"x86_64-pc-gnu\"" "$1"' \
    _ "$builder"
# The package itself is a native x86_64-linux build (the daemon's target
# libraries come from gexp splicing, not from a cross build), while the
# compiler, the C cross gcc/g++ and the target lib dirs stay on the triplet.
check 'the daemon is a native x86_64-linux derivation' \
    bash -c 'grep -qF "#:system \"x86_64-linux\"" "$1" &&
             ! grep -qF "#:target " "$1" &&
             grep -qF "],\"x86_64-linux\"," "$2"' _ "$builder" "$drv"
check 'the cross compiler, cross gcc and cross g++ are the x86_64-pc-gnu ones' \
    bash -c 'grep -qF "bin/x86_64-pc-gnu-ghc" "$1" &&
             grep -qF "bin/x86_64-pc-gnu-gcc" "$1" &&
             grep -qF "bin/x86_64-pc-gnu-g++" "$1"' _ "$builder"
# The C library is Hurdkit's cross glibc.  Guix's own cross glibc named beside
# it would mix two C libraries.
check 'the target libraries are the Hurd cross builds' \
    bash -c 'grep -qE -- "-glibc-hurdkit-cross-[0-9]" "$1" &&
             ! grep -qF "glibc-cross-x86_64-pc-gnu" "$1" &&
             grep -qE "libgcrypt-[0-9][^/\"]*/lib" "$1"' _ "$builder"

echo "1..$number"
exit "$failures"
