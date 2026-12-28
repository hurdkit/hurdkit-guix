#!/usr/bin/env bash
# Build, boot and manage the Guix GNU/Hurd (x86_64-gnu) guest that is
# declared in guix/hurd64.scm.
#
# Usage: guix_vm.sh <command> [arguments]
#
#   image              build the declared system into img/guix/hurd64.base.qcow2
#   keys               create the accounts' SSH keys in img/keys when missing
#                      (image does that too; the declarations read them)
#   start [persist] [-- QEMU-ARG...]
#                      boot in the background and wait for SSH; with
#                      "persist" its disk state is kept between runs
#   status             say whether the guest runs and answers on SSH
#   ssh USER [CMD...]  run a command in the guest (a login shell without CMD)
#   stop               shut the guest down (halt, then stop QEMU)
#   screenshot [FILE]  save the guest output as a PPM picture
#   run                boot in the foreground with a throw-away disk
#   repair             check and repair the root filesystem of the kept state
#   reset-state        delete the kept disk state
#   monitor COMMAND    send a command to the QEMU human monitor
#   qmp COMMAND ...    use QMP: status, screenshot, key, motion, button, quit
#   print-options      print QEMU graphics, tracing and control arguments
#
# The base image is never booted: the guest always runs from a
# copy-on-write overlay, so the base image stays as Guix built it.
#
# Every setting below can be overridden from the environment; the Makefile
# passes some of them.

set -euo pipefail

SCRIPT_DIR="${GUIX_SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
REPO_ROOT="${GUIX_REPO_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
GUIX_SSH_PORT="${GUIX_SSH_PORT:-2223}"
GUIX_DIR="${GUIX_DIR:-$REPO_ROOT/img/guix}"
GUIX_MEMORY="${GUIX_MEMORY:-2048}"
# Virtual CPUs; empty means QEMU's default of one.
GUIX_CPUS="${GUIX_CPUS:-}"
QMP_SOCKET="${QMP_SOCKET:-${XDG_RUNTIME_DIR:-/tmp}/hurdkit-guix-${GUIX_SSH_PORT}.qmp}"
source "$SCRIPT_DIR/guix_qemu_options.sh"

GUIX="${GUIX:-guix}"
GUIX_OS="${GUIX_OS:-$REPO_ROOT/guix/hurd64.scm}"
GUIX_IMAGE_TYPE="${GUIX_IMAGE_TYPE:-hurd64-qcow2}"
GUIX_HOST_SIGNING_KEY="${GUIX_HOST_SIGNING_KEY:-/etc/guix/signing-key.pub}"
# Extra options for "guix system image", for example "--image-size=8G".
GUIX_IMAGE_OPTS="${GUIX_IMAGE_OPTS:-}"
SSH_KEY_DIR="${SSH_KEY_DIR:-$REPO_ROOT/img/keys}"
# How ssh logs in: "key", with the account's key from SSH_KEY_DIR, or
# "empty-password", for the released image, whose root has an empty
# password that sshd accepts (guix/hurd64-release.scm).
GUIX_LOGIN="${GUIX_LOGIN:-key}"
SSH_HOST="${SSH_HOST:-127.0.0.1}"
# Optional QEMU arguments for "start", supplied after "--". Positional
# parameters preserve spaces in paths and options across script boundaries.
# Bash arrays cannot be exported into a child script.
declare -a GUIX_VM_EXTRA_ARGS=()
QEMU_SYSTEM="${QEMU_SYSTEM:-qemu-system-x86_64}"
QEMU_IMG="${QEMU_IMG:-qemu-img}"
# How long one boot may take until SSH answers, and how often a boot that
# hangs is tried again (see "start" below). Without KVM a boot takes
# minutes; raise the timeout then.
GUIX_BOOT_TIMEOUT="${GUIX_BOOT_TIMEOUT:-180}"
GUIX_BOOT_ATTEMPTS="${GUIX_BOOT_ATTEMPTS:-3}"
# Seconds on the host, including authentication and the remote command.
# Set GUIX_SSH_TIMEOUT per invocation for long builds and test suites.
GUIX_LOGIN_TIMEOUT=${GUIX_LOGIN_TIMEOUT:-30}
GUIX_SSH_TIMEOUT=${GUIX_SSH_TIMEOUT:-120}
GUIX_STOP_SSH_TIMEOUT=${GUIX_STOP_SSH_TIMEOUT:-15}
GUIX_HALT_TIMEOUT=${GUIX_HALT_TIMEOUT:-60}
GUIX_IMAGE_BASENAME="${GUIX_IMAGE_BASENAME:-hurd64}"
BASE_IMG="$GUIX_DIR/$GUIX_IMAGE_BASENAME.base.qcow2"
# A symlink into /gnu/store. It is a garbage collector root: as long as it
# exists, "guix gc" does not delete the image that Guix built.
STORE_LINK="$GUIX_DIR/$GUIX_IMAGE_BASENAME.store-image"
STATE_IMG="$GUIX_DIR/state.qcow2"
RUN_IMG="$GUIX_DIR/tmp/run.qcow2"
SERIAL_LOG="$GUIX_DIR/serial.log"
PID_FILE="$GUIX_DIR/qemu.pid"
# The monitor socket does not live in GUIX_DIR: the path of a Unix socket
# is limited to 107 bytes, and a checkout in a deep directory exceeds that
# ("UNIX socket path must be less than 108 bytes"). One socket per SSH
# port, so that guests of two checkouts do not collide.
MONITOR_SOCKET="${XDG_RUNTIME_DIR:-/tmp}/hurdkit-guix-${GUIX_SSH_PORT}.monitor"
LOCK_FILE="$GUIX_DIR/.build.lock"
# Image layouts and the halt marker are properties of the declared guest.
ROOT_PARTITION="${GUIX_ROOT_PARTITION:-1}"
GUEST_SSH_PORT="${GUIX_GUEST_SSH_PORT:-2222}"
GUIX_GUEST_KIND="${GUIX_GUEST_KIND:-hurd}"

