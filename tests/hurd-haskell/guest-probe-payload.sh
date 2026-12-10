#!/usr/bin/env bash
# HS-9 stage 3: run the cross-built HurdProbe in the goonix Hurd
# guest (hurd64-haskell-probe.scm) on zergling2, over SSH, and
# compare with the Debian Hurd boot13 result.
set -uo pipefail
export HOME=/home/hurdkit XDG_RUNTIME_DIR=/run/user/1003 NIX_REMOTE=daemon
PKG=/var/lib/z2run/laptop-publish/goonix-459daa9
export PATH=$PKG/bin:$PATH
export GUIX=$PKG/bin/guix
export GUIX_DAEMON_SOCKET=/var/guix/daemon-socket/socket
export GUIX_STATE_DIRECTORY=/var/guix
export GUILE_LOAD_PATH=$PKG/share/guile/site/3.0
export GUILE_LOAD_COMPILED_PATH=$PKG/lib/guile/3.0/site-ccache
export GUIX_SUBSTITUTE_URLS="https://ci.guix.gnu.org https://bordeaux.guix.gnu.org"
D=/home/wrath/goonix/.worktrees/z2-jobs/hs9-guest-probe1
DFGB=$(df -BG /srv/z2-data | tail -1 | awk '{print $4}' | tr -d G)
echo DF_FREE_GB=$DFGB
if test "$DFGB" -lt 15; then echo DF_STOP; exit 3; fi
cd $D || exit 4

echo "=== probe store path (from the 8r build closure) ==="
PROBE=$($GUIX build --no-grafts -L guix/modules hurd-haskell-probe 2>probe-build-err.log) && echo "PROBE=$PROBE" || { echo "probe build failed"; tail -20 probe-build-err.log; exit 5; }

echo "=== building guest image (probe variant) ==="
GUIX_IMAGE_OPTS=--no-substitutes
export GUIX_IMAGE_OPTS
timeout 7200 make guix-image GUIX_SUDO=: GUIX_OS=guix/hurd64-haskell-probe.scm > image-build.log 2>&1
rc=$?
echo "IMAGE_RC=$rc"
tail -5 image-build.log
if test $rc -ne 0; then exit $rc; fi

cleanup() { bash scripts/guix_vm.sh stop >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "=== booting guest ==="
timeout 1200 bash scripts/guix_vm.sh start > guest-start.log 2>&1
rc=$?
echo "START_RC=$rc"
tail -8 guest-start.log
if test $rc -ne 0; then exit $rc; fi

echo "=== guest facts ==="
bash scripts/guix_vm.sh ssh root 'uname -a; ls -d /gnu/store/*gmp-6.3.0 2>/dev/null; ls /gnu/store/'"$PROBE"'/bin 2>/dev/null || find /gnu/store -maxdepth 2 -name HurdProbe 2>/dev/null' 2>&1 | tee guest-facts.txt

echo "=== running the probe in the guest ==="
timeout 600 bash scripts/guix_vm.sh ssh root "$PROBE/bin/HurdProbe +RTS -N2" 2>&1 | tee probe-run.txt
rc=$?
echo "PROBE_RC=$rc"
grep -E "PASS|FAIL|PROBE-" probe-run.txt | tail -15
echo "GUEST-PROBE-DONE rc=$rc"
exit $rc
