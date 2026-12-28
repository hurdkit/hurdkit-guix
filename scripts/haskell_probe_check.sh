#!/usr/bin/env bash
# Gate for the Hurd Haskell runtime probe: build the
# hurd64-haskell-probe guest image, boot it, and run HurdProbe under
# the VM-limit launcher and without it, as root and as the
# unprivileged account.
#
# Runs under vm-limit-launcher must always pass, for root and for the
# unprivileged account alike.
#
# Launcher-free runs are judged by the explicitly requested guest
# policy, HASKELL_PROBE_POLICY; it is never inferred from the limits a
# run happens to print:
#
#   stock    (default) the guest of guix/hurd64-haskell-probe.scm, on
#            the distribution kernel, where a task's default VM limit
#            is the guest's RAM. The plain -N4 control run (root and
#            unprivileged) is accepted as a true success or as the
#            known start-up failure: exit status 1 with exactly the
#            worker-thread creation diagnostic and no PROBE-BEGIN
#            line. Any other exit, a hang or timeout, or any other
#            text fails the gate. On such a guest plain -N2 is not a
#            control: the bound-thread check's forkOS workers can hit
#            the same VM limit and the run then fails in that check.
#   hurdkit  strict: intended for a guest whose kernel makes the
#            per-task VM limit opt-in (Hurdkit's GNU Mach). Every
#            launcher-free run must pass: -N1, -N2 and -N4, root and
#            unprivileged, with every probe check PASS.
#
# The policy does not select the operating system; GUIX_OS does.  The
# strict runs can be pointed at the stock guest to put its VM limit
# under pressure, for example:
#   HASKELL_PROBE_POLICY=hurdkit GUIX_OS=$PWD/guix/hurd64-haskell-probe.scm \
#     bash scripts/haskell_probe_check.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export GUIX_DIR="${GUIX_DIR:-$ROOT/img/guix-haskell-probe}"
export GUIX_SSH_PORT="${GUIX_SSH_PORT:-2232}"
export GUIX_OS="${GUIX_OS:-$ROOT/guix/hurd64-haskell-probe.scm}"
LAUNCHER_LIMIT="${HASKELL_PROBE_LAUNCHER_LIMIT:-8G}"
POLICY="${HASKELL_PROBE_POLICY:-stock}"
# shellcheck source=scripts/haskell_guest.sh
source "$ROOT/scripts/haskell_guest.sh"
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
check_guest_devices || exit 1

echo "# guest policy: $POLICY (explicit, not inferred from observed limits)"

# probe_passed RC OUTPUT: a passing probe run (exit 0, PROBE-ALL PASS,
# no PROBE ... FAIL line).
probe_passed() {
    (( $1 == 0 )) && grep -q 'PROBE-ALL PASS' <<<"$2" && ! grep -q '^PROBE .* FAIL' <<<"$2"
}

# startup_thread_failure RC OUTPUT: the run died before PROBE-BEGIN with
# the known worker-thread creation error and nothing else.  Only exit
# status 1 with exactly that one diagnostic line counts; a timeout
# (124/137) or an ssh failure (255) with a partial diagnostic is a gate
# failure, not an allowed stock result.  The ssh client notices written
# to stderr are not part of the run's output and are dropped first.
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

# run_launcher_probe USER LABEL AMBIENT...
#   Run the probe under the launcher; a zero exit with PROBE-ALL PASS and
#   no PROBE ... FAIL line is the only passing result.
run_launcher_probe() {
    local user="$1" label="$2"; shift 2
    local output rc
    echo "# $user $label: $*"
    output="$(GUIX_SSH_TIMEOUT=${HASKELL_PROBE_SSH_TIMEOUT:-360} guix_vm ssh "$user" timeout --kill-after=5 300 "$@" 2>&1)"
    rc=$?
    printf '%s\n' "$output"
    if probe_passed "$rc" "$output"; then
        echo "PASS: $user $label"
    else
        echo "FAIL: $user $label (exit $rc)"
        status=1
    fi
}

# plain_probe USER N CONTROL|STRICT
#   Run the probe without the launcher.  CONTROL is the stock -N4
#   control: a true success or the known startup failure.  STRICT is
#   the Hurdkit expectation: a full pass, nothing else.
plain_probe() {
    local user="$1" n="$2" mode="$3"
    local output rc label="probe -N$n without launcher"
    echo "# $user $label: $PROBE +RTS -N$n"
    output="$(GUIX_SSH_TIMEOUT=${HASKELL_PROBE_SSH_TIMEOUT:-360} guix_vm ssh "$user" timeout --kill-after=5 300 \
        env "PROBE_EXPECT_CAPS=$n" "$PROBE" +RTS "-N$n" -RTS 2>&1)"
    rc=$?
    printf '%s\n' "$output"
    if [[ "$mode" == strict ]]; then
        if probe_passed "$rc" "$output"; then
            echo "PASS: $user $label"
        else
            echo "FAIL: $user $label (exit $rc)"
            status=1
        fi
    else
        if probe_passed "$rc" "$output"; then
            echo "PASS: $user $label"
        elif startup_thread_failure "$rc" "$output"; then
            echo "PASS: $user $label - startup thread-creation failure allowed on stock"
        else
            echo "FAIL: $user $label (exit $rc)"
            status=1
        fi
    fi
}

echo "# limits without the launcher (printed, not a verdict)"
guix_vm ssh root "$LIMITS_CHECK" 2>&1 || { if [[ $? == 124 ]]; then status=1; fi; }

echo "# limits under the launcher"
if ! guix_vm ssh root "$LAUNCHER" "$LAUNCHER_LIMIT" "$LIMITS_CHECK" 2>&1; then
    echo "FAIL: limits-check under the launcher"
    status=1
else
    echo "PASS: limits-check under the launcher"
fi

run_launcher_probe root "probe -N1 under launcher" \
    env PROBE_EXPECT_CAPS=1 "$LAUNCHER" "$LAUNCHER_LIMIT" "$PROBE" +RTS -N1 -RTS
for i in 1 2 3 4 5; do
    run_launcher_probe root "probe -N2 under launcher (run $i)" \
        env PROBE_EXPECT_CAPS=2 "$LAUNCHER" "$LAUNCHER_LIMIT" "$PROBE" +RTS -N2 -RTS
done
run_launcher_probe root "probe -N4 under launcher" \
    env PROBE_EXPECT_CAPS=4 "$LAUNCHER" "$LAUNCHER_LIMIT" "$PROBE" +RTS -N4 -RTS

run_launcher_probe peon "probe -N4 under launcher (unprivileged)" \
    env PROBE_EXPECT_CAPS=4 "$LAUNCHER" "$LAUNCHER_LIMIT" "$PROBE" +RTS -N4 -RTS

if [[ "$POLICY" == hurdkit ]]; then
    echo "# strict policy: every launcher-free run must pass, root and unprivileged"
    for n in 1 2 4; do
        plain_probe root "$n" strict
    done
    for n in 1 2 4; do
        plain_probe peon "$n" strict
    done
else
    echo "# stock policy: plain -N4 control (true success or known startup failure)"
    plain_probe root 4 control
    plain_probe peon 4 control
fi

stop_guest
exit "$status"
