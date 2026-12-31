#!/usr/bin/env bash
# TAP: check_guest_devices (scripts/haskell_guest.sh) without a guest.  A guest
# on virtio passes; one with rumpdisk or netdde, or with another disk or network
# driver, fails.  The console lines are cut from the serial logs of a guest of
# each kind: virtio-blk has rumpdisk's name, and only what the two drivers say
# tells them apart.  The process lines are as 'ps' prints them on the Hurd:
# each column, also the first, begins with a space, and a boot module has no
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

# What the kernel says of the boot modules, the same with either driver.
modules=('task loaded: pci-arbiter --host-priv-port=1 --device-master-port=2 --next-task=3'
         'task loaded: acpi --next-task=1'
         'task loaded: rumpdisk --next-task=1'
         'task loaded: ext2fs --readonly'
         'task loaded: exec')
virtio_blk=("${modules[@]}"
            'virtio-blk: bootstrap mode'
            'virtio-blk: virtio device 1001 at 0000:00:05.0'
            'virtio-blk: wd0: device up, 2901299200 bytes'
            'virtio-blk: device server running, entering trivfs loop')
rumpdisk=("${modules[@]}"
          'rumpdisk rumpdisk: Initializing Rump block device layer...'
          '[   1.0000050] ahcisata0 at pci0 dev 31 function 2: vendor 8086 product 2922 (rev. 0x02)'
          '[   1.1700050] wd0 at atabus0 drive 0')
virtio_processes=('     3 ext2fs --readonly' '     7 rumpdisk --next-task=1'
                  '    48 /gnu/store/x-virtio/bin/virtio-net --serve')

# The serial log ends its lines as a serial console does.
boot() { printf '%s\r\n' "$@" > "$work/serial.log"; }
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

boot "${virtio_blk[@]}"
facts vnet0 virtio-net "${virtio_processes[@]}"
expect 'a guest on virtio passes' 0 '^PASS'

boot "${rumpdisk[@]}"
expect 'a guest with rumpdisk fails' 1 '^FAIL: the real rumpdisk started'
expect 'nothing says that virtio-blk drives the disk' 1 "^FAIL: the disk's driver is not virtio-blk"

boot "${modules[@]}"
expect 'a console without a line of the driver fails' 1 "^FAIL: the disk's driver is not virtio-blk"

# What two processors made of two lines when both wrote at once.
boot "${modules[@]}" 'virtio-blk: bootstrap mode' \
     'virtio-blk: virtio device 1000 at 0000:00vi:r0t6.io0-b' \
     'lk: wd0: device up, 2901299200 bytes'
expect 'a console with mixed lines passes' 0 '^PASS'

boot "${virtio_blk[@]}" 'rumpdisk rumpdisk: Initializing Rump block device layer...'
facts vnet0 virtio-net "${virtio_processes[@]}" '     9 /hurd/rumpdisk'
expect 'rumpdisk beside virtio-blk fails' 1 '^FAIL: the real rumpdisk started'
expect 'a second disk server fails' 1 '^FAIL: processes named rumpdisk: 2, not one'

boot "${virtio_blk[@]}"
facts vnet0 virtio-net "${virtio_processes[0]}" "${virtio_processes[2]}"
expect 'a guest without its disk server fails' 1 '^FAIL: processes named rumpdisk: 0, not one'
facts vnet0 virtio-net "${virtio_processes[@]}" '    50 /hurd/netdde'
expect 'a guest with netdde fails' 1 '^FAIL: the guest runs netdde'
facts eth0 virtio-net "${virtio_processes[@]}"
expect 'a network stack on another card fails' 1 '^FAIL: pfinet is not on vnet0'
expect 'a failure shows the processes' 1 'rumpdisk --next-task=1'
expect 'a failure shows the boot modules' 1 '^boot modules: .*rumpdisk'
expect 'a failure shows what the driver said' 1 '^console: virtio-blk: wd0: device up'

echo '(operating-system %os)' > "$GUIX_OS"
guest_on_virtio=0
expect 'a guest not declared for virtio is not checked' 0 ''

echo "1..$number"
exit "$failures"
