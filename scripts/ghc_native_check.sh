#!/usr/bin/env bash
# Gate for the GHC that runs on the Hurd: build the guix/hurd64-ghc-native.scm
# image, boot it, and run tests/hurd-ghc-native/guest-check.sh in it.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export GUIX_DIR="${GUIX_DIR:-$ROOT/img/guix-ghc-native}"
export GUIX_SSH_PORT="${GUIX_SSH_PORT:-2261}"
export GUIX_OS="${GUIX_OS:-$ROOT/guix/hurd64-ghc-native.scm}"
export GUIX_CPUS="${GUIX_CPUS:-2}"
export GUIX_MEMORY="${GUIX_MEMORY:-4096}"
export GUIX_IMAGE_OPTS="${GUIX_IMAGE_OPTS:---image-size=16G}"
export GUIX_BOOT_TIMEOUT="${GUIX_BOOT_TIMEOUT:-600}"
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

guix_vm ssh peon 'cat > /tmp/ghc-check.sh' \
    < "$ROOT/tests/hurd-ghc-native/guest-check.sh" || exit 1
# a login shell does not come with the system profile for a command
GUIX_SSH_TIMEOUT=${GHC_NATIVE_SSH_TIMEOUT:-5500} guix_vm ssh peon "export PATH=/run/current-system/profile/bin:\$PATH
    export GHC_CHECK_STEPS='${GHC_CHECK_STEPS:-}'
    df -k / && timeout --kill-after=30 5400 sh /tmp/ghc-check.sh" || status=1

stop_guest
exit "$status"
