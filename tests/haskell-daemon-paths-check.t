#!/usr/bin/env bash
# TAP: the daemon-paths gate's pieces agree without a guest.  The host
# script and the guest gate parse, the fixture files the host script ships
# exist, the guest gate's default GATE_BASE matches the directory the host
# script copies into, and the Guix client rejects bad arguments.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1
HOST=scripts/haskell_daemon_paths_check.sh
FIXTURES=tests/hurd-haskell-daemon-paths
GATE=$FIXTURES/guest-gate.sh
CLIENT=$FIXTURES/client.scm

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

check 'the host script parses' bash -c 'bash -n "$1"' _ "$HOST"
check 'the guest gate parses' bash -c 'bash -n "$1"' _ "$GATE"
for f in "$CLIENT" "$GATE" "$FIXTURES/README.md"; do
    check "$f exists" test -f "$f"
done

check 'the host script ships the client and the guest gate' \
    bash -c 'grep -qF "for f in client.scm guest-gate.sh" "$0" || grep -qF "client.scm guest-gate.sh" "$0"' "$HOST"
check 'the host script copies into the directory the guest gate defaults to' \
    bash -c 'base="$(sed -n "s/^GUEST_BASE=//p" "$0")"
             def="$(sed -n "s/^GATE_BASE=\"\${GATE_BASE:-\([^}]*\)}\"/\1/p" "$1")"
             [[ -n "$base" && "$base" = "$def" ]]' "$HOST" "$GATE"
check 'the host script boots the direct-daemon guest declaration by default' \
    bash -c 'grep -qF "guix/hurd64-haskell-direct.scm" "$0"' "$HOST"
check 'the host script has its own SSH port default, not the earlier gates'  \
    bash -c 'p="$(sed -n "s/^export GUIX_SSH_PORT=\"\${GUIX_SSH_PORT:-\([0-9]*\)}\"/\1/p" "$0")"
             [[ -n "$p" && "$p" != 2232 && "$p" != 2233 && "$p" != 2234 && "$p" != 2241 ]]' "$HOST"
check 'the guest gate classifies timeouts, ssh and other exits apart' \
    bash -c 'grep -qF "rc == 124" "$0" && grep -qF "rc == 255" "$0"' "$HOST"

source "$FIXTURES/service.sh" || exit 1
pkg=/gnu/store/example-goonix-with-haskell-daemon
suffix=1.5.0-goonix.1234567/bin/guix-daemon
wrapper=$pkg-$suffix
hs=/gnu/store/example-goonix-hurd-haskell-daemon-$suffix
direct() { [[ $(daemon_binary "$pkg-direct-$suffix" "$hs" 1234567 </dev/null) == "$hs" ]]; }
wrapped() { printf '%s\0--listen\0' "$1" | daemon_binary "$wrapper" "$wrapper" 1234567; }
launches_haskell() { [[ $(wrapped "$hs") == "$hs" ]]; }
rejects_cpp() { ! wrapped "$wrapper.cxx"; }
rejects_stale() { ! wrapped "${hs/1234567/7654321}"; }
check 'direct package resolves to the pinned binary' direct
check 'wrapper launched the pinned daemon' launches_haskell
check 'wrapper fell back to C++' rejects_cpp
check 'wrapper launched a different revision' rejects_stale

# The Guix client needs the goonix Guix; without it only the file checks run.
GUIX="${GUIX:-guix}"
if ! "$GUIX" --version 2>/dev/null | head -n 1 | grep -q goonix; then
    echo 'ok - client argument checks skipped (needs goonix)'
    number=$((number + 1))
else
    export GUILE_AUTO_COMPILE=0
    work="$(mktemp -d "${TMPDIR:-/tmp}/hurdkit-daemon-paths.XXXXXX")"
    export HOME="$work/home"
    mkdir -p "$HOME"
    rc=0
    out="$("$GUIX" repl -q -- "$CLIENT" 2>&1)" || rc=$?
    check 'the client with no command prints usage and exits 2' \
        bash -c '[[ "$1" = 2 ]] && grep -q "^usage: client.scm" <<<"$2"' _ "$rc" "$out"
    rc=0
    out="$("$GUIX" repl -q -- "$CLIENT" bogus 2>&1)" || rc=$?
    check 'the client with an unknown command prints usage and exits 2' \
        bash -c '[[ "$1" = 2 ]] && grep -q "^usage: client.scm" <<<"$2"' _ "$rc" "$out"
    rc=0
    out="$("$GUIX" repl -q -- "$CLIENT" state not-a-store-path 2>&1)" || rc=$?
    check 'the client state on a non-store path reports STATE-ERROR and exits 2' \
        bash -c '[[ "$1" = 2 ]] && grep -q "^STATE-ERROR " <<<"$2"' _ "$rc" "$out"
    rm -rf "$work"
fi

echo "1..$number"
exit "$failures"
