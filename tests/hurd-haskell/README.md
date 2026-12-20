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
`System.Timeout` on a stuck action,
on one that completes, and on a timed-out action whose own cleanup
(`finally`) still runs; cancellation of a thread blocked in `threadWaitRead`
and reuse of the descriptor afterwards; a weak-pointer finalizer that runs
only after garbage collection.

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
always pass, for root and for the unprivileged account alike. The
expectation for the launcher-free runs comes from the requested guest
policy (`HASKELL_PROBE_POLICY`), never from the limits a run prints:

- `stock` (the guest of `guix/hurd64-haskell-probe.scm`, on the
  distribution kernel): the plain `-N4` control run, as root and as the
  unprivileged account, is accepted only as a full pass or as the known
  startup failure - exit status 1 with exactly the worker-thread creation
  diagnostic and no `PROBE-BEGIN` line. Anything else fails the gate.
- `hurdkit` (strict; a guest whose kernel makes the per-task VM limit
  opt-in): every launcher-free run must pass - `-N1`, `-N2` and `-N4`,
  root and unprivileged, with every check PASS. Run on the stock guest
  this mode fails by design.

On the stock guest, plain `-N2` is not a control: at `-N2` the two OS
threads the bound-thread check creates with `forkOS` reach the same
per-task limit, and the run ends with `PROBE bound FAIL exception: user
error (Cannot create OS thread.)`. The check is reporting a real
failure of the kernel, not a probe fault; the launcher raises the limit
and the same run passes under the launcher. To see it on a stock guest:

```sh
HASKELL_PROBE_POLICY=stock bash scripts/haskell_probe_check.sh
# or, directly in the guest:
HurdProbe +RTS -N2 -RTS   # -> PROBE bound FAIL ... Cannot create OS thread.
```
