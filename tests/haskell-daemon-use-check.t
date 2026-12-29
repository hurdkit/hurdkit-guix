#!/usr/bin/env bash
# TAP: the daemon-use gate without a guest.  Each part of the guest half is
# run against stand-ins for guix, herd and the client: once as a healthy
# daemon would behave, where the part must pass, and once per defect, where
# it must fail.  The host half runs against a stand-in for guix_vm.sh, to
# show that a failed part does not stop or hide the others.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1
# A locale which this system lacks makes every bash print a warning.
export LC_ALL=C
HOST=scripts/haskell_daemon_use_check.sh
FIXTURES=tests/hurd-haskell-daemon-use
GATE=$FIXTURES/guest-gate.sh

number=0
failures=0
ok() { number=$((number + 1)); echo "ok $number - $*"; }
not_ok() {
    number=$((number + 1)); failures=$((failures + 1))
    echo "not ok $number - $1"
    sed 's/^/# /' <<<"${2:-}"
}
check() {
    local description="$1"; shift
    if "$@"; then ok "$description"; else not_ok "$description"; fi
}

check 'the host script parses' bash -n "$HOST"
check 'the guest gate parses' bash -n "$GATE"
for f in client.scm host.scm guest-gate.sh hold-builder.sh README.md; do
    check "$FIXTURES/$f exists" test -f "$FIXTURES/$f"
done

tmp="$(mktemp -d "${TMPDIR:-/tmp}/hurdkit-daemon-use.XXXXXX")" || exit 1
trap 'rm -rf "$tmp"' EXIT

