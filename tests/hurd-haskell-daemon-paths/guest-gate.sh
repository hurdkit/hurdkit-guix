#!/usr/bin/env bash
# In-guest half of scripts/haskell_daemon_paths_check.sh.  Runs as root in
# the guest against its running guix-daemon service (the Haskell daemon of
# guix/hurd64-haskell-daemon.scm and its Hurdkit direct variant).
#
# Environment: GATE_BASE (directory holding client.scm; /tmp/hs-paths),
# GATE_NONCE (unique per run; names the gate derivations and store paths so
# that no earlier run's outputs can be reused) and GATE_EXPECT_CPUS (the
# vCPUs this boot was given).  Prints PASS:/FAIL: lines and ends with
# GATE-RESULT PASS or GATE-RESULT FAIL.  Exit status 0 only if every check
# passed.
#
# What is exercised through real Guix clients: the daemon's archive signing
# and verification (it spawns `guix authenticate` itself: System.Process
# createProcess from the threaded RTS), export, gc delete and import with
# an authorized key and with an unauthorized one; gc store queries on
# built outputs (two outputs, a dependent derivation that reads its input);
# `guix build --check` on a deterministic and on a non-deterministic
# builder.  A failure that looks like a missing spawn path is reported with
# the daemon's own error text, never worked around.
set -u

GATE_BASE="${GATE_BASE:-/tmp/hs-paths}"
NONCE="${GATE_NONCE:?GATE_NONCE not set}"
EXPECT_CPUS="${GATE_EXPECT_CPUS:-}"
CLIENT="$GATE_BASE/client.scm"
GATE="$GATE_BASE/work-$NONCE"
export PATH="/run/current-system/profile/bin:$PATH"
export GUIX_DAEMON_SOCKET="${GUIX_DAEMON_SOCKET:-/var/guix/daemon-socket/socket}"
# The locale the session came with, printed below.
session_locale="LANG=${LANG-unset} LC_ALL=${LC_ALL-unset} GUIX_LOCPATH=${GUIX_LOCPATH-unset}"
# Run guix in a locale that the guest has.  Without one it prints a hint about
# locales on stderr.  LC_ALL=C does not prevent that: guix then asks for
# C.UTF-8 itself and prints the same hint where C.UTF-8 cannot be loaded.
export GUIX_LOCPATH="${GUIX_LOCPATH:-/run/current-system/locale}"
export LC_ALL=en_US.utf8
status=0

mkdir -p "$GATE/home"
chmod 1777 "$GATE"
fail() { echo "FAIL: $*"; status=1; }
pass() { echo "PASS: $*"; }
section() { echo "# --- $* ---"; }

# client COMMAND ARGS...: one Guix client process against the guest daemon.
client() {
    HOME="$GATE/home" GUILE_AUTO_COMPILE=0 guix repl -q -- "$CLIENT" "$@"
}

# field NAME FILE: the first NAME=value value in FILE.
field() {
    sed -n "s/^$1=//p" "$2" | head -n 1
}

# grep_field NAME FILE: like field, but the value of "NAME ..." on a line.
ask() {
    client ask > "$1" 2>&1
}

# state PATH: client state into $GATE/state.txt; echoes the STATE line.
state() {
    client state "$1" > "$GATE/state.txt" 2>&1
    cat "$GATE/state.txt"
}

section "guest environment (Hurdkit kernel and Hurd)"
uname -a
echo "session locale: $session_locale"
proc_server="$(readlink -f /hurd/proc 2>/dev/null || true)"
echo "proc server: $proc_server"
case "$proc_server" in
    *hurd-hurdkit*) pass "servers are hurd-hurdkit" ;;
    *) fail "servers are not hurd-hurdkit ($proc_server)" ;;
esac
cpus="$(nproc)"
echo "cpus: $cpus"
if [ -n "$EXPECT_CPUS" ] && [ "$cpus" = "$EXPECT_CPUS" ]; then
    pass "guest reports $cpus cpus (expected $EXPECT_CPUS)"
else
    fail "guest reports $cpus cpus; expected ${EXPECT_CPUS:-the kernel count}"
fi

