#!/usr/bin/env bash
# TAP: a guest's packages are rewritten once.  The system's transformation and
# the build systems see the copies of a graft again, and must leave them as
# they are: a second rewrite patches a patched source and gives the whole stack
# new derivations.  Runs GUIX (default: guix on PATH), which needs goonix's
# packages; nothing is built.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1
GUIX="${GUIX:-guix}"
export GUILE_AUTO_COMPILE=0
if ! "$GUIX" flake --help >/dev/null 2>&1; then
    echo '1..0 # SKIP this guix has no goonix packages (goonix has)'
    exit 0
fi

echo '1..5'
out=$(timeout 900 "$GUIX" repl -L guix/modules -- tests/transform-once.scm 2>&1)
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
for package in libxcrypt mit-krb5 openssh; do
    check "AGAIN-$package=same" "$package comes back as it is"
done
check 'PATCHED-TWICE=' 'no source gets a patch twice'
check 'PATCHED=libxcrypt mit-krb5 ' 'the walk reached the patched sources'
[ "$status" = 0 ] || tail -n 30 <<<"$out" | sed 's/^/# /'
exit "$status"
