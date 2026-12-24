#!/usr/bin/env bash
# TAP: check_guest_devices (scripts/haskell_guest.sh) without a guest.  A guest
# on virtio passes; one with rumpdisk or netdde, or with another disk or network
# driver, fails.  The process lines are as 'ps' prints them on the Hurd: each
# column, also the first, begins with a space, and a boot module has no
# directory in its name.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/hurdkit-guest-devices.XXXXXX")"
trap 'rm -rf "${work:?}"' EXIT

export GUIX_DIR="$work" GUIX_OS="$work/os.scm"
echo '(operating-system-on-hurdkit %os)' > "$GUIX_OS"
# shellcheck source=scripts/haskell_guest.sh
source "$REPO_ROOT/scripts/haskell_guest.sh"
# The guest answers every command with the facts of the case.
guix_vm() {
    if [[ "$*" == *'fsysopts'* ]]; then cat "$work/facts"; else sed -n 's/^ *[0-9]* / /p' "$work/facts"; fi
}
printf '%s\n' "$work/serial.log" > "$work/.serial-current"

virtio_modules=(pci-arbiter acpi 'virtio-blk --next-task=1' ext2fs exec)
virtio_processes=('     3 ext2fs --readonly' '     7 virtio-blk --next-task=1'
                  '    48 /gnu/store/x-virtio/bin/virtio-net --serve')

boot() { printf 'task loaded: %s\r\n' "$@" > "$work/serial.log"; }
facts() { # interface network-driver process-line...
    {
        echo 'ROOT ext2fs --writable --store-type=typed part:1:device:wd0'
        echo "NET /hurd/pfinet --interface=/dev/$1 --address=10.0.2.15"
        echo "VNET0 /gnu/store/x-virtio/bin/$2 --serve"
        echo '   PID Args'
        printf '%s\n' "${@:3}"
    } > "$work/facts"
}

number=0
failures=0
# expect DESCRIPTION STATUS PATTERN
expect() {
    local out rc=0
    number=$((number + 1))
    out="$(check_guest_devices 2>&1)" || rc=$?
    if [[ "$rc" == "$2" ]] && grep -q -- "$3" <<<"$out"; then
        echo "ok $number - $1"
    else
        echo "not ok $number - $1 (status $rc)"
        sed 's/^/# /' <<<"$out"
        failures=$((failures + 1))
    fi
}

boot "${virtio_modules[@]}"
facts vnet0 virtio-net "${virtio_processes[@]}"
expect 'a guest on virtio passes' 0 '^PASS'

boot pci-arbiter acpi 'rumpdisk --next-task=1' ext2fs exec
facts vnet0 virtio-net '     7 rumpdisk --next-task=1' "${virtio_processes[2]}"
expect 'a guest with rumpdisk fails' 1 '^FAIL: the guest runs rumpdisk'
expect 'the boot modules alone give rumpdisk away' 1 '^FAIL: the kernel loaded rumpdisk'

boot "${virtio_modules[@]}"
facts vnet0 virtio-net "${virtio_processes[@]}" '     9 rumpdisk --next-task=1'
expect 'rumpdisk beside virtio-blk fails' 1 '^FAIL: the guest runs rumpdisk'
facts vnet0 virtio-net "${virtio_processes[@]}" '    50 /hurd/netdde'
expect 'a guest with netdde fails' 1 '^FAIL: the guest runs netdde'
facts eth0 virtio-net "${virtio_processes[@]}"
expect 'a network stack on another card fails' 1 '^FAIL: pfinet is not on vnet0'
expect 'a failure shows the processes' 1 'virtio-blk --next-task=1'
expect 'a failure shows the boot modules' 1 '^boot modules: .*virtio-blk'

echo '(operating-system %os)' > "$GUIX_OS"
guest_on_virtio=0
expect 'a guest not declared for virtio is not checked' 0 ''

echo "1..$number"
exit "$failures"
