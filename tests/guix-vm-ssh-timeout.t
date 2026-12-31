#!/usr/bin/env bash
# Simulate a connected guest that never answers, without a VM.
set -eu
vm=$(dirname "$0")/../scripts/guix_vm.sh
work=$(mktemp -d)
export GUIX_DIR=$work XDG_RUNTIME_DIR=$work GUIX_LOGIN=empty-password
export GUIX_SSH_TIMEOUT=1 GUIX_LOGIN_TIMEOUT=1 GUIX_STOP_SSH_TIMEOUT=1
export GUIX_HALT_TIMEOUT=2 GUIX_BOOT_ATTEMPTS=2 GUIX_BOOT_TIMEOUT=30
export PATH="$work:$PATH"
touch "$work/hurd64.base.qcow2"
printf '%s\n' '#!/bin/sh' 'exec sleep 20' > "$work/ssh"
printf '%s\n' '#!/bin/sh' 'exit 0' > "$work/qemu-img"
printf '%s\n' '#!/bin/sh' 'sleep 30 </dev/null >/dev/null 2>&1 &' \
    'echo $! > "$GUIX_DIR/qemu.pid"' 'echo boot >> "$GUIX_DIR/boots"' > "$work/qemu-system-x86_64"
chmod +x "$work/"{ssh,qemu-img,qemu-system-x86_64}
trap 'if [[ -s $work/qemu.pid ]]; then kill "$(cat "$work/qemu.pid")" 2>/dev/null || :; fi' EXIT
check() {
    local name=$1 rc=0
    shift
    timeout -k 1 16 bash "$vm" "$@" > "$work/log" 2>&1 || rc=$?
    if ((rc != 0)) && grep -q "SSH timed out.*$name" "$work/log"; then
        echo "ok $n - $name"
    else
        sed 's/^/# /' "$work/log"
        echo "not ok $n - $name"
        failed=1
    fi
}
echo 1..3
failed=0
n=1 check slow-check ssh root slow-check
n=2 check true start
[[ $(wc -l < "$work/boots") == 1 ]] || failed=1
sleep 30 &
echo $! > "$work/qemu.pid"
n=3 check halt stop
exit "$failed"
