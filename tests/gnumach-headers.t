#!/usr/bin/env bash
# TAP: the GNU Mach headers that glibc, the cross toolchain and all that is
# built with them use are those of the kernel the guests run, though they are
# pinned apart from it. When this fails, move %gnumach-headers-commit in
# (hurdkit packages libc). Runs GUIX (default: guix on PATH), which needs
# goonix's packages and a store daemon; builds the headers twice, and the
# cross gcc without a libc if the store lacks it.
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
name="the headers' pin has the headers of the kernel's pin"
log=$(mktemp) || exit 1
trap 'rm -f "$log"' EXIT
build() { timeout 7200 "$GUIX" build -L guix/modules "$@" 2>>"$log" | tail -n 1; }
pinned=$(build -e '(@@ (hurdkit packages libc) %xgnumach-headers)')
kernel=$(build -f tests/gnumach-headers.scm)
# mach_host.defs and message.h: both trees hold what MIG and the compiler read
if [ -f "$pinned/include/mach/mach_host.defs" ] &&
    [ -f "$kernel/include/mach/message.h" ] &&
    diff -r "$pinned/include" "$kernel/include" >>"$log" 2>&1; then
    echo "ok 1 - $name"
else
    tail -n 40 "$log" | sed 's/^/# /'
    echo "not ok 1 - $name"
    exit 1
fi