section "service identity and capability evidence"
# The service is socket-activated: the first connection starts it.  One
# client contact here, so that its status below is the running service's.
client ask > "$GATE/ask-wake.txt" 2>&1 || true
status_out="$(herd status guix-daemon 2>&1)" || fail "herd status guix-daemon failed"
echo "$status_out"
start_svc="$(grep -o 'running since [^ (]*' <<<"$status_out")"
[ -n "$start_svc" ] || fail "guix-daemon is not running"
svc_cmd="$(sed -n 's/^  Command: \([^ ]*\).*/\1/p' <<<"$status_out")"
echo "service program: $svc_cmd"
if [ -n "$svc_cmd" ] && [ -x "$svc_cmd" ]; then
    pass "service program exists"
else
    fail "service program is missing ($svc_cmd)"
fi
source "$GATE_BASE/service.sh" || exit 1
resolved=$(readlink -f "$svc_cmd")
report_pid=$(field DAEMON_PID "$GATE/ask-wake.txt")
cmdline=/dev/null
if [[ $resolved == "$svc_cmd" && $report_pid =~ ^[0-9]+$ ]]; then
    cmdline=/proc/$report_pid/cmdline
fi
if bin=$(daemon_binary "$svc_cmd" "$resolved" "$GATE_GOONIX" < "$cmdline") && [[ -x $bin ]]; then
    pass "service runs the pinned Haskell daemon ($bin)"
else
    fail "cannot verify Haskell daemon $GATE_GOONIX for $svc_cmd (pid $report_pid)"
    echo "GATE-RESULT FAIL"
    exit 1
fi
version_line="$(timeout 60 "$bin" --version 2>&1 | head -n 1)"
echo "daemon --version: $version_line"
case "$version_line" in
    "guix-daemon (GNU Guix) 0"*) pass "service program answers --version as the Haskell daemon" ;;
    *) fail "service program did not answer as the Haskell daemon: $version_line" ;;
esac
# Capability evidence: the baked options of the binary which the service runs
# ask for the online processors, with -N or, up to a limit, with -maxN, and not
# for a fixed number.  +RTS --info names the options, and +RTS -s the number
# which they come to in this guest.
info_line="$(timeout 60 "$bin" --version +RTS --info -RTS 2>&1 | grep -F 'Flag -with-rtsopts' || true)"
echo "rts flag: $info_line"
case "$info_line" in
    *-N[0-9]*) fail "baked RTS flags ask for a fixed number of capabilities: $info_line" ;;
    *-N* | *-maxN[1-9]*) pass "baked RTS flags ask for the online processors (-N or -maxN)" ;;
    *) fail "baked RTS flags name neither -N nor -maxN: $info_line" ;;
esac
cap_limit="$(sed -n 's/.*-maxN\([0-9][0-9]*\).*/\1/p' <<<"$info_line")"
expect_caps="$EXPECT_CPUS"
if [ -n "$cap_limit" ] && [ -n "$expect_caps" ] && [ "$expect_caps" -gt "$cap_limit" ]; then
    expect_caps="$cap_limit"
fi
tasks_line="$(timeout 60 "$bin" --version +RTS -s -RTS 2>&1 | grep -E '^ *TASKS:' || true)"
echo "rts tasks: $tasks_line"
resolved_n="$(sed -n 's/.*using -N\([0-9][0-9]*\)).*/\1/p' <<<"$tasks_line")"
echo "capabilities (of the same binary, started here): ${resolved_n:-unknown}"
if [ -n "$expect_caps" ] && [ "$resolved_n" = "$expect_caps" ]; then
    pass "the Haskell daemon binary takes $resolved_n capabilities on the guest's $EXPECT_CPUS cpus"
else
    fail "the Haskell daemon binary takes '${resolved_n:-unknown}' capabilities, expected $expect_caps"
fi
if ask "$GATE/ask-idle.txt"; then
    cat "$GATE/ask-idle.txt"
    daemon_pid="$(field DAEMON_PID "$GATE/ask-idle.txt")"
    if [ -n "$daemon_pid" ]; then
        pass "daemon reports its pid ($daemon_pid) through operation 85"
    else
        fail "no daemon pid in the session report"
    fi
else
    fail "the daemon did not report its sessions: $(tr '\n' ' ' < "$GATE/ask-idle.txt")"
