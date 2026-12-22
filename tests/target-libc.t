#!/usr/bin/env bash
# TAP: what is built for the Hurd with Hurdkit's toolchain is built from no
# other C library, also not through an input that a build system adds by
# itself, like the perl of a Perl module. Runs GUIX (default: guix on PATH),
# which needs goonix's packages and a store daemon; nothing is built.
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
name='a Perl module for the Hurd is built from no other libc'
if out=$(timeout 900 "$GUIX" repl -L guix/modules -- tests/target-libc.scm 2>&1) &&
    grep -q '^HURDKIT-LIBC=glibc-hurdkit-cross-' <<<"$out" &&
    grep -qx 'STOCK-LIBC=' <<<"$out"; then
    echo "ok 1 - $name"
else
    tail -n 30 <<<"$out" | sed 's/^/# /'
    echo "not ok 1 - $name"
    exit 1
fi
