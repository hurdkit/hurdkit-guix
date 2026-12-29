#!/usr/bin/env bash
# Gate for using the Haskell guix-daemon the way a system does, in the
# direct-daemon Hurdkit guest (guix/hurd64-haskell-direct.scm):
#
#   substitutes  this host serves one item with "guix publish"; the guest
#                daemon refuses it while the server's key is not authorized
#                and downloads it, without building, once it is
#   package      "guix build" of a real package from source in the guest,
#                its inputs delivered beforehand
#   packages    build several packages together and check their outputs
#   gc           a full "guix gc" with one rooted and one unrooted item,
#                "guix gc --verify=contents", then another build
#   restart      "herd restart guix-daemon" with an idle client and a
#                building one, then the interrupted derivation again, while
#                the builder of the first attempt, if it lives on, writes
#                into the output
#   slots        clients with limit 1 take turns for build slots, and two
#                clients with limit 1 build one at a time after another
#                client's higher limit has ended
#   wal          a store database left in write-ahead-log mode with a
#                committed item in the log alone is set back to a rollback
#                journal at daemon start, with the item intact
#
# Every part is run and reported on its own: a failed part does not stop
# the others, and the guest is booted again when a part leaves it
# unreachable.  HASKELL_USE_PARTS selects parts.  No part needs the
# internet in the guest; both package parts need this host to have the inputs, or
# a substitute server that has them.
#
# Run in nix develop.  Both package parts also need this host's archive signing key
# (GUIX_HOST_SIGNING_KEY, default /etc/guix/signing-key.pub; "make
# guix-authorize-host" creates one) to be the key the host daemon signs
# exports with, and the guest image to trust it (guix/hurd64.scm does when
# /etc/guix/signing-key.pub exists, and the gate authorizes it too).
#
# The environment variables of scripts/guix_vm.sh apply.  GUIX is the
# goonix that builds the image and runs on this side.  GUIX_DIR holds this
# gate's image and its disposable boot overlay.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export GUIX_DIR="${GUIX_DIR:-$ROOT/img/guix-hs-use}"
listening() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
# Pick a free port when none is given, so two gates on one machine do not
# collide on one fixed port.
free_port() {
    local p tries=0
    while (( tries < 200 )); do
        p=$(( 20000 + RANDOM % 20000 + RANDOM % 100 ))
        if [ "$p" != "${GUIX_SSH_PORT:-}" ] && ! listening "$p" &&
            ! ps -eo args | grep -E "(:|port=)$p([ -]|$)" | grep -qE 'qemu-system|guix publish'; then
            printf '%s\n' "$p"
            return 0
        fi
        tries=$(( tries + 1 ))
    done
    return 1
}
if [ -z "${GUIX_SSH_PORT:-}" ]; then
    GUIX_SSH_PORT="$(free_port)" || { echo "haskell-daemon-use-check: no free SSH port found" >&2; exit 1; }
fi
export GUIX_SSH_PORT
export GUIX_OS="${GUIX_OS:-$ROOT/guix/hurd64-haskell-direct.scm}"
export GUIX_CPUS="${GUIX_CPUS:-2}"
export GUIX_MEMORY="${GUIX_MEMORY:-4096}"
# hurd64-haskell-direct.scm boots on Hurdkit's virtio-blk root and virtio-net.
export GUIX_ROOT_DISK="${GUIX_ROOT_DISK:-virtio-blk}"
export GUIX_NIC="${GUIX_NIC:-virtio}"
# room for the package's inputs
export GUIX_IMAGE_OPTS="${GUIX_IMAGE_OPTS:---image-size=8G}"
GUIX="${GUIX:-guix}"
PARTS="${HASKELL_USE_PARTS:-substitutes package gc restart slots wal}"
PACKAGE="${HASKELL_USE_PACKAGE:-hello}"
PACKAGES=(hello sed grep diffutils findutils m4 which time ed)
PUBLISH_PORT="${HASKELL_USE_PUBLISH_PORT:-}"
FIXTURES="$ROOT/tests/hurd-haskell-daemon-use"
declare -A LIMIT=([substitutes]=1800 [package]=7200 [packages]=4200 [gc]=7200 [restart]=3600
                  [slots]=1800 [wal]=1800)
declare -A RESULT=()
status=0
started=0
publish_pid=""
work="$(mktemp -d "${TMPDIR:-/tmp}/hurdkit-hs-use.XXXXXX")" || exit 1

guix_vm() { bash "$ROOT/scripts/guix_vm.sh" "$@"; }
# a command in the guest as root, with a limit on this side as well: a
# guest that stops answering must not hang the gate
guest() {
    local limit="$1"; shift
    GUIX_SSH_TIMEOUT="$limit" bash "$ROOT/scripts/guix_vm.sh" ssh root "$@"
}
host_scm() {
    GUILE_AUTO_COMPILE=0 "$GUIX" repl -q -- "$FIXTURES/host.scm" "$@"
}
stop_publish() {
    if [ -n "$publish_pid" ]; then
        kill "$publish_pid" 2>/dev/null
        wait "$publish_pid" 2>/dev/null
        publish_pid=""
    fi
}
stop_guest() {
    if ((started)); then
        started=0
        guix_vm stop || { echo "FAIL: the guest did not shut down cleanly"; status=1; }
    fi
}
cleanup() {
    stop_guest
    stop_publish
    rm -rf "$work"
}
trap cleanup EXIT

