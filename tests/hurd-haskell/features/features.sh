#!/usr/bin/env bash
# Build and run the checks of single features of the threaded runtime.
#
#   features.sh [GHC]             build here, run, and run the broken variants
#   features.sh build GHC OUTDIR  GHC may be a cross compiler
#   features.sh run OUTDIR        on the system the programs are for
#   features.sh mutants OUTDIR    every check with its property broken, in the
#                                 program or by a runtime option, must say FAIL
#   features.sh list              the names of the checks
#
# run prints one verdict line per check and run, then one line per check with
# the count, and exits non-zero if any run failed, timed out or gave no
# verdict.  RC_CAPS is the number of capabilities (default 4), RC_REPEAT the
# number of runs of each check (default 1), RC_ONLY a list of checks,
# RC_GUARD_SCALE a factor for the time limits (default 1).
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)

die() { echo "features: $*" >&2; exit 2; }

programs='Resize Sparks Gc Marks Stops Async Stm Deadlock Fork ForkLocks Eventlog Reports Affinity Manager Bound Children Files Regions Enumerate Options Ports Session Arena Census Objects'

# PROGRAM|CHECK|runtime options|broken: argument|broken: runtime options
# @ stands for the number of capabilities.
table() {
    cat <<'TABLE'
Resize|resize|-N@|mutant|-N@
Resize|resize-busy|-N@|mutant|-N@
Sparks|sparks||mutant|
Gc|gc-parallel|-N@ -T||-N@ -qg -T
Gc|gc-threads|-N@ -qn2 -T||-N@ -qg -T
Gc|gc-serial|-N@ -qg -T||-N@ -T
Gc|gc-nursery|-N@ -A64k -T||-N@ -A64m -T
Gc|gc-idle|-N@ -I0.01 -A64m -T||-N@ -I0 -A64m -T
Gc|nonmoving||mutant|
Marks|mark-start||mutant|
Marks|mark-exit||mutant|
Marks|mark-sync||mutant|
Marks|mark-fork||mutant|
Marks|mark-pause||mutant|
Marks|mark-last||mutant|
Marks|mark-copy||mutant|
Stops|end-caps||mutant|
Stops|end-fork||mutant|
Stops|end-pause||mutant|
Stops|end-flush||mutant|
Stops|fork-pause||mutant|
Async|throwto-caps|-N@|mutant|-N@
Async|throwto-rounds|-N@|mutant|-N@
Async|throwto-mvar|-N@|mutant|-N@
Async|throwto-stm|-N@|mutant|-N@
Async|throwto-safe|-N@|mutant|-N@
Async|throwto-interruptible|-N@|mutant|-N@
Async|mask|-N@|mutant|-N@
Async|uninterruptible-mask|-N@|mutant|-N@
Async|timeout-load|-N@|mutant|-N@
Stm|stm-accounts|-N@|mutant|-N@
Stm|stm-retry|-N@|mutant|-N@
Deadlock|blocked-mvar|-N@|mutant|-N@
Deadlock|blocked-stm|-N@|mutant|-N@
Deadlock|blocked-bound|-N@|mutant|-N@
Deadlock|blocked-finalizer|-N@|mutant|-N@
Fork|fork-process|-N@|mutant|-N@
ForkLocks|fork-locks|-N@|mutant|-N@
Manager|write-stm|-N@|mutant|-N@
Manager|close-stm|-N@|mutant|-N@
Manager|close-callback|-N@|mutant|-N@
Manager|timer-update|-N@|mutant|-N@
Bound|bound-slots|-N@|mutant|-N@
Bound|fork-unmask|-N@|mutant|-N@
Children|child-group|-N@|mutant|-N@
Children|signal-info|-N@|mutant|-N@
Files|fd-relative|-N@|mutant|-N@
Files|handle-lock|-N@|mutant|-N@
Files|pty-mode|-N@|mutant|-N@
Files|named-sem|-N@|mutant|-N@
Files|shared-fd|-N@|mutant|-N@
Regions|compact-copy|-N@|mutant|-N@
Regions|weak-once|-N@|mutant|-N@
Regions|pinned-gc|-N@ -T|mutant|-N@ -T
Regions|cpu-accounting|-N@ -T|mutant|-N@ -T
Enumerate|pause-roots|-N@|mutant|-N@
Enumerate|attached-threads|-N@|mutant|-N@
Enumerate|loaded-code|-N@|mutant|-N@
Options|startup-options|-N@|mutant|-N@
Options|gc-options|-N@ -G3 -Z -F3 -Fd2 -qg1 -qb2 --disable-delayed-os-memory-return -AL2m -O1m -H32m -m4 -M256m -Mgrace=1m -Iw1||-N@ -G2 -Z -F3 -Fd2 -qg1 -qb2 --disable-delayed-os-memory-return -AL2m -O1m -H32m -m4 -M256m -Mgrace=1m -Iw1
Options|flush-events|-N@|mutant|-N@
Options|manual-census|-N@|mutant|-N@
Objects|rts-loader|-N@ --write-tix-file=no|mutant|-N@ --write-tix-file=no
Objects|coverage-file|-N@ --write-tix-file=no|mutant|-N@ --write-tix-file=no
Census|profile-era|-N@|mutant|-N@
Embed|embed-hooks|-N@ -l|mutant|-N@ -l
Arena|mapped-file|-N@|mutant|-N@
Arena|many-workers|-N@|mutant|-N@
Arena|stable-callback|-N@|mutant|-N@
Arena|allocation-off|-N@|mutant|-N@
Session|signal-mask|-N@|mutant|-N@
Session|exec-session|-N@|mutant|-N@
Session|child-term|-N@|mutant|-N@
Ports|fd-reuse|-N@|mutant|-N@
Ports|pipe-buffer|-N@|mutant|-N@
Ports|record-lock|-N@|mutant|-N@
Ports|dir-stream|-N@|mutant|-N@
init-check|c-callers||mutant|
init-check|init-twice||mutant|
init-check|reinit||mutant|
Eventlog|eventlog-form||mutant|
Eventlog|eventlog||mutant|
Reports|heap-profile||mutant|
Reports|stats||mutant|
Affinity|affinity|-N@ -qa||-N@
TABLE
}

