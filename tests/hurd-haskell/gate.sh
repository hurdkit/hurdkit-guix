#!/usr/bin/env bash
# Build and run the Hurd Haskell runtime probe with the threaded runtime.
# Usage: gate.sh [GHC] [N...]   (GHC defaults to ghc in PATH, N defaults to 1 2 4)
# Each run must print PROBE-ALL PASS, no PROBE ... FAIL line, and exit 0.
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ghc=${1:-ghc}
shift || true
if (($#)); then counts=("$@"); else counts=(1 2 4); fi
work=$(mktemp -d /tmp/hurd-haskell-probe-gate.XXXXXX)
trap 'rm -rf "$work"' EXIT
"$ghc" -threaded -rtsopts -with-rtsopts=-N -O2 \
    -outputdir "$work" -o "$work/HurdProbe" \
    "$here/HurdProbe.hs" "$here/probe.c"
status=0
for n in "${counts[@]}"; do
    echo "# probe -N$n"
    out="$work/out-$n"
    if PROBE_EXPECT_CAPS="$n" timeout --kill-after=5 120 \
        "$work/HurdProbe" +RTS "-N$n" -RTS >"$out" 2>&1 \
        && grep -q 'PROBE-ALL PASS' "$out" \
        && ! grep -q '^PROBE .* FAIL' "$out"; then
        cat "$out"
        echo "PASS: probe -N$n"
    else
        cat "$out"
        echo "FAIL: probe -N$n"
        status=1
    fi
done
exit "$status"
