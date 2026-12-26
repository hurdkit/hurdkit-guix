# Daemon paths gate (Haskell daemon, direct guest)

The fixtures of `scripts/haskell_daemon_paths_check.sh`.  The host script
builds and boots the guest of `guix/hurd64-haskell-direct.scm` (the
direct Haskell daemon on Hurdkit's GNU Mach and Hurd), copies this
directory into `/tmp/hs-paths` and runs `guest-gate.sh` there as root.
The guest has no network: every derivation is built by its own daemon
from store-resident programs, and every substitute is disabled.

The guest has no other users to call: the Hurd has no `SO_PEERCRED`, so
the daemon cannot read a client's uid and treats every client as
untrusted, root included (the C++ daemon compiles out the same check on
the Hurd).  Operations that need a trusted client (repairing, the
session lock files) are therefore not asserted here.

## Files

- `client.scm`: one Guix client command per process (`guix repl -q --
  client.scm COMMAND ...`): `setup GATE NONCE` creates the gate
  derivations and prints shell assignments; `build DRV` builds one
  derivation and exits 0 on success, 1 on a build failure the daemon
  reported (`BUILD-FAILED`), 2 otherwise; `state PATH` asks the daemon
  whether PATH is valid and prints its text on one line; `ask` asks the
  daemon for its sessions (goonix operation 85); `unauth-archive FILE
  NONCE` writes an export archive of a nonexistent path signed by a fresh
  RSA-4096 key that is not in the guest's ACL.
- `guest-gate.sh`: the checks.  Prints `PASS:`/`FAIL:` lines and ends
  with `GATE-RESULT PASS` or `GATE-RESULT FAIL`; exit status 0 only if
  every check passed.

## Gate derivations

All are for the guest's system name `x86_64-gnu` and built by the
guest's bash.  Their names carry the run's nonce so an earlier run's
outputs cannot satisfy a later check.

- `two`: outputs `out` and `doc`.
- `dep`: input-addressed on `two`'s `out`; reads it, and writes its
  content and its store path into its own output (so the reference is
  discovered by the scanning registrar).
- `det`: always writes the same text.
- `nondet`: writes `$RANDOM-$$-$EPOCHREALTIME`, shell builtins only, so
  two builds differ.
- `arch`: the path exported, deleted and re-imported.

## Checks

1. Environment: `/hurd/proc` is `hurd-hurdkit`; `nproc` equals
   `GATE_EXPECT_CPUS` (the vCPUs the guest was booted with).
2. Service identity: the service command is the direct Haskell daemon
   package, resolves to the Haskell daemon binary, answers `--version`
   as the Haskell daemon; the binary's baked RTS flags ask for the online
   processors (`-N`, or `-maxN` with a limit) and the same binary takes that
   many capabilities in the guest (`+RTS -s` `TASKS:` line); operation 85
   reports the daemon's pid; when procfs
   shows that pid, its task has more threads than one.  A note says so
   if procfs omits it.
3. Archive key: the guest's key pair exists (generated with `guix
   archive --generate-key='(genkey (rsa (nbits 4:4096)))'` if not) and is
   authorized in the ACL.  The key type of the guest's own
   `signing-key.pub` is printed as a note, not a verdict.
4. Export: `guix archive --export` of a built path succeeds and the
   archive is non-empty.  The daemon signs it, spawning `guix
   authenticate` from its own process.
5. Delete and re-import: `guix gc -D` removes the path (invalid, gone);
   `guix archive --import` with the key authorized restores it with
   identical content.
6. Unauthorized key: an archive signed by a fresh RSA-4096 key that is not
   in the ACL is refused with `unauthorized public key`; its path is not
   in the store; the daemon serves the next request (same pid).
7. Store queries: `two`'s two outputs are valid with the expected
   content; `dep` builds and its output holds its input's content and
   store path.  `gc --references` of `dep` names `two`'s `out`;
   `--references` of `out` does not name `dep`; `--referrers` of `out`
   names `dep`; `--derivers` of `out` names `two`'s derivation and of
   `dep`'s output names `dep`'s derivation; `gc --verify=contents` over
   the store reports no corruption.
8. `guix build --check`: passes on `det` and the output is unchanged;
   fails on `nondet` with the `differs` error, the output still holds
   its first build's value and is valid, and no `-check` output is left.
9. End: same daemon pid, no client sessions left, the service kept its
   start time, `guix gc --list-live` answers.