die() {
    echo "guix_vm: $*" >&2
    exit 1
}

need() {
    command -v "$1" >/dev/null 2>&1 || die "$1 is required but not in PATH"
}

# The image has to be built by goonix, the Guix that flake.lock pins:
# another Guix (for example an upstream one installed with "guix pull")
# evaluates a different package graph, and the image is then not the one
# this repository declares. GUIX_ANY_VERSION=1 skips the check.
require_goonix() {
    local version
    version="$("$GUIX" --version 2>/dev/null | head -n 1)"
    if [[ "${GUIX_ANY_VERSION:-0}" == 1 || "$version" == *goonix* ]]; then
        return 0
    fi
    # A flake reference needs the flake command, which only goonix has. A
    # guix run from a goonix checkout (pre-inst-env) has it, but an
    # upstream-style version string: accept it for a flake reference, not
    # for a file.
    if [[ "$GUIX_OS" == *#* ]] && "$GUIX" flake --help >/dev/null 2>&1; then
        return 0
    fi
    die "$GUIX is not goonix ($version); run this inside nix develop"
}

# The process ID of the running QEMU, or nothing.
qemu_pid() {
    local pid
    [[ -f "$PID_FILE" ]] || return 0
    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
        echo "$pid"
    fi
}

# ssh_login_options USER
#
# Set SSH_LOGIN_OPTIONS to the ssh options that log in as USER the way
# GUIX_LOGIN says. Returns failure when the key of USER is missing.
ssh_login_options() {
    local user="$1" key
    case "$GUIX_LOGIN" in
        key)
            key="$SSH_KEY_DIR/${user}_rsa"
            # IdentitiesOnly and IdentityAgent=none: offer this key and
            # nothing else. ssh would otherwise try every key of a running
            # agent first, and sshd closes the connection after six failed
            # attempts.
            SSH_LOGIN_OPTIONS=(-i "$key" -o IdentitiesOnly=yes -o IdentityAgent=none)
            if [[ ! -f "$key" ]]; then
                echo "guix_vm: no SSH key for $user: $key" >&2
                return 1
            fi
            ;;
        empty-password)
            # No key and no password prompt: sshd lets an account with an
            # empty password in on ssh's first request, the "none" method.
            SSH_LOGIN_OPTIONS=(-o PubkeyAuthentication=no -o IdentityAgent=none
                -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no)
            ;;
        *)
            die "GUIX_LOGIN is '$GUIX_LOGIN'; use key or empty-password"
            ;;
    esac
}

