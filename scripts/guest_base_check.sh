#!/usr/bin/env bash
# Gate for the base of the Hurd guests (hurdkit system base): build the
# guix/hurd64-haskell-base.scm image, boot it, and check that it runs on
# virtio, with one libc, its locales, kill(-1) for build users, and reboot and
# halt.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export GUIX_DIR="${GUIX_DIR:-$ROOT/img/guix-haskell-base}"
export GUIX_SSH_PORT="${GUIX_SSH_PORT:-2237}"
export GUIX_OS="${GUIX_OS:-$ROOT/guix/hurd64-haskell-base.scm}"
export GUIX_CPUS="${GUIX_CPUS:-2}"
# shellcheck source=scripts/haskell_guest.sh
source "$ROOT/scripts/haskell_guest.sh"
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

GUIX_SSH_TIMEOUT=${BASE_CHECK_SSH_TIMEOUT:-660} guix_vm ssh root 'timeout --kill-after=5 600 sh -s' < "$ROOT/tests/hurd-base/guest-check.sh" || status=1
guix_vm ssh root 'cat > /tmp/kill-broadcast.scm' < "$ROOT/tests/hurd-base/kill-broadcast.scm" || status=1
GUIX_SSH_TIMEOUT=${BASE_CHECK_SSH_TIMEOUT:-660} guix_vm ssh root 'timeout --kill-after=5 300 /run/current-system/profile/bin/guile --no-auto-compile -s /tmp/kill-broadcast.scm' || status=1
guix_vm ssh root 'cat > /tmp/many-ptys.scm' < "$ROOT/tests/hurd-base/many-ptys.scm" || status=1
GUIX_SSH_TIMEOUT=${BASE_CHECK_SSH_TIMEOUT:-660} guix_vm ssh root 'timeout --kill-after=5 300 /run/current-system/profile/bin/guile --no-auto-compile -s /tmp/many-ptys.scm' || status=1

# 'reboot' and 'halt', typed into a shell, stop the services and finish, also
# with a process which ignores SIGTERM and with a translator of the root file
# system which is being started: this one never checks in.
type_and_wait() {
    local command="$1" i
    guix_vm ssh root 'cat > /tmp/stop-line.scm' < "$ROOT/tests/hurd-base/stop-line.scm" &&
    guix_vm ssh root 'herd load root /tmp/stop-line.scm || exit 1
        ( trap "" TERM; exec sleep 1000 ) > /dev/null 2>&1 < /dev/null &
        settrans -cp /root/never-starting "$(command -v sleep)" 100000 || exit 1
        cat /root/never-starting > /dev/null 2>&1 < /dev/null &
        sleep 3' || return 1
    # An interactive shell ignores SIGTERM, as any user's does.
    exec 8> >(guix_vm ssh root -tt > /dev/null 2>&1)
    echo "$command" >&8
    for ((i = 0; i < 120; i++)); do
        case $command in
            halt) guix_vm status > /dev/null 2>&1; [[ $? == 1 ]] && break ;;
            reboot) (( $(grep -ac 'shepherd\[1\]: Starting service root\.' "$serial") > 1 )) &&
                        guix_vm status > /dev/null 2>&1 && break ;;
        esac
        sleep 1
    done
    exec 8>&-
    ((i < 120))
}
serial="$(cat "$GUIX_DIR/.serial-current")"
stops=0
for command in reboot halt; do
    stops=$((stops + 1))
    if ! type_and_wait "$command"; then
        echo "FAIL: $command did not finish, see $serial"
        status=1
        break
    fi
    if (( $(grep -ac 'stop-line: stopped' "$serial") == stops )); then
        echo "PASS: $command stopped the services and finished"
    else
        echo "FAIL: $command stopped no services, see $serial"
        status=1
    fi
done

stop_guest
exit "$status"