fi
daemon_pid="${daemon_pid:-}"
threads="$(sed -n 's/^Threads:[[:space:]]*//p' "/proc/$daemon_pid/status" 2>/dev/null || true)"
if [ -n "$threads" ]; then
    echo "daemon /proc/$daemon_pid/status Threads: $threads"
    if [ -n "$resolved_n" ] && [ "$threads" -ge "$((resolved_n + 1))" ]; then
        pass "the running daemon task has $threads threads for $resolved_n capability(-ies)"
    else
        fail "the running daemon task reports $threads threads, too few for $resolved_n capabilities"
    fi
else
    echo "note: /proc/$daemon_pid/status not readable (the Hurd's procfs listed no directory for the daemon); capability evidence is the binary's own RTS report above"
fi

section "gate derivations"
# guix writes messages of its own beside the client's assignments: only the
# assignment lines of its standard output are sourced.
if client setup "$GATE" "$NONCE" > "$GATE/setup.out" 2> "$GATE/setup.err"; then
    grep -E "^(GATE|DRV|OUT)_[A-Z_]+='[^']*'\$" "$GATE/setup.out" > "$GATE/drvs.sh"
    cat "$GATE/setup.err" "$GATE/drvs.sh"
    # shellcheck disable=SC1091
    . "$GATE/drvs.sh"
else
    cat "$GATE/setup.out" "$GATE/setup.err"
    fail "could not create the gate derivations"
fi
for v in DRV_TWO OUT_TWO OUT_TWO_DOC DRV_DEP OUT_DEP DRV_DET OUT_DET DRV_NONDET OUT_NONDET DRV_ARCH OUT_ARCH; do
    eval "val=\${$v:-}"
    [ -n "$val" ] || fail "gate setup did not set $v"
done

section "archive key, export, delete and import"
# The guest's own archive key: the service's activation generates one at
# boot when it is missing; generate it here if it is not there, RSA-4096.
# No elliptic-curve keys anywhere in this gate, the guest's own included.
if [ -s /etc/guix/signing-key.sec ] && [ -s /etc/guix/signing-key.pub ]; then
    pass "the guest's archive key pair exists under /etc/guix"
    ls -l /etc/guix/signing-key.sec /etc/guix/signing-key.pub
else
    echo "note: no key pair under /etc/guix; generating an RSA-4096 one with guix archive --generate-key"
    if timeout 300 guix archive --generate-key='(genkey (rsa (nbits 4:4096)))' > "$GATE/genkey.log" 2>&1; then
        cat "$GATE/genkey.log"
        if [ -s /etc/guix/signing-key.sec ] && [ -s /etc/guix/signing-key.pub ]; then
            pass "guix archive --generate-key created the key pair"
        else
            fail "guix archive --generate-key exited 0 but left no key pair"
        fi
    else
        cat "$GATE/genkey.log"
        fail "guix archive --generate-key failed (exit $?)"
    fi
fi
# The kind of key the guest's own pair is: printed as a note, not a verdict
# (the guest's key comes from its declaration's activation).
if grep -q '(rsa' /etc/guix/signing-key.pub 2>/dev/null; then
    echo "note: the guest's own signing-key.pub is an rsa key"
elif grep -q '(ecc' /etc/guix/signing-key.pub 2>/dev/null; then
    echo "note: the guest's own signing-key.pub is an ecc key (the Ed25519 default of guix archive --generate-key)"
else
    echo "note: the guest's own signing-key.pub is neither rsa nor ecc: $(head -c 80 /etc/guix/signing-key.pub 2>/dev/null | tr '\n' ' ')"
fi
if timeout 120 guix archive --authorize < /etc/guix/signing-key.pub > "$GATE/authorize.log" 2>&1; then
    cat "$GATE/authorize.log"
    pass "the guest's own archive key is authorized in the guest ACL"
else
    cat "$GATE/authorize.log"
    fail "guix archive --authorize failed (exit $?)"
fi

# Build the archive source path through the daemon.
if client build "$DRV_ARCH" > "$GATE/arch-build.log" 2>&1; then
    cat "$GATE/arch-build.log"
    pass "the daemon built the archive source derivation"
else
    cat "$GATE/arch-build.log"
    fail "the daemon did not build $DRV_ARCH"
fi
arch_expected="arch-$NONCE"
state "$OUT_ARCH"
if grep -q "^STATE path=$OUT_ARCH valid=yes text=$arch_expected|\$" "$GATE/state.txt"; then
    pass "archive source output is valid with the expected content"
