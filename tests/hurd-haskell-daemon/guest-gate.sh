#!/usr/bin/env bash
# In-guest half of scripts/haskell_daemon_check.sh.  Runs as root in the
# guest against its running guix-daemon service (the Haskell daemon of
# guix/hurd64-haskell-daemon.scm and its Hurdkit variant).
#
# Environment: GATE_BASE (directory holding client.scm; /tmp/hs-gate) and
# GATE_NONCE (unique per run; names the gate derivations so that no earlier
# run's outputs can be reused).  Prints PASS:/FAIL: lines and ends with
# GATE-RESULT PASS or GATE-RESULT FAIL.  Exit status 0 only if every check
# passed.
#
# Concurrency here is proven with marker files only, never with timing: a
# builder writes its start marker before it waits for another builder's
# start marker, so two derivations that wait for each other can only finish
# if both builders were started and ran at the same time.  This shows
# LOGICAL overlap of builders on one CPU; a run on this kernel does not
# prove execution on several CPUs.
set -u

GATE_BASE="${GATE_BASE:-/tmp/hs-gate}"
NONCE="${GATE_NONCE:?GATE_NONCE not set}"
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

# Builders run as the daemon's build users and write their start markers
# here; the directory must be writable by them.
mkdir -p "$GATE/home"
chmod 1777 "$GATE"
pid_alive() { kill -0 "$1" 2>/dev/null; }
fail() { echo "FAIL: $*"; status=1; }
pass() { echo "PASS: $*"; }
section() { echo "# --- $* ---"; }

# wait_pid_gone PID SECONDS DESCRIPTION: wait for a process belonging to the
# builder this gate started to end.  Keep polling instead of using `wait`:
# the builder is the daemon's child, not this shell's child.  A pid reported
# by the daemon but already gone is success.
wait_pid_gone() {
    local pid="$1" limit="$2" desc="$3" n=0
    while pid_alive "$pid"; do
        n=$((n + 1))
        if [ "$n" -gt "$limit" ]; then
            fail "timeout waiting for $desc (pid $pid)"
            return 1
        fi
        sleep 1
    done
    return 0
}

# client COMMAND ARGS...: one Guix client process against the guest daemon.
client() {
    HOME="$GATE/home" GUILE_AUTO_COMPILE=0 guix repl -q -- "$CLIENT" "$@"
}

# client_exec COMMAND ARGS...: the same, replacing the shell with the client
# so that a background job's pid is the client process itself: killing that
# pid kills the connection.
client_exec() {
    HOME="$GATE/home" GUILE_AUTO_COMPILE=0 exec guix repl -q -- "$CLIENT" "$@"
}

# wait_any GLOB SECONDS DESCRIPTION: wait until some file matches GLOB.  The
# builders record their start in a file of their own, named with their PID,
# because each build user can create its files in the gate directory but
# not write to another's.
wait_any() {
    local pattern="$1" limit="$2" desc="$3" n=0
    while ! compgen -G "$pattern" >/dev/null 2>&1; do
        n=$((n + 1))
        if [ "$n" -gt "$limit" ]; then
            echo "FAIL: timeout waiting for $desc ($pattern)"
            status=1
            return 1
        fi
        sleep 1
    done
    return 0
}

# finish PID SECONDS DESCRIPTION: wait until the process PID ends; its exit
# status goes to exit_status.  A process still alive at the limit is killed
# and reported as a failure of its own.
exit_status=0
finish() {
    local pid="$1" limit="$2" desc="$3" n=0
    while pid_alive "$pid"; do
        n=$((n + 1))
        if [ "$n" -gt "$limit" ]; then
            echo "FAIL: timeout waiting for $desc to finish (pid $pid)"
            status=1
            kill -9 "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
            exit_status=124
            return
        fi
        sleep 1
    done
    wait "$pid"
    exit_status=$?
}

# ask FILE: ask the daemon for its sessions (operation 85) into FILE.
# Returns the client's status; 0 with SESSIONS= in FILE.
ask() {
    client ask > "$1" 2>&1
}

# field NAME FILE: the first NAME=value value in FILE.
field() {
    sed -n "s/^$1=//p" "$2" | head -n 1
}

