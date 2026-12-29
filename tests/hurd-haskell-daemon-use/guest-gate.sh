#!/usr/bin/env bash
# In-guest half of scripts/haskell_daemon_use_check.sh.  Runs as root in the
# guest against its running guix-daemon service (the Haskell daemon of
# guix/hurd64-haskell-direct.scm), one part per call:
#
#   guest-gate.sh substitutes | package | packages | gc | restart | slots | wal
#
# Environment: GATE_BASE (directory holding client.scm; /tmp/hs-use),
# GATE_NONCE (unique per run and part; names the gate derivations so that no
# earlier outputs can be reused) and, for the parts that need them:
#   substitutes  SUBST_URL, ITEM_NAME, ITEM_HEX, ITEM_PATH, ITEM_TEXT and
#                the server's public key in GATE_BASE/publish.pub
#   package      PACKAGE (hello); its inputs are already in the store
#   slots, wal   run their own daemon from GATE_SYSTEM_BIN/PATH on private
#                stores and sockets, never touching the guest's service
# GATE_SYSTEM_BIN names the directory of the system's programs.
#
# Prints PASS:/FAIL: lines and ends with "PART-RESULT <part> PASS" or
# "PART-RESULT <part> FAIL".  Exit status 0 only if every check passed.
set -u

PART="${1:?usage: guest-gate.sh substitutes|package|packages|gc|restart|slots|wal}"
GATE_BASE="${GATE_BASE:-/tmp/hs-use}"
NONCE="${GATE_NONCE:?GATE_NONCE not set}"
CLIENT="$GATE_BASE/client.scm"
GATE="$GATE_BASE/work-$NONCE"
export PATH="${GATE_SYSTEM_BIN:-/run/current-system/profile/bin}:$PATH"
export GUIX_DAEMON_SOCKET="${GUIX_DAEMON_SOCKET:-/var/guix/daemon-socket/socket}"
export GUIX_BUILD_OPTIONS=""
status=0

# Builders run as the daemon's build users and write their markers here.
mkdir -p "$GATE/home"
chmod 1777 "$GATE"
fail() { echo "FAIL: $*"; status=1; }
pass() { echo "PASS: $*"; }
note() { echo "NOTE: $*"; }
pid_alive() { kill -0 "$1" 2>/dev/null; }

client() {
    HOME="$GATE/home" GUILE_AUTO_COMPILE=0 guix repl -q -- "$CLIENT" "$@"
}
# the same, replacing the shell: a background job's pid is the client's own
client_exec() {
    HOME="$GATE/home" GUILE_AUTO_COMPILE=0 exec guix repl -q -- "$CLIENT" "$@"
}
# guix, the command, with a time limit: guix_cmd SECONDS ARGS...
guix_cmd() {
    local limit="$1"; shift
    HOME="$GATE/home" GUILE_AUTO_COMPILE=0 timeout "$limit" guix "$@"
}

# load_derivation FILE ARGS...: run "client ARGS" and set the DRV and OUT
# names it gives.  guix may write messages of its own beside them: only the
# assignment lines of the standard output are sourced, from FILE.
load_derivation() {
    local out="$1"; shift
    if client "$@" > "$out.out" 2> "$out.err"; then
        grep -E "^(DRV|OUT)(_[A-Z]+)?='[^']*'\$" "$out.out" > "$out"
        cat "$out.err" "$out"
        if [ "$(grep -c '^DRV' "$out")" = 1 ] && [ "$(grep -c '^OUT' "$out")" = 1 ]; then
            # shellcheck disable=SC1090
            . "$out"
            return 0
        fi
    fi
    cat "$out.out" "$out.err"
    fail "could not create the derivation (client $1)"
    return 1
}

