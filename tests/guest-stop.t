#!/usr/bin/env bash
set -eu
GUIX_OS=/dev/null
source "$(dirname "$0")/../scripts/haskell_guest.sh"
guix_vm() { [[ $1 == stop ]] && return "$rc"; }
echo '1..3'
started=1 overall=0 rc=1
stop_guest overall
[[ $overall == 1 && $started == 0 ]]
echo 'ok 1 - failed shutdown fails the gate'
rc=0
stop_guest overall
[[ $overall == 1 ]]
echo 'ok 2 - repeated cleanup preserves failure'
started=1 status=0
stop_guest
[[ $status == 0 && $started == 0 ]]
echo 'ok 3 - successful shutdown preserves success'
