#!/usr/bin/env bash
# Guest side: run the concurrency gate, then inspect the build directories
# its cleanup failed to remove.  Both guest files come from the committed
# fixture directories; no scratch path is a guest dependency.
set -u
GATE_BASE="${GATE_BASE:-/tmp/hs-cleanup}"
export GATE_NONCE="${GATE_NONCE:?GATE_NONCE not set}"
export PATH="/run/current-system/profile/bin:$PATH"
export GUIX_DAEMON_SOCKET="${GUIX_DAEMON_SOCKET:-/var/guix/daemon-socket/socket}"
# As in guest-gate.sh: a locale the guest has, for the guix calls below.
export GUIX_LOCPATH="${GUIX_LOCPATH:-/run/current-system/locale}"
export LC_ALL=en_US.utf8

# Prove the transport before any client work.  A missing guest file is a
# diagnostic setup failure, never a daemon build result.
for file in client.scm guest-gate.sh guest-postmortem.sh; do
    if [ ! -f "$GATE_BASE/$file" ]; then
        printf 'SETUP-FAIL missing %s/%s\n' "$GATE_BASE" "$file"
        exit 127
    fi
    printf 'GUEST-FILE %s/%s\n' "$GATE_BASE" "$file"
done
# The gate has no network in its builders; keep this shell's job control off
# so that a noninteractive SSH command cannot inherit monitor-mode SIGINT.
set +m

printf '%s\n' '# --- concurrency gate ---'
timeout 1500 bash "$GATE_BASE/guest-gate.sh"
gate_rc=$?
printf 'GATE-RC=%s\n' "$gate_rc"

printf '%s\n' '# --- post-mortem: daemon errors and one failing build log ---'
grep -E 'removeDirectory|goonix-build|build-failed|builder failed' \
    /var/log/guix-daemon.log 2>&1 || true
log="$(find /var/log/guix/drvs -type f -name '*hs-gate-*.drv.gz' 2>/dev/null | head -n 1)"
if [ -n "$log" ]; then
    printf 'FAILING-BUILD-LOG %s\n' "$log"
    zcat "$log" 2>&1 || true
else
    printf '%s\n' 'FAILING-BUILD-LOG none found'
fi

printf '%s\n' '# --- leftover build directories ---'
printf '%s\n' 'ROOT /var/guix/build:'
stat -c 'STAT %n type=%F mode=%a owner=%u:%g inode=%i' /var/guix/build 2>&1 || true
showtrans /var/guix/build 2>&1 || true
showtrans -p /var/guix/build 2>&1 || true
fsysopts /var/guix/build 2>&1 || true

# Bash's nullglob only controls this enumeration; no builder depends on it.
shopt -s nullglob
leftovers=(/var/guix/build/goonix-build-*)
printf 'LEFTOVER-COUNT=%s\n' "${#leftovers[@]}"
for d in "${leftovers[@]}"; do
    printf 'LEFTOVER %s\n' "$d"
    ls -laR "$d" 2>&1
    find "$d" -print 2>&1
    while IFS= read -r node; do
        printf 'NODE %s\n' "$node"
        stat -c 'STAT %n type=%F mode=%a owner=%u:%g inode=%i' "$node" 2>&1 || true
        printf 'ACTIVE-TRANSLATOR '
        showtrans "$node" 2>&1 || true
        printf 'PASSIVE-TRANSLATOR '
        showtrans -p "$node" 2>&1 || true
        printf 'FSYSOPTS '
        fsysopts "$node" 2>&1 || true
    done < <(find "$d" -print 2>/dev/null)
done

printf '%s\n' '# --- copy-free rm -rf attempt and exact errno ---'
for d in "${leftovers[@]}"; do
    printf 'RM-RF-ATTEMPT %s\n' "$d"
    rm -rf "$d"
    rm_rc=$?
    printf 'RM-RF-RC=%s\n' "$rm_rc"
    if [ -e "$d" ]; then
        stat -c 'REMAINS %n type=%F mode=%a owner=%u:%g inode=%i' "$d" 2>&1 || true
    fi
done

printf '%s\n' '# --- daemon and store after the cleanup attempt ---'
herd status guix-daemon 2>&1 || true
guix gc --list-live 2>&1 | tail -n 5 || true
printf 'POSTMORTEM-RC=0\n'
# A diagnostic run is successful only if the actual gate passed.  Inspecting
# leftovers must not turn a failed gate into a successful guest command.
exit "$gate_rc"