build() {
    local ghc=$1 out=$2 p extra cc
    mkdir -p "$out" || die "cannot create $out"
    out=$(CDPATH='' cd -- "$out" && pwd)
    cp "$here"/*.hs "$here"/*.c "$here/features.sh" "$out/" || die 'cannot copy sources'
    cd "$out" || die "cannot enter $out"
    local flags=(-threaded -O2 -fno-omit-yields -rtsopts)
    cc=$("$ghc" --info | sed -n 's/.*("C compiler command","\([^"]*\)").*/\1/p')
    "$cc" -shared -fPIC -o rc-loaded.so loaded.c || die 'cannot build the test library'
    "$ghc" -threaded -O2 -no-hs-main -outputdir o-Embed -o Embed embed.c -optl-pthread \
        || die 'cannot build the embedding check'
    for p in $programs; do
        extra=()
        case $p in
            Async|Affinity) extra=(features.c) ;;
            Bound) extra=(bound.c) ;;
            Arena) extra=(arena.c) ;;
            Marks) extra=(marks.c) ;;
            Stops) extra=(stops.c) ;;
            Census) extra=(-prof -fprof-auto) ;;
            Objects) extra=(-fhpc -hpcdir "o-$p") ;;
            Enumerate) extra=(enumerate.c) ;;
        esac
        "$ghc" "${flags[@]}" -outputdir "o-$p" -o "$p" "$p.hs" \
            ${extra[@]+"${extra[@]}"} -optl-pthread > "build-$p.log" 2>&1 \
            || { cat "build-$p.log" >&2; die "$p does not build"; }
    done
    # the Haskell half first: the C half includes its stub header
    { "$ghc" -threaded -O2 -outputdir o-init -stubdir stubs -c InitLib.hs \
      && "$ghc" -threaded -O2 -no-hs-main -outputdir o-init -stubdir stubs -optc-Istubs -Istubs \
          -o init-check InitLib.hs init_main.c -optl-pthread
    } > build-init.log 2>&1 || { cat build-init.log >&2; die 'init-check does not build'; }
}

# run_one LIMIT PROGRAM CHECK ARGUMENT OPTIONS: the output of one run; a run
# without a verdict line gets a FAIL one. Return nonzero for a missing
# or inconsistent verdict so it cannot count as detecting a mutant.
run_one() {
    local limit=$1 program=$2 check=$3 argument=$4 options=$5 out verdict rc=0
    local -a command=("./$program" "$check")
    [ -z "$argument" ] || command+=("$argument")
    # shellcheck disable=SC2206
    [ -z "$options" ] || command+=(+RTS $options -RTS)
    out=$(timeout --kill-after=5 "$limit" "${command[@]}" 2>&1) || rc=$?
    printf '%s\n' "$out"
    verdict=$(grep -E "^RTS threaded $check (PASS|FAIL|SKIP) " <<<"$out")
    if [ -z "$verdict" ]; then
        echo "RTS threaded $check FAIL no verdict, exit=$rc: ${command[*]}"
        return 2
    elif [[ $verdict = *$'\n'* ]]; then
        echo "RTS threaded $check FAIL more than one verdict: ${command[*]}"
        return 2
    elif [[ $verdict = "RTS threaded $check FAIL "* ]]; then
        [ "$rc" = 1 ] || return 2
    elif [ "$rc" != 0 ]; then
        echo "RTS threaded $check FAIL exit=$rc after its verdict: ${command[*]}"
        return 2
    fi
}

