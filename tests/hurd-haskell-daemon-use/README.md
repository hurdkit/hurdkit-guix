# Haskell daemon: use gate

`make haskell-daemon-use-check` (run inside `nix develop`) builds and boots the
direct-daemon guest `guix/hurd64-haskell-direct.scm`, whose `guix-daemon` is
goonix's Haskell daemon directly (no launcher and no C++ daemon beside it), and
uses that daemon the way a system does. Each part runs and is reported on its
own; a part that fails does not stop the others, and a guest that no longer
answers over SSH is booted again before the next part.

## What it needs

- A host running goonix's daemon (`guix` in `nix develop` talks to it), with
  QEMU (`qemu-system-x86_64`, `qemu-img`), `ssh`, `ssh-keygen`, `flock` and
  `timeout`, all of which `nix develop` provides. `/dev/kvm` is used when
  readable and writable; without KVM the guest runs unaccelerated and every
  part takes several times longer.
- Two TCP ports on `127.0.0.1`: `GUIX_SSH_PORT` for SSH to the guest and, for
  `substitutes`, `HASKELL_USE_PUBLISH_PORT` on which this host runs
  `guix publish` for the guest (reached by the guest at `10.0.2.2`, QEMU's
  host loopback address). Both are chosen free by the gate when their
  variable is unset; set either variable only to choose the port yourself.
  Give each run its own `GUIX_DIR` if several runs happen on one machine,
  because `GUIX_DIR` holds the pid file, monitor socket, serial log and
  disposable boot overlay.
- For `package` and `packages`:
  - the inputs of `HASKELL_USE_PACKAGE` (`hello` by default) or the batch below for `x86_64-gnu`
    must be in this host's store or offered by a substitute server this host
    can reach. Nothing is built on the host: if an input would have to be
    built, the part fails before fetching anything.
  - an archive signing key on this host, `GUIX_HOST_SIGNING_KEY` (default
    `/etc/guix/signing-key.pub`, created with `make guix-authorize-host`). The
    archive of the inputs is exported and signed by the host's daemon, so
    that key must be the daemon's own signing key. The guest is given the
    public key by `guix/hurd64.scm` when `/etc/guix/signing-key.pub` exists
    when the image is built, and the gate also authorizes it in the running
    guest before importing.
- Nothing in the guest reaches the internet.

## Time

- The image of a new goonix pin cross-compiles goonix and the Haskell daemon
  for GNU/Hurd, for which there are no substitutes: that takes hours. Once
  they are in the store, building the image is quick.
- A boot that does not answer within `GUIX_BOOT_TIMEOUT` seconds is tried
  again with a fresh overlay, `GUIX_BOOT_ATTEMPTS` times in all.
- Each part has a limit in the guest, and 300 s more on this side of the SSH
  connection:

| part | limit |
|---|---|
| `substitutes` | 30 min |
| `package` | 2 h; before that 1 h to collect the inputs on this host and 2 h to import them |
| `packages` | 70 min for the batch, at most 40 min per build command, with the same input limits as `package` |
| `gc` | 2 h |
| `restart` | 1 h |
| `slots` | 30 min |
| `wal` | 30 min |

The script prints `PART-SECONDS <part> <n>` for each part and `GATE-SECONDS <n>`
for the run from first part to last. `HASKELL_USE_PARTS` selects parts (default
`substitutes package gc restart slots wal`); for example `HASKELL_USE_PARTS=gc` runs one.
Use `GUIX_CPUS=4 HASKELL_USE_PARTS=packages make haskell-daemon-use-check`
for the parallel batch. When both source tests are selected the second
gets a fresh overlay so it must build its own copy of `hello`.

## What each part shows