# guest_ssh [-b] USER [COMMAND...]
#
# Run COMMAND in the guest as USER, or a login shell without COMMAND.
# -b is batch mode: ssh never asks for anything and fails instead.
guest_ssh() {
    local -a batch=() control=()
    if [[ "${1:-}" == "-b" ]]; then
        batch=(-o BatchMode=yes)
        shift
    fi
    local user="$1"; shift
    ssh_login_options "$user" || exit 1
    local rc=0 limit=$GUIX_SSH_TIMEOUT
    [[ $limit =~ ^[1-9][0-9]*$ ]] || die "invalid SSH timeout: $limit"
    if [[ -t 0 ]]; then control+=(--foreground); fi
    timeout "${control[@]}" --kill-after=2 "$limit" ssh "${SSH_LOGIN_OPTIONS[@]}" \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=10 "${batch[@]}" \
        -p "$GUIX_SSH_PORT" "$user@$SSH_HOST" "$@" || rc=$?
    if ((rc == 124 || rc == 137)); then
        printf 'guix_vm: SSH timed out after %ss: %s %s\n' "$limit" "$user" "${*:-login shell}" >&2
        return 124
    fi
    return "$rc"
}

# Wait up to TIMEOUT seconds until root can log in. The forwarded port
# accepts connections as soon as QEMU runs, long before sshd listens, so
# only a successful login counts.
wait_for_ssh() {
    local timeout="$1" deadline
    deadline=$(( SECONDS + timeout ))
    while (( SECONDS < deadline )); do
        if GUIX_SSH_TIMEOUT=$GUIX_LOGIN_TIMEOUT guest_ssh -b root true; then
            return 0
        elif [[ $? == 124 ]]; then
            return 124
        fi
        [[ -n "$(qemu_pid)" ]] || die "QEMU exited while the guest was booting; see $SERIAL_LOG"
        sleep 3
    done
    return 1
}

# Stop QEMU without asking the guest. Only for a guest that is hung or
# already halted.
kill_qemu() {
    local pid="$1" i
    kill "$pid" 2>/dev/null || true
    for (( i = 0; i < 10; i++ )); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    kill -9 "$pid" 2>/dev/null || true
    rm -f "$PID_FILE"
    if [[ -z "$(qemu_pid)" ]]; then
        rm -f "$MONITOR_SOCKET" "$QMP_SOCKET"
    fi
}

qemu_command() {
    local disk="$1"
    local -a caller_args=("${@:2}")
    local -a accel=() cpus=() extra=()
    guix_qemu_options || return 1
    [[ -z "$GUIX_CPUS" ]] || cpus=(-smp "$GUIX_CPUS")
    if declare -p GUIX_VM_EXTRA_ARGS >/dev/null 2>&1; then
        extra=("${GUIX_VM_EXTRA_ARGS[@]}")
    fi
    local arg
    for arg in "${extra[@]}"; do
        case "$arg" in
            -hda|-pidfile|-monitor|-qmp|-serial|-netdev|-daemonize|-display)
                die "QEMU option $arg is managed by guix_vm.sh; do not override it"
                ;;
        esac
    done
    if [[ -r /dev/kvm && -w /dev/kvm ]]; then
        accel=(-enable-kvm)
    else
        echo "guix_vm: KVM is not available, the guest runs without acceleration" >&2
    fi
    # -M q35: required for the 64-bit Hurd, the default machine type has
    # problems with memory above 4 GB of address space.
    # e1000: the network card the guest has a driver for.
    # GUIX_ROOT_DISK: how the root disk is attached.  Default "ide" (-hda).
    # "virtio-blk" attaches it as virtio-blk-pci at slot 0x5, whose q35
    # INTx line (PIRQ A, IRQ 10 per Hurdkit's hurd_vm.sh) no other device
    # shares.  The NIC is then pinned to slot 0x6 (PIRQ B), whether it is
    # the default e1000 or GUIX_NIC=virtio's virtio-net-pci.
    local -a rootdisk net
    local nic_addr=
    case "${GUIX_ROOT_DISK:-ide}" in
        ide)
            rootdisk=(-hda "$disk")
            ;;
        virtio-blk)
            rootdisk=(-drive "if=none,id=root,file=$disk,format=qcow2,cache=writeback"
                      -device "virtio-blk-pci,drive=root,disable-legacy=off,addr=0x5")
            nic_addr=,addr=0x6
            ;;
        *)
            die "GUIX_ROOT_DISK must be 'ide' or 'virtio-blk', not '${GUIX_ROOT_DISK}'"
            ;;
    esac
    # GUIX_NIC selects the network card.  "e1000" is the existing default;
    # "virtio" uses the legacy-capable virtio-net transport on net0.
    case "${GUIX_NIC:-e1000}" in
        e1000)
            net=(-device "e1000,netdev=net0$nic_addr")
            ;;
        virtio)
            net=(-device "virtio-net-pci,netdev=net0,disable-legacy=off$nic_addr")
            ;;
        *)
            die "GUIX_NIC must be 'e1000' or 'virtio', not '${GUIX_NIC}'"
            ;;
    esac
    "$QEMU_SYSTEM" -M q35 "${accel[@]}" -m "$GUIX_MEMORY" "${cpus[@]}" \
        "${net[@]}" \
        -netdev "user,id=net0,hostfwd=tcp:${SSH_HOST}:${GUIX_SSH_PORT}-:${GUEST_SSH_PORT}" \
        "${rootdisk[@]}" "${GUIX_QEMU_OPTIONS[@]}" "${extra[@]}" "${caller_args[@]}"
}

