#!/usr/bin/env bash
# Gate for the Haskell guix-daemon in a Hurdkit guest: identity, two
# simultaneous clients on one derivation, two clients on independent
# derivations whose builders wait for each other's start marker, a failed
# build and its retry, a client killed mid-build, and the store and daemon
# still serving afterwards; a clean halt ends the run.
#
# The guest is guix/hurd64-haskell-daemon-hurdkit.scm: the guest's
# guix-daemon is the Haskell daemon of guix/hurd64-haskell-daemon.scm on
# Hurdkit's GNU Mach and Hurd (two processors built into the kernel;
# boot it with GUIX_CPUS=2).  GUIX_OS selects another declaration built
# on guix/hurd64-haskell-daemon.scm, such as a direct-daemon variant.
#
# The checks prove logical concurrency with marker files, not execution
# on several CPUs: at this kernel every CPU except 0 is in the slave
# processor set, so a task runs on one CPU whatever its capability count.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export GUIX_DIR="${GUIX_DIR:-$ROOT/img/guix-hs-daemon}"
export GUIX_SSH_PORT="${GUIX_SSH_PORT:-2233}"
export GUIX_OS="${GUIX_OS:-$ROOT/guix/hurd64-haskell-daemon-hurdkit.scm}"
export GUIX_CPUS="${GUIX_CPUS:-2}"
# shellcheck source=scripts/haskell_guest.sh
source "$ROOT/scripts/haskell_guest.sh"
GUEST_TIMEOUT="${HASKELL_DAEMON_GUEST_TIMEOUT:-2400}"
FIXTURES="$ROOT/tests/hurd-haskell-daemon"
GUEST_BASE=/tmp/hs-gate
status=0
started=0
guix_vm() { bash "$ROOT/scripts/guix_vm.sh" "$@"; }
stop_guest() {
    if ((started)); then
        started=0
        guix_vm stop || status=1
    fi
}
trap stop_guest EXIT

# Refuse a port that another guest uses before the image is built.
if ps -eo args | grep -E 'qemu-system.*hostfwd=[^ ]*:'"$GUIX_SSH_PORT"'-' | grep -v grep; then
    echo "haskell-daemon-check: port $GUIX_SSH_PORT is in use" >&2
    exit 1
fi

guix_vm image || exit 1
guix_vm start || exit 1
started=1
check_guest_devices || exit 1

# Ship the client and the guest half of the gate.
tar -C "$FIXTURES" -cf - client.scm guest-gate.sh |
    guix_vm ssh root "rm -rf $GUEST_BASE && mkdir -p $GUEST_BASE && tar -C $GUEST_BASE -xf -" ||
    { echo "FAIL: could not copy the gate into the guest"; exit 1; }

nonce="$(date +%s)-$$"
echo "# guest gate, nonce $nonce"
output="$(guix_vm ssh root env GATE_BASE="$GUEST_BASE" GATE_NONCE="$nonce" \
    timeout "$GUEST_TIMEOUT" bash "$GUEST_BASE/guest-gate.sh" 2>&1)"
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