# state PATH FILE: the daemon's validity and the content of PATH
state() {
    client state "$1" > "$2" 2>&1
    cat "$2"
}
# is_state FILE PATH yes|no [TEXT]
is_state() {
    if [ $# -ge 4 ]; then
        grep -qxF "STATE path=$2 valid=$3 text=$4" "$1"
    else
        grep -q "^STATE path=$2 valid=$3 " "$1"
    fi
}

field() {
    sed -n "s/^$1=//p" "$2" | head -n 1
}

# first_file GLOB: the first file of that name, or a failure.  Not compgen: a
# bash built without programmable completion does not have it.
first_file() {
    local f IFS=
    for f in $1; do
        if [ -e "$f" ]; then printf '%s\n' "$f"; return 0; fi
    done
    return 1
}
# wait_file GLOB SECONDS
wait_file() {
    local n=0
    while ! first_file "$1" >/dev/null; do
        n=$((n + 1))
        [ "$n" -le "$2" ] || return 1
        sleep 1
    done
}
# tell PID STEP WHAT: what a builder of hold-builder.sh does next
tell() {
    echo "$3" > "$GATE/do-$NONCE-$1-$2"
}
# answer PID STEP: whether that builder could write ("wrote" or "refused");
# empty when it did not say
answer() {
    local file="$GATE/did-$NONCE-$1-$2" n=0
    while [ ! -s "$file" ]; do
        n=$((n + 1))
        [ "$n" -le 180 ] || return 1
        sleep 1
    done
    cat "$file"
}
# wait_builder CLIENT SECONDS: a builder has started; fails at once when the
# client that asked for it ends without one
wait_builder() {
    local n=0
    while ! first_file "$GATE/starts-$NONCE-*" >/dev/null; do
        pid_alive "$1" || return 1
        n=$((n + 1))
        [ "$n" -le "$2" ] || return 1
        sleep 1
    done
}
# wait_gone PID SECONDS
wait_gone() {
    local n=0
    while pid_alive "$1"; do
        n=$((n + 1))
        [ "$n" -le "$2" ] || return 1
        sleep 1
    done
}
# finish PID SECONDS: wait for a child of this shell; its status goes to
# exit_status, 124 when it had to be killed.
exit_status=0
finish() {
    if wait_gone "$1" "$2"; then
        wait "$1"
        exit_status=$?
    else
        kill -9 "$1" 2>/dev/null
        wait "$1" 2>/dev/null
        exit_status=124
    fi
}

# the daemon answers before the part starts, so that a part that follows a
# failed one is judged on its own
daemon_ready() {
    if timeout 120 env HOME="$GATE/home" GUILE_AUTO_COMPILE=0 \
        guix repl -q -- "$CLIENT" ask > "$GATE/ready.txt" 2>&1; then
        return 0
    fi
    note "the daemon did not answer at the start of this part: $(tr '\n' ' ' < "$GATE/ready.txt"); restarting the service"
    timeout 300 herd restart guix-daemon
}

part_substitutes() {
    : "${SUBST_URL:?}" "${ITEM_NAME:?}" "${ITEM_HEX:?}" "${ITEM_PATH:?}" "${ITEM_TEXT:?}"
    local DRV="" OUT="" rc
    load_derivation "$GATE/fod.sh" fod "$ITEM_NAME" "$ITEM_HEX" "$GATE" || return
    if [ "$OUT" = "$ITEM_PATH" ]; then
        pass "the derivation's output is the item the server holds"
    else
        fail "the derivation's output $OUT is not the served item $ITEM_PATH"
        return
    fi
    state "$OUT" "$GATE/s0.txt"
    is_state "$GATE/s0.txt" "$OUT" no || fail "the item is valid before the test"

    # the server's key is not authorized yet: no substitute may be taken,
    # so the daemon runs the builder, which fails
    client build-subst "$DRV" "$SUBST_URL" > "$GATE/unauth.log" 2>&1
    rc=$?
    cat "$GATE/unauth.log"
    if [ "$rc" != 0 ] && ! grep -q '^BUILD-OK ' "$GATE/unauth.log"; then
        pass "with the key not authorized the build does not succeed (exit $rc)"
    else
        fail "the build succeeded although the server's key is not authorized"
    fi
    if first_file "$GATE/built-$ITEM_NAME-*" >/dev/null; then
        pass "with the key not authorized the daemon ran the builder instead"
    else
        fail "the builder did not run although no substitute may be used"
    fi
    state "$OUT" "$GATE/s1.txt"
    if is_state "$GATE/s1.txt" "$OUT" no; then
        pass "the item of the unauthorized server is not in the store"
    else
        fail "the item of the unauthorized server is valid"
    fi

    if timeout 120 guix archive --authorize < "$GATE_BASE/publish.pub" > "$GATE/authorize.log" 2>&1; then
        pass "the server's key is authorized"
    else
        cat "$GATE/authorize.log"
        fail "guix archive --authorize failed"
    fi
    rm -f "$GATE/built-$ITEM_NAME-"*
    client build-subst "$DRV" "$SUBST_URL" > "$GATE/auth.log" 2>&1
    rc=$?
    cat "$GATE/auth.log"
    if [ "$rc" = 0 ] && grep -q '^BUILD-OK ' "$GATE/auth.log"; then
        pass "with the key authorized the build succeeds"
    else
        fail "with the key authorized the build failed (exit $rc)"
    fi
    if first_file "$GATE/built-$ITEM_NAME-*" >/dev/null; then
        fail "the builder ran: the item was built, not downloaded"
    else
        pass "the builder did not run: the item was downloaded"
    fi
    state "$OUT" "$GATE/s2.txt"
    if is_state "$GATE/s2.txt" "$OUT" yes "$ITEM_TEXT|"; then
        pass "the downloaded item is valid with the server's content"
    else
        fail "the downloaded item is not valid with the server's content"
    fi
}

part_packages() {
    local -x LC_ALL=C
    local targets="$GATE_BASE/targets" name drv out stage pid after
    local -a names=() mode=() opts=(--no-grafts --no-substitutes --no-offload
                                     --keep-going --max-jobs=4 --cores=1)
    while read -r name drv out; do names+=("$name"); done < "$targets"
    if (( ${#names[@]} != BATCH_COUNT || BATCH_COUNT < 2 )); then
        fail "incomplete package list"
        return
    fi
    pid=$(field DAEMON_PID "$GATE/ready.txt")
    [[ $pid =~ ^[1-9][0-9]*$ ]] || { fail "missing daemon PID"; return; }
    if ! guix_cmd 240 build "${opts[@]}" --dry-run "${names[@]}" > "$GATE/dry.log" 2>&1; then
        cat "$GATE/dry.log"
        fail "cannot plan package builds"
        return
    fi
    cat "$GATE/dry.log"
    sed -n 's|^ *\(/[^ ]*\.drv\)$|\1|p' "$GATE/dry.log" > "$GATE/planned"
    while read -r name drv out; do
        if [[ -e $out || -L $out ]] || ! grep -Fxq "$drv" "$GATE/planned"; then
            fail "$name is not a fresh source build"
            return
        fi
    done < "$targets"
    while read -r drv; do
        [[ $drv == *-module-import*.drv ]] && continue
        if ! awk -v d="$drv" '$2 == d { found=1 } END { exit !found }' "$targets"; then
            fail "unexpected build input $drv"
            return
        fi
    done < "$GATE/planned"

    for stage in build check; do
        if [[ $stage == check ]]; then mode=(--check); fi
        if ! guix_cmd 2400 build "${opts[@]}" "${mode[@]}" "${names[@]}" \
                > "$GATE/$stage.out" 2> "$GATE/$stage.log"; then
            tail -60 "$GATE/$stage.log"
            fail "package batch failed during $stage"
            return
        fi
        while read -r name drv out; do
            # A zero exit or the old output alone cannot prove a rebuild.
            if ! grep -Fq "successfully built $drv" "$GATE/$stage.log" ||
               ! grep -Fxq "$out" "$GATE/$stage.out" ||
               ! guix_cmd 30 gc --derivers "$out" | grep -Fxq "$drv"; then
                fail "$stage did not confirm $name ($drv)"
                return
            fi
            pass "$stage $name $out"
        done < "$targets"
    done
    after=$(guix_cmd 60 repl -q -- "$CLIENT" ask) || { fail "daemon stopped answering"; return; }
    grep -Fxq "DAEMON_PID=$pid" <<<"$after" || fail "daemon PID changed during package builds"
}

part_package() {
    local package="${PACKAGE:-hello}" drv out rc unexpected planned
    echo "guest store space:"; df -k /gnu/store
    drv="$(guix_cmd 1800 build --no-grafts --no-substitutes -d "$package" 2> "$GATE/drv.log")"
    rc=$?
    if [ "$rc" != 0 ] || [ -z "$drv" ]; then
        tail -n 20 "$GATE/drv.log"
        fail "guix build -d $package failed (exit $rc)"
        return
    fi
    echo "derivation: $drv (the build host computed ${HOST_DRV:-nothing})"
    guix_cmd 1800 build --no-grafts --no-substitutes --dry-run "$package" > "$GATE/dry.log" 2>&1
    rc=$?
    cat "$GATE/dry.log"
    [ "$rc" = 0 ] || { fail "guix build --dry-run failed (exit $rc)"; return; }
    planned="$(sed -n 's|^ *\(/[^ ]*\.drv\)$|\1|p' "$GATE/dry.log")"
    if ! grep -qxF "$drv" <<<"$planned"; then
        fail "$package is not going to be built (already in the store?)"
        return
    fi
    # only the package and the Guile modules of its builder: anything else
    # means an input was not delivered and a toolchain build would follow
    unexpected="$(grep -vxF "$drv" <<<"$planned" | grep -v -- '-module-import' | grep . || true)"
    if [ -n "$unexpected" ]; then
        printf 'not delivered:\n%s\n' "$unexpected"
        fail "building $package would build more than the package itself"
        return
    fi
    pass "only $package (and its builder's modules) is left to build"
    guix_cmd 3600 build --no-grafts --no-substitutes "$package" > "$GATE/out.log" 2> "$GATE/build.log"
    rc=$?
    tail -n 60 "$GATE/build.log"
    if [ "$rc" != 0 ]; then
        fail "guix build $package failed (exit $rc)"
        return
    fi
    out="$(tail -n 1 "$GATE/out.log")"
    pass "guix build $package succeeded: $out"
    state "$out" "$GATE/p1.txt"
    is_state "$GATE/p1.txt" "$out" yes || fail "the built output is not valid"
    if [ "$package" = hello ]; then
        if [ "$(timeout 60 "$out/bin/hello" 2>&1)" = "Hello, world!" ]; then
            pass "the built program runs"
        else
            fail "the built hello did not print its greeting"
        fi
    fi
    if timeout 120 guix gc --derivers "$out" 2>/dev/null | grep -qxF "$drv"; then
        pass "the output's deriver is the derivation that was built"
    else
        fail "guix gc --derivers does not name $drv"
    fi
}

part_gc() {
    local DRV_KEPT="" OUT_KEPT="" DRV_LOST="" OUT_LOST="" DRV_AFTER="" OUT_AFTER="" rc
    load_derivation "$GATE/kept.sh" item "$GATE" "$NONCE" kept || return
    load_derivation "$GATE/lost.sh" item "$GATE" "$NONCE" lost || return
    if guix_cmd 600 build --no-substitutes --substitute-urls="" \
        --root="$GATE/kept-root" "$DRV_KEPT" > "$GATE/kept.log" 2>&1; then
        pass "built the item to keep, with a root"
    else
        cat "$GATE/kept.log"
        fail "could not build the rooted item"
    fi
    if client build "$DRV_LOST" > "$GATE/lost.log" 2>&1; then
        pass "built the item without a root"
    else
        cat "$GATE/lost.log"
        fail "could not build the unrooted item"
    fi
    state "$OUT_KEPT" "$GATE/k0.txt"; state "$OUT_LOST" "$GATE/l0.txt"
    if is_state "$GATE/k0.txt" "$OUT_KEPT" yes && is_state "$GATE/l0.txt" "$OUT_LOST" yes; then
        pass "both items are valid before the collection"
    else
        fail "the two items are not both valid before the collection"
    fi

    guix_cmd 2400 gc > "$GATE/gc.log" 2>&1
    rc=$?
    tail -n 30 "$GATE/gc.log"
    if [ "$rc" = 0 ]; then
        pass "the full guix gc finished"
    else
        fail "the full guix gc failed (exit $rc)"
    fi
    state "$OUT_KEPT" "$GATE/k1.txt"
    if is_state "$GATE/k1.txt" "$OUT_KEPT" yes "kept-$NONCE|"; then
        pass "the rooted item survived with its content"
    else
        fail "the rooted item did not survive the collection"
    fi
    state "$OUT_LOST" "$GATE/l1.txt"
    if is_state "$GATE/l1.txt" "$OUT_LOST" no && [ ! -e "$OUT_LOST" ]; then
        pass "the unrooted item was collected"
    else
        fail "the unrooted item is still valid or on disk"
    fi

    guix_cmd 2400 gc --verify=contents > "$GATE/verify.log" 2>&1
    rc=$?
    cat "$GATE/verify.log"
    if [ "$rc" = 0 ] && ! grep -qiE 'was modified|disappeared|corrupt|expected hash' "$GATE/verify.log"; then
        pass "gc --verify=contents reported no damage"
    else
        fail "gc --verify=contents reported damage or failed (exit $rc)"
    fi

    load_derivation "$GATE/after.sh" item "$GATE" "$NONCE" after || return
    if client build "$DRV_AFTER" > "$GATE/after.log" 2>&1; then
        pass "a new derivation builds after the collection"
    else
        cat "$GATE/after.log"
        fail "no build after the collection"
    fi
    state "$OUT_AFTER" "$GATE/a1.txt"
    is_state "$GATE/a1.txt" "$OUT_AFTER" yes "after-$NONCE|" || fail "the output built after the collection is wrong"
}

part_restart() {
    local DRV_HOLD="" OUT_HOLD="" rc idle builder marker builder_pid old_pid new_pid
    local old_uid client2 second_pid second_uid old_lives=0 turn=1 said
    load_derivation "$GATE/hold.sh" hold "$GATE" "$NONCE" || return
    client_exec idle "$GATE" > "$GATE/idle.log" 2>&1 &
    idle=$!
    if ! wait_file "$GATE/idle-connected" 120; then
        cat "$GATE/idle.log"
        fail "the idle client did not connect"
        kill -9 "$idle" 2>/dev/null
        return
    fi
    client_exec build "$DRV_HOLD" > "$GATE/b1.log" 2>&1 &
    builder=$!
    if ! wait_builder "$builder" 180; then
        cat "$GATE/b1.log"
        fail "the builder did not start"
        kill -9 "$idle" "$builder" 2>/dev/null
        return
    fi
    marker="$(first_file "$GATE/starts-$NONCE-*")"
    builder_pid="${marker##*-}"
    old_uid="$(cat "$marker")"
    pid_alive "$builder_pid" || fail "the builder process $builder_pid is not there before the restart"
    # the next marker is the second builder's
    mv "$marker" "$GATE/first-builder"
    client ask > "$GATE/ask0.txt" 2>&1
    cat "$GATE/ask0.txt"
    old_pid="$(field DAEMON_PID "$GATE/ask0.txt")"
    [ -n "$old_pid" ] || fail "no daemon pid before the restart"

    timeout 300 herd restart guix-daemon > "$GATE/restart.log" 2>&1
    rc=$?
    cat "$GATE/restart.log"
    if [ "$rc" = 0 ]; then
        pass "herd restart guix-daemon returned"
    else
        fail "herd restart guix-daemon did not succeed (exit $rc)"
    fi
    finish "$builder" 120
    cat "$GATE/b1.log"
    if [ "$exit_status" != 0 ] && [ "$exit_status" != 124 ] && ! grep -q '^BUILD-OK ' "$GATE/b1.log"; then
        pass "the building client ended with an error (exit $exit_status)"
    else
        fail "the building client did not end with an error (exit $exit_status, 124 = still waiting)"
    fi
    # a builder that outlives its daemon is accepted: a fact, not a check
    if wait_gone "$builder_pid" 30; then
        note "the first builder ($builder_pid, uid $old_uid) is gone after the restart: what it would write cannot be tried"
    else
        note "the first builder ($builder_pid, uid $old_uid) is still running after the restart"
        old_lives=1
    fi
    : > "$GATE/idle-go"
    finish "$idle" 120
    cat "$GATE/idle.log"
    if [ "$exit_status" != 0 ] && [ "$exit_status" != 124 ] && ! grep -q '^IDLE-OK' "$GATE/idle.log"; then
        pass "the idle client's connection was closed (exit $exit_status)"
    else
        fail "the idle client was not cut off cleanly (exit $exit_status, 124 = still waiting)"
    fi
    state "$OUT_HOLD" "$GATE/h0.txt"
    is_state "$GATE/h0.txt" "$OUT_HOLD" no || fail "the interrupted build left a valid output"

    client_exec build "$DRV_HOLD" > "$GATE/b2.log" 2>&1 &
    client2=$!
    if wait_builder "$client2" 600; then
        marker="$(first_file "$GATE/starts-$NONCE-*")"
        second_pid="${marker##*-}"
        second_uid="$(cat "$marker")"
        # The daemon ends what a build user still runs before it gives that
        # user to another build: the first builder can then write no more.
        if [ "$old_lives" = 1 ] && [ "$second_uid" = "$old_uid" ]; then
            if wait_gone "$builder_pid" 10; then
                pass "the first builder was ended before its user $old_uid was given to the second build"
                old_lives=0
            else
                fail "the first builder still runs while its user $old_uid builds again"
            fi
        fi
        # the first builder writes while the second one is building
        if [ "$old_lives" = 1 ]; then
            tell "$builder_pid" "$turn" append
            said="$(answer "$builder_pid" "$turn")" || said="no answer"
            turn=2
            note "during the second build (uid $second_uid) the first builder tried to add to the output: $said"
            [ "$said" != "no answer" ] || fail "the first builder did not answer while the second one was building"
        fi
        tell "$second_pid" 1 finish
    fi
    finish "$client2" 600
    cat "$GATE/b2.log"
    if [ "$exit_status" = 0 ] && grep -q '^BUILD-OK ' "$GATE/b2.log"; then
        pass "the same derivation builds after the restart"
    else
        fail "the same derivation does not build after the restart (exit $exit_status; 124 = a lock still held?)"
    fi
    state "$OUT_HOLD" "$GATE/h1.txt"
    if is_state "$GATE/h1.txt" "$OUT_HOLD" yes "held-$NONCE|"; then
        pass "the output built after the restart holds what its own builder wrote"
    else
        fail "the output built after the restart is wrong"
    fi
    # and once more when the new output is valid
    if [ "$old_lives" = 1 ] && is_state "$GATE/h1.txt" "$OUT_HOLD" yes; then
        note "the valid output is $(stat -c 'owner %u:%g, mode %a' "$OUT_HOLD")"
        tell "$builder_pid" "$turn" rewrite
        said="$(answer "$builder_pid" "$turn")" || said="no answer"
        note "after the output became valid the first builder tried to replace it: $said"
        [ "$said" != "no answer" ] || fail "the first builder did not answer after the output became valid"
        state "$OUT_HOLD" "$GATE/h2.txt"
        if is_state "$GATE/h2.txt" "$OUT_HOLD" yes "held-$NONCE|"; then
            pass "the first builder's later write did not change the valid output"
        else
            fail "the first builder changed the valid output"
        fi
    fi
    guix_cmd 1800 gc --verify=contents > "$GATE/verify.log" 2>&1
    rc=$?
    cat "$GATE/verify.log"
    if [ "$rc" = 0 ] && ! grep -qiE 'was modified|disappeared|corrupt|expected hash' "$GATE/verify.log"; then
        pass "gc --verify=contents reports no damage after the restart"
    else
        fail "gc --verify=contents reports damage after the restart, or failed (exit $rc)"
    fi
    if [ ! -e "$OUT_HOLD.lock" ]; then
        pass "no lock file is left for the output"
    else
        fail "a lock file is left: $OUT_HOLD.lock"
    fi
    client ask > "$GATE/ask1.txt" 2>&1
    cat "$GATE/ask1.txt"
    new_pid="$(field DAEMON_PID "$GATE/ask1.txt")"
    if [ -n "$new_pid" ] && [ "$new_pid" != "$old_pid" ]; then
        pass "a new daemon process serves ($old_pid -> $new_pid)"
    else
        fail "the daemon process did not change ($old_pid -> $new_pid)"
    fi
    if [ "$(field SESSIONS "$GATE/ask1.txt")" = 0 ]; then
        pass "no session is left over"
    else
        fail "sessions left over after the restart"
    fi
    pid_alive "$builder_pid" && kill -9 "$builder_pid" 2>/dev/null
}

# --- Parts run against their own daemon instances --------------------------
# Both parts start guix-daemon from the system profile on stores, state
# directories and sockets of their own under GATE, so the guest's service is
# never touched.

td_dirs=""

# stop_test_daemon DIR: stop the daemon whose pid is in DIR/pid and any
# builders its tests left behind (recorded in DIR/work/pid-*).
stop_test_daemon() {
    local dir="$1" pid="" i=0 b
    [ -f "$dir/pid" ] && pid="$(cat "$dir/pid" 2>/dev/null)"
    if [ -n "$pid" ] && pid_alive "$pid"; then
        kill -TERM "$pid" 2>/dev/null || true
        while [ "$i" -lt 20 ] && pid_alive "$pid"; do
            i=$((i + 1))
            sleep 1
        done
        kill -9 "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -f "$dir/pid" "$dir/sock"
    for f in "$dir"/work/pid-*; do
        [ -f "$f" ] || continue
        b="$(cat "$f" 2>/dev/null)"
        [ -n "$b" ] && kill -9 "$b" 2>/dev/null || true
    done
}

stop_all_test_daemons() {
    local d
    for d in $td_dirs; do
        stop_test_daemon "$d"
    done
    td_dirs=""
}

# start_test_daemon DIR SOCK LIMIT: start TEST_DAEMON on DIR with limit LIMIT
# and socket SOCK.  Succeeds once SOCK exists (created after start-up opened
# the database).
start_test_daemon() {
    local dir="$1" sock="$2" limit="$3" n=0
    mkdir -p "$dir/store" "$dir/db" "$dir/var" "$dir/etc" "$dir/cache" "$dir/work"
    chmod 1777 "$dir/work"
    rm -f "$sock"
    env -u LISTEN_FDS -u LISTEN_PID \
        NIX_STORE_DIR="$dir/store" \
        GUIX_DATABASE_DIRECTORY="$dir/db" \
        GUIX_STATE_DIRECTORY="$dir/var" \
        GUIX_DAEMON_SOCKET="$sock" \
        GUIX_LOG_DIRECTORY="$dir/var/log/guix" \
        GUIX_CONFIGURATION_DIRECTORY="$dir/etc" \
        XDG_CACHE_HOME="$dir/cache" \
        "$TEST_DAEMON" --disable-chroot --no-substitutes --no-offload \
        --max-jobs="$limit" --build-users-group="" --listen="$sock" \
        > "$dir/daemon.log" 2>&1 &
    local pid=$!
    echo "$pid" > "$dir/pid"
    while [ "$n" -lt 60 ]; do
        [ -S "$sock" ] && return 0
        pid_alive "$pid" || return 1
        n=$((n + 1))
        sleep 1
    done
    return 1
}

# start_test_ready DIR SOCK: start_test_daemon DIR SOCK 1, then wait until a
# client round trip is answered.
start_test_ready() {
    local dir="$1" sock="$2" n=0
    start_test_daemon "$dir" "$sock" 1 || return 1
    while [ "$n" -lt 30 ]; do
        if tcli "$sock" "$dir/store" 20 ask > "$dir/ready.log" 2>&1; then
            return 0
        fi
        pid_alive "$(cat "$dir/pid" 2>/dev/null)" || return 1
        n=$((n + 1))
        sleep 1
    done
    return 1
}

# tcli SOCK STORE SECONDS [ARGS...]: client.scm against a test daemon, with
# a time limit of SECONDS.  Calls guix directly so timeout runs it.
tcli() {
    local sock="$1" store="$2" limit="$3"; shift 3
    timeout "$limit" env GUIX_DAEMON_SOCKET="$sock" NIX_STORE_DIR="$store" \
        HOME="$GATE/home" GUILE_AUTO_COMPILE=0 \
        guix repl -q -- "$CLIENT" "$@"
}

part_slots() {
    TEST_DAEMON="$(command -v guix-daemon 2>/dev/null || true)"
    if [ -z "$TEST_DAEMON" ] || [ ! -x "$TEST_DAEMON" ]; then
        fail "no executable guix-daemon in the guest's PATH for slots"
        return
    fi
    note "testing daemon $TEST_DAEMON"
    td_dirs="$GATE/td-turns $GATE/td-limit"
    trap stop_all_test_daemons EXIT

    local d="$GATE/td-turns" s="$GATE/s-turns.sock" rc=1
    if start_test_ready "$d" "$s"; then
        pass "test daemon for turns serves its own store with limit 1"
        tcli "$s" "$d/store" 240 slots-turns "$d/work" > "$GATE/turns.log" 2>&1
        rc=$?
        cat "$GATE/turns.log"
    else
        tail -n 20 "$d/daemon.log" "$d/ready.log" 2>/dev/null
        fail "test daemon for turns did not start and serve its own store"
    fi
    if [ "$rc" = 0 ] && grep -q '^SLOTS-TURNS-OK$' "$GATE/turns.log"; then
        pass "clients with limit 1 take turns for build slots"
    else
        fail "clients with limit 1 did not take turns for build slots (exit $rc)"
    fi
    stop_test_daemon "$d"

    d="$GATE/td-limit" s="$GATE/s-limit.sock"
    rc=1
    if start_test_ready "$d" "$s"; then
        tcli "$s" "$d/store" 240 slots-limit "$d/work" > "$GATE/limit.log" 2>&1
        rc=$?
        cat "$GATE/limit.log"
    else
        tail -n 20 "$d/daemon.log" "$d/ready.log" 2>/dev/null
    fi
    if [ "$rc" = 0 ] && grep -q '^SLOTS-LIMIT-OK$' "$GATE/limit.log"; then
        pass "two clients with limit 1 build one at a time after another client's limit 4 ended"
    else
        fail "two clients with limit 1 did not build one at a time after another client's limit 4 ended (exit $rc)"
    fi
    stop_all_test_daemons
    trap - EXIT
}

# journal_versions DB: print the two version bytes at offsets 18 and 19.
journal_versions() {
    od -An -tu1 -j18 -N2 "$1" 2>/dev/null | tr -s ' ' ' ' | sed 's/^ //; s/ $//'
}

part_wal() {
    TEST_DAEMON="$(command -v guix-daemon 2>/dev/null || true)"
    if [ -z "$TEST_DAEMON" ] || [ ! -x "$TEST_DAEMON" ]; then
        fail "no executable guix-daemon in the guest's PATH for wal"
        return
    fi
    note "testing daemon $TEST_DAEMON"
    local d="$GATE/td-wal" sock="$GATE/s-wal.sock" db="$GATE/td-wal/db/db.sqlite"
    local item="" ready="$GATE/wal-writer-ready" writer_pid="" n=0 versions after_versions log_gone="no" brc=1
    td_dirs="$d"
    trap stop_all_test_daemons EXIT

    mkdir -p "$d/db" "$d/store"

    # A writer with shared memory leaves a committed item in the log alone,
    # then is killed so its close cannot set the mode back.  No timeout
    # wrapper here: exec replaces the subshell so writer_pid is guile itself
    # and SIGKILL reaches it, not a wrapper which would leave it running.
    (
        exec env GUIX_DAEMON_SOCKET="$sock" NIX_STORE_DIR="$d/store" \
            HOME="$GATE/home" GUILE_AUTO_COMPILE=0 \
            guix repl -q -- "$CLIENT" \
            wal-leave "$db" "$d/store" "hs-use-wal-$NONCE" "wal-kept-$NONCE" "$ready"
    ) > "$GATE/wal-writer.log" 2>&1 &
    writer_pid=$!
    if ! wait_file "$ready" 60; then
        cat "$GATE/wal-writer.log"
        fail "writer did not leave the database in write-ahead-log mode"
        kill -9 "$writer_pid" 2>/dev/null || true
        wait "$writer_pid" 2>/dev/null || true
        trap - EXIT
        return
    fi
    item="$(head -n 1 "$ready")"
    kill -9 "$writer_pid" 2>/dev/null || true
    wait "$writer_pid" 2>/dev/null || true
    versions="$(journal_versions "$db")"
    cat "$GATE/wal-writer.log"
    if [ "$versions" = "2 2" ] && [ -s "$db-wal" ]; then
        pass "the writer left the database in write-ahead-log mode with a non-empty log"
    else
        fail "the database is not in write-ahead-log mode after the writer died (versions '$versions')"
        trap - EXIT
        return
    fi

    # Start the daemon under test on that database.  Socket existence proves
    # start-up finished opening the store before any client connected.
    if ! start_test_daemon "$d" "$sock" 1; then
        tail -n 20 "$d/daemon.log"
        fail "the daemon did not start on a database left in write-ahead-log mode"
        stop_all_test_daemons
        trap - EXIT
        return
    fi
    after_versions="$(journal_versions "$db")"
    [ ! -e "$db-wal" ] && log_gone="yes"
    tail -n 15 "$d/daemon.log"
    if [ "$after_versions" = "1 1" ] && [ "$log_gone" = "yes" ]; then
        pass "at daemon start, before any client connected, the database has a rollback journal and the log is gone"
    else
        fail "at daemon start the database still has versions '$after_versions' (log removed: $log_gone)"
    fi

    tcli "$sock" "$d/store" 30 state "$item" > "$GATE/wal-item.log" 2>&1
    cat "$GATE/wal-item.log"
    if is_state "$GATE/wal-item.log" "$item" yes "wal-kept-$NONCE"; then
        pass "a client of the restarted daemon finds the item from the log valid with its content"
    else
        fail "the item committed in the log is not valid to a client of the restarted daemon"
    fi
    local DRV_WALNEW=""
    if load_tdrv "$GATE/wal-new.sh" "$sock" "$d/store" item "$d/work" "$NONCE" walnew; then
        tcli "$sock" "$d/store" 60 build "$DRV_WALNEW" > "$GATE/wal-build.log" 2>&1
        brc=$?
    else
        : > "$GATE/wal-build.log"
    fi
    if [ "$brc" = 0 ]; then
        pass "a new derivation builds on the restarted daemon"
    else
        cat "$GATE/wal-new.sh" "$GATE/wal-new.sh.err" "$GATE/wal-build.log" 2>/dev/null
        fail "a new derivation did not build on the restarted daemon (exit $brc)"
    fi
    stop_all_test_daemons
    trap - EXIT
}

# load_tdrv OUT SOCK STORE ARGS...: load_derivation for a test daemon.
load_tdrv() {
    local out="$1" sock="$2" store="$3"; shift 3
    if tcli "$sock" "$store" 60 "$@" > "$out.out" 2> "$out.err"; then
        grep -E "^(DRV|OUT)(_[A-Z]+)?='[^']*'\$" "$out.out" > "$out"
        if [ "$(grep -c '^DRV' "$out")" = 1 ] && [ "$(grep -c '^OUT' "$out")" = 1 ]; then
            # shellcheck disable=SC1090
            . "$out"
            return 0
        fi
    fi
    cat "$out.out" "$out.err"
    fail "could not create the derivation on the test daemon (client $1)"
    return 1
}

case "$PART" in
    substitutes|package|packages|gc|restart|slots|wal) ;;
    *) echo "unknown part: $PART" >&2; exit 2 ;;
esac
echo "# --- part $PART ($(uname -m), nonce $NONCE) ---"
case "$PART" in
    slots|wal) "part_$PART" ;;
    *)
        if daemon_ready; then
            "part_$PART"
        else
            fail "the daemon does not answer and could not be restarted"
        fi ;;
esac
if [ "$status" = 0 ]; then
    echo "PART-RESULT $PART PASS"
else
    echo "PART-RESULT $PART FAIL"
fi
exit "$status"
