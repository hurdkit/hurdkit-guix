#!/usr/bin/env bash
# TAP test: the Guix of the guest (guix/goonix.scm) is built from the same
# goonix commit that flake.lock pins for the host-side guix command, and
# the branch that the pin follows is the pin branch in both flake.nix and
# flake.lock, so `nix flake update` does not move it to another branch.
# A mismatch builds images with one Guix and runs another inside them.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
number=0
ok() { number=$((number + 1)); echo "ok $number - $*"; }
not_ok() { number=$((number + 1)); echo "not ok $number - $*"; }

lock_rev="$(python3 -I -c '
import json, sys
nodes = json.load(open(sys.argv[1]))["nodes"]
print(nodes[nodes["root"]["inputs"]["goonix"]]["locked"]["rev"])
' "$REPO_ROOT/flake.lock" 2>/dev/null)"
lock_ref="$(python3 -I -c '
import json, sys
nodes = json.load(open(sys.argv[1]))["nodes"]
print(nodes[nodes["root"]["inputs"]["goonix"]]["original"].get("ref", ""))
' "$REPO_ROOT/flake.lock" 2>/dev/null)"
nix_ref="$(sed -n 's|^[[:space:]]*inputs\.goonix\.url = "github:[^/]*/[^/]*/\([^"]*\)";$|\1|p' \
    "$REPO_ROOT/flake.nix")"
scm_rev="$(sed -n 's/^(define %goonix-commit "\([0-9a-f]*\)")$/\1/p' \
    "$REPO_ROOT/guix/goonix.scm")"

failures=0
if [[ ${#scm_rev} == 40 && ${#lock_rev} == 40 ]]; then
    ok 'both pins name a full commit'
else
    not_ok "could not read the pins (lock '$lock_rev', guix/goonix.scm '$scm_rev')"
    failures=1
fi
if [[ -n "$lock_rev" && "$scm_rev" == "$lock_rev" ]]; then
    ok 'guix/goonix.scm builds the goonix commit of flake.lock'
else
    not_ok "guix/goonix.scm builds $scm_rev, flake.lock pins $lock_rev"
    echo '# update %goonix-commit and its hash in guix/goonix.scm (see its header)'
    failures=1
fi
# The branch that flake.lock's original ref follows and that flake.nix
# names.  The pin is on daemon-hurd, the commit of the goonix branch which
# the guests go with; a pin that follows the goonix branch moves to
# whatever its tip is on the next `nix flake update`.  Comparing the two refs alone would
# not see both moved back together.
pin_branch=daemon-hurd
if [[ "$lock_ref" == "$pin_branch" && "$nix_ref" == "$pin_branch" ]]; then
    ok "flake.nix and flake.lock follow the goonix branch $pin_branch"
else
    not_ok "flake.lock's original ref is '$lock_ref', flake.nix names '$nix_ref', the pin branch is '$pin_branch'"
    echo '# name the pin branch in inputs.goonix.url and flake.lock original.ref'
    failures=1
fi
echo "1..$number"
exit "$failures"
