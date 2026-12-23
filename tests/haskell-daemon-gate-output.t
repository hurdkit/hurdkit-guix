#!/usr/bin/env bash
# TAP: how the daemon gates read guix's output, without a guest.  guix prints
# messages of its own on stderr, among them a hint about locales that holds
# quotes and backquotes.  The gates' own lines run here against a guix that
# prints it: the hint must not reach the shell text that a gate sources, and
# must not be taken for the client's version.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1
work="$(mktemp -d "${TMPDIR:-/tmp}/hurdkit-gate-output.XXXXXX")"
trap 'rm -rf "${work:?}"' EXIT

number=0
failures=0
# expect DESCRIPTION OUTPUT PRESENT [ABSENT]
expect() {
    number=$((number + 1))
    if grep -q -- "$3" <<<"$2" && { [ -z "${4:-}" ] || ! grep -q -- "$4" <<<"$2"; }; then
        echo "ok $number - $1"
    else
        echo "not ok $number - $1"
        sed 's/^/# /' <<<"$2"
        failures=$((failures + 1))
    fi
}

hint() {
    cat >&2 <<'HINT'
hint: Consider installing the `glibc-locales' package and defining
`GUIX_LOCPATH', along these lines:

     guix install glibc-locales
     export GUIX_LOCPATH="$HOME/.guix-profile/lib/locale"

See the "Application Setup" section in the manual, for more info.

HINT
}

# gate_setup GATE-SCRIPT CLIENT-STATUS: run the gate's "gate derivations"
# section, then print every name it requires with the value it got.
gate_setup() {
    local gate="$1" client_status="$2"
    (
        set -u
        GATE="$work/setup" NONCE=1 status=0
        rm -rf "$GATE" && mkdir -p "$GATE"
        read -r -a names <<<"$(sed -n 's/^for v in \(.*\); do$/\1/p' "$gate" | head -n 1)"
        fail() { echo "FAIL: $*"; }
        pass() { echo "PASS: $*"; }
        section() { :; }
        client() {
            local name
            hint
            [ "$client_status" = 0 ] || return "$client_status"
            for name in "${names[@]}"; do
                printf "%s='/gnu/store/value-of-%s'\n" "$name" "$name"
            done
        }
        # shellcheck disable=SC1090
        source <(sed -n '/^section "gate derivations"$/,/^done$/p' "$gate")
        for name in "${names[@]}"; do
            eval "echo \"$name is \${$name:-unset}\""
        done
        echo "names: ${#names[@]}"
    ) 2>&1
}

for gate in tests/hurd-haskell-daemon/guest-gate.sh \
            tests/hurd-haskell-daemon-paths/guest-gate.sh; do
    of="$(basename "$(dirname "$gate")")"
    out="$(gate_setup "$gate" 0)"
    expect "$of: the setup's names are set beside the hint" "$out" \
        "^DRV_[A-Z_]* is /gnu/store/value-of-DRV_" '^FAIL\| is unset$\|syntax error\|unexpected EOF'
    expect "$of: the hint stays in the log" "$out" 'Consider installing'
    out="$(gate_setup "$gate" 1)"
    expect "$of: a failed setup fails the gate" "$out" '^FAIL: could not create the gate derivations'
done

# version_check CLIENT-LINE DAEMON-VERSION: run the gate's comparison of the
# daemon's version with the client's.
version_check() {
    local client_line="$1" daemon="$2"
    (
        set -u
        GATE="$work" status=0 svc_cmd=daemon_program
        fail() { echo "FAIL: $*"; }
        pass() { echo "PASS: $*"; }
        timeout() { shift; "$@"; }
        guix() { hint; [ -z "$client_line" ] || echo "$client_line"; }
        daemon_program() { echo "guix-daemon (GNU Guix) $daemon"; }
        # shellcheck disable=SC1090
        source <(sed -n '/^client_version/,/^fi$/p' tests/hurd-haskell-daemon/guest-gate.sh)
    ) 2>&1
}

differs='^PASS: daemon version .* differs from the client'
out="$(version_check 'guix (GNU Guix) 1.5.0' 0.1.0.0)"
expect 'another version than the client passes' "$out" "$differs" '^FAIL'
out="$(version_check 'guix (GNU Guix) 1.5.0' 1.5.0)"
expect "the client's own version fails" "$out" '^FAIL: daemon version' "$differs"
out="$(version_check '' 0.1.0.0)"
expect 'no client version line fails' "$out" '^FAIL: guix --version' "$differs"

echo "1..$number"
exit "$failures"
