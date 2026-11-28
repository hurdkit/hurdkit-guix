#!/usr/bin/env bash
# TAP: "guix shell" in this repository enters the default shell of flake.scm
# with the host tools of the make targets, and without the key options that
# the systems need. Runs GUIX (default: guix on PATH) in a scratch copy of the
# tracked files and compares the profile it enters with the one that
# evaluate-flake-shell resolves (tests/goonix-shell-resolve.scm). The profile
# of the shell is built; no system is.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1
GUIX="${GUIX:-guix}"
export GUILE_AUTO_COMPILE=0
if ! "$GUIX" flake --help >/dev/null 2>&1; then
    echo '1..0 # SKIP this guix has no flake command (goonix has)'
    exit 0
fi
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    echo '1..0 # SKIP under GitHub Actions: the flake evaluator'"'"'s container on a runner and the time limit of the job are untested'
    exit 0
fi
command -v git >/dev/null 2>&1 || { echo '1..0 # SKIP git is not available'; exit 0; }

work="$(mktemp -d "${TMPDIR:-/tmp}/hurdkit-guix-shell.XXXXXX")"
trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT
mkdir -p "$work/home" "$work/config/guix" "$work/cache"
chmod 700 "$work/home" "$work/config"
export HOME="$work/home" XDG_CONFIG_HOME="$work/config" XDG_CACHE_HOME="$work/cache"

# The tracked files only: no flake.local.scm, so no key option comes from
# this machine. "guix shell" enters a flake's shell only in a directory it
# is told to trust.
mkdir -p "$work/tree"
git ls-files -z | xargs -0 cp --parents -t "$work/tree"
git -C "$work/tree" init -q
git -C "$work/tree" add .
echo "$work/tree" > "$work/config/guix/shell-authorized-directories"
cd "$work/tree" || exit 1

number=0
failures=0
check() {
    local description="$1"; shift
    number=$((number + 1))
    if "$@" >"$work/result" 2>"$work/error"; then
        echo "ok $number - $description"
    else
        echo "not ok $number - $description"
        sed 's/^/# /' "$work/error" | tail -n 12
        failures=$((failures + 1))
    fi
}
stop_on_failure() {
    if ((failures)); then
        echo "1..$number"
        exit "$failures"
    fi
}

check 'the default shell resolves to a profile without key options' bash -c '
    "$1" repl -- "$2" "$3" >"$4" && grep -q "^PROFILE=/" "$4"' _ \
    "$GUIX" "$REPO_ROOT/tests/goonix-shell-resolve.scm" "$work/tree" "$work/resolved"
stop_on_failure
resolved="$(sed -n 's/^PROFILE=//p' "$work/resolved")"

# The commands that the make targets and scripts/ run on the host.
commands=(make qemu-system-x86_64 qemu-img qemu-nbd ssh ssh-keygen scp flock
          setsid partx e2fsck nbdfuse git gawk sed grep tar python3 tclsh socat
          convert)
# No "--" and no package: that is how "guix shell" enters the flake's shell.
check 'guix shell enters a profile' bash -c '
    guix="$1" out="$2"; shift 2
    {
        echo "echo ENV=\$GUIX_ENVIRONMENT"
        for command in "$@"; do
            echo "echo $command=\$(command -v $command)"
        done
        echo "python3 -c \"import pexpect\" && echo pexpect=yes"
        echo exit
    } | SHELL=/bin/sh "$guix" shell >"$out" && grep -q "^ENV=/" "$out"' _ \
    "$GUIX" "$work/entered" "${commands[@]}"
stop_on_failure
entered="$(sed -n 's/^ENV=//p' "$work/entered")"

check 'the entered profile is the default shell of the flake' \
    test "$entered" = "$resolved"
for command in "${commands[@]}"; do
    check "$command comes from the shell" bash -c '
        path="$(sed -n "s/^$2=//p" "$1")"
        [[ "$path" == "$3"/* ]] || { echo "$2: ${path:-not found}" >&2; exit 1; }' _ \
        "$work/entered" "$command" "$entered"
done
check 'python3 of the shell imports pexpect' grep -qx 'pexpect=yes' "$work/entered"

echo "1..$number"
exit "$failures"