else
    fail "archive source output is not valid with the expected content"
fi

# Export: the daemon signs, which spawns `guix authenticate` from its own
# process (System.Process createProcess on the threaded RTS).
if HOME="$GATE/home" GUILE_AUTO_COMPILE=0 timeout 240 guix archive --export "$OUT_ARCH" > "$GATE/arch.nar" 2> "$GATE/export.err"; then
    export_rc=0
else
    export_rc=$?
fi
cat "$GATE/export.err"
if [ "$export_rc" = 0 ] && [ -s "$GATE/arch.nar" ]; then
    pass "guix archive --export signed the path through the daemon's authenticate helper ($(wc -c < "$GATE/arch.nar") bytes)"
else
    fail "guix archive --export failed (exit $export_rc); the daemon's own error is above"
fi

# Delete the path with gc -D, then import it back with the key authorized.
if [ "$export_rc" = 0 ]; then
    if timeout 120 guix gc -D "$OUT_ARCH" > "$GATE/gc-delete.log" 2>&1; then
        cat "$GATE/gc-delete.log"
        pass "guix gc -D deleted the archive source path"
    else
        cat "$GATE/gc-delete.log"
        fail "guix gc -D failed (exit $?)"
    fi
    state "$OUT_ARCH"
    if grep -q "^STATE path=$OUT_ARCH valid=no " "$GATE/state.txt"; then
        pass "the deleted path is no longer valid"
    else
        fail "the deleted path is still valid"
    fi
    if [ ! -e "$OUT_ARCH" ]; then
        pass "the deleted path is gone from the store directory"
    else
        fail "the deleted path is still on disk"
    fi
    if timeout 240 guix archive --import < "$GATE/arch.nar" > "$GATE/import.log" 2>&1; then
        cat "$GATE/import.log"
        pass "guix archive --import re-imported the archive signed by the authorized key"
    else
        cat "$GATE/import.log"
        fail "guix archive --import of the authorized archive failed (exit $?)"
    fi
    state "$OUT_ARCH"
    if grep -q "^STATE path=$OUT_ARCH valid=yes text=$arch_expected|\$" "$GATE/state.txt"; then
        pass "the imported path is valid with identical content"
    else
        fail "the imported path is not valid with identical content"
    fi
else
    fail "skipped delete and re-import: the export failed above"
fi

# An archive signed by a key that is not in the ACL: must be refused with
# the authorization error, and the daemon must still serve.
if client unauth-archive "$GATE/unauth.nar" "$NONCE" > "$GATE/unauth.log" 2>&1; then
    cat "$GATE/unauth.log"
    unauth_path="$(sed -n 's/^UNAUTH-ARCHIVE path=\([^ ]*\) .*/\1/p' "$GATE/unauth.log" | head -n 1)"
    echo "unauthorized archive path: $unauth_path"
    if timeout 240 guix archive --import < "$GATE/unauth.nar" > "$GATE/unauth-import.log" 2>&1; then
        cat "$GATE/unauth-import.log"
        fail "an archive signed by an unauthorized key was accepted"
    else
        rc=$?
        cat "$GATE/unauth-import.log"
        if grep -q 'unauthorized public key' "$GATE/unauth-import.log"; then
            pass "the unauthorized archive was refused with the authorization error (exit $rc)"
        else
            fail "the unauthorized archive was refused, but not with the authorization error (exit $rc)"
        fi
    fi
    state "$unauth_path"
    if grep -q "^STATE path=$unauth_path valid=no " "$GATE/state.txt"; then
        pass "the refused archive's path is not in the store"
    else
        fail "the refused archive's path is valid"
    fi
else
    cat "$GATE/unauth.log"
    fail "could not build the unauthorized-key archive fixture"
fi
if ask "$GATE/ask-after-unauth.txt"; then
    after_pid="$(field DAEMON_PID "$GATE/ask-after-unauth.txt")"
    if [ -n "$daemon_pid" ] && [ "$after_pid" = "$daemon_pid" ]; then
        pass "the daemon still serves the next request (pid $after_pid)"
    else
        fail "daemon pid changed: $daemon_pid -> $after_pid"
    fi
else
    fail "the daemon did not answer after the refused import"
fi

