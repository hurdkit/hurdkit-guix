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
few hundred MB across two capabilities with major GCs.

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

The gate is the same run natively in a GNU/Hurd guest.