# --- the guest half ---------------------------------------------------
stubs="$tmp/stubs"
mkdir -p "$stubs"
cat > "$stubs/guix" <<'SH'
#!/usr/bin/env bash
# stand-in for guix in the guest: the store is $S/store, a path is valid
# when $S/valid/<name> exists, $BREAK names the defect to show
S=${STUB:?}
is_wal_socket() { [ -n "${GUIX_DAEMON_SOCKET:-}" ] && [[ "$GUIX_DAEMON_SOCKET" == */s-wal.sock ]]; }
wal_db_of() {
    local store="$1"
    printf '%s/db/db.sqlite' "${store%/store}"
}
valid() { : > "$S/valid/${1##*/}"; }
invalid() { rm -rf "$S/valid/${1##*/}" "$1"; }
put() { printf '%s\n' "$2" > "$1"; valid "$1"; }
if [ "$1" = repl ]; then
    shift 4    # repl -q -- client.scm
    case "$1" in
        fod) echo "DRV='$S/store/$2.drv'"; echo "OUT='$S/store/$2'" ;;
        item) t=${4^^}; echo "DRV_$t='$S/store/item-$3-$4.drv'"; echo "OUT_$t='$S/store/item-$3-$4'" ;;
        hold) echo "DRV_HOLD='$S/store/hold-$3.drv'"; echo "OUT_HOLD='$S/store/hold-$3'" ;;
        build-subst)
            out=${2%.drv}
            if [ -e "$S/authorized" ] || [ "$BREAK" = unauthorized-accepted ]; then
                [ "$BREAK" = built-anyway ] && : > "$S/gate/built-${out##*/}-9"
                put "$out" "$ITEM_TEXT"; echo "BUILD-OK $2"; exit 0
            fi
            : > "$S/gate/built-${out##*/}-9"; echo "BUILD-FAILED $2"; exit 1 ;;
        build)
            out=${2%.drv}; name=${out##*/}
            case "$name" in
                item-*)
                    if is_wal_socket && [ -e "$(wal_db_of "${NIX_STORE_DIR:?}")-wal" ]; then
                        echo "BUILD-FAILED $2"; exit 1
                    fi
                    n=${name#item-}; put "$out" "${n##*-}-${n%-*}"; echo "BUILD-OK $2" ;;
                hold-*)
                    # the real builder, run by this stand-in for the daemon
                    nonce=${name#hold-}
                    if [ -e "$S/restarted" ] && [ "$BREAK" = rebuild-fails ]; then
                        echo "BUILD-FAILED $2"; exit 1
                    fi
                    if [ ! -e "$S/restarted" ]; then
                        # the first builder; it may outlive the daemon
                        first=$out
                        first_uid=901
                        if [ "$BREAK" = builder-isolated ]; then
                            first=$out.apart
                            first_uid=903
                        fi
                        # a healthy daemon gives the next build another build user
                        second_uid=902
                        [ "$BREAK" = builder-survives ] && second_uid=$first_uid
                        out=$first GATE_FAKE_UID=$first_uid bash -e "$HOLD_BUILDER" "$S/gate" "$nonce" sleep \
                            > /dev/null 2>&1 < /dev/null &
                        echo $! > "$S/builder"
                        while [ ! -e "$S/restarted" ]; do sleep 0.2; done
                        echo "BUILD-ERROR connection closed"; exit 2
                    fi
                    rm -f "$out"    # as a daemon does with an invalid output
                    if ! out=$out GATE_FAKE_UID=$second_uid bash -e "$HOLD_BUILDER" "$S/gate" "$nonce" sleep \
                        > /dev/null 2>&1 < /dev/null; then
                        echo "BUILD-FAILED $2"; exit 1
                    fi
                    valid "$out"
                    [ "$BREAK" = lock-left ] && : > "$out.lock"
                    echo "BUILD-OK $2" ;;
            esac ;;
        idle)
            : > "$S/gate/idle-connected"
            while [ ! -e "$S/gate/idle-go" ]; do sleep 0.2; done
            if [ -e "$S/restarted" ]; then echo "IDLE-ERROR closed"; exit 2; fi
            echo IDLE-OK ;;
        slots-turns)
            if [ "$BREAK" = turns-not-taken ]; then
                echo 'guix repl: error: the clients which wait did not take turns ("w" "v" "u")'
                exit 1
            fi
            echo "SERVED w"; echo "SERVED u"; echo "SERVED z"; echo "SLOTS-TURNS-OK" ;;
        slots-limit)
            if [ "$BREAK" = limit-stays-raised ]; then
                echo "guix repl: error: z started while y held the one build slot"
                exit 1
            fi
            echo "SLOTS-LIMIT-OK" ;;
        wal-leave)
            # $2 db, $3 store, $4 name, $5 text, $6 ready
            db=$(wal_db_of "$3")
            item="$3/mmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmm-$4"
            printf '%s' "$5" > "$item"
            mkdir -p "$(dirname "$db")"
            printf 'SQLite format 3' > "$db"
            i=0; while [ "$i" -lt 82 ]; do printf '\000'; i=$((i + 1)); done >> "$db"
            printf '\002\002' | dd of="$db" bs=1 seek=18 conv=notrunc status=none
            echo "frames-of-$4" > "$db-wal"
            [ "$BREAK" = wal-lose-item ] && : > "$item.invalid"
            echo "$item" > "$6"
            exec sleep 600 ;;
        state)
            if [[ "${2##*/}" == mmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmm-* ]]; then
                wdb="${NIX_STORE_DIR%/store}/db/db.sqlite"
                if [ -e "$wdb-wal" ] || [ -e "${2}.invalid" ]; then
                    echo "STATE path=$2 valid=no text="
                else
                    echo "STATE path=$2 valid=yes text=$(cat "$2")"
                fi
            elif [ -e "$S/valid/${2##*/}" ]; then
                echo "STATE path=$2 valid=yes text=$( [ -f "$2" ] && tr '\n' '|' < "$2")"
            else
                echo "STATE path=$2 valid=no text="
            fi ;;
        ask)
            if is_wal_socket; then
                db=$(wal_db_of "${NIX_STORE_DIR:?}")
                if [ -e "${db}-wal" ]; then
                    echo "guix repl: error: failed to open database: unable to open database file" >&2
                    exit 2
                fi
            fi
            if [ -e "$S/restarted" ]; then echo DAEMON_PID=200; else echo DAEMON_PID=100; fi
            echo SESSIONS=0 ;;
    esac
    exit 0
