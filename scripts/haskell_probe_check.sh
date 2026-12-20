#!/usr/bin/env bash
# Gate for the Hurd Haskell runtime probe: build the
# hurd64-haskell-probe guest image, boot it, and run HurdProbe under
# the VM-limit launcher and without it, as root and as the
# unprivileged account.
#
# Launcher runs must always pass: GNU Mach on the stock guest caps a
# task's committed VM at the guest's RAM, and the launcher raises that
# limit (default 8G, HASKELL_PROBE_LAUNCHER_LIMIT) before exec.
#
# The expectation for the launcher-free runs comes from the explicitly
# requested guest policy, HASKELL_PROBE_POLICY, and is never inferred
# from the limits a run happens to print:
#
#   stock    (default) the guest of guix/hurd64-haskell-probe.scm, on
#            the distribution kernel. A launcher-free run may pass, or
#            it may fail at startup with the known worker-thread
#            creation error and nothing else. Any other failure (a
#            hang, a timeout, a wrong exit, a failed probe check, a
#            different message) fails the gate.
#   hurdkit  a guest whose kernel makes the per-task VM limit opt-in
#            (Hurdkit's GNU Mach). Launcher-free runs must pass,
#            unprivileged included; a launcher-free failure fails the
#            gate.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export GUIX_DIR="${GUIX_DIR:-$ROOT/img/guix-haskell-probe}"
export GUIX_SSH_PORT="${GUIX_SSH_PORT:-2232}"
export GUIX_OS="${GUIX_OS:-$ROOT/guix/hurd64-haskell-probe.scm}"
LAUNCHER_LIMIT="${HASKELL_PROBE_LAUNCHER_LIMIT:-8G}"
POLICY="${HASKELL_PROBE_POLICY:-stock}"
case "$POLICY" in
    stock|hurdkit) ;;
    *) echo "haskell_probe_check: HASKELL_PROBE_POLICY is stock or hurdkit, not '$POLICY'" >&2
       exit 2 ;;
esac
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

echo "# guest policy: $POLICY (explicit, not inferred from observed limits)"

# probe_passed: the output of a run is a passing probe.
probe_passed() {
    (( $1 == 0 )) && grep -q 'PROBE-ALL PASS' <<<"$2" && ! grep -q '^PROBE .* FAIL' <<<"$2"
}

# startup_thread_failure: the run died before PROBE-BEGIN with the known
# worker-thread creation error and nothing else.  Only exit status 1 with
# exactly that one diagnostic line counts: a timeout (124/137) or an ssh
# failure (255) with a partial diagnostic is a gate failure, not an
# allowed stock result.  The ssh client's own diagnostics (the local
# ssh_config notice and the host-key warning written to stderr) are not
# part of the run's output and are dropped before the comparison.
startup_thread_failure() {
    local rc="$1" output="$2" lines
    (( rc == 1 )) || return 1
    ! grep -q 'PROBE-BEGIN' <<<"$output" || return 1
    lines="$(sed -e '/^\/etc\/ssh\/ssh_config /d' \
                 -e '/^\*\* WARNING: connection is not using/d' \
                 -e '/^\*\* This session may be vulnerable/d' \
                 -e '/^\*\* The server may need to be upgraded/d' \
                 -e '/^$/d' <<<"$output")"
    [[ "$lines" == "HurdProbe: failed to create OS thread: Success" ]]
}

# run_probe USER LABEL AMBIENT...
#   Run the probe with the launcher; a zero exit with PROBE-ALL PASS and
#   no PROBE ... FAIL line is the only passing result.
run_probe() {
    local user="$1" label="$2"; shift 2
    local output rc
    echo "# $user $label: $*"
    output="$(guix_vm ssh "$user" timeout --kill-after=5 300 "$@" 2>&1)"
    rc=$?
    printf '%s\n' "$output"
    if probe_passed "$rc" "$output"; then
        echo "PASS: $user $label"
    else
        echo "FAIL: $user $label (exit $rc)"
        status=1
    fi
}

# plain_probe USER N
#   Run the probe without the launcher and judge it by the guest policy.
plain_probe() {
    local user="$1" n="$2"
    local output rc label="probe -N$n without launcher"
    echo "# $user $label: $PROBE +RTS -N$n"
    output="$(guix_vm ssh "$user" timeout --kill-after=5 300 \
        env "PROBE_EXPECT_CAPS=$n" "$PROBE" +RTS "-N$n" -RTS 2>&1)"
    rc=$?
    printf '%s\n' "$output"
    if probe_passed "$rc" "$output"; then
        echo "PASS: $user $label"
    elif [[ "$POLICY" == stock ]] && startup_thread_failure "$rc" "$output"; then
        echo "PASS: $user $label - startup thread-creation failure allowed on stock"
    else
        echo "FAIL: $user $label (exit $rc)"
        status=1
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

run_probe root "probe -N1 under launcher" \
    env PROBE_EXPECT_CAPS=1 "$LAUNCHER" "$LAUNCHER_LIMIT" "$PROBE" +RTS -N1 -RTS
for i in 1 2 3 4 5; do
    run_probe root "probe -N2 under launcher (run $i)" \
        env PROBE_EXPECT_CAPS=2 "$LAUNCHER" "$LAUNCHER_LIMIT" "$PROBE" +RTS -N2 -RTS
done
run_probe root "probe -N4 under launcher" \
    env PROBE_EXPECT_CAPS=4 "$LAUNCHER" "$LAUNCHER_LIMIT" "$PROBE" +RTS -N4 -RTS

run_probe peon "probe -N4 under launcher (unprivileged)" \
    env PROBE_EXPECT_CAPS=4 "$LAUNCHER" "$LAUNCHER_LIMIT" "$PROBE" +RTS -N4 -RTS

for n in 1 2 4; do
    plain_probe root "$n"
done
for n in 1 2 4; do
    plain_probe peon "$n"
done

stop_guest
exit "$status"