# wait_sessions COUNT SECONDS FILE: ask until SESSIONS=COUNT in FILE.
wait_sessions() {
    local want="$1" limit="$2" file="$3" n=0 got
    while :; do
        if ask "$file"; then
            got="$(field SESSIONS "$file")"
            [ "$got" = "$want" ] && return 0
        fi
        n=$((n + 1))
        if [ "$n" -gt "$limit" ]; then
            echo "FAIL: timeout waiting for $want sessions (last ask: $(tr '\n' ' ' < "$file"))"
            status=1
            return 1
        fi
        sleep 1
    done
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
if [ "${cpus:-0}" -ge 2 ]; then
    pass "guest reports $cpus cpus (SMP kernel)"
else
    fail "guest reports $cpus cpus; the SMP kernel needs at least 2"
fi

section "service identity (Haskell daemon)"
# The service is socket-activated: the first connection to the daemon
# socket starts it.  One client contact here, so that its status below is
# the running service's.
client ask > "$GATE/ask-wake.txt" 2>&1 || true
status_out="$(herd status guix-daemon 2>&1)" || fail "herd status guix-daemon failed"
echo "$status_out"
start_before="$(grep -o 'running since [^ (]*' <<<"$status_out")"
[ -n "$start_before" ] || fail "guix-daemon is not running"
svc_cmd="$(sed -n 's/^  Command: \([^ ]*\).*/\1/p' <<<"$status_out")"
echo "service program: $svc_cmd"
if [ -n "$svc_cmd" ] && [ -x "$svc_cmd" ]; then
    pass "service program exists"
else
    fail "service program is missing ($svc_cmd)"
fi
if head -c 2 "$svc_cmd" 2>/dev/null | grep -q '^#!'; then
    if grep -q 'goonix-hurd-haskell-daemon' "$svc_cmd"; then
        pass "service wrapper names the Haskell daemon binary"
    else
        fail "service wrapper at $svc_cmd does not name goonix-hurd-haskell-daemon"
    fi
else
    echo "service program is not a script (no wrapper)"
fi
client_version="$(timeout 60 guix --version 2> "$GATE/client-version.err" |
    sed -n 's/^guix (GNU Guix) //p')"
echo "client version: ${client_version:-none}"
[ -n "$client_version" ] ||
    fail "guix --version printed no version line: $(head -n 1 "$GATE/client-version.err")"
daemon_version_line="$(timeout 60 "$svc_cmd" --version 2>&1 | head -n 1)"
echo "daemon --version: $daemon_version_line"
case "$daemon_version_line" in
    "guix-daemon (GNU Guix) "*) pass "service program answers --version as guix-daemon" ;;
    *) fail "service program did not answer as guix-daemon: $daemon_version_line" ;;
esac
daemon_version="${daemon_version_line#guix-daemon (GNU Guix) }"
if [ -n "$daemon_version" ] && [ -n "$client_version" ] &&
    [ "$daemon_version" != "$client_version" ]; then
    pass "daemon version '$daemon_version' differs from the client's '$client_version' (not the C++ daemon)"
else
    fail "daemon version '$daemon_version' is not shown to differ from the client's '$client_version': this may not be the Haskell daemon (C++ fallback?)"
fi
echo "daemon socket: ${GUIX_DAEMON_SOCKET:-/var/guix/daemon-socket/socket}"

if ask "$GATE/ask-idle.txt"; then
    cat "$GATE/ask-idle.txt"
    idle_pid="$(field DAEMON_PID "$GATE/ask-idle.txt")"
    idle_sessions="$(field SESSIONS "$GATE/ask-idle.txt")"
    if [ -n "$idle_pid" ] && [ "$idle_sessions" = 0 ]; then
        pass "daemon reports its sessions (operation 85): pid $idle_pid, none other connected"
    else
        fail "unexpected session report at rest: $(tr '\n' ' ' < "$GATE/ask-idle.txt")"
    fi
else
    fail "the daemon did not report its sessions: $(tr '\n' ' ' < "$GATE/ask-idle.txt")"
fi
daemon_pid="${idle_pid:-}"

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
for v in DRV_S OUT_S DRV_X OUT_X DRV_Y OUT_Y DRV_F OUT_F DRV_C OUT_C DRV_H OUT_H; do
    eval "val=\${$v:-}"
    [ -n "$val" ] || fail "gate setup did not set $v"
done
if [ "$status" = 0 ]; then
    pass "gate derivations created (nonce $NONCE)"
fi