fi
drv=$S/store/aaaa-hello-2.12.drv
if [[ -f $S/base/targets ]]; then
    if [[ $1 == gc && $2 == --derivers ]]; then
        awk -v out="$3" '$3 == out {print $2}' "$S/base/targets"
        exit
    fi
    [[ $* == *--max-jobs=4* && $* == *--no-substitutes* && $* == *"hello sed" ]] || exit 1
    if [[ $* == *--dry-run* ]]; then
        awk '{print "  " $2}' "$S/base/targets"
        if [[ $BREAK == extra-input ]]; then echo "  $S/store/toolchain.drv"; fi
        exit 0
    fi
    if [[ -e $S/built ]]; then
        [[ $* == *--check* && $BREAK != mismatch ]] || exit 1
    else
        [[ $* != *--check* ]] || exit 1
        : > "$S/built"
    fi
    while read -r name path out; do
        echo "$out"
        if [[ $BREAK == cached && $name == sed && $* == *--check* ]]; then continue; fi
        echo "successfully built $path" >&2
    done < "$S/base/targets"
    if [[ $BREAK == pid-change ]]; then : > "$S/restarted"; fi
    exit 0
fi
case "$*" in
    "archive "*) : > "$S/authorized" ;;
    "build "*--dry-run*)
        echo "The following derivations would be built:"
        echo "  $drv"
        echo "  $S/store/bbbb-module-import-compiled.drv"
        [ "$BREAK" = toolchain-missing ] && echo "  $S/store/cccc-gcc-14.drv" ;;
    "build "*" -d "*) echo "$drv" ;;
    "build "*--root=*)
        d=${!#}; o=${d%.drv}; n=${o##*/}; n=${n#item-}; put "$o" "${n##*-}-${n%-*}"; echo "$o" ;;
    "build "*)
        o=$S/store/dddd-hello-2.12
        mkdir -p "$o/bin"
        greeting='Hello, world!'
        [ "$BREAK" = wrong-program ] && greeting=nothing
        printf '#!/usr/bin/env bash\necho "%s"\n' "$greeting" > "$o/bin/hello"
        chmod +x "$o/bin/hello"; valid "$o"; echo "$o" ;;
    "gc --derivers"*) echo "$drv" ;;
    "gc --verify=contents"*)
        [ "$BREAK" = corrupt ] && echo "path '$S/store/x' was modified! expected hash" ;;
    gc*)
        for f in "$S"/store/item-*; do
            case "$f" in
                *-lost) [ "$BREAK" = lost-survives ] || invalid "$f" ;;
                *-kept) [ "$BREAK" = kept-collected ] && invalid "$f" ;;
            esac
        done ;;
esac
exit 0
SH
cat > "$stubs/herd" <<'SH'
#!/usr/bin/env bash
S=${STUB:?}
[ "$1" = restart ] || exit 1
case $BREAK in
    builder-survives|builder-isolated) ;;
    *) kill "$(cat "$S/builder")" 2>/dev/null ;;
esac
: > "$S/restarted"
SH
chmod +x "$stubs/guix" "$stubs/herd"

