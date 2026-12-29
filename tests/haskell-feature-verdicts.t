#!/usr/bin/env bash
# A broken variant must be rejected by the check itself.
set -uo pipefail
dir=$(dirname "$0")/hurd-haskell/features
export RC_ONLY=resize
echo '1..9'
# The child shell running features.sh calls this exported function in
# place of timeout, so no compiler or built programs are required.
# shellcheck disable=SC2317,SC2329
timeout() {
    case $response in
        missing) return 127 ;;
        crash) echo "RTS threaded resize PASS result" ; return 139 ;;
        mixed) echo "RTS threaded resize PASS result" ; echo "RTS threaded resize FAIL other" ; return 1 ;;
        stuck) echo "RTS threaded resize FAIL STUCK" ; return 3 ;;
        wrong) echo "RTS threaded resize FAIL exit status zero" ;;
        ignored) echo "RTS threaded resize PASS unchanged" ;;
        detected) echo "RTS threaded resize FAIL wrong count" ; return 1 ;;
    esac
}
export -f timeout
number=0
failed=0
for response in missing crash mixed stuck wrong ignored detected; do
    number=$((number+1))
    rc=0
    out=$(response="$response" bash "$dir/features.sh" mutants "$dir" 2>&1) || rc=$?
    if [[ $response = detected ]]; then
        expected=0
        word='noticed:'
    else
        expected=1
        word='NOT NOTICED:'
    fi
    if [[ $rc = "$expected" && $out = *"MUTANT resize $word"* ]]; then
        echo "ok $number - $response"
    else
        echo "not ok $number - $response (exit $rc, expected $expected)"
        while IFS= read -r line; do printf '# %s\n' "$line"; done <<<"$out"
        failed=1
    fi
done
for choice in zero typo; do
    number=$((number+1))
    if [ "$choice" = zero ]; then
        export RC_REPEAT=0 RC_ONLY=resize
    else
        export RC_REPEAT=1 RC_ONLY='resize bogus'
    fi
    if response=ignored bash "$dir/features.sh" run "$dir" >/dev/null 2>&1; then
        echo "not ok $number - $choice accepted"
        failed=1
    else
        echo "ok $number - $choice rejected"
    fi
done
exit "$failed"