section "store queries on built outputs: two outputs, a dependent derivation"
if client build "$DRV_TWO" > "$GATE/two.log" 2>&1; then
    cat "$GATE/two.log"
    pass "the daemon built the two-output derivation"
else
    cat "$GATE/two.log"
    fail "the daemon did not build $DRV_TWO"
fi
state "$OUT_TWO"
if grep -q "^STATE path=$OUT_TWO valid=yes text=first-$NONCE|\$" "$GATE/state.txt"; then
    pass "output out is valid with the expected content"
else
    fail "output out is not valid with the expected content"
fi
state "$OUT_TWO_DOC"
if grep -q "^STATE path=$OUT_TWO_DOC valid=yes text=doc-$NONCE|\$" "$GATE/state.txt"; then
    pass "output doc is valid with the expected content"
else
    fail "output doc is not valid with the expected content"
fi
if client build "$DRV_DEP" > "$GATE/dep.log" 2>&1; then
    cat "$GATE/dep.log"
    pass "the daemon built the dependent derivation"
else
    cat "$GATE/dep.log"
    fail "the daemon did not build $DRV_DEP"
fi
state "$OUT_DEP"
if grep -q "^STATE path=$OUT_DEP valid=yes text=first-$NONCE|$OUT_TWO|\$" "$GATE/state.txt"; then
    pass "the dependent output holds its input's content and path"
else
    fail "the dependent output does not hold its input's content and path"
fi

# gc --references OUT_DEP: the input output it reads.
timeout 120 guix gc --references "$OUT_DEP" > "$GATE/refs-dep.txt" 2>&1 || fail "guix gc --references failed"
cat "$GATE/refs-dep.txt"
if grep -qxF "$OUT_TWO" "$GATE/refs-dep.txt"; then
    pass "gc --references of the dependent output names its input output"
else
    fail "gc --references of the dependent output does not name $OUT_TWO"
fi
timeout 120 guix gc --references "$OUT_TWO" > "$GATE/refs-two.txt" 2>&1 || fail "guix gc --references failed"
cat "$GATE/refs-two.txt"
if grep -qxF "$OUT_DEP" "$GATE/refs-two.txt"; then
    fail "gc --references of the input output names its dependent"
else
    pass "gc --references of the input output does not name the dependent"
fi

# gc --referrers OUT_TWO: the dependent output that mentions it.
timeout 120 guix gc --referrers "$OUT_TWO" > "$GATE/referrers-two.txt" 2>&1 || fail "guix gc --referrers failed"
cat "$GATE/referrers-two.txt"
if grep -qxF "$OUT_DEP" "$GATE/referrers-two.txt"; then
    pass "gc --referrers of the input output names the dependent output"
else
    fail "gc --referrers of the input output does not name $OUT_DEP"
fi

# gc --derivers: each built output's own derivation.
timeout 120 guix gc --derivers "$OUT_TWO" > "$GATE/derivers-two.txt" 2>&1 || fail "guix gc --derivers failed"
cat "$GATE/derivers-two.txt"
if grep -qxF "$DRV_TWO" "$GATE/derivers-two.txt"; then
    pass "gc --derivers of the two-output derivation's output names its derivation"
else
    fail "gc --derivers does not name $DRV_TWO"
fi
timeout 120 guix gc --derivers "$OUT_DEP" > "$GATE/derivers-dep.txt" 2>&1 || fail "guix gc --derivers failed"
cat "$GATE/derivers-dep.txt"
if grep -qxF "$DRV_DEP" "$GATE/derivers-dep.txt"; then
    pass "gc --derivers of the dependent output names its derivation"
else
    fail "gc --derivers does not name $DRV_DEP"
fi

# gc --verify=contents over the whole store: every valid path's NAR
# re-hashed against the database.
if timeout 900 guix gc --verify=contents > "$GATE/verify.log" 2>&1; then
    cat "$GATE/verify.log"
    pass "gc --verify=contents reported no corruption"
else
    cat "$GATE/verify.log"
    fail "gc --verify=contents reported an error (exit $?)"
fi

section "guix build --check: deterministic and non-deterministic"
if client build "$DRV_DET" > "$GATE/det.log" 2>&1; then
    cat "$GATE/det.log"
    pass "the daemon built the deterministic derivation"
else
    cat "$GATE/det.log"
    fail "the daemon did not build $DRV_DET"
