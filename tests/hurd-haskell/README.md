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

# Runtime checks against Linux

The same programs run natively on Linux and, cross-built, on GNU/Hurd; a
check that passes on Linux and not on the Hurd is a difference to explain.

```sh
./rts-check.sh                      # build with ghc and run here
./rts-check.sh build GHC OUTDIR     # GHC may be the cross compiler
./rts-check.sh run OUTDIR           # on the system the programs are for
```

A cross build needs GNU Mach's and the Hurd's headers, which are a package of
their own beside the C library. Outside of a Guix build the compiler does not
find them by itself:

```sh
export CROSS_C_INCLUDE_PATH=$(guix build -L guix/modules --no-grafts -e \
    '(cadr (car ((@ (guix packages) package-propagated-inputs)
                 (@@ (hurdkit packages haskell) %hurd-cross-libc))))')/include
```

`TickerEintr.hs`: unsafe and safe foreign calls that sleep in `nanosleep`
and `poll` must not fail with `EINTR` or return early, whatever thread makes
them, and the timer tick must still preempt.

`RtsChecks.hs`: a thread on every capability runs at the same time (skipped,
with the numbers, where as many plain C threads cannot either, as on one
CPU); safe foreign calls, and signal handlers, while every capability
is busy; thousands of `threadDelay` and `registerDelay` timers, none early;
descriptor waits on 400 pipes, which needs descriptors above 256, the limit
of select on the Hurd, and waits on such descriptors for writing, for the end
of a pipe and on a closed one, and (non-threaded) the exception for a
descriptor closed under a wait, below and above that limit; an idle
program collects and runs finalizers (`-I0.3`), and does not with `-I0`; a
program that only waits takes little processor time; the thread number the
eventlog records is each OS thread's own and never 0.

`WaitChurn.hs`, for as long as asked: bound and unbound threads that block on
each other through MVars, STM and safe foreign calls, while large objects
are allocated and collected and memory is mapped and unmapped.  A thread
outside the runtime reports progress and ends the run when some kind of
thread stops.

```sh
./wait-churn 600 +RTS -N4           # seconds; a second number: MiB held
```

`RtsLib.hs` with `rts_libmain.c`: a C program starts the runtime with
`hs_init` and calls a Haskell shared library from several threads.

`HeapCommit.hs` with `heap_commit.c`: the runtime uses freed heap blocks
again.  `reuse`: the machine's free memory must not keep falling while the
heap is filled, freed and filled again.  `race`: other threads map memory
meanwhile; none of it may land inside the heap, and the program must not die
with "Unable to commit".

```sh
./heap-commit reuse
./heap-commit race 60 +RTS -N2      # seconds
```

`FdModes.hs`: the mode of a `Handle` made from a descriptor, for a file
opened each way and for the two ends of a pipe.

`ExePath.hs` with `exe_path.c`: `getExecutablePath` and `executablePath`
name the program's own file when it is started by an absolute or relative
path, from `PATH`, through symbolic links, with `.` or `..` in the path or
from a removed directory, and fail or give nothing when the file has been
removed or cannot be reached.

A cross compiler needs GNU Mach's and the Hurd's headers for some of the C
files here: inside a Guix build it has them, elsewhere name their directory
in `CROSS_C_INCLUDE_PATH`.

The runner also builds one of the checks with `-prof`, and runs two
programs that make the runtime's memory calls without Haskell.
`decommit_check.c`: whether memory the runtime releases leaves the process,
and whether releasing or committing again part of a region gives the old
pages back to the machine.
`map_fixed_race.c`: whether committing part of a reserved range with
`mmap(MAP_FIXED)` leaves a hole that another thread's mapping can take.

Without `-threaded` there are no `forkOS`, `registerDelay` or idle
collection, and a foreign call stops every Haskell thread; those parts are
left out of the non-threaded runs.

`lib-suites.sh` builds and runs the test programs of the `unix` and `process`
libraries from the compiler's source release, without cabal; `shim/` holds
the few tasty functions they use.  `unix`'s `Test.hsc` is left out, as it
needs tasty-quickcheck; the modules it runs that have their own entry point
are built alone.

