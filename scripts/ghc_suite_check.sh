#!/usr/bin/env bash
# GHC testsuite gate of hurdkit-guix.
#   make ghc-suite-check   -> scripts/ghc_suite_check.sh        (Hurd guest)
#   make ghc-suite-linux   -> scripts/ghc_suite_check.sh linux  (Linux host)
#   scripts/ghc_suite_check.sh build  build compiler, sources and guest image, then exit
#   make ghc-suite-full    GHC_SUITES=all GHC_WAYS=all GHC_GROUP_TIMEOUT=43200
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIX="$ROOT/tests/hurd-ghc-suite"
GUIX="${GUIX:-guix}"
PY="${GHC_SUITE_PYTHON:-$(command -v python3)}"
export GUILE_AUTO_COMPILE=0

BUILD_ONLY=0
case "${1:-}" in
    ""|hurd) MODE=hurd ;;
    linux)   MODE=linux ;;
    build)   MODE=hurd; BUILD_ONLY=1 ;;
    *) echo "usage: ghc_suite_check.sh [hurd|linux|build]" >&2; exit 2 ;;
esac

ALL_SUITES="concurrent stm rts ffi base"
SUITES="${GHC_SUITES:-$ALL_SUITES}"
[ "$SUITES" = all ] && SUITES=$ALL_SUITES
for g in $SUITES; do
    case " $ALL_SUITES " in *" $g "*) ;; *)
        echo "ghc-suite: unknown suite $g (known: $ALL_SUITES)" >&2; exit 2 ;;
    esac
done
WAYS="${GHC_WAYS:-normal threaded1}"
ONLY="${GHC_ONLY:-}"
KNOWN="${GHC_KNOWN_FAILURES:-$FIX/$([ "$MODE" = linux ] && echo linux-known-failures.tsv || echo known-failures.tsv)}"
[ -f "$KNOWN" ] || { echo "ghc-suite: known-failures file missing: $KNOWN" >&2; exit 2; }
RESULTS_PARENT="${GHC_RESULTS_DIR:-$ROOT/img/ghc-suite-results}"
mkdir -p "$RESULTS_PARENT" || exit 2
RUN="$(mktemp -d "$RESULTS_PARENT/run.XXXXXX")" || exit 2

if [ -n "$ONLY" ]; then
    kept=""
    for g in $SUITES; do
        for item in $ONLY; do
            case "$item" in "$g":*) kept="$kept $g"; break ;; esac
        done
    done
    SUITES=$(echo $kept)
    [ -n "$SUITES" ] || { echo "ghc-suite: GHC_ONLY matches no suite in GHC_SUITES" >&2; exit 2; }
fi

# Pure expressions from this checkout's own modules (inputs.scm opens no
# store connection and lowers nothing itself).
inputs="$("$GUIX" repl -q -L "$ROOT/guix/modules" -- "$FIX/inputs.scm" "$MODE")" || exit 2
eval "$inputs"
echo "ghc-suite: building compiler and testsuite sources" >&2
build_pkg() {
    # A package's primary output is its "out" directory (never doc/debug/static).
    "$GUIX" build -L "$ROOT/guix/modules" -e "$1" 2>>"$RUN/guix-build.log" \
        | grep '/' | grep -v -E -- '-(doc|debug|static)$' | tail -n 1
}
GHC_OUT=$(build_pkg "$GHC_PKG") || { tail -n 30 "$RUN/guix-build.log" >&2; exit 2; }
TESTS_OUT=$(build_pkg "$TESTS_PKG") || { tail -n 30 "$RUN/guix-build.log" >&2; exit 2; }
TOOLCHAIN_OUT=$(build_pkg "$TOOLCHAIN_PKG") || { tail -n 30 "$RUN/guix-build.log" >&2; exit 2; }
HEADERS_OUT=$(build_pkg "$HEADERS_PKG") || { tail -n 30 "$RUN/guix-build.log" >&2; exit 2; }
for d in "$GHC_OUT" "$TESTS_OUT" "$TOOLCHAIN_OUT" "$HEADERS_OUT"; do
    [ -d "$d" ] || { echo "ghc-suite: package output missing: $d" >&2; exit 2; }
