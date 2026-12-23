#!/usr/bin/env bash
# TAP: a guest on Hurdkit's Hurd gets no other, neither in its system profile
# nor inside its drivers. Runs GUIX (default: guix on PATH), which needs
# goonix's packages and a store daemon; nothing is built.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1
GUIX="${GUIX:-guix}"
export GUILE_AUTO_COMPILE=0
if ! "$GUIX" flake --help >/dev/null 2>&1; then
    echo '1..0 # SKIP this guix has no goonix packages (goonix has)'
    exit 0
fi

echo '1..3'
out=$(timeout 900 "$GUIX" repl -L guix/modules -- tests/one-hurd.scm 2>&1)
status=0
number=0
check() { # line that must be there, name
    number=$((number + 1))
    if grep -qx "$1" <<<"$out"; then
        echo "ok $number - $2"
    else
        echo "not ok $number - $2"
        status=1
    fi
}
check 'PROFILE-HURD=hurd-hurdkit ' "the system profile lists Hurdkit's Hurd only"
# Nothing of goonix's Hurd, and something of Hurdkit's, so that the list the
# first line was taken from is not an empty one.
built_with_hurdkit() { # label, name
    local found=1
    grep -qx "$1-GOONIX=" <<<"$out" && grep -q "^$1-HURDKIT=hurd-hurdkit" <<<"$out" && found=0
    number=$((number + 1))
    if [ "$found" = 0 ]; then
        echo "ok $number - $2"
    else
        echo "not ok $number - $2"
        status=1
    fi
}
built_with_hurdkit DRIVER "the virtio drivers are built with Hurdkit's Hurd"
built_with_hurdkit HEADERS "their headers are those of Hurdkit's Hurd"
[ "$status" = 0 ] || tail -n 30 <<<"$out" | sed 's/^/# /'
exit "$status"
