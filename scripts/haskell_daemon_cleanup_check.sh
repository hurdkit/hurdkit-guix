#!/usr/bin/env bash
# Opt-in diagnostic: run the Haskell daemon concurrency gate, then inspect
# the build directories that its cleanup failed to remove.  The host and all
# guest files are in the committed tree; the fixture tar is the only staging.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export GUIX_DIR="${GUIX_DIR:-$ROOT/img/guix-hs-daemon-cleanup}"
export GUIX_SSH_PORT="${GUIX_SSH_PORT:-2236}"
export GUIX_OS="${GUIX_OS:-$ROOT/guix/hurd64-haskell-direct.scm}"
export GUIX_CPUS="${GUIX_CPUS:-2}"
# shellcheck source=scripts/haskell_guest.sh
source "$ROOT/scripts/haskell_guest.sh"
GUEST_TIMEOUT="${HASKELL_DAEMON_CLEANUP_TIMEOUT:-2400}"
FIXTURES="$ROOT/tests/hurd-haskell-daemon"
POSTMORTEM_FIXTURES="$ROOT/tests/hurd-haskell-daemon-cleanup"
GUEST_BASE=/tmp/hs-cleanup
status=0
started=0
# GUIX_VM is for the host-side transport dry-run; the real command uses the
# same scripts/guix_vm.sh as the shipped daemon gates.
guix_vm() { bash "${GUIX_VM:-$ROOT/scripts/guix_vm.sh}" "$@"; }
stop_guest() {
    if ((started)); then
        started=0
        guix_vm stop || status=1
    fi
}
trap stop_guest EXIT

if ps -eo args | grep -E 'qemu-system.*hostfwd=[^ ]*:'"$GUIX_SSH_PORT"'-' | grep -v grep; then
    echo "haskell-daemon-cleanup-check: port $GUIX_SSH_PORT is in use" >&2
    exit 1
fi

guix_vm image || exit 1
guix_vm start || exit 1
started=1
check_guest_devices || exit 1

# Exactly the transport shape of the merged daemon paths gate: one tar of
# all committed guest files, over guix_vm ssh, followed by a guest command
# under timeout with its output captured.
tar -C "$FIXTURES" -cf - client.scm guest-gate.sh |
    guix_vm ssh root "rm -rf $GUEST_BASE && mkdir -p $GUEST_BASE && tar -C $GUEST_BASE -xf -" ||
    { echo "FAIL: could not copy the gate fixtures into the guest"; exit 1; }
tar -C "$POSTMORTEM_FIXTURES" -cf - guest-postmortem.sh |
    guix_vm ssh root "tar -C $GUEST_BASE -xf -" ||
    { echo "FAIL: could not copy the post-mortem fixture into the guest"; exit 1; }

nonce="$(date +%s)-$$"
echo "# daemon cleanup gate and post-mortem, nonce $nonce, GUIX_CPUS=$GUIX_CPUS"
output="$(guix_vm ssh root env GATE_BASE="$GUEST_BASE" GATE_NONCE="$nonce" \
    GATE_EXPECT_CPUS="$GUIX_CPUS" timeout "$GUEST_TIMEOUT" \
    bash "$GUEST_BASE/guest-postmortem.sh" 2>&1)"
rc=$?
printf '%s\n' "$output"
if (( rc == 124 || rc == 137 )); then
    echo "FAIL: guest gate timed out after ${GUEST_TIMEOUT}s"
    status=1
elif (( rc == 255 )); then
    echo "FAIL: ssh connection to the guest failed"
    status=1
elif (( rc != 0 )) || ! grep -q '^GATE-RESULT PASS$' <<<"$output"; then
    echo "FAIL: guest gate (exit $rc)"
    status=1
else
    echo "PASS: guest gate"
fi

stop_guest
exit "$status"