validate_selection() {
    local name known
    local -a chosen
    [ -n "${RC_ONLY:-}" ] || return 0
    known=$(table | cut -d'|' -f2)
    read -ra chosen <<<"${RC_ONLY//$'\n'/ }"
    [ "${#chosen[@]}" -gt 0 ] || die 'no checks selected'
    for name in "${chosen[@]}"; do
        grep -Fxq -- "$name" <<<"$known" || die "unknown check $name"
    done
    RC_ONLY="${chosen[*]}"
}

selected() {
    [ -z "${RC_ONLY:-}" ] && return 0
    case " $RC_ONLY " in *" $1 "*) return 0 ;; esac
    return 1
}

run() {
    local out=$1 caps=${RC_CAPS:-4} repeat=${RC_REPEAT:-1} status=0
    local program check options broken_arg broken_options i said pass fail skip start limit
    local scale=${RC_GUARD_SCALE:-1}
    local -a summary=()
    [[ $repeat =~ ^[1-9][0-9]*$ ]] || die 'RC_REPEAT must be a positive integer'
    validate_selection
    cd "$out" || die "cannot enter $out"
    while IFS='|' read -r program check options broken_arg broken_options <&3; do
        selected "$check" || continue
        pass=0 fail=0 skip=0 start=$SECONDS
        # a hung resize-busy mostly cannot report itself: end it sooner
        limit=$((240 * scale))
        [ "$check" != resize-busy ] || limit=$((90 * scale))
        for ((i = 0; i < repeat; i++)); do
            said=$(run_one "$limit" "$program" "$check" '' "${options//@/$caps}") || status=1
            printf '%s\n' "$said"
            if printf '%s\n' "$said" | grep -q "^RTS threaded $check FAIL "; then
                fail=$((fail + 1))
            elif printf '%s\n' "$said" | grep -q "^RTS threaded $check SKIP "; then
                skip=$((skip + 1))
            else
                pass=$((pass + 1))
            fi
        done
        [ "$fail" = 0 ] || status=1
        summary+=("COUNT $check passed=$pass failed=$fail skipped=$skip of $repeat seconds=$((SECONDS - start))")
    done 3< <(table)
    printf '%s\n' "${summary[@]}"
    local verdict=PASS
    [ "$status" = 0 ] || verdict=FAIL
    echo "FEATURES $verdict capabilities=$caps"
    return "$status"
}

mutants() {
    local out=$1 caps=${RC_CAPS:-4} status=0
    local program check options broken_arg broken_options said
    validate_selection
    cd "$out" || die "cannot enter $out"
    while IFS='|' read -r program check options broken_arg broken_options <&3; do
        selected "$check" || continue
        if ! said=$(run_one $((240 * ${RC_GUARD_SCALE:-1})) "$program" "$check" "$broken_arg" "${broken_options//@/$caps}"); then
            status=1
            echo "MUTANT $check NOT NOTICED: $said"
        elif printf '%s\n' "$said" | grep -q "^RTS threaded $check FAIL "; then
            echo "MUTANT $check noticed: $(printf '%s\n' "$said" | grep -m1 "^RTS threaded $check FAIL " | cut -c1-220)"
        elif printf '%s\n' "$said" | grep -q "^RTS threaded $check SKIP "; then
            echo "MUTANT $check not applicable here"
        else
            status=1
            echo "MUTANT $check NOT NOTICED: $(printf '%s\n' "$said" | tail -n 3 | tr '\n' ' ')"
        fi
    done 3< <(table)
    local verdict=PASS
    [ "$status" = 0 ] || verdict=FAIL
    echo "MUTANTS $verdict capabilities=$caps"
    return "$status"
}

case ${1:-} in
    build) [ $# = 3 ] || die 'usage: features.sh build GHC OUTDIR'; build "$2" "$3" ;;
    run) [ $# = 2 ] || die 'usage: features.sh run OUTDIR'; run "$2" ;;
    mutants) [ $# = 2 ] || die 'usage: features.sh mutants OUTDIR'; mutants "$2" ;;
    list) table | cut -d'|' -f2 ;;
    *)
        work=$(mktemp -d "${TMPDIR:-/tmp}/features.XXXXXX") || die 'no work directory'
        trap 'rm -rf "$work"' EXIT
        (build "${1:-ghc}" "$work") || exit 2
        status=0
        (run "$work") || status=1
        (mutants "$work") || status=1
        exit "$status"
        ;;
esac