# the server of the substitutes part: a key of its own, one item, and
# "guix publish" on the loopback, which the guest reaches at 10.0.2.2
ITEM_NAME="" ITEM_PATH="" ITEM_HEX="" ITEM_TEXT=""
serve_item() {
    local nonce="$1" n=0 assignments
    if [ -z "$PUBLISH_PORT" ]; then
        PUBLISH_PORT="$(free_port)" || { echo "no free port for guix publish"; return 1; }
    elif listening "$PUBLISH_PORT"; then
        echo "port $PUBLISH_PORT is in use"
        return 1
    fi
    echo "publish port $PUBLISH_PORT"
    ITEM_NAME="hs-use-substitute-$nonce"
    ITEM_TEXT="substituted-$nonce"
    printf '%s\n' "$ITEM_TEXT" > "$work/item" || return 1
    mkdir -p "$work/key" || return 1
    host_scm keygen "$work/key" || return 1
    assignments="$(host_scm item "$ITEM_NAME" "$work/item")" || return 1
    eval "$(grep -E "^ITEM_(PATH|HEX)='[^']*'\$" <<<"$assignments")"
    [ -n "$ITEM_PATH" ] && [ -n "$ITEM_HEX" ] || return 1
    "$GUIX" publish --listen=127.0.0.1 --port="$PUBLISH_PORT" \
        --private-key="$work/key/publish.sec" --public-key="$work/key/publish.pub" \
        > "$work/publish.log" 2>&1 &
    publish_pid=$!
    while ! listening "$PUBLISH_PORT"; do
        n=$((n + 1))
        if [ "$n" -gt 120 ] || ! kill -0 "$publish_pid" 2>/dev/null; then
            echo "guix publish did not start:"
            cat "$work/publish.log"
            return 1
        fi
        sleep 1
    done
}

# the inputs of the package part: fetched on this side, sizes printed
declare -A input_bytes
collect_inputs() {
    local part=$1 name=$2 rc log="$work/$1.log.inputs"
    shift 2
    timeout 3600 env GUILE_AUTO_COMPILE=0 "$GUIX" repl -q -- "$FIXTURES/host.scm" \
        inputs "$name" "$work/$part.closure" "$@" > "$log" 2>&1
    rc=$?
    cat "$log"
    [[ $rc == 0 && -s $work/$part.closure ]] || return 1
    input_bytes[$part]="$(sed -n 's/^CLOSURE_PATHS=[0-9]* CLOSURE_BYTES=//p' "$log")"
    [[ -n ${input_bytes[$part]} ]]
}

ship() {
    tar -C "$FIXTURES" -cf - client.scm guest-gate.sh hold-builder.sh |
        guest 300 "mkdir $GUEST_BASE && tar -C $GUEST_BASE -xf -" ||
        return 1
    if [ -f "$work/key/publish.pub" ]; then
        guest 120 "cat > $GUEST_BASE/publish.pub" < "$work/key/publish.pub" || return 1
    fi
}
boot() {
    guix_vm start || return 1
    started=1
    ship
}
# boot again when the guest no longer answers
ensure_guest() {
    if ((started)) && guest "${GUIX_LOGIN_TIMEOUT:-30}" true < /dev/null > /dev/null; then
        return 0
    elif [[ $? == 124 ]]; then
        return 1
    fi
    echo "# the guest does not answer: booting it again"
    stop_guest
    boot
}

# guest_part PART NONCE [NAME=VALUE...]: the in-guest half; succeeds only
# on the guest's own PASS line
guest_part() {
    local part="$1" nonce="$2" rc output
    shift 2
    output="$work/$part.log"
    guest "$(( LIMIT[$part] + 300 ))" env GATE_BASE="$GUEST_BASE" GATE_NONCE="$nonce" "$@" \
        timeout "${LIMIT[$part]}" bash "$GUEST_BASE/guest-gate.sh" "$part" \
        < /dev/null > "$output" 2>&1
    rc=$?
    cat "$output"
    if (( rc == 124 || rc == 137 )); then
        echo "FAIL: part $part timed out"
    elif (( rc == 255 )); then
        echo "FAIL: the ssh connection to the guest failed during part $part"
    fi
    (( rc == 0 )) && grep -qx "PART-RESULT $part PASS" "$output"
}

