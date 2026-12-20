# Hurd Haskell runtime probe

A threaded Haskell program that checks the runtime facilities the goonix
Haskell daemon needs on GNU/Hurd, each under its own timeout. One line per
check:

```
PROBE <name> PASS|FAIL <detail>
```

and a non-zero exit status if any check fails. The checks are: threads
under `+RTS -N2` exchanging through an MVar; `threadDelay` and a
`registerDelay` timeout; an STM `atomically`/`retry` exchange between two
threads; waiting on a socketpair with `threadWaitRead`; a child process
with pipes and an exit code, and several children waited on at once; a
signal handler (`installHandler`, `raiseSignal`); monotonic time; an fcntl
record lock taken by one process and refused to a second; allocation of a
few hundred MB across two capabilities with major GCs; the number of
capabilities the runtime actually created (`getNumCapabilities`, and when
`PROBE_EXPECT_CAPS=N` is set in the environment, that the count equals N);
simultaneous bound OS threads (`forkOS`) that are each bound
(`isCurrentThreadBound`), start together, and increment one shared counter
without loss; STM updates from several threads contending on one TVar;
`System.Timeout` on a stuck action, on one that completes, and on a
timed-out action whose own cleanup (`finally`) still runs; cancellation of
a thread blocked in `threadWaitRead` and reuse of the descriptor
afterwards; a weak-pointer finalizer that runs only after garbage
collection.

Boot libraries only (`base`, `bytestring`, `containers`, `unix`, `process`,
`stm`, `time`) plus the C helpers in `probe.c` (socketpair, monotonic
clock, record locks). The lock check runs the probe itself in `locktry`
mode as the second process.

Build and run (any host, e.g. Linux to validate the probe's logic):

```sh
ghc -threaded -rtsopts -with-rtsopts=-N -O2 \
    -o HurdProbe HurdProbe.hs probe.c
./HurdProbe +RTS -N2
```

The gate is the same run natively in a GNU/Hurd guest
(`scripts/haskell_probe_check.sh`). Runs under `vm-limit-launcher` must
always pass, for root and for the unprivileged account alike.
Launcher-free runs are judged by an explicitly requested guest policy
(`HASKELL_PROBE_POLICY`), not by the limits a run happens to print:

- `stock` (the guest of `guix/hurd64-haskell-probe.scm`, where GNU Mach's
  default per-task VM limit is the guest's RAM): the plain `-N4` control
  run, as root and as the unprivileged account, is accepted as a full
  pass or as the known start-up failure - exit status 1 with exactly the
  worker-thread creation diagnostic and no `PROBE-BEGIN` line. Anything
  else fails the gate.
- `hurdkit` (strict; meant for a guest whose kernel makes the per-task VM
  limit opt-in): every launcher-free run must pass - `-N1`, `-N2` and
  `-N4`, root and unprivileged, with every check PASS.

The policy does not select the operating system; `GUIX_OS` does. The
strict launcher-free runs can therefore be pointed at the stock guest to
put its VM limit under pressure:

```sh
HASKELL_PROBE_POLICY=hurdkit GUIX_OS="$PWD/guix/hurd64-haskell-probe.scm" \
    bash scripts/haskell_probe_check.sh
```

On a guest whose default per-task VM limit is its RAM, the heap
reservation and the per-thread stacks can use it up, and creating a thread
can then fail: at start-up for a high capability count, or inside the
bound-thread check when `forkOS` creates its workers (the probe reports
that in the check's FAIL line). Raising the limit with `vm-limit-launcher`
lets the same runs pass. A kernel that makes the limit opt-in removes that
pressure; the strict policy is there to confirm that improvement holds,
not to require an old failure.
