#!/usr/bin/env bash
# Gate for the Haskell guix-daemon paths that no earlier gate covered, in
# the direct-daemon Hurdkit guest: archive signing and import (authorized
# and unauthorized keys), gc store queries on built outputs with two outputs
# and a dependency, and `guix build --check` deterministic and not.
#
# The guest is guix/hurd64-haskell-direct.scm: the guest's guix-daemon is
# the Haskell daemon binary itself (no VM-limit launcher, no C++ fallback)
# on Hurdkit's GNU Mach and Hurd (two processors built into the kernel;
# boot it with GUIX_CPUS=2, or 1 for the single-CPU pass).
#
# What is proven about capabilities: the Haskell daemon binary is built with
# runtime options which take the number of capabilities from the online
# processors (-N, or -maxN with a limit).  The guest gate reads that from the
# same binary the service runs (+RTS --info for the baked options, +RTS -s
# TASKS for the number they come to) and, when procfs
# shows the daemon, from its task's thread count; the service's own session
# report gives its pid.  GNU Mach keeps the processors other than the boot
# processor in a separate processor set unless a task is moved there, so a
# task runs on the boot processor whatever its capability count: this is
# capability count, not parallel execution.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export GUIX_DIR="${GUIX_DIR:-$ROOT/img/guix-hs-paths}"
export GUIX_SSH_PORT="${GUIX_SSH_PORT:-2235}"
export GUIX_OS="${GUIX_OS:-$ROOT/guix/hurd64-haskell-direct.scm}"
export GUIX_CPUS="${GUIX_CPUS:-2}"
# shellcheck source=scripts/haskell_guest.sh
source "$ROOT/scripts/haskell_guest.sh"
GUEST_TIMEOUT="${HASKELL_PATHS_GUEST_TIMEOUT:-2700}"
FIXTURES="$ROOT/tests/hurd-haskell-daemon-paths"
GUEST_BASE=/tmp/hs-paths
status=0
started=0
guix_vm() { bash "$ROOT/scripts/guix_vm.sh" "$@"; }
trap stop_guest EXIT

# Refuse a port that another guest uses before the image is built.
if ps -eo args | grep -E 'qemu-system.*hostfwd=[^ ]*:'"$GUIX_SSH_PORT"'-' | grep -v grep; then
    echo "haskell-daemon-paths-check: port $GUIX_SSH_PORT is in use" >&2
    exit 1
fi

guix_vm image || exit 1
guix_vm start || exit 1
started=1
check_guest_devices || exit 1

# Ship the client and the guest half of the gate.
pin=$(sed -n 's/^(define %goonix-commit "\([0-9a-f]*\)")$/\1/p' "$ROOT/guix/goonix.scm")
[[ ${#pin} == 40 ]] || exit 1
tar -C "$FIXTURES" -cf - client.scm guest-gate.sh service.sh |
    guix_vm ssh root "rm -rf $GUEST_BASE && mkdir -p $GUEST_BASE && tar -C $GUEST_BASE -xf -" ||
    { echo "FAIL: could not copy the gate into the guest"; exit 1; }

nonce="$(date +%s)-$$"
echo "# guest gate, nonce $nonce, GUIX_CPUS=$GUIX_CPUS"
output="$(GUIX_SSH_TIMEOUT=${HASKELL_GATE_SSH_TIMEOUT:-$((GUEST_TIMEOUT + 60))} guix_vm ssh root env GATE_BASE="$GUEST_BASE" GATE_NONCE="$nonce" \
    GATE_GOONIX="${pin:0:7}" GATE_EXPECT_CPUS="$GUIX_CPUS" timeout "$GUEST_TIMEOUT" bash "$GUEST_BASE/guest-gate.sh" 2>&1)"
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
