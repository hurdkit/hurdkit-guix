#!/usr/bin/env bash
# Gate for the Hurd Haskell runtime probe: build the
# hurd64-haskell-probe guest image, boot it, and run HurdProbe
# under the VM-limit launcher.  GNU Mach's default per-task VM
# size limit is the guest's RAM; the launcher raises it (the
# gate's limit defaults to 8G, HASKELL_PROBE_LAUNCHER_LIMIT)
# before exec, because without the raise the runtime's heap
# reservation plus thread stacks exceed the default at higher
# capability counts.  The last run is the negative control: the
# same -N4 run without the launcher, expected to fail on the
# standard guest.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export GUIX_DIR="${GUIX_DIR:-$ROOT/img/guix-haskell-probe}"
export GUIX_SSH_PORT="${GUIX_SSH_PORT:-2232}"
export GUIX_OS="${GUIX_OS:-$ROOT/guix/hurd64-haskell-probe.scm}"
LAUNCHER_LIMIT="${HASKELL_PROBE_LAUNCHER_LIMIT:-8G}"
PROBE=/run/current-system/profile/bin/HurdProbe
LAUNCHER=/run/current-system/profile/bin/vm-limit-launcher
LIMITS_CHECK=/run/current-system/profile/bin/hurd-vm-limits-check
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

guix_vm image || exit 1
guix_vm start || exit 1
started=1

# run_probe AMBIENT...: run the probe; verdict is PROBE-ALL PASS
# in the output and a zero exit status.
run_probe() {
    local label="$1"; shift
    local output rc
    echo "# $label: $*"
    output="$(guix_vm ssh root timeout 300 "$@" 2>&1)"
    rc=$?
    printf '%s\n' "$output"
    if ((rc != 0)) || ! grep -q 'PROBE-ALL PASS' <<<"$output"; then
        echo "FAIL: $label (exit $rc)"
        status=1
    else
        echo "PASS: $label"
    fi
}

echo "# limits without the launcher (printed, not a verdict)"
guix_vm ssh root "$LIMITS_CHECK" 2>&1 || true

echo "# limits under the launcher"
if ! guix_vm ssh root "$LAUNCHER" "$LAUNCHER_LIMIT" "$LIMITS_CHECK" 2>&1; then
    echo "FAIL: limits-check under the launcher"
    status=1
else
    echo "PASS: limits-check under the launcher"
fi

run_probe "probe -N1 under launcher" \
    "$LAUNCHER" "$LAUNCHER_LIMIT" "$PROBE" +RTS -N1
for i in 1 2 3 4 5; do
    run_probe "probe -N2 under launcher (run $i)" \
        "$LAUNCHER" "$LAUNCHER_LIMIT" "$PROBE" +RTS -N2
done
run_probe "probe -N4 under launcher" \
    "$LAUNCHER" "$LAUNCHER_LIMIT" "$PROBE" +RTS -N4

echo "# negative control: -N4 without the launcher (must fail)"
output="$(guix_vm ssh root timeout 300 "$PROBE" +RTS -N4 2>&1)"
rc=$?
printf '%s\n' "$output"
if ((rc == 0)) && grep -q 'PROBE-ALL PASS' <<<"$output"; then
    echo "FAIL: -N4 without the launcher passed (control lost)"
    status=1
else
    echo "PASS: -N4 without the launcher failed as expected (exit $rc)"
fi

stop_guest
exit "$status"