done
if [ "$MODE" = hurd ]; then XGCC_OUT=$TOOLCHAIN_OUT; else C_TOOLCHAIN_OUT=$TOOLCHAIN_OUT; fi
export TESTS_ROOT="${TESTS_OUT}"
# Host GHC of the same series supplies hpc and hp2ps when a cross compiler has none.
HOST_GHC_OUT=$(build_pkg "$HOST_GHC_PKG") || exit 2
HPC_HOST="$(ls "$GHC_OUT"/bin/*hpc 2>/dev/null | head -n 1)"
[ -n "$HPC_HOST" ] || HPC_HOST="$(ls "$HOST_GHC_OUT"/bin/hpc 2>/dev/null || true)"
HP2PS_HOST="$(ls "$GHC_OUT"/bin/*hp2ps 2>/dev/null | head -n 1)"
[ -n "$HP2PS_HOST" ] || HP2PS_HOST="$(ls "$HOST_GHC_OUT"/bin/hp2ps 2>/dev/null || true)"
export HPC="${HPC:-$HPC_HOST}" HP2PS_ABS="${HP2PS_ABS:-$HP2PS_HOST}"
echo "ghc-suite: mode=$MODE groups=$SUITES ways=$WAYS caps=${GHC_CAPS:-default} results=$RUN"

status=0
started=0
VM_SCRIPT="${GHC_SUITE_VM_SCRIPT:-$ROOT/scripts/guix_vm.sh}"
guix_vm() { bash "$VM_SCRIPT" "$@"; }
SSHOPTS=(-F /dev/null -o IdentitiesOnly=yes -o IdentityAgent=none
         -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
         -o LogLevel=ERROR -o BatchMode=yes -o ConnectTimeout=10)

guest_root() {
    GUIX_SSH_TIMEOUT=${GHC_SUITE_SSH_TIMEOUT:-90} bash "$VM_SCRIPT" ssh root "$@"
}
clean_guest_runs() {
    [ "$MODE" = hurd ] || return 0
    guest_root 'rm -rf "$HOME/ghc-suite-cache" "$HOME"/ghct.* "$HOME/ghc-suite-prof" "$HOME/ghc-suite-left.log" 2>/dev/null || true' >/dev/null 2>&1
}
stop_guest() {
    if [ "$MODE" = hurd ] && ((started)); then
        if [ -n "${RUN:-}" ] && [ -d "$GUIX_DIR" ]; then
            # Keep each boot's serial log under a fresh number; never
            # overwrite the serial log of a guest that had stopped.
            mkdir -p "$RUN/serial-logs"
            for f in "$GUIX_DIR"/serial*.log; do
                [ -f "$f" ] || continue
                n=1
                while [ -e "$RUN/serial-logs/${n}-$(basename "$f")" ]; do
                    n=$((n + 1))
                done
                cp -f "$f" "$RUN/serial-logs/${n}-$(basename "$f")"
            done
        fi
        started=0
        guix_vm stop || status=1
    fi
}
start_guest() {
    local extra=()
    swap_on=0
    if [ "$MODE" = hurd ] && [ "${GHC_SUITE_SWAP:-1}" = 1 ]; then
        if [ ! -f "$GUIX_DIR/swap.qcow2" ]; then
            qemu-img create -q -f qcow2 "$GUIX_DIR/swap.qcow2.tmp" 2G || return 1
            mv -f "$GUIX_DIR/swap.qcow2.tmp" "$GUIX_DIR/swap.qcow2" || return 1
        fi
        swap_on=1
        extra=(-drive "if=none,id=ghcsuite-swap,file=$GUIX_DIR/swap.qcow2,format=qcow2,cache=writeback"
               -device "virtio-blk-pci,drive=ghcsuite-swap,disable-legacy=off,addr=0x7")
    fi
    if guix_vm start -- -global kvm-pit.lost_tick_policy=discard "${extra[@]}"; then
        started=1
        if ((swap_on)); then
            # A fresh raw block device (never a file on ext2) for Mach's default
            # pager, so short memory never pages to a swapless pager.
            guest_root '
                hbase=$(dirname "$(dirname "$(readlink -f /hurd/mach-defpager)")")
                SW="$hbase/sbin/swapon"
                [ -x "$SW" ] || SW=$(command -v swapon)
                [ -n "$SW" ] && [ -x "$SW" ] || exit 1
                "$SW" --no-signature /dev/wd1 || exit 1
                "$SW" -S || exit 1
            ' >> "$RUN/swap-setup.log" 2>&1 || {
                echo "ghc-suite: could not enable guest swap on /dev/wd1" >&2
                return 1
            }
            echo "ghc-suite: guest swap enabled on /dev/wd1"
        fi
        return 0
    fi
    return 1
}
trap stop_guest EXIT

