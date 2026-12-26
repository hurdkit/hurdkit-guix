#!/usr/bin/env bash
# Gate for netdde: boot a Hurd guest that runs netdde for its e1000, with
# a device whose 64-bit BAR does not fit below 4 GiB, and check that
#
#   - no 64-bit BAR was taken away: netdde sizes the BARs of every device
#     on the bus, and one that writes 0 into a BAR above 4 GiB leaves
#     that device unmapped;
#   - data still moves over netdde's e1000, in both directions.
#
# pci-testdev's "membar" is such a BAR.  Because it cannot be placed below
# 4 GiB, the firmware moves the other 64-bit BARs above it as well.
#
# GUIX_OS picks the guest; it must run netdde.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export GUIX_DIR="${GUIX_DIR:-$ROOT/img/guix-netdde}"
export GUIX_SSH_PORT="${GUIX_SSH_PORT:-2240}"
export GUIX_OS="${GUIX_OS:-$ROOT/guix/hurd64-hurdkit.scm}"
export GUIX_NIC=e1000
MEMBAR="${NETDDE_MEMBAR:-2G}"
DATA_MIB="${NETDDE_DATA_MIB:-32}"
status=0
started=0
tmp="$(mktemp -d)" || exit 1
guix_vm() { bash "$ROOT/scripts/guix_vm.sh" "$@"; }
cleanup() {
    if ((started)); then
        started=0
        guix_vm stop || status=1
    fi
    rm -rf -- "$tmp"
}
trap cleanup EXIT

fail() {
    echo "netdde_check: FAIL: $*"
    status=1
}

guix_vm image || exit 1
guix_vm start -- -device "pci-testdev,membar=$MEMBAR" || exit 1
started=1

echo "# netdde in the guest:"
guix_vm ssh root 'readlink -f /run/current-system/profile/hurd/netdde'

# Data over netdde's e1000, checked by content in both directions.
head -c "$((DATA_MIB * 1048576))" /dev/urandom >"$tmp/up"
want="$(sha256sum <"$tmp/up")"
got="$(timeout 600 bash "$ROOT/scripts/guix_vm.sh" ssh root \
    'cat >/tmp/netdde-data && sha256sum </tmp/netdde-data' <"$tmp/up")"
[[ "$got" == "$want" ]] || fail "host to guest: sent '$want', the guest has '$got'"
back="$(timeout 600 bash "$ROOT/scripts/guix_vm.sh" ssh root \
    'cat /tmp/netdde-data' | sha256sum)"
[[ "$back" == "$want" ]] || fail "guest to host: sent '$want', got back '$back'"
echo "# $DATA_MIB MiB each way over e1000 done"

# The 64-bit BARs as the device model has them now.  QEMU says of an unmapped
# one "(not mapped)", or gives its address as all ones.
if ! guix_vm monitor "info pci" >"$tmp/pci"; then
    fail "the QEMU monitor did not answer"
fi
tr -d '\r' <"$tmp/pci" | grep -a -E 'PCI device|BAR[0-5]: 64 bit' >"$tmp/bars"
cat "$tmp/bars"
bar2="$(awk '/PCI device 1b36:0005/ { testdev = 1; next }
             /PCI device/ { testdev = 0 }
             testdev && /BAR2:/ { print; exit }' "$tmp/bars")"
address="$(sed -n 's/.*memory at \(0x[0-9a-f]*\).*/\1/p' <<<"$bar2")"
if [[ -z "$bar2" ]]; then
    fail "no 64-bit BAR of pci-testdev in 'info pci'"
elif [[ -z "$address" || "$address" == 0xffffffffffffffff ]]; then
    fail "pci-testdev's BAR is no longer mapped"
elif (( address < 0x100000000 )); then
    fail "pci-testdev's BAR is at $address, below 4 GiB: the check shows nothing"
fi
if grep -a 'BAR[0-5]: 64 bit' "$tmp/bars" | grep -a -q 'at 0xffffffffffffffff\|not mapped'; then
    fail "a 64-bit BAR is no longer mapped"
fi

if ((status == 0)); then
    echo "netdde_check: PASS"
fi
exit "$status"