fi
det_text="$(sed -n 's/^STATE .* text=//p' <<<"$(state "$OUT_DET")")"
echo "deterministic output text: $det_text"
if HOME="$GATE/home" GUILE_AUTO_COMPILE=0 timeout 300 guix build --check --no-substitutes \
    --substitute-urls="" "$DRV_DET" > "$GATE/check-det.log" 2>&1; then
    cat "$GATE/check-det.log"
    pass "guix build --check passed on the deterministic derivation"
else
    cat "$GATE/check-det.log"
    fail "guix build --check failed on the deterministic derivation (exit $?)"
fi
state "$OUT_DET"
if [ "$(sed -n 's/^STATE .* text=//p' "$GATE/state.txt")" = "$det_text" ]; then
    pass "the deterministic output is unchanged after the check"
else
    fail "the deterministic output changed after the check"
fi

if client build "$DRV_NONDET" > "$GATE/nondet.log" 2>&1; then
    cat "$GATE/nondet.log"
    pass "the daemon built the non-deterministic derivation"
else
    cat "$GATE/nondet.log"
    fail "the daemon did not build $DRV_NONDET"
fi
nondet_text="$(sed -n 's/^STATE .* text=//p' <<<"$(state "$OUT_NONDET")")"
echo "non-deterministic output text: $nondet_text"
if HOME="$GATE/home" GUILE_AUTO_COMPILE=0 timeout 300 guix build --check --no-substitutes \
    --substitute-urls="" "$DRV_NONDET" > "$GATE/check-nondet.log" 2>&1; then
    rc=0
else
    rc=$?
fi
cat "$GATE/check-nondet.log"
if [ "$rc" != 0 ] && grep -q 'differs' "$GATE/check-nondet.log"; then
    pass "guix build --check failed on the non-deterministic derivation with the differs error (exit $rc)"
else
    fail "guix build --check on the non-deterministic derivation: exit $rc, message above"
fi
state "$OUT_NONDET"
if [ "$(sed -n 's/^STATE .* text=//p' "$GATE/state.txt")" = "$nondet_text" ]; then
    pass "the non-deterministic output still holds the value of its first build"
else
    fail "the non-deterministic output changed"
fi
if grep -q "^STATE path=$OUT_NONDET valid=yes " "$GATE/state.txt"; then
    pass "the non-deterministic output is still valid"
else
    fail "the non-deterministic output is no longer valid"
fi
if [ ! -e "$OUT_NONDET-check" ]; then
    pass "no check output was left beside the non-deterministic output"
else
    fail "a check output $OUT_NONDET-check was left behind"
fi

section "the same daemon process survived; the store still answers"
if ask "$GATE/ask-end.txt"; then
    cat "$GATE/ask-end.txt"
    end_pid="$(field DAEMON_PID "$GATE/ask-end.txt")"
    end_sessions="$(field SESSIONS "$GATE/ask-end.txt")"
    if [ -n "$daemon_pid" ] && [ "$end_pid" = "$daemon_pid" ]; then
        pass "same daemon process at the end (pid $end_pid)"
    else
        fail "daemon pid changed: $daemon_pid -> $end_pid"
    fi
    if [ "$end_sessions" = 0 ]; then
        pass "no client sessions left at the end"
    else
        fail "sessions left at the end: $end_sessions"
    fi
else
    fail "the daemon did not answer at the end: $(tr '\n' ' ' < "$GATE/ask-end.txt")"
fi
status_out_end="$(herd status guix-daemon 2>&1)"
start_after="$(grep -o 'running since [^ (]*' <<<"$status_out_end")"
if [ -n "$start_svc" ] && [ "$start_after" = "$start_svc" ]; then
    pass "guix-daemon service kept its start time ($start_after)"
else
    fail "guix-daemon restarted: '$start_svc' -> '$start_after'"
fi
if timeout 120 guix gc --list-live > "$GATE/live.txt" 2>&1 && grep -q '^/gnu/store/' "$GATE/live.txt"; then
    pass "guix gc --list-live answers ($(wc -l < "$GATE/live.txt") live paths)"
else
    fail "guix gc --list-live failed"
fi

if [ "$status" = 0 ]; then
    echo "GATE-RESULT PASS"
else
    echo "GATE-RESULT FAIL"
fi
exit "$status"