cat > "$stubs/guix-daemon" <<'SH'
#!/usr/bin/env bash
# stand-in guix-daemon: sets a write-ahead-log database back when REPAIR_WAL
# is set (as a daemon with that feature does at start), then listens on --listen=
sock= db=${GUIX_DATABASE_DIRECTORY:?}/db.sqlite
for a in "$@"; do case "$a" in --listen=*) sock=${a#--listen=} ;; esac; done
[ -n "$sock" ] || exit 2
rm -f "$sock"
if [ -n "${REPAIR_WAL:-}" ] && [ "${BREAK:-}" != wal-no-setback ] && [ -f "$db-wal" ]; then
    printf '\001\001' | dd of="$db" bs=1 seek=18 conv=notrunc status=none
    rm -f "$db-wal" "$db-shm"
fi
exec socat "UNIX-LISTEN:$sock" /dev/null
SH
chmod +x "$stubs/guix-daemon"

# run_part PART DEFECT: the part's output in $out, its status in $rc
run_part() {
    local part="$1" defect="$2"
    local S="$tmp/$part-${2:-healthy}-${STUB_REPAIR_WAL:-norepair}"
    mkdir -p "$S/store" "$S/valid" "$S/base"
    : > "$S/base/publish.pub"
    : > "$S/base/client.scm"
    if [[ $part == packages ]]; then
        for name in hello sed; do
            echo "$name $S/store/$name.drv $S/store/$name"
        done > "$S/base/targets"
    fi
    out="$(STUB="$S" BATCH_COUNT=2 BREAK="$defect" REPAIR_WAL="${STUB_REPAIR_WAL:-}" \
        GATE_SYSTEM_BIN="$stubs" GATE_BASE="$S/base" \
        HOLD_BUILDER="$REPO_ROOT/$FIXTURES/hold-builder.sh" \
        PATH="$stubs:$PATH" \
        GATE_NONCE=n1 SUBST_URL=http://10.0.2.2:1 ITEM_NAME=served ITEM_HEX=00 \
        ITEM_PATH="$S/store/served" ITEM_TEXT=from-server PACKAGE=hello \
        bash -c 'mkdir -p "$STUB/base/work-n1"
                 ln -sfn "$STUB/base/work-n1" "$STUB/gate"
                 exec timeout 120 bash "$0" "$1"' "$GATE" "$part" 2>&1)"
    rc=$?
}
passes() {
    run_part "$1" ""
    if [ "$rc" = 0 ] && grep -qx "PART-RESULT $1 PASS" <<<"$out"; then
        ok "$1: passes on a healthy daemon"
    else
        not_ok "$1: passes on a healthy daemon" "$out"
    fi
}
# fails PART DEFECT MESSAGE: the part fails, and says why
fails() {
    run_part "$1" "$2"
    if [ "$rc" != 0 ] && [ "$rc" != 124 ] && grep -qx "PART-RESULT $1 FAIL" <<<"$out" &&
        grep -q "^FAIL: .*$3" <<<"$out"; then
        ok "$1: with $2 it fails: $3"
    else
        not_ok "$1: with $2 it fails: $3 (exit $rc)" "$out"
    fi
}
passes substitutes
fails substitutes unauthorized-accepted 'the build succeeded although'
fails substitutes built-anyway 'the item was built, not downloaded'
passes package
passes packages
fails packages extra-input 'unexpected build input'
fails packages mismatch 'batch failed during check'
fails packages cached 'check did not confirm sed'
fails packages pid-change 'daemon PID changed'
fails package toolchain-missing 'would build more than the package itself'
fails package wrong-program 'did not print its greeting'
passes gc
fails gc kept-collected 'the rooted item did not survive'
fails gc lost-survives 'the unrooted item is still valid'
fails gc corrupt 'reported damage'
passes restart
# a first builder that lives on but cannot reach the new output is accepted
run_part restart builder-isolated
if [ "$rc" = 0 ] && grep -qx "PART-RESULT restart PASS" <<<"$out" &&
    grep -q '^NOTE: the first builder .* is still running' <<<"$out" &&
    grep -q "^PASS: the first builder's later write did not change" <<<"$out"; then
    ok 'restart: a surviving builder that does no harm passes'
else
    not_ok "restart: a surviving builder that does no harm passes (exit $rc)" "$out"
fi
# one that can is caught both while the output is built and afterwards
run_part restart builder-survives
if [ "$rc" != 0 ] && [ "$rc" != 124 ] && grep -qx "PART-RESULT restart FAIL" <<<"$out" &&
    grep -q '^FAIL: the output built after the restart is wrong' <<<"$out" &&
    grep -q '^FAIL: the first builder changed the valid output' <<<"$out"; then
    ok 'restart: a surviving builder that writes into the new output fails'
else
    not_ok "restart: a surviving builder that writes into the new output fails (exit $rc)" "$out"
fi
fails restart corrupt 'reports damage after the restart'
fails restart lock-left 'a lock file is left'
fails restart rebuild-fails 'does not build after the restart'

# REPAIR_WAL is exported to the stand-in guix-daemon: 1 for a daemon which sets
# a write-ahead-log database back at start, empty for one which does not.
passes slots
fails slots turns-not-taken 'did not take turns for build slots'
fails slots limit-stays-raised 'did not build one at a time after another'
STUB_REPAIR_WAL=1 passes wal
fails wal wal-no-setback 'at daemon start the database still has'
STUB_REPAIR_WAL=1 fails wal wal-lose-item 'the item committed in the log is not valid'


# --- the host half ----------------------------------------------------
root="$tmp/root"
mkdir -p "$root/scripts" "$root/$FIXTURES"
cp "$HOST" "$root/scripts/"
cp "$FIXTURES"/* "$root/$FIXTURES/"
cat > "$root/scripts/guix_vm.sh" <<'SH'
#!/usr/bin/env bash
# stand-in: the guest answers each part as PART_FAILS says
case "$1" in
    start) echo start >> "$BOOTS"; rm -f "$BOOTS.dead" ;;
    ssh)
        shift 2
        case "$*" in
            *guest-gate.sh*)
                part=${!#}
                case " $PART_FAILS " in
                    *" $part "*) echo "PART-RESULT $part FAIL"; : > "$BOOTS.dead"; exit 1 ;;
                esac
                echo "PART-RESULT $part PASS" ;;
            true) [ ! -e "$BOOTS.dead" ] ;;
            *) cat > /dev/null ;;
        esac ;;
esac
SH
cat > "$tmp/guix" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$tmp/guix"
# Fake `guix` for substitutes tests: answers `guix publish` by listening on the
# --port given (via a bash TCP listener subshell is not a listener; use socat).
if command -v socat > /dev/null 2>&1; then
    cat > "$tmp/guix-pub" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = publish ]; then
    for a in "$@"; do case "$a" in --port=*) port=${a#--port=} ;; esac; done
    echo "port=$port" >> "$PUBLOG"
    exec socat TCP4-LISTEN:"$port",bind=127.0.0.1,reuseaddr,fork PIPE
elif [ "${1:-}" = repl ]; then
    shift 4
    case "${1:-}" in
        keygen) mkdir -p "$2"; : > "$2/publish.sec"; : > "$2/publish.pub"; exit 0 ;;
        item) echo "ITEM_PATH='/gnu/store/mmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmm-$2'"; echo "ITEM_HEX='00'"; exit 0 ;;
    esac
fi
exit 1
SH
    chmod +x "$tmp/guix-pub"
fi
host_run() {
    local tag="${3:-main}" sshport=2299
    [ -n "${3:-}" ] && sshport=""
    : > "$tmp/boots.$tag"
    rm -f "$tmp/boots.$tag.dead"
    out="$(BOOTS="$tmp/boots.$tag" PART_FAILS="$1" GUIX="${GUIX_FOR_HOST_RUN:-$tmp/guix}" \
        PUBLOG="${PUBLOG:-}" HASKELL_USE_PARTS="$2" GUIX_SSH_PORT="$sshport" HASKELL_USE_PUBLISH_PORT="${PUBPORT_FOR_HOST_RUN-8299}" \
        timeout 300 bash "$root/scripts/haskell_daemon_use_check.sh" 2>&1)"
    rc=$?
}
host_run "" "gc restart"
if [ "$rc" = 0 ] && grep -qx 'GATE-RESULT PASS' <<<"$out"; then
    ok 'the host passes when every part passes'
else
    not_ok 'the host passes when every part passes' "$out"
fi
host_run gc "substitutes package gc restart"
summary="$(sed -n 's/^PART //p' <<<"$out" | tr '\n' ' ')"
if [ "$rc" = 1 ] && grep -qx 'GATE-RESULT FAIL' <<<"$out" &&
    [ "$summary" = "substitutes: FAIL package: FAIL gc: FAIL restart: PASS " ]; then
    ok 'each part is reported on its own; a later one still runs'
else
    not_ok 'each part is reported on its own; a later one still runs' "$out"
fi
if [ "$(wc -l < "$tmp/boots.main")" = 2 ]; then
    ok 'a guest that stops answering is booted again'
else
    not_ok 'a guest that stops answering is booted again' "$out"
fi

if command -v socat > /dev/null 2>&1; then
    # Hold fixed default 8237 occupied: the gate with HASKELL_USE_PUBLISH_PORT
    # unset must pick another port and pass; two gates at once get different ports.
    socat TCP4-LISTEN:8237,bind=127.0.0.1,reuseaddr,fork PIPE &
    holder=$!
    sleep 0.5
    PUBLOG="$tmp/pub1.log"; : > "$PUBLOG"
    GUIX_FOR_HOST_RUN="$tmp/guix-pub" PUBPORT_FOR_HOST_RUN="" host_run "" "substitutes" main
    p1="$(sed -n 's/^port=//p' "$PUBLOG")"
    ok_not_fixed=0
    if [ "$rc" = 0 ] && [ -n "$p1" ] && [ "$p1" != 8237 ]; then ok_not_fixed=1; fi
    [ "$ok_not_fixed" = 1 ] && ok 'publish port is chosen free when 8237 is taken' || not_ok 'publish port is chosen free when 8237 is taken' "$out"
    kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null

    # Two concurrent runs without HASKELL_USE_PUBLISH_PORT get two distinct ports.
    ( PUBLOG="$tmp/puba.log" GUIX_FOR_HOST_RUN="$tmp/guix-pub" PUBPORT_FOR_HOST_RUN="" host_run "" "substitutes" a; echo "$rc" > "$tmp/rca" ) &
    ca=$!
    ( PUBLOG="$tmp/pubb.log" GUIX_FOR_HOST_RUN="$tmp/guix-pub" PUBPORT_FOR_HOST_RUN="" host_run "" "substitutes" b; echo "$rc" > "$tmp/rcb" ) &
    cb=$!
    wait "$ca" "$cb"
    pa="$(sed -n 's/^port=//p' "$tmp/puba.log" 2>/dev/null)"
    pb="$(sed -n 's/^port=//p' "$tmp/pubb.log" 2>/dev/null)"
    if [ -f "$tmp/rca" ] && [ -f "$tmp/rcb" ] && [ "$(cat "$tmp/rca")" = 0 ] && [ "$(cat "$tmp/rcb")" = 0 ] && [ -n "$pa" ] && [ -n "$pb" ] && [ "$pa" != "$pb" ]; then
        ok 'two gates at once choose two different publish ports'
    else
        not_ok 'two gates at once choose two different publish ports' "pa=$pa pb=$pb"
    fi
fi

# The Scheme halves need the goonix Guix; without it they are not checked.
GUIX="${GUIX:-guix}"
if ! "$GUIX" --version 2>/dev/null | head -n 1 | grep -q goonix; then
    ok 'Scheme usage checks skipped (needs goonix)'
else
    for f in client host; do
        rc=0
        out="$(HOME="$tmp" GUILE_AUTO_COMPILE=0 "$GUIX" repl -q -- "$FIXTURES/$f.scm" 2>&1)" || rc=$?
        if [ "$rc" = 2 ] && grep -q "^usage: $f.scm" <<<"$out"; then
            ok "$f.scm with no command prints its usage"
        else
            not_ok "$f.scm with no command prints its usage (exit $rc)" "$out"
        fi
    done
fi

echo "1..$number"
exit "$failures"
