# Opt-in Haskell daemon cleanup diagnostic

`scripts/haskell_daemon_cleanup_check.sh` boots the direct-daemon Hurdkit
guest, runs the concurrency gate from `tests/hurd-haskell-daemon`, and then inspects the
build directories left by failed daemon cleanup.  It is not part of the
default or CI targets.

The host ships the existing `tests/hurd-haskell-daemon/client.scm` and
`guest-gate.sh`, plus this directory's `guest-postmortem.sh`, in tar archives
over `scripts/guix_vm.sh ssh`, the transport used by the daemon
paths gate.  No guest file comes from a scratch path.  The guest checks all
three paths before it starts a client; a missing file is a setup failure, not
a daemon result.  The gate uses the functional daemon gate's actual builders;
it adds no probes to them.  After it finishes, the guest lists each
leftover `goonix-build-*` directory and its nodes, including active/passive
translators, stat types, permissions, owners and inodes.  It prints daemon
errors and one build log, then tries `rm -rf` on those leftovers as root and
records the exact error.  These are disposable guest files, not host store
objects.  The daemon's service state and a read-only store query are shown at
the end, and the guest is stopped cleanly.

Run it from the project development shell; the guest needs KVM.

Host dry-run (no guest or image):

```sh
GUIX_VM=/path/to/stub-guix_vm.sh \
  bash scripts/haskell_daemon_cleanup_check.sh
```

The stub prints argv and extracts each nonempty fixture archive; the check
compares every required file against the committed fixture and prints the
guest path it must occupy.  The stub's final no-output gate result is
expected to be classified as a failure by the host, proving that a quiet
stub cannot masquerade as a passing guest.
