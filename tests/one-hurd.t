#!/usr/bin/env bash
# TAP: a guest on Hurdkit's Hurd gets no other. Runs GUIX (default: guix on
# PATH), which needs goonix's packages and a store daemon; nothing is built.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1
GUIX="${GUIX:-guix}"
export GUILE_AUTO_COMPILE=0
if ! "$GUIX" flake --help >/dev/null 2>&1; then
    echo '1..0 # SKIP this guix has no goonix packages (goonix has)'
    exit 0
fi

echo '1..1'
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
[ "$status" = 0 ] || tail -n 30 <<<"$out" | sed 's/^/# /'
exit "$status"