new_overlay() {
    local overlay="$1"
    mkdir -p "$(dirname "$overlay")"
    rm -f "$overlay"
    # The backing file has to be an absolute path: qemu-img resolves a
    # relative one against the directory of the overlay.
    "$QEMU_IMG" create -q -f qcow2 -b "$(readlink -f "$BASE_IMG")" -F qcow2 "$overlay"
}

# The SSH keys of the accounts live in img/keys. Missing ones are created;
# existing keys are kept.
ensure_keys() {
    local account key
    mkdir -p "$SSH_KEY_DIR"
    chmod 700 "$SSH_KEY_DIR"
    for account in root peon; do
        key="$SSH_KEY_DIR/${account}_rsa"
        if [[ ! -f "$key" ]]; then
            need ssh-keygen
            echo "guix_vm: generating the SSH key of $account"
            ssh-keygen -q -t rsa -b 4096 -N "" -C "$account@hurd" -f "$key"
        fi
        chmod 600 "$key"
        [[ -f "$key.pub" ]] || ssh-keygen -y -f "$key" > "$key.pub"
    done
}

cmd_image() {
    need "$GUIX"; need "$QEMU_IMG"; need flock
    require_goonix
    local flake_reference=
    if [[ "$GUIX_OS" == *#* ]]; then
        flake_reference=yes
        "$GUIX" flake --help >/dev/null 2>&1 || \
            die "$GUIX has no flake command, which a flake reference ($GUIX_OS) needs"
        # guix resolves the path part of PATH#NAME against the working
        # directory. Anchor a relative one to this repository so the gate
        # builds this flake no matter where it was started from.
        local flake_path="${GUIX_OS%%#*}" flake_name="${GUIX_OS#*#}"
        if [[ "$flake_path" != /* ]]; then
            local anchored="$REPO_ROOT/$flake_path"
            [[ -d "$anchored" ]] || die "GUIX_OS flake path does not exist: $GUIX_OS (looked in $anchored)"
            GUIX_OS="$(cd "$anchored" && pwd)#$flake_name"
        fi
    else
        # A relative file declaration is anchored to this repository too, so
        # both forms of GUIX_OS resolve the same way regardless of cwd.
        if [[ "$GUIX_OS" != /* ]]; then
            GUIX_OS="$REPO_ROOT/$GUIX_OS"
        fi
        [[ -f "$GUIX_OS" ]] || die "system declaration not found: $GUIX_OS"
    fi
    ensure_keys
    [[ -z "$(qemu_pid)" ]] || die "the guest is running; stop it first (make guix-stop)"
    if [[ -e "$STATE_IMG" ]]; then
        die "$STATE_IMG is a kept disk state on top of the current base image and
would be corrupt on top of a new one. Remove it first: make guix-reset-state"
    fi
    mkdir -p "$GUIX_DIR"
    # The build is serialised: two concurrent builds would write the same
    # base image.
    exec 9>"$LOCK_FILE"
    flock 9

    local store_image previous=""
    if [[ -L "$STORE_LINK" ]]; then
        previous="$(readlink -f "$STORE_LINK")"
    fi
    # guix refuses to replace an existing root ("failed to create GC
    # root"), so the old one is removed first. It cannot be renamed into
    # place either: guix registers the root under the path given to
    # --root, and a link moved away from that path no longer protects the
    # image from "guix gc".
    rm -f "$STORE_LINK"
    # guix prints the store file name of the image as the last line of its
    # standard output; the build log goes to standard error.
    # shellcheck disable=SC2086
    if [[ -n "$flake_reference" ]]; then
        local -a flake_options=(
            "--option=root-public-key=$(cat "$SSH_KEY_DIR/root_rsa.pub")"
            "--option=peon-public-key=$(cat "$SSH_KEY_DIR/peon_rsa.pub")"
        )
        if [[ -f "$GUIX_HOST_SIGNING_KEY" ]]; then
            flake_options+=("--option=host-signing-key=$(cat "$GUIX_HOST_SIGNING_KEY")")
        fi
        store_image="$("$GUIX" system image \
            --image-type="$GUIX_IMAGE_TYPE" "${flake_options[@]}" \
            $GUIX_IMAGE_OPTS --root="$STORE_LINK" "$GUIX_OS" | tail -n 1)"
    else
        store_image="$("$GUIX" system image --load-path="$REPO_ROOT/guix/modules" \
            --image-type="$GUIX_IMAGE_TYPE" \
            $GUIX_IMAGE_OPTS --root="$STORE_LINK" "$GUIX_OS" | tail -n 1)"
    fi
    [[ -f "$store_image" ]] || die "guix did not produce an image (got: '$store_image')"
    echo "guix_vm: built $store_image"
    if [[ -f "$BASE_IMG" && "$store_image" == "$previous" ]]; then
        echo "guix_vm: nothing changed, the base image is up to date"
        return 0
    fi

    # The image in the store is read-only and compressed. The base image is
    # an uncompressed copy next to the overlays; it is written to a
    # temporary file first, so that an interrupted build never leaves a
    # partial base image behind.
    "$QEMU_IMG" convert -f qcow2 -O qcow2 "$store_image" "$BASE_IMG.tmp"
    mv -f "$BASE_IMG.tmp" "$BASE_IMG"
    echo "guix_vm: base image $BASE_IMG"
}

cmd_start() {
    local mode="${1:-}" disk
    need "$QEMU_SYSTEM"; need "$QEMU_IMG"
    [[ -f "$BASE_IMG" ]] || die "no base image; build it first (make guix-image)"
    [[ -z "$(qemu_pid)" ]] || die "the guest is already running (pid $(qemu_pid))"
    [[ -n "$QEMU_SYSTEM" ]] || die "QEMU_SYSTEM is empty"
    # Populate this array before expanding it in the launch command below.
    guix_qemu_options || return 1
    case "$mode" in
        "")
            disk="$RUN_IMG"
            ;;
        persist)
            disk="$STATE_IMG"
            [[ -f "$disk" ]] || new_overlay "$disk"
            ;;
        *)
            die "unknown start mode: $mode (use nothing or 'persist')"
            ;;
    esac
    # The 64-bit Hurd sometimes hangs at boot: the TCP/IP server (pfinet)
    # never finishes starting, shepherd waits for it forever with the
    # guest idle, and sshd never starts. A boot that does not answer on SSH
    # in time is stopped and tried again. Disposable retries use a new
    # overlay, since the forcibly stopped one is not a clean boot state.
    local attempt
    # Each attempt has its own serial log; logs of an earlier start would
    # be mistaken for this one's.
    rm -f "$GUIX_DIR"/serial-[0-9]*.log
    for (( attempt = 1; attempt <= GUIX_BOOT_ATTEMPTS; attempt++ )); do
        # A timed-out guest may have written anywhere in its disposable
        # overlay before the forced stop. Never boot that dirty state again:
        # an unclean ext2 filesystem can then fail during early boot.
        # Persistent state is deliberately retained and repaired below.
        if [[ "$mode" != persist ]]; then
            new_overlay "$disk"
        fi
        SERIAL_LOG="$GUIX_DIR/serial-$attempt.log"
        : > "$SERIAL_LOG"
        printf '%s\n' "$SERIAL_LOG" > "$GUIX_DIR/.serial-current"
        rm -f "$MONITOR_SOCKET" "$QMP_SOCKET"
        # The monitor and QMP sockets let the host talk to QEMU itself.
        qemu_command "$disk" "${GUIX_QEMU_DISPLAY_OPTIONS[@]}" -serial "file:$SERIAL_LOG" \
            -monitor "unix:$MONITOR_SOCKET,server=on,wait=off" \
            -pidfile "$PID_FILE" -daemonize
        echo "guix_vm: boot $attempt/$GUIX_BOOT_ATTEMPTS: QEMU started (pid $(qemu_pid)), disk $disk"
        if wait_for_ssh "$GUIX_BOOT_TIMEOUT"; then
            echo "guix_vm: the guest answers on SSH port $GUIX_SSH_PORT"
            return 0
        elif [[ $? == 124 ]]; then
            kill_qemu "$(qemu_pid)"
            return 124
        fi
        echo "guix_vm: no SSH after ${GUIX_BOOT_TIMEOUT}s; last lines of $SERIAL_LOG:" >&2
        tail -n 5 "$SERIAL_LOG" >&2 || true
        kill_qemu "$(qemu_pid)"
        if [[ "$mode" == persist ]]; then
            # The guest was stopped without a shutdown; the root filesystem
            # (ext2, no journal) is checked before the next boot.
            echo "guix_vm: checking the kept state after the forced stop" >&2
            repair_state >/dev/null \
                || die "the repair of $STATE_IMG failed; run make guix-repair to see why"
        fi
    done
    die "the guest did not answer on SSH in $GUIX_BOOT_ATTEMPTS boots; see $SERIAL_LOG"
}

cmd_status() {
    local pid
    pid="$(qemu_pid)"
    if [[ -z "$pid" ]]; then
        echo "stopped"
        return 1
    fi
    if GUIX_SSH_TIMEOUT=$GUIX_LOGIN_TIMEOUT guest_ssh -b root true; then
        echo "running (pid $pid), SSH answers on port $GUIX_SSH_PORT"
    else
        echo "running (pid $pid), SSH does not answer"
        return 2
    fi
}

cmd_ssh() {
    [[ $# -ge 1 ]] || die "usage: guix_vm.sh ssh USER [COMMAND...]"
    local user="$1"; shift
    guest_ssh "$user" "$@"
}

cmd_stop() {
    local pid i clean=0 stop_rc=0
    [[ $GUIX_STOP_SSH_TIMEOUT =~ ^[1-9][0-9]*$ ]] || die "invalid stop SSH timeout"
    [[ $GUIX_HALT_TIMEOUT =~ ^[1-9][0-9]*$ ]] || die "invalid halt timeout"
    if [[ "$GUIX_GUEST_KIND" == linux ]]; then
        # Let the guest unmount its filesystems and request ACPI power-off.
        # QMP quit is not a graceful shutdown and must not be used first.
        # Guix's /sbin/halt is Shepherd's halt, not util-linux's halt -p.
        # Power-off can drop the connection. Preserve a timeout from
        # either command even if the guest subsequently powers off.
        local request
        for request in sync 'sync; herd power-off root'; do
            GUIX_SSH_TIMEOUT=$GUIX_STOP_SSH_TIMEOUT guest_ssh -b root "$request" >/dev/null && continue
            if [[ $? == 124 ]]; then stop_rc=124; fi
        done
        for (( i = 0; i < GUIX_HALT_TIMEOUT; i++ )); do
            [[ -z "$(qemu_pid)" ]] && break
            sleep 1
        done
        pid="$(qemu_pid)"
        if [[ -z "$pid" ]]; then
            echo "guix_vm: Linux guest shut down cleanly"
            rm -f "$RUN_IMG"
            return "$stop_rc"
        fi
        echo "guix_vm: Linux guest did not power off; stopping QEMU" >&2
        kill_qemu "$pid"
        return 1
    fi
    pid="$(qemu_pid)"
    if [[ -z "$pid" ]]; then
        echo "guix_vm: the guest is not running"
        rm -f "$PID_FILE" "$RUN_IMG"
        return 0
    fi
    if [[ -s "$GUIX_DIR/.serial-current" ]]; then
        local active_log
        active_log="$(cat "$GUIX_DIR/.serial-current")"
        if [[ -f "$active_log" ]]; then
            SERIAL_LOG="$active_log"
        fi
    fi
    # A clean shutdown matters for a kept state: the root filesystem is
    # ext2 without a journal. "halt" shuts the Hurd down. Then GNU Mach
    # powers the virtual machine off, or ends in a loop after printing this
    # line on its console (the serial line, see console=com0 in
    # guix/hurd64.scm). From then on QEMU can be stopped safely.
    local done_line="Shutdown completed successfully" halt_pid
    # The SSH client may wait on its connection after halt has already
    # stopped the guest. It is a control channel, not the shutdown gate:
    # it runs in the background, bounded, while the serial log is watched.
    ssh_login_options root || true
    timeout --signal=TERM --kill-after=2s "$GUIX_STOP_SSH_TIMEOUT" \
        ssh "${SSH_LOGIN_OPTIONS[@]}" -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        -o ConnectTimeout=10 -o BatchMode=yes \
        -p "$GUIX_SSH_PORT" "root@$SSH_HOST" halt >/dev/null 2>&1 &
    halt_pid=$!
    for (( i = 0; i < GUIX_HALT_TIMEOUT; i++ )); do
        kill -0 "$pid" 2>/dev/null || break
        grep -a -q "$done_line" "$SERIAL_LOG" 2>/dev/null && break
        sleep 1
    done
    kill "$halt_pid" 2>/dev/null || true
    wait "$halt_pid" 2>/dev/null || stop_rc=$?
    if ((stop_rc == 124 || stop_rc == 137)); then
        echo "guix_vm: SSH timed out after ${GUIX_STOP_SSH_TIMEOUT}s: root halt" >&2
    fi
    if grep -a -q "$done_line" "$SERIAL_LOG" 2>/dev/null || ! kill -0 "$pid" 2>/dev/null; then
        clean=1
        echo "guix_vm: the guest has shut down"
    else
        echo "guix_vm: the guest did not shut down within $GUIX_HALT_TIMEOUT s; stopping QEMU anyway" >&2
        echo "guix_vm: run make guix-repair before the next persistent boot" >&2
    fi
    kill_qemu "$pid"
    if [[ "$SERIAL_LOG" != "$GUIX_DIR/serial.log" && -f "$SERIAL_LOG" ]]; then
        cp -f "$SERIAL_LOG" "$GUIX_DIR/serial.log"
    fi
    rm -f "$RUN_IMG"
    echo "guix_vm: stopped"
    (( clean && stop_rc != 124 && stop_rc != 137 ))
}

cmd_qmp() {
    [[ -n "$(qemu_pid)" ]] || die "the guest is not running"
    [[ -S "$QMP_SOCKET" ]] || die "no QMP socket: $QMP_SOCKET"
    need tclsh
    tclsh "$SCRIPT_DIR/qmp.tcl" "$@"
}

cmd_screenshot() {
    [[ -n "$(qemu_pid)" ]] || die "the guest is not running"
    if [[ "$GUIX_GUEST_KIND" == linux ]]; then
        need scp
        command -v magick >/dev/null 2>&1 || need convert
        bash "$SCRIPT_DIR/linux_screenshot.sh" "${1:-$GUIX_DIR/screen.ppm}"
    elif [[ "${GUIX_GPU:-none}" == none ]]; then
        cmd_qmp screenshot "${1:-$GUIX_DIR/screen.ppm}"
    else
        cmd_qmp screenshot "${1:-$GUIX_DIR/screen.ppm}" gpu0 0
    fi
}

cmd_run() {
    need "$QEMU_SYSTEM"; need "$QEMU_IMG"
    [[ -f "$BASE_IMG" ]] || die "no base image; build it first (make guix-image)"
    [[ -z "$(qemu_pid)" ]] || die "the guest is already running (pid $(qemu_pid))"
    local disk
    mkdir -p "$GUIX_DIR/tmp"
    disk="$(mktemp -u "$GUIX_DIR/tmp/XXXXXX.qcow2")"
    trap 'rm -f "$disk"' EXIT
    new_overlay "$disk"
    echo "guix_vm: booting; the console of the guest follows. SSH: make guix-ssh" >&2
    echo "guix_vm: to stop: 'halt' in the guest, or Ctrl-A X here" >&2
    # -nographic puts the serial line, which carries the console of the
    # guest, on this terminal.
    qemu_command "$disk" -nographic
}

cmd_monitor() {
    (( $# >= 1 )) || die "usage: guix_vm.sh monitor COMMAND"
    [[ -n "$(qemu_pid)" ]] || die "the guest is not running"
    [[ -S "$MONITOR_SOCKET" ]] || die "no monitor socket: $MONITOR_SOCKET"
    # Only this diagnostic command needs Python; building, booting, SSH
    # and stopping do not.
    need python3
    python3 -I - "$MONITOR_SOCKET" "$*" <<'PY'
import socket, sys
path, command = sys.argv[1:]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(3)
s.connect(path)
try:
    s.recv(65536)
except TimeoutError:
    pass
s.sendall((command + "\n").encode())
while True:
    try:
        data = s.recv(65536)
    except TimeoutError:
        break
    if not data:
        break
    sys.stdout.write(data.decode(errors="replace"))
s.close()
PY
}

# Check and repair the root filesystem (ext2, no journal) of the kept
# state. qemu-nbd serves the qcow2 file, nbdfuse shows that server as a raw
# disk file, and e2fsck opens the root partition in it by its byte offset.
repair_state() {
    local tool dir disk nbd_pid fuse_pid="" start rc=1
    for tool in qemu-nbd nbdfuse partx e2fsck; do need "$tool"; done
    dir="$(mktemp -d)"
    disk="$dir/disk"
    qemu-nbd -k "$dir/nbd.sock" -f qcow2 "$STATE_IMG" &
    nbd_pid=$!
    if timeout 10 bash -c 'until [[ -S "$1" ]]; do sleep 0.2; done' _ "$dir/nbd.sock"; then
        nbdfuse "$disk" --unix "$dir/nbd.sock" 2> "$dir/nbdfuse.log" &
        fuse_pid=$!
        if timeout 10 bash -c 'until [[ -f "$1" ]]; do sleep 0.2; done' _ "$disk" &&
            start="$(partx -g -n "$ROOT_PARTITION" -o START "$disk")" &&
            [[ -n "$start" ]]; then
            # e2fsck exits with 1 or 2 when it corrected errors.
            rc=0
            e2fsck -fy "$disk?offset=$(( start * 512 ))" || rc=$?
            (( rc & ~3 )) || rc=0
            sync
        else
            cat "$dir/nbdfuse.log" >&2
        fi
    fi
    # Without nbdfuse the file is gone, and qemu-nbd closes the image.
    [[ -z "$fuse_pid" ]] || { kill "$fuse_pid"; wait "$fuse_pid"; } 2>/dev/null || true
    { kill "$nbd_pid"; wait "$nbd_pid"; } 2>/dev/null || true
    rm -rf "$dir"
    return "$rc"
}

cmd_repair() {
    [[ -z "$(qemu_pid)" ]] || die "the guest is running; stop it first (make guix-stop)"
    [[ -f "$STATE_IMG" ]] || die "there is no kept state to repair ($STATE_IMG)"
    repair_state || die "the repair of $STATE_IMG failed"
}

cmd_reset_state() {
    [[ -z "$(qemu_pid)" ]] || die "the guest is running; stop it first (make guix-stop)"
    rm -f "$STATE_IMG"
    echo "guix_vm: kept state removed"
}

cmd_print_options() {
    guix_qemu_options
    printf '%q ' "${GUIX_QEMU_OPTIONS[@]}" "${GUIX_QEMU_DISPLAY_OPTIONS[@]}"
    echo
}

command="${1:-}"
[[ -n "$command" ]] || die "usage: guix_vm.sh image|keys|start [persist] [-- QEMU-ARG...]|status|ssh USER [CMD...]|stop|screenshot [FILE]|run|repair|reset-state|monitor COMMAND|qmp COMMAND|print-options"
shift
case "$command" in
    image)       cmd_image "$@" ;;
    keys)        ensure_keys ;;
    start)
        start_mode=""
        if [[ "${1:-}" == persist ]]; then
            start_mode=persist
            shift
        fi
        if [[ "${1:-}" == -- ]]; then
            shift
            GUIX_VM_EXTRA_ARGS=("$@")
            set --
        fi
        cmd_start "$start_mode" "$@"
        ;;
    status)      cmd_status "$@" ;;
    ssh)         cmd_ssh "$@" ;;
    stop)        cmd_stop "$@" ;;
    screenshot)  cmd_screenshot "$@" ;;
    run)         cmd_run "$@" ;;
    repair)      cmd_repair "$@" ;;
    reset-state) cmd_reset_state "$@" ;;
    monitor)     cmd_monitor "$@" ;;
    qmp)         cmd_qmp "$@" ;;
    print-options) cmd_print_options "$@" ;;
    *)           die "unknown command: $command" ;;
esac
