#!/usr/bin/env bash
# Gate for the base of the Hurd guests (hurdkit system base): build the
# guix/hurd64-haskell-base.scm image, boot it, and check that it runs on
# virtio, with one libc, its locales, and kill(-1) for build users.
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

guix_vm ssh root 'timeout --kill-after=5 600 sh -s' < "$ROOT/tests/hurd-base/guest-check.sh" || status=1
guix_vm ssh root 'cat > /tmp/kill-broadcast.scm' < "$ROOT/tests/hurd-base/kill-broadcast.scm" || status=1
guix_vm ssh root 'timeout --kill-after=5 300 /run/current-system/profile/bin/guile --no-auto-compile -s /tmp/kill-broadcast.scm' || status=1

stop_guest
exit "$status"