| part | what it does | it fails when |
|---|---|---|
| `substitutes` | this host serves one fresh item with `guix publish` under a fresh RSA-4096 key; the guest asks for a fixed-output derivation of that item with that server before and after authorizing the key | the item is taken from an unauthorized server, the unauthorized request did not fall back to building, or once authorized the item was built instead of downloaded or arrived with the wrong content |
| `package` | the build host collects the build inputs of `HASKELL_USE_PACKAGE` (`hello`) for `x86_64-gnu` without building them, exports and delivers them to the guest; the guest builds the package from source with substitutes off | the inputs cannot be obtained without building or do not fit in the guest's disk, more than the package itself (plus its builder's modules) is left to build, the built program does not run and print its greeting, or the output's recorded deriver is not the derivation built |
| `packages` | build hello, sed, grep, diffutils, findutils, m4, which, time and ed together with four jobs, one core each, package tests enabled and substitutes off, then repeat with `--check` | missing inputs, unexpected or cached builds, a failed build or comparison, a missing output or wrong deriver, or a change of daemon PID |
| `gc` | one item is built with a root and one without, then a full `guix gc`, `guix gc --verify=contents`, and a new build | the collection fails, the wrong item is kept or deleted, verification reports damage, or a new derivation does not build afterwards |
| `restart` | `herd restart guix-daemon` while one client is idle and one is building `hold-builder.sh`'s derivation; the same derivation is then built again while the first builder, if it outlived its daemon, is told to write into the output, and again after the output is valid | `herd restart` fails, a client stays waiting or ends cleanly as if nothing happened, an interrupted output is left valid, the derivation fails to build again, a builder is left holding a lock or session, `guix gc --verify=contents` finds damage, or an old builder changes the rebuilt or valid output |
| `slots` | on a private store and daemon with `--max-jobs=1`, clients holding limit-1 connections ask for builds while a first build holds the slot: A for two builds, then B and C for one each, and in a second scenario after a client's limit-4 request ends | builds do not go one at a time, or do not take turns (one of A's two, then B, then C), or two clients with limit 1 run at once because a finished request left the daemon's limit raised |
| `wal` | on a private store and daemon: a client writer opens the store database directly with SQLite, turns on write-ahead logging in exclusive locking mode, registers an item in the log, and is killed; then a fresh daemon starts on that database | the writer fails to leave a non-empty write-ahead log, the daemon fails to start, the database still has write-ahead-log format or a leftover log file before any client connects, or a client of that daemon cannot read the item from the log or build a new item |

`slots` and `wal` run `guix-daemon` from the guest's system profile on stores,
databases and sockets of their own under the part's work directory and stop
them afterwards; they do not touch the guest's service. `wal` tests what a
daemon on GNU/Hurd does with a write-ahead-log database because that SQLite has
no shared memory between processes; on a system whose SQLite can read such a
database the `wal` part would fail because a sound database is not set back.

### A builder that outlives its daemon

`restart` accepts that the first builder still runs after `herd restart` and
prints a `NOTE:` line saying so. What it checks is what that builder can do:
before the second build it must not share a build user with a still-running
builder unless the daemon has ended it first, and neither while the second
build runs nor once the output is valid may its writes change that output.
`guix gc --verify=contents` afterwards checks the store as a whole, and no
`.lock` file or leftover session may remain.

## Files and settings

- `scripts/haskell_daemon_use_check.sh`: host half — image, boot, substitute
  server, input collection and delivery, per-part reporting (`PART <part>:
  PASS|FAIL`, `GATE-RESULT PASS|FAIL`).
- `tests/hurd-haskell-daemon-use/guest-gate.sh`: guest half, run over SSH as
  root against the running daemon (`substitutes|package|packages|gc|restart`) or against
  its own (`slots|wal`).
- `tests/hurd-haskell-daemon-use/client.scm`: the guest's store client
  (derivation builders, builds, idle connection, validity, daemon sessions).
- `tests/hurd-haskell-daemon-use/hold-builder.sh`: builder of the `restart`
  part, which writes its markers and obeys step files in the gate directory.
- `tests/hurd-haskell-daemon-use/host.scm`: fresh signing key, store item and
  input collection on the build host.
- `tests/haskell-daemon-use-check.t`: TAP test run by `make guix-test`, which
  runs both halves against stand-ins for `guix`, `herd` and `guix_vm.sh`
  without booting anything.

Environment variables: `GUIX` (the goonix to run, default `guix`), `GUIX_DIR`
(default `img/guix-hs-use`), `GUIX_SSH_PORT` and `HASKELL_USE_PUBLISH_PORT`
(both chosen free when unset),
`HASKELL_USE_PARTS`, `HASKELL_USE_PACKAGE`, `GUIX_HOST_SIGNING_KEY`,
`GUIX_CPUS` (default `2`; set `1` to run on one virtual processor; the
declaration's kernel is built for several, so `GUIX_CPUS` is what QEMU is given),
`GUIX_MEMORY` (MiB, default `4096`), `GUIX_IMAGE_OPTS` (default
`--image-size=8G`), `GUIX_ROOT_DISK` (default `virtio-blk`), `GUIX_NIC`
(default `virtio`), `GUIX_BOOT_TIMEOUT`, `GUIX_BOOT_ATTEMPTS`.
