# Hurd Haskell daemon gate

The functional gate of the guest's Haskell `guix-daemon`
(`guix/hurd64-haskell-daemon.scm`, on Hurdkit's GNU Mach and Hurd in
`guix/hurd64-haskell-daemon-hurdkit.scm`). `make haskell-daemon-check`
(build it in `nix develop`) runs `scripts/haskell_daemon_check.sh`: it
builds the guest image, boots it with `GUIX_CPUS=2`, copies the files of
this directory into it and runs `guest-gate.sh` there as root.

`guest-gate.sh` drives the running service with real Guix clients and
ends in `GATE-RESULT PASS` only when every check holds:

- the guest is the Hurdkit guest (`uname -a` names it, `/hurd/proc` is the
  `hurd-hurdkit` server, `nproc` is at least 2);
- the service is the Haskell daemon: its program answers `--version` as
  `guix-daemon (GNU Guix)` with a version string different from the
  client's (the C++ daemon prints the client's), and it answers goonix
  operation 85 (`(guix daemon-sessions)`: `client.scm ask`) with a report
  naming its sessions — the C++ daemon names none. Nothing requires or
  rejects a launcher around the daemon. Lock files in the report are not
  checked: only a trusted client is given them, and the Hurd's socket
  credentials (SO_PEERCRED) are not available to the daemon, so its
  client is untrusted; the sessions' client PIDs and builder children
  are reported to any client;
- two clients on one derivation: one builder start in total, while both
  wait the session report shows one session holding the builder child
  and one session holding none, both clients succeed and the output
  holds the expected content;
- two clients on independent derivations whose builders each wait for the
  other's start marker: both succeed only if both builders were started
  and ran at the same time, and the session report shows both sessions
  with a child; both outputs hold their expected content;
- a builder that fails its first run once (a marker of its own makes the
  retry succeed): the client gets the daemon's failure, no output is
  valid, and the retry succeeds with the expected content;
- a client killed with SIGKILL mid-build: the daemon stops that client's
  builder (its process ends), no session is left, the output is not
  valid, and a new client's build of the same derivation succeeds;
- one derivation built through `guix build`; `guix gc --list-live`
  answers; the daemon's pid and the service's start time are unchanged
  from the beginning to the end; no session is left.

`client.scm` is the client: `setup` creates the derivations (a bash
builder synchronising through marker files in the gate directory, one
derivation of each kind, named by the run's nonce so no earlier run's
outputs can be reused), `build` is one build request on one connection
(no substitutes, no offload, `build-max-jobs` 2), `state` prints a
path's validity and contents, `ask` sends operation 85.

The concurrency checks prove simultaneous clients and overlapping
builders on one CPU, with marker files and bounded polling instead of
waits on time. On the Hurdkit kernel at its pin every CPU except 0 is in
the slave processor set, so a task runs on one CPU whatever its
capability count; a run here does not show execution on several CPUs.

Environment: `GUIX_OS` selects the guest declaration (default
`guix/hurd64-haskell-daemon-hurdkit.scm`), `GUIX_DIR`, `GUIX_SSH_PORT`,
`GUIX_CPUS`, `HASKELL_DAEMON_GUEST_TIMEOUT` (the guest half's time limit
in seconds).