section "two clients, one derivation"
client build "$DRV_S" > "$GATE/s-a.log" 2>&1 &
pa=$!
wait_any "$GATE/starts-S-*" 120 "builder of S to start" || true
client build "$DRV_S" > "$GATE/s-b.log" 2>&1 &
pb=$!
if wait_sessions 2 60 "$GATE/ask-s.txt"; then
    cat "$GATE/ask-s.txt"
    with_child="$(grep -c 'CHILDREN=1$' "$GATE/ask-s.txt")"
    no_child="$(grep -c 'CHILDREN=0$' "$GATE/ask-s.txt")"
    if [ "$with_child" = 1 ] && [ "$no_child" = 1 ]; then
        pass "while two clients wait on S: one session holds the builder, one waits"
    else
        fail "expected one session with a builder child and one without: $(tr '\n' ' ' < "$GATE/ask-s.txt")"
    fi
    s_child="$(sed -n 's/^CHILD //p' "$GATE/ask-s.txt" | head -n 1)"
    if [ -n "$s_child" ] && pid_alive "$s_child"; then
        pass "the reported builder child pid $s_child is a live process"
    else
        fail "the reported builder child pid '$s_child' is not a live process"
    fi
fi
: > "$GATE/release-S"
finish "$pa" 300 "client A of S"
ra=$exit_status
finish "$pb" 300 "client B of S"
rb=$exit_status
cat "$GATE/s-a.log" "$GATE/s-b.log"
if [ "$ra" = 0 ] && [ "$rb" = 0 ] && \
    grep -q '^BUILD-OK ' "$GATE/s-a.log" && grep -q '^BUILD-OK ' "$GATE/s-b.log"; then
    pass "both clients got S built (exit $ra, $rb)"
else
    fail "the two clients on S: exits $ra, $rb"
fi
starts="$(ls "$GATE"/starts-S-* 2>/dev/null | wc -l)"
if [ "$starts" = 1 ]; then
    pass "S was built once for both clients (one builder start)"
else
    fail "S has $starts builder starts, expected 1: $(ls "$GATE"/starts-S-* 2>/dev/null | tr '\n' ' ')"
fi
client state "$OUT_S" > "$GATE/state-s.txt" 2>&1
cat "$GATE/state-s.txt"
if grep -q "^STATE path=$OUT_S valid=yes text=built-S-$NONCE\$" "$GATE/state-s.txt"; then
    pass "S output is valid with the expected content"
else
    fail "S output is not valid with the expected content"
fi
wait_sessions 0 60 "$GATE/ask-after-s.txt" || true
echo "after S: $(tr '\n' ' ' < "$GATE/ask-after-s.txt")"

section "two clients, two independent derivations (both builders running at once)"
client build "$DRV_X" > "$GATE/x.log" 2>&1 &
px=$!
client build "$DRV_Y" > "$GATE/y.log" 2>&1 &
py=$!
if wait_any "$GATE/starts-X-*" 150 "builder of X to start" && \
   wait_any "$GATE/starts-Y-*" 150 "builder of Y to start (X's builder waits for this)"; then
    pass "both builders started: each saw the other's start marker"
fi
if wait_sessions 2 60 "$GATE/ask-xy.txt"; then
    cat "$GATE/ask-xy.txt"
    both_children="$(grep -c 'CHILDREN=1$' "$GATE/ask-xy.txt")"
    if [ "$both_children" = 2 ]; then
        pass "two sessions, each holding its builder child: X and Y run together"
    else
        fail "expected two sessions with a child each: $(tr '\n' ' ' < "$GATE/ask-xy.txt")"
    fi
fi
: > "$GATE/release-X"
: > "$GATE/release-Y"
finish "$px" 300 "client of X"
rx=$exit_status
finish "$py" 300 "client of Y"
ry=$exit_status
cat "$GATE/x.log" "$GATE/y.log"
if [ "$rx" = 0 ] && [ "$ry" = 0 ] && \
    grep -q '^BUILD-OK ' "$GATE/x.log" && grep -q '^BUILD-OK ' "$GATE/y.log"; then
    pass "both independent clients finished (exit $rx, $ry)"
else
    fail "independent builds: exits $rx, $ry"
fi
for n in X Y; do
    case $n in X) drv=$DRV_X; out=$OUT_X ;; Y) drv=$DRV_Y; out=$OUT_Y ;; esac
    client state "$out" > "$GATE/state-$n.txt" 2>&1
    cat "$GATE/state-$n.txt"
    if grep -q "^STATE path=$out valid=yes text=built-$n-$NONCE\$" "$GATE/state-$n.txt"; then
        pass "$n output is valid with the expected content"
    else
        fail "$n output is not valid with the expected content"
    fi
done
wait_sessions 0 60 "$GATE/ask-after-xy.txt" || true

section "failed build, then retry"
client build "$DRV_F" > "$GATE/f1.log" 2>&1; rf1=$?
cat "$GATE/f1.log"
if [ "$rf1" = 1 ] && grep -q '^BUILD-FAILED ' "$GATE/f1.log"; then
    pass "first F build failed in the daemon (BUILD-FAILED, exit 1)"