export GHC_SUITE_GUEST_USER=peon
if [ "$MODE" = hurd ]; then
    free_port() { "$PY" -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'; }
    export GUIX_DIR="${GUIX_DIR:-$ROOT/img/guix-ghc-suite}"
    export GUIX_SSH_PORT="${GUIX_SSH_PORT:-$(free_port)}"
    export GUIX_MEMORY="${GUIX_MEMORY:-4096}"
    cpus="${GHC_SUITE_CPUS:-${GUIX_CPUS:-1}}"
    case "$cpus" in
        ''|*[!0-9]*|0) echo "ghc-suite: GHC_SUITE_CPUS must be a positive integer (got '$cpus')" >&2; exit 2 ;;
    esac
    export GUIX_CPUS="$cpus"
    base_os="${GUIX_OS:-$ROOT/guix/hurd64-haskell-direct.scm}"
    case "$base_os" in /*) ;; *) base_os="$ROOT/$base_os" ;; esac
    [ -f "$base_os" ] || { echo "ghc-suite: GUIX_OS not found: $base_os" >&2; exit 2; }
    export GUIX_IMAGE_OPTS="${GUIX_IMAGE_OPTS:---image-size=12G}"
    export GUIX_ROOT_DISK=virtio-blk
    export GUIX_NIC=virtio
    export GUIX_BOOT_TIMEOUT="${GUIX_BOOT_TIMEOUT:-300}"
    # guix/hurd64.scm embeds img/keys/{root,peon}_rsa.pub relative to itself.
    export SSH_KEY_DIR="$ROOT/img/keys"
    mkdir -p "$GUIX_DIR/tmp"

    pset="${GHC_SUITE_PSET_CPUS:-$cpus}"
    # The loaded file shares this module: never name its binding %os or %base.
    cat > "$GUIX_DIR/guest-os.scm" <<SCM
(use-modules (gnu) (hurdkit system base))
(define %ghc-suite-guest-base (load "$base_os"))
(operating-system-on-hurdkit
 (operating-system
  (inherit %ghc-suite-guest-base)
  (kernel-arguments
   (append (operating-system-user-kernel-arguments %ghc-suite-guest-base)
           (list "default_pset_cpus=$pset")))))
SCM
    export GUIX_OS="$GUIX_DIR/guest-os.scm"
    if ((BUILD_ONLY)); then
        guix_vm image || exit 2
        echo "ghc-suite: compiler, sources and guest image built (GUIX_DIR=$GUIX_DIR)" >&2
        exit 0
    fi

    guix_vm image || exit 2
    start_guest || exit 2
    KEYDIR="$SSH_KEY_DIR"

    # Verify the booted kernel line carries default_pset_cpus=; the number of
    # processors belongs to every result of this run.
    boot_cmdline=""
    for _ in 1 2 3; do
        if boot_cmdline=$(guest_root 'cat /proc/cmdline') && [ -n "$boot_cmdline" ]; then
            break
        fi
        sleep 5
    done
    printf '%s\n' "$boot_cmdline" > "$RUN/kernel-cmdline.txt"
    echo "ghc-suite: guest boot line: $boot_cmdline"
    case " $boot_cmdline " in
        *" default_pset_cpus="*) ;;
        *) echo "ghc-suite: guest boot line has no default_pset_cpus=; refusing to run" >&2; exit 2 ;;
    esac
    export GHC_SUITE_GHC="$GHC_OUT/bin/x86_64-pc-gnu-ghc"
    CROSS=1
    export GHC_SUITE_WRAPPER="$FIX/wrapper.sh"
    export GHC_SUITE_GUEST_PORT="$GUIX_SSH_PORT"
    export GHC_SUITE_GUEST_KEY="$KEYDIR/peon_rsa"
    export GHC_SUITE_GUEST_HOST=127.0.0.1
    export GHC_SUITE_WRAPPER_LOG="$RUN/wrapper-errors.log"
    # Outside a Guix build the cross gcc finds GNU Mach and Hurd headers here.
    export CROSS_C_INCLUDE_PATH="$HEADERS_OUT/include${CROSS_C_INCLUDE_PATH:+:$CROSS_C_INCLUDE_PATH}"
    export GHC_TEST_CC="$XGCC_OUT/bin/x86_64-pc-gnu-gcc"
    clean_guest_runs || { echo "ghc-suite: could not clean guest work directory" >&2; exit 2; }
else
    export GHC_SUITE_GHC="$GHC_OUT/bin/ghc"
    CROSS=0
    export C_TOOLCHAIN_OUT
    export CROSS_LINUX_HEADERS="$HEADERS_OUT"
    # Native programs need Guix's libffi and gmp from the compiler's own store
    # references (never a hard-coded store hash).
    llp=""
    for ref in $("$GUIX" gc --references "$GHC_OUT" 2>/dev/null || true); do
        case "$(basename "$ref")" in
            *-libffi-*|*-gmp-*) [ -d "$ref/lib" ] && llp="$ref/lib${llp:+:$llp}" ;;
        esac
    done
    export LD_LIBRARY_PATH="$llp${LD_LIBRARY_PATH:-}"
fi

# Each group runs; if its guest stops answering, open cases of the attempt
# are marked HUNG, the guest is started afresh and the group goes on with
# the cases that had no result yet.  The gate fails on the stop itself.
for group in $SUITES; do
    gdir="$RUN/$group"
    mkdir -p "$gdir"
    for attempt in 1 2 3; do
        adir="$gdir/attempt-$attempt"
        mkdir -p "$adir"
        done_file="$gdir/done.tsv"
        : > "$done_file"
        if [ "$attempt" -gt 1 ]; then
            cat "$gdir"/attempt-*/results.tsv 2>/dev/null | awk -F'\t' \
                '$1 != "start" && $1 != "end" && $1 != "hung" {print}' > "$done_file"
        fi
        export GHC_SUITE_GUEST_FAILMARK="$adir/guest-dead"
        GHC_SUITE_DONE_FILE="$done_file" GHC_KNOWN_FAILURES="$KNOWN" \
            bash "$FIX/run-driver.sh" "$GHC_SUITE_GHC" "$CROSS" "$group" "$adir" \
            < /dev/null > "$adir/runner.log" 2>&1
        rc=$?
        if [ -f "$adir/guest-dead" ]; then
            "$PY" -I - "$adir/results.tsv" <<'PYEOF'
