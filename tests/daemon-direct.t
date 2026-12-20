#!/usr/bin/env bash
# TAP: the direct Haskell daemon guest package runs the Haskell daemon
# binary itself as bin/guix-daemon: no VM-limit launcher in front of it and
# no C++ daemon beside it. It is a link tree over the Hurd build of the
# guest's guix; nothing is built: the derivation is inspected.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1
GUIX="${GUIX:-guix}"
if ! "$GUIX" --version 2>/dev/null | head -n 1 | grep -q goonix; then
    echo '1..0 # SKIP needs goonix (nix develop)'
    exit 0
fi
export GUILE_AUTO_COMPILE=0
work="$(mktemp -d "${TMPDIR:-/tmp}/hurdkit-daemon-direct.XXXXXX")"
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

drv="$("$GUIX" build -L guix/modules --target=x86_64-pc-gnu --no-grafts -d \
           goonix-with-haskell-daemon-direct 2>"$work/err" | tail -n 1)"
check 'goonix-with-haskell-daemon-direct evaluates for the Hurd target' \
    bash -c '[[ -f "$1" ]]' _ "${drv:-/nonexistent}"
if [[ ! -f "${drv:-}" ]]; then
    sed 's/^/# /' "$work/err" | tail -n 5
    echo "1..$number"
    exit 1
fi

builder="$(grep -o '/gnu/store/[^"]*-builder' "$drv" | head -n 1)"
check 'the builder of the derivation is in the store' \
    bash -c '[[ -n "$1" && -f "$1" ]]' _ "$builder"

check 'the builder names the Haskell daemon binary as bin/guix-daemon' \
    bash -c '[[ -n "$1" ]] &&
             grep -qF -- "-goonix-hurd-haskell-daemon-" "$1" &&
             grep -qF -- "/bin/guix-daemon\"" "$1"' _ "$builder"
check 'the VM-limit launcher is not part of the package' \
    bash -c '[[ -n "$1" ]] && ! grep -qF -- "vm-limit-launcher" "$1"' _ "$builder"
check 'no C++ daemon is kept beside it' \
    bash -c '[[ -n "$1" ]] && ! grep -qF -- "guix-daemon.cxx" "$1"' _ "$builder"
check 'the link tree is taken from the Hurd build of the guest guix' \
    bash -c '[[ -n "$1" ]] && grep -qE -- "-goonix-[0-9][^/\"]*-goonix\." "$1"' \
    _ "$builder"
check 'the Haskell daemon is a dependency of the derivation' \
    bash -c 'printf "%s" "$1" | grep -qF -- "-goonix-hurd-haskell-daemon-"' \
    _ "$(cat "$drv")"

echo "1..$number"
exit "$failures"
