# GHC testsuite gate

`make ghc-suite-check` (inside `nix develop`) runs GHC's tests on the Hurd with `ghc-for-hurd`
and upstream's `runtests.py`, each program in a Hurd guest over SSH through `wrapper.sh`.
`make ghc-suite-linux` runs them on the host with `ghc-with-rts-fixes`. `make ghc-suite-full`
runs all groups in every way the compiler has.

## What it runs

- Packages: `ghc-for-hurd`, `ghc-with-rts-fixes`, `ghc-testsuite-source` (the testsuite origin
  of `ghc-for-hurd` from `downloads.haskell.org` merged with its `libraries/base/tests`,
  `libraries/stm/tests` and `rts`), and host `ghc-9.10` for `hpc`/`hp2ps`.
  `inputs.scm` only prints package expressions; the script runs `guix build` on them.
- Groups `concurrent`, `stm`, `rts`, `ffi`, `base` in ways `normal threaded1` by default, with
  upstream's own time limits (`config.timeout * run_timeout_multiplier`), never lengthened.
- Guest `GUIX_OS` (default `guix/hurd64-haskell-direct.scm`) in `GUIX_DIR`, booted with
  `default_pset_cpus` on its boot line and `kvm-pit.lost_tick_policy=discard`. The gate refuses
  to run (exit 2) if `/proc/cmdline` lacks `default_pset_cpus=`. Serial logs of every boot are
  kept numbered under the run directory.
- Cross builds use `CROSS_C_INCLUDE_PATH` (GNU Mach and Hurd headers) and `GHC_TEST_CC` plus
  `hsc2hs --cross-compile`. Target `libgmp` and `libffi` directories are added as link rpaths
  (from the compiler's store references, never hard-coded). Interpreter and `makefile_test`
  tests are skipped by the driver in cross runs and counted as skipped. `T17414` is skipped by
  name (`hurdkit/gnumach#62`).
- `wrapper.sh` caches test directories by hash on the guest (keeping only a bounded number of
  archives so the guest's root disk never fills), stages them before each timed run, extracts
  fresh per run, sets a guest-side limit above the driver's own, keeps `/dev/null`, file and
  stream stdin distinct, keeps stderr clean of harness text, and fails on leftover processes.
- If SSH fails, `wrapper.sh` probes three times, 10 s apart; only then it writes
  `GHC_SUITE_GUEST_FAILMARK` and exits 97. The gate marks the attempt incomplete,
  marks open cases `HUNG`, boots afresh and runs the cases still lacking a result
  (keeping each test's own upstream `only_ways`, such as `threaded1`-only tests).
  Cases that were `HUNG` in an interrupted attempt stay `HUNG` (`HUNG` is never
  excused, even when the rerun passes), and the gate fails (exit 1).

## How to start it

```sh
nix develop --no-write-lock-file .#default
make ghc-suite-check
make ghc-suite-linux
make ghc-suite-full
GHC_SUITES=concurrent GHC_ONLY="concurrent:conc001 concurrent:conc004" make ghc-suite-check
GHC_SUITE_CPUS=2 make ghc-suite-check
```

`scripts/ghc_suite_check.sh build` builds compiler, sources and guest image and stops without booting.

| variable | default | meaning |
|---|---|---|
| `GHC_SUITES` | `concurrent stm rts ffi base` | groups to run, or `all` |
| `GHC_WAYS` | `normal threaded1` | ways to run, or `all` |
| `GHC_CAPS` | empty | sets `-N<N>` on threaded ways (`threaded*` and ways carrying `-N`) |
| `GHC_ONLY` | empty | `GROUP:TEST` words to run |
| `GHC_THREADS` | `2` | driver `--threads` |
| `GHC_GROUP_TIMEOUT` | `5400` (`43200` for `full`) | seconds per group attempt |
| `GHC_KNOWN_FAILURES` | `known-failures.tsv` / `linux-known-failures.tsv` | list file |
| `GHC_RESULTS_DIR` | `img/ghc-suite-results` | parent of `run.*` result directories |
| `GHC_EXCLUDE_EXTRA` | empty | extra test names to skip |
| `GHC_SUITE_CPUS` | `GUIX_CPUS` or `1` | guest virtual CPUs and `default_pset_cpus` on boot line |
| `GHC_SUITE_SWAP` | `1` | attach a dedicated raw swap disk (`0` disables swap) |
| `GUIX_MEMORY` | `4096` | guest RAM in MiB |
| `GUIX_SSH_PORT` | free loopback port | host SSH port |
| `GUIX_DIR` | `img/guix-ghc-suite` | image, overlay, serial logs, `guest-os.scm` |
| `GUIX_OS` | `guix/hurd64-haskell-direct.scm` | system declaration |

## What the list means

Rows in `known-failures.tsv` (Hurd) and `linux-known-failures.tsv` (Linux) are tab-separated:

```
GROUP <TAB> TEST <TAB> WAY <TAB> WHY
sometimes <TAB> GROUP <TAB> TEST <TAB> WAY <TAB> WHY
skip <TAB> GROUP <TAB> TEST <TAB> WAY <TAB> WHY
```

`skip` omits exactly that test in that way on the Hurd (through upstream's
`omit_ways`, counted as skipped, never passed) and prints `SKIP-LISTED` with its
reason; it never runs on the Linux half. For example `IOManager` in way `normal`
is skipped on a guest whose Hurd lacks the `libpipe` `pipe_pair_select` fix,
because it kills `pflocal` and every session with it.

`WHY` begins with `Linux too: ` or `open: `, or names a `hurdkit/...#N` request. Unlisted
failures (`FAIL`), `HUNG`, `NO-VERDICT` and `INCOMPLETE` fail the gate (exit 1); exit 2 means
bad arguments, a malformed list or a guest without `default_pset_cpus=`. `HUNG` is never
excused. Listed failures print `KNOWN` and are excused; listed rows passing now print
`NOW-PASSING` without failing, except `sometimes` rows. `fragile-fail` prints `FRAGILE-FAIL`
and counts as `fragile-fail=N` in `GATE-SUMMARY` without failing, as upstream does.
A line of `results.tsv` with way `none` is a failure of that test as a whole.