else
    fail "first F build: exit $rf1 (expected 1 with BUILD-FAILED)"
fi
if grep -q 'gate deliberate failure of F' "$GATE/f1.log"; then
    pass "the builder's failure message reached the client's log"
else
    echo "note: the builder's own stderr text is not in the client log"
fi
client state "$OUT_F" > "$GATE/state-f1.txt" 2>&1
cat "$GATE/state-f1.txt"
if grep -q "^STATE path=$OUT_F valid=no " "$GATE/state-f1.txt"; then
    pass "failed F has no valid output"
else
    fail "failed F left a valid output"
fi
client build "$DRV_F" > "$GATE/f2.log" 2>&1; rf2=$?
cat "$GATE/f2.log"
client state "$OUT_F" > "$GATE/state-f2.txt" 2>&1
cat "$GATE/state-f2.txt"
if [ "$rf2" = 0 ] && grep -q '^BUILD-OK ' "$GATE/f2.log" && \
    grep -q "^STATE path=$OUT_F valid=yes text=built-F-$NONCE\$" "$GATE/state-f2.txt"; then
    pass "retry of F succeeded with the expected content"
else
    fail "retry of F: exit $rf2"
fi

section "client killed mid-build: builder stops, store and daemon recover"
client_exec build "$DRV_C" > "$GATE/c1.log" 2>&1 &
pc=$!
if wait_any "$GATE/starts-C-*" 120 "builder of C to start"; then
    if wait_sessions 1 60 "$GATE/ask-c.txt"; then
        cat "$GATE/ask-c.txt"
        c_child="$(sed -n 's/^CHILD //p' "$GATE/ask-c.txt" | head -n 1)"
        echo "builder child of C: ${c_child:-none}"
        kill -9 "$pc" 2>/dev/null
        wait "$pc" 2>/dev/null
        if [ -n "$c_child" ]; then
            wait_pid_gone "$c_child" 60 "the builder process of the disconnected client" || true
        else
            fail "no builder child pid was reported for C"
        fi
    else
        kill -9 "$pc" 2>/dev/null
        wait "$pc" 2>/dev/null
    fi
else
    kill -9 "$pc" 2>/dev/null
    wait "$pc" 2>/dev/null
fi
if [ -n "${c_child:-}" ] && ! pid_alive "$c_child"; then
    pass "builder child $c_child ended after its client was killed"
fi
if wait_sessions 0 60 "$GATE/ask-after-c.txt"; then
    pass "no session is left after the killed client"
fi
client state "$OUT_C" > "$GATE/state-c1.txt" 2>&1
cat "$GATE/state-c1.txt"
if grep -q "^STATE path=$OUT_C valid=no " "$GATE/state-c1.txt"; then
    pass "C has no valid output after the cancelled build"
else
    fail "the cancelled build of C left a valid output"
fi
: > "$GATE/release-C"
client build "$DRV_C" > "$GATE/c2.log" 2>&1; rc2=$?
cat "$GATE/c2.log"
client state "$OUT_C" > "$GATE/state-c2.txt" 2>&1
cat "$GATE/state-c2.txt"
if [ "$rc2" = 0 ] && grep -q '^BUILD-OK ' "$GATE/c2.log" && \
    grep -q "^STATE path=$OUT_C valid=yes text=built-C-$NONCE\$" "$GATE/state-c2.txt"; then
    pass "the retry of C after the cancellation succeeded with the expected content"
else
    fail "the retry of C after the cancellation: exit $rc2"
fi

section "guix build through the command-line client"
: > "$GATE/release-H"
if HOME="$GATE/home" GUILE_AUTO_COMPILE=0 timeout 240 guix build --no-substitutes \
    --substitute-urls="" "$DRV_H" > "$GATE/h.log" 2>&1; then
    pass "guix build built H"
else
    fail "guix build H failed: $(tail -n 20 "$GATE/h.log" | tr '\n' ' ')"
fi
cat "$GATE/h.log"
client state "$OUT_H" > "$GATE/state-h.txt" 2>&1
cat "$GATE/state-h.txt"
if grep -q "^STATE path=$OUT_H valid=yes text=built-H-$NONCE\$" "$GATE/state-h.txt"; then
    pass "H output is valid with the expected content"
else
    fail "H output is not valid with the expected content"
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
if [ -n "$start_before" ] && [ "$start_after" = "$start_before" ]; then
    pass "guix-daemon service kept its start time ($start_after)"
else
    fail "guix-daemon restarted: '$start_before' -> '$start_after'"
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
