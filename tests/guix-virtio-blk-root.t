#!/usr/bin/env bash
# TAP: a system that inherits from a virtio-blk root one boots what it has
# changed, on virtio-blk, by default. Evaluation only: no daemon, no guest.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GUIX="${GUIX:-guix}"
if ! "$GUIX" --version 2>/dev/null | head -n 1 | grep -q goonix; then
    echo '1..0 # SKIP needs goonix (nix develop)'
    exit 0
fi
export GUILE_AUTO_COMPILE=0 REPO_ROOT
exec "$GUIX" repl -L "$REPO_ROOT/guix/modules" -- \
    "$REPO_ROOT/tests/guix-virtio-blk-root.scm"