run_substitutes() {
    [ -n "$publish_pid" ] || { echo "FAIL: no substitute server"; return 1; }
    guest_part substitutes "$1" \
        SUBST_URL="http://10.0.2.2:$PUBLISH_PORT" ITEM_NAME="$ITEM_NAME" \
        ITEM_HEX="$ITEM_HEX" ITEM_PATH="$ITEM_PATH" ITEM_TEXT="$ITEM_TEXT"
}

run_package() {
    local part=$1 free CLOSURE_BYTES="${input_bytes[$1]:-}" label=$PACKAGE
    if [[ $part == packages ]]; then label="${PACKAGES[*]}"; fi
    if [ -z "$CLOSURE_BYTES" ]; then
        echo "FAIL: this host could not get the inputs of $label (see above)"
        return 1
    fi
    free="$(guest 120 df -P -k /gnu/store < /dev/null | awk 'NR==2 {print $4}')"
    echo "# inputs of $label: $CLOSURE_BYTES bytes; free in the guest store: ${free:-unknown} KiB"
    # the build itself needs room too
    if [ -z "$free" ] || (( free * 1024 < CLOSURE_BYTES + CLOSURE_BYTES / 4 + 524288000 )); then
        echo "FAIL: the inputs of $label do not fit in the guest"
        return 1
    fi
    # the archive is signed with this host's key
    local key="${GUIX_HOST_SIGNING_KEY:-/etc/guix/signing-key.pub}"
    if [ ! -r "$key" ] || ! guest 300 "guix archive --authorize" < "$key"; then
        echo "FAIL: could not authorize this host's archive key in the guest"
        return 1
    fi
    # shellcheck disable=SC2046
    if ! "$GUIX" archive --export $(cat "$work/$part.closure") |
        guest "${HASKELL_IMPORT_SSH_TIMEOUT:-7200}" "guix archive --import" > "$work/import.log" 2>&1; then
        tail -n 20 "$work/import.log"
        echo "FAIL: could not deliver the inputs of $label to the guest"
        return 1
    fi
    tail -n 3 "$work/import.log"
    if [[ $part == packages ]]; then
        sed -n 's/^TARGET //p' "$work/$part.log.inputs" |
            guest 60 "cat > $GUEST_BASE/targets" || return 1
        guest_part packages "$2" BATCH_COUNT="${#PACKAGES[@]}"
    else
        guest_part package "$2" PACKAGE="$PACKAGE" HOST_DRV="$(sed -n 's/^PACKAGE_DRV=//p' "$work/$part.log.inputs")"
    fi
}

# Refuse a port that another guest uses before the image is built.
if ps -eo args | grep -E 'qemu-system.*hostfwd=[^ ]*:'"$GUIX_SSH_PORT"'-' | grep -v grep; then
    echo "haskell-daemon-use-check: port $GUIX_SSH_PORT is in use" >&2
    exit 1
fi

nonce="$(date +%s)-$$"
GUEST_BASE=/tmp/hs-use-$nonce
echo "# parts: $PARTS; nonce $nonce; GUIX_CPUS=$GUIX_CPUS GUIX_MEMORY=$GUIX_MEMORY $GUIX_IMAGE_OPTS"
for part in $PARTS; do
    case "$part" in
        substitutes) serve_item "$nonce" || echo "# the substitute server could not be set up" ;;
        package) collect_inputs package "$PACKAGE" || echo "# the inputs of $PACKAGE could not be collected" ;;
        packages) collect_inputs packages "${PACKAGES[@]}" || echo "# could not collect batch inputs" ;;
        gc|restart|slots|wal) ;;
        *) echo "haskell-daemon-use-check: unknown part $part" >&2; exit 2 ;;
    esac
done

guix_vm image || exit 1
boot || { echo "FAIL: could not boot the guest and copy the gate into it"; exit 1; }

total_started=$SECONDS
package_run=0
for part in $PARTS; do
    echo "# ===== part $part ====="
    part_started=$SECONDS
    # Both source tests can request hello. Never reuse a previous output.
    if [[ $part == package || $part == packages ]]; then
        if ((package_run)); then stop_guest; fi
        package_run=1
    fi
    if ! ensure_guest; then
        echo "FAIL: no guest for part $part"
        RESULT[$part]=FAIL
    elif case "$part" in
            substitutes) run_substitutes "$nonce-s" ;;
            package|packages) run_package "$part" "$nonce-$part" ;;
            *) guest_part "$part" "$nonce-$part" ;;
        esac; then
        RESULT[$part]=PASS
    else
        RESULT[$part]=FAIL
    fi
    echo "PART-SECONDS $part $((SECONDS - part_started))"
done

stop_guest
echo "# ===== result ====="
for part in $PARTS; do
    echo "PART $part: ${RESULT[$part]:-FAIL}"
    [ "${RESULT[$part]:-FAIL}" = PASS ] || status=1
done
if [ "$status" = 0 ]; then
    echo "GATE-RESULT PASS"
else
    echo "GATE-RESULT FAIL"
fi
echo "GATE-SECONDS $((SECONDS - total_started))"
exit "$status"