import sys
p = sys.argv[1]
try:
    lines = open(p, encoding='utf-8').read().splitlines()
except OSError:
    sys.exit(0)
done = set()
for l in lines:
    f = l.split('\t')
    if len(f) >= 3 and f[0] not in ('start', 'end'):
        done.add((f[1], f[2]))
out = open(p, 'a', encoding='utf-8')
for l in lines:
    f = l.split('\t')
    if len(f) >= 3 and f[0] == 'start' and (f[1], f[2]) not in done:
        out.write('hung\t%s\t%s\tguest stopped\n' % (f[1], f[2]))
        done.add((f[1], f[2]))
out.close()
PYEOF
            printf 'guest stopped (%s); open cases marked HUNG\n' "$(cat "$adir/guest-dead" 2>/dev/null || echo unreachable)" > "$adir/incomplete"
            echo "ghc-suite: guest stopped in $group (attempt $attempt); rebooting to continue group"
            status=1
            if [ "$MODE" = hurd ]; then
                stop_guest
                start_guest || break
                clean_guest_runs || true
            fi
            continue
        fi
        [ "$rc" -ne 0 ] && [ ! -s "$adir/summary.txt" ] && status=1
        break
    done
    clean_guest_runs || true
done

"$PY" -I "$FIX/compare.py" \
    --known "$KNOWN" --root "$RUN" \
    --groups "$(echo $SUITES | tr ' ' ',')" \
    --ways "$WAYS" --only "$ONLY" \
    --table "$RUN/results-table.tsv" > "$RUN/verdict.txt" 2>&1
crc=$?
cat "$RUN/verdict.txt"
[ "$crc" -ne 0 ] && status=1

stop_guest
echo "ghc-suite: results in $RUN (status $status)"
exit "$status"