```sh
./lib-suites.sh build GHC ghc-9.10.2/libraries OUTDIR
./lib-suites.sh run OUTDIR          # on the system the programs are for
```

## Checks of single features

`features/` has one small program for each feature of the threaded runtime
which GHC's testsuite and the checks above do not reach: a change of the
number of capabilities under load, sparks, the collector's settings and the
non-moving collector, asynchronous exceptions, STM under contention, deadlock
detection, `forkProcess` (also while the parent's threads hold locks of the C
library), a C program which starts and stops the runtime,
the eventlog, heap profiles and statistics, and `+RTS -qa`.  Every result is
exact; time limits only guard, and a check which runs into one says
`FAIL STUCK` and how far it got.  Every check can also be run with its
property broken, in the program or by a runtime option, and then has to say
`FAIL`. The broken variant must give one failure verdict and exit with
status one. A crash, a time limit or a missing executable fails the run.

Use `features/features.sh list` for the individual names. For instance,
to check that replacing a watched descriptor wakes the old readers with
an error and that a fresh wait sees the replacement, run

```sh
RC_CAPS=2 RC_ONLY='fd-reuse' ./features/features.sh run OUTDIR
RC_CAPS=2 RC_ONLY='fd-reuse' ./features/features.sh mutants OUTDIR
```

The checks exercise these paths together with their callers.

* `Manager` and `Ports` cover readiness, cancellation, close, descriptor
  reuse and updated deadlines. `Ports` and `Files` also exercise buffered
  pipes, record and handle locks across processes, directory streams,
  relative opens, a pseudoterminal, a named semaphore and shared memory.
* `Bound`, `Children` and `Session` check native thread state, exception and
  signal masks, delivery to children, concurrent waits, exec and process
  groups. A child acknowledges its group and handler before an interrupt.
* `Marks` holds the thread of the non-moving collector at its start and at two
  places while the program ends, lets children of `forkProcess` collect and end,
  and pauses the runtime while other threads collect.
* `Stops` ends many programs while another thread stops all capabilities: to
  set their number, to fork, to pause the runtime, or to flush the event log.
  It also forks children while a C thread pauses the runtime.
* `Regions` and `Arena` exercise GC accounting, live references, finalizers,
  compact regions, mapped pages, callbacks and allocation limits. The
  thread enumeration check holds its workers at a gate during collection.
* `Enumerate`, `Embed` and `Objects` use the C runtime interfaces to pause
  execution, inspect roots, attach threads and check runtime hooks. They
  also exercise loading a shared object and accumulating coverage counts.
* `Options` and `Census` check argument processing, collector settings,
  eventlog flushes, requested heap samples and profiling eras. Building
  `Census` requires the compiler's profiling libraries.

Run in a fresh writable output directory. Keep `rc-loaded.so` beside the
programs. Use an isolated environment for the named IPC checks. They use
exclusive creation and unlink their names immediately after opening them.
Scratch files and reports stay in the output directory with `run` and
`mutants`.

`resize-busy` changes the number of capabilities while a thread on each only
allocates.  GHC 9.10.2 as released hangs in it: `setNumCapabilities` stops the
runtime's ticker, then waits for a thread of its own to run, which nothing
preempts.  `ghc-for-hurd` and `ghc-with-rts-fixes`, the compiler for Linux
which its results are compared with, carry GHC's later fix
(`guix/patches/ghc-rts-setnumcapabilities-ticker.patch`); a compiler without it
fails this check.

```sh
./features/features.sh GHC                    # build, run, run the broken ones
./features/features.sh build GHC OUTDIR
RC_REPEAT=20 ./features/features.sh run OUTDIR
./features/features.sh mutants OUTDIR
```

Where the system has no processor affinity, `affinity` says `SKIP` with the
error `sched_getaffinity` gives: the runtime itself says nothing and `-qa`
does nothing.  GHCi and Template Haskell need a compiler which runs on the
target, so nothing here covers them.
