#!/usr/bin/env bash
# No-guest checks for the opt-in daemon cleanup diagnostic.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1
HOST=scripts/haskell_daemon_cleanup_check.sh
FIXTURES=tests/hurd-haskell-daemon
POST=tests/hurd-haskell-daemon-cleanup/guest-postmortem.sh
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
check 'the host parses' bash -n "$HOST"
check 'the gate parses' bash -n "$GATE"
check 'the post-mortem parses' bash -n "$POST"
for file in client.scm guest-gate.sh; do
    check "the existing gate fixture has $file" test -f "$FIXTURES/$file"
done
check 'the committed post-mortem exists' test -f "$POST"
check 'the committed fixture documentation exists' test -f tests/hurd-haskell-daemon-cleanup/README.md
check 'the host ships the existing client and gate' \
    bash -c 'grep -qF "tar -C \"\$FIXTURES\" -cf - client.scm guest-gate.sh" "$1" && grep -qF "FIXTURES=\"\$ROOT/tests/hurd-haskell-daemon\"" "$1"' _ "$HOST"
check 'the post-mortem is shipped from its committed directory' \
    bash -c 'grep -qF "tar -C \"\$POSTMORTEM_FIXTURES\" -cf - guest-postmortem.sh" "$1"' _ "$HOST"
check 'the guest path agrees with the wrapper default' \
    bash -c 'grep -qF "GUEST_BASE=/tmp/hs-cleanup" "$1" && grep -qF "GATE_BASE=\"\${GATE_BASE:-/tmp/hs-cleanup}\"" "$2"' _ "$HOST" "$POST"
check 'the guest checks all shipped files before any build' \
    bash -c 'grep -qF "for file in client.scm guest-gate.sh guest-postmortem.sh" "$1" && grep -qF "SETUP-FAIL missing" "$1"' _ "$POST"
check 'the post-mortem runs after the gate, including on failure' \
    bash -c 'grep -qF "timeout 1500 bash \"\$GATE_BASE/guest-gate.sh\"" "$1" && grep -qF "GATE-RC" "$1"' _ "$POST"
check 'the post-mortem cannot mask a failed gate' \
    bash -c 'grep -qF "exit \"\$gate_rc\"" "$1"' _ "$POST"
check 'cleanup is confined to the guest build directory' \
    bash -c 'grep -qF "leftovers=(/var/guix/build/goonix-build-*)" "$1" && grep -qF "rm -rf \"\$d\"" "$1"' _ "$POST"
check 'the host classifies timeout and ssh failures separately' \
    bash -c 'grep -qF "rc == 124" "$1" && grep -qF "rc == 255" "$1"' _ "$HOST"
if command -v guile >/dev/null 2>&1; then
    check 'the guest parses its real client' \
        env -u LD_LIBRARY_PATH -u NIX_STORE GUILE_AUTO_COMPILE=0 guile -c '
          (use-modules (ice-9 textual-ports))
          (with-input-from-file (caddr (command-line))
            (lambda () (let loop () (let ((x (read))) (unless (eof-object? x) (loop))))))' _ "$CLIENT"
else
    number=$((number + 1))
    echo "ok $number - the guest parses its real client # SKIP needs guile"
fi
check 'the actual builder barrier runs and sees its peer marker' \
    bash -c '
      work="$(mktemp -d)"
      trap '\''rm -rf "$work"'\'' EXIT
      sed -n "/^(define builder-text$/,/^\\\")$/p" "$1" |
          sed "1d; \$d; s/\\\\\"/\"/g; s/\\\\n/\\n/g" > "$work/builder.sh"
      # shellcheck disable=SC1091
      source <(sed -n "/^wait_glob()/,/^}/p" "$work/builder.sh")
      : > "$work/starts-Q-123"
      slp=sleep
      waited=0
      wait_glob "$work/starts-Q-*"' _ "$CLIENT"
check 'the actual builder barrier refuses a missing marker' \
    bash -c '
      work="$(mktemp -d)"
      trap '\''rm -rf "$work"'\'' EXIT
      sed -n "/^(define builder-text$/,/^\\\")$/p" "$1" |
          sed "1d; \$d; s/\\\\\"/\"/g; s/\\\\n/\\n/g" > "$work/builder.sh"
      # shellcheck disable=SC1091
      source <(sed -n "/^wait_glob()/,/^}/p" "$work/builder.sh")
      slp=sleep
      waited=120
      out="$(wait_glob "$work/starts-NONE-*" 2>&1)"
      [[ "$out" == *GATE-WAIT-TIMEOUT* ]]' _ "$CLIENT"

# Reading Scheme is not enough: an embedded shell comment can make the reader
# accept a client that Guix cannot expand.  Execute the actual client through
# guix repl, as the daemon paths gate's own checks do.  These need no guest
# and never connect to a daemon.
GUIX="${GUIX:-guix}"
if ! "$GUIX" --version 2>/dev/null | head -n 1 | grep -q goonix; then
    check 'client expansion checks skipped (needs goonix)' true
else
    export GUILE_AUTO_COMPILE=0
    work="$(mktemp -d "${TMPDIR:-/tmp}/hurdkit-daemon-cleanup.XXXXXX")"
    export HOME="$work/home"
    mkdir -p "$HOME"
    rc=0
    out="$("$GUIX" repl -q -- "$CLIENT" 2>&1)" || rc=$?
    check 'the client with no command expands, prints usage and exits 2' \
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
