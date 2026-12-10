#!/usr/bin/env bash
# Build and run the Hurd Haskell runtime probe with the threaded runtime.
# Usage: gate.sh [GHC]   (GHC defaults to ghc in PATH)
set -euo pipefail
here=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ghc=${1:-ghc}
work=$(mktemp -d /tmp/hurd-haskell-probe-gate.XXXXXX)
trap 'rm -rf "$work"' EXIT
"$ghc" -threaded -rtsopts -with-rtsopts=-N -O2 \
    -outputdir "$work" -o "$work/HurdProbe" \
    "$here/HurdProbe.hs" "$here/probe.c"
"$work/HurdProbe" +RTS -N2
