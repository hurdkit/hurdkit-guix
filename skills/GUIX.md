# Skill: Build and Manage the Guix 64-bit GNU/Hurd Guest

## Trigger

Use this skill for work on the Guix guest (`guix/`, `Makefile`,
`scripts/guix_*.sh`), or when a Guix guest does not boot or answer.

## Inputs

- `flake.nix` and `flake.lock`: the development shell, with goonix (our
  fork of GNU Guix) at a pinned commit.
- `flake.scm` and `guix.lock`: the guests and the host tools as a goonix
  flake (see "The goonix flake"); `guix.lock` is Guix's lock, `flake.lock`
  Nix's.
- `guix/hurd64.scm`: the system declaration of the guest, which is
  `guix/hurd64-base.scm` with key-based SSH.
- `guix/hurd64-hurdkit-release.scm`: the released image, which is
  `guix/hurd64-release.scm` on Hurdkit's parts (see "Release images").
- `guix/goonix.scm`: goonix as the guest's own Guix (same commit as
  `flake.lock`).
- `Makefile`: the make targets of the guests.
- `scripts/guix_vm.sh`: builds, boots and manages the guest.
- `scripts/guix_release.sh`, `scripts/ci_runner.sh`,
  `.github/workflows/`: the released images and their pipeline, and the
  test guests in CI (see "Release images" and "Guest tests in CI").
- `img/guix/`: the base image, overlays and logs of the guest.
- `img/keys/`: the SSH keys of the guest's root and peon accounts.

## Goal

Build and boot a 64-bit GNU/Hurd guest from a declarative Guix system,
with key-based SSH.

## Constraints

- This repository stands alone. Nothing in it reads a file of a checkout
  of Hurdkit or of any other repository (`tests/guix-standalone.t` checks
  what a test can check of that).
- Whatever the guests need from another repository (GNU Mach, the Hurd,
  the drivers and their test matrices, test programs that live in Hurdkit)
  is a Guix package or origin at a pinned commit with its hash. A pin moves
  only when someone moves it, so a change elsewhere cannot break a target
  here.
- Scheme, and what serves only these guests, belongs here. A fix to the
  source of GNU Mach, the Hurd or a driver goes to that source's repository
  as a pull request, and the pin moves here once it is merged. A test that
  does not need Guix goes to Hurdkit and is pinned here.
- This document states no counts, durations, versions or test results. A
  pin or a default that moves must not make it wrong: name the variable or
  the command that tells instead.
- Never edit goonix for this work, and never change goonix's glibc: every
  package links against it, so a changed glibc rebuilds the whole guest
  locally. Only a guest on Hurdkit's parts has another one, from this
  repository's own toolchain (see "Hurdkit's glibc"), and pays that price.

## Procedure

### Build the image

Host, shell and guest all run goonix at the commit that `flake.lock`
pins: the host's daemon (see "Host daemon"), the `guix` command of the
`nix develop` shell, and the guest's Guix through
`guix/goonix.scm`. Run every Guix command in that shell and never run
`guix pull` for this work.

```sh
nix develop
guix system image --image-type=hurd64-qcow2 guix/hurd64.scm
```

The declaration reads the accounts' public keys from `img/keys/`
(`root_rsa.pub`, `peon_rsa.pub`); `ssh-keygen -q -t rsa -b 4096 -N ''
-f img/keys/root_rsa` creates a missing pair, and `bash
scripts/guix_vm.sh keys` every missing one.

`guix system image` prints the image in the store: a read-only, compressed
qcow2. The first build on a machine cross-compiles goonix for the guest;
everything else is downloaded from the build farm. Boot it without changing
it:

```sh
qemu-system-x86_64 -M q35 -enable-kvm -m 2048 -snapshot -hda IMAGE \
    -device e1000,netdev=net0 \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:2223-:2222 -nographic
ssh -i img/keys/root_rsa -p 2223 root@127.0.0.1 guix --version
```

The guest's `guix --version` prints the same goonix line as on the host.

### The goonix flake

`flake.scm` gives the guests to goonix's `flake` command and to the
commands that take `DIRECTORY#NAME` (`guix flake show` lists them):
`images` for `hurd64`, `hurd64-hurdkit`, `hurd64-drivers`,
`hurd64-platform` and `hurd64-wayland`, `linux-reference` among the
`systems`, and `shells.default`, the host tools of `flake.nix`. The Hurd
guests are no `systems`: an operating system does not name its target, so
`guix flake show` and `guix flake check` would build a Hurd system for the
host; an image names its target. The flake has no inputs: the `guix` that
runs the command evaluates it, in a container that sees the tracked files
only.

The flake does not see `img/keys/`: its options give the public keys,
`root-public-key` and `peon-public-key`, and `host-signing-key` for the
host's public signing key, which the Hurd guests trust. An option comes
from `--option=NAME=VALUE` or from `flake.local.scm`, which is not tracked
(`guix secrets` writes it). A system or image without the two account
keys fails with an error that names the option; the shell needs none.

```sh
make GUIX_OS=.#hurd64 guix-image
guix flake show --option=root-public-key="$(cat img/keys/root_rsa.pub)" \
    --option=peon-public-key="$(cat img/keys/peon_rsa.pub)"
```

For a flake reference, `guix_vm.sh image` passes the contents of
`img/keys/*.pub` as those options, and `/etc/guix/signing-key.pub` when it
exists; they take precedence over `flake.local.scm`, and no private key is
passed. `GUIX_OS` keeps a flake reference through `make` and through the
stage and driver gates, and a relative one (`.#hurd64`), like a relative
file declaration, is anchored to this repository. `guix_vm.sh` refuses a
flake reference when `$GUIX` has no `flake` command.

`guix shell` in a checkout whose directory is listed in
`~/.config/guix/shell-authorized-directories` enters `shells.default`. Its
`guix` is the one that entered it, not the commit that `flake.lock` pins.
Its ImageMagick has `convert` and no `magick`; `make linux-ref-screenshot`
takes `convert` when there is no `magick`.

`tests/goonix-flake.t` evaluates the images through the flake and compares
them with the declarations; `tests/goonix-shell.t` enters the shell. Both
skip with a `guix` that has no `flake` command, and under GitHub Actions:
the flake evaluator's container on a runner and the time limit of the
`guix-test` check are untested, and running them in CI is a step of its
own.

### Host daemon

The host's Guix daemon has to be goonix too. On NixOS, with goonix as an
input of the system flake (`goonix.url = "github:hurdkit/goonix/daemon-hurd";`,
locked at the commit `flake.lock` pins; goonix's `main` branch mirrors
upstream Guix, its `goonix` branch has the fork, and its `daemon-hurd`
branch names the commit of the fork which the guests go with, which the pin
follows):

```nix
services.guix.enable = true;
services.guix.package = inputs.goonix.packages.${pkgs.stdenv.hostPlatform.system}.default;
services.avahi.enable = false;  # services.guix would switch it on
```

After a switch that changes the daemon, check `systemctl is-active
guix-daemon.socket`. If the service restarted before its socket ("Socket
service guix-daemon.service already active, refusing"), run `systemctl stop
guix-daemon.service` and `systemctl start guix-daemon.socket`.

To move the goonix pin, update `flake.lock` (`nix flake update goonix`),
the system flake's lock, and `%goonix-commit` with its hash in
`guix/goonix.scm`; `tests/goonix-pin.t` compares the last two.

### Host archive signing

`guix/hurd64.scm` authorizes the host's archive signing key,
`/etc/guix/signing-key.pub`, when the host has one, so `guix copy` from the
host into the guest works. `make guix-authorize-host` creates a missing key
pair (the private key stays in `/etc/guix/signing-key.sec`); on NixOS
without `/run/wrappers/bin` in `PATH`, add
`GUIX_SUDO=/run/wrappers/bin/sudo`. An image built before the key existed
does not trust it: rebuild the image.

### Boot and manage the guest

```sh
make guix-image guix-start    # build, then boot and wait for SSH
make guix-ssh                 # a root shell; guix-ssh-peon for peon
make guix-stop
```

`make guix-image` builds the image as above, converts it into
`img/guix/hurd64.base.qcow2` and creates the accounts' SSH keys in
`img/keys/` when they are missing; a second run reports that it is up to
date. It refuses a `guix` whose first `--version` line lacks `goonix`
(`GUIX_ANY_VERSION=1` overrides that for experiments).

`make guix-start` boots a disposable overlay of the base image, waits for a
successful SSH login on the host port `GUIX_SSH_PORT`, and boots again when
a boot does not answer in time (G15). `make guix-status` says whether the
guest runs and answers. `make guix-stop` sends `halt` over SSH and waits
until QEMU has ended or GNU Mach's shutdown marker is in the serial log
(G16); then it stops a QEMU that still runs. A forced stop without either
returns failure. The variables at the top of `Makefile` and of
`scripts/guix_vm.sh` say what can be set, with their defaults.

### Rebuild and persistent state

Change the declaration, then `make guix-stop guix-image guix-start`.

`make guix-start-persist` keeps the disk in `img/guix/state.qcow2`, an
overlay of the current base image (G8). After an unclean stop, run
`make guix-repair`: it checks the root filesystem of the kept state with
`e2fsck`, and what the guest had not written yet is lost (`sync` does not
wait on the Hurd). `make guix-reset-state` deletes the kept state; `make
guix-image` refuses to replace the base while one exists.

### When a guest does not answer

Read `img/guix/serial-N.log` (`.serial-current` names the active boot;
`serial.log` keeps the last one after stop) and save the screen with
`make guix-screenshot` (`img/guix/screen.ppm`). `bash scripts/guix_vm.sh
monitor 'info pci'` talks to the QEMU monitor. A boot that times out gets a
fresh overlay; a kept state is repaired before the next attempt.

### Package modules, GNU Mach and Hurd variants

Packages of this repository are Guile modules under `guix/modules/hurdkit/`;
`guix_vm.sh` and the test scripts pass `-L guix/modules`. Build one with
`guix build -L guix/modules --target=x86_64-pc-gnu NAME`. A module that
does not compile breaks every image build: `make guix-test` (its
`guix-packages.t`) shows which.

`(hurdkit packages hurd)` has `gnumach-hurdkit` (Hurdkit's GNU Mach, with
its shared-interrupt fixes) and `hurd-hurdkit`, a newer Hurd, each at a
commit that the module pins. `hurd-hurdkit` carries compatibility patches
for goonix's older rumpkernel and GNU Mach headers, and builds serially
(G23).

`gnumach-hurdkit-smp` is the same kernel source built for several
processors (`--enable-ncpus`, a compile-time upper bound that the module
sets). The guests of this repository boot it; start one with `GUIX_CPUS`
set to that bound, which `scripts/guix_vm.sh` passes to QEMU as `-smp`
(empty means QEMU's default of one). To go back to one processor, name
`gnumach-hurdkit` as a guest's `#:kernel`. Tickless idle
(`--enable-tickless`) is an option of the same source and is not
enabled.

`gnumach-hurdkit-vm` is that source with the options of the kernel in
Hurdkit's own virtual machine image: one processor, tickless idle, and
neither device drivers nor the debugger in the kernel.

`operating-system-with-hurd` from `(hurdkit system)` replaces the Hurd of a
system: the boot servers, and also `pfinet`, the console, getty and login,
whose services otherwise keep starting goonix's default Hurd. In such a
guest, `ps -ef` shows every translator from the one Hurd.
`guix/hurd64-hurdkit.scm` is the guest with both.

### Hurdkit's glibc

`(hurdkit packages libc)` has Hurdkit's glibc and MIG at pinned commits, the
cross gcc built with them, and `hurdkit-target-variant`, which rebuilds a
package and all that it uses in the guest with that toolchain. A guest gets
it through `operating-system-on-hurdkit` of `(hurdkit system base)`: the
operating system it returns has Hurdkit's GNU Mach (`gnumach-hurdkit-smp`
unless `#:kernel` names another), Hurd and glibc, its root disk on virtio-blk
and its network card on virtio-net. Boot such a guest with
`GUIX_ROOT_DISK=virtio-blk GUIX_NIC=virtio`.

No build farm has any package of such a guest, so its first build compiles
the toolchain and every package. A moved pin of glibc, MIG or the GNU Mach
headers does that again, and so does one of the Hurd, whose headers the
toolchain uses. The headers' pin is apart from the kernel's for that reason:
move it when `tests/gnumach-headers.t` fails, which says that a new kernel
changed them. Before a build, `tests/toolchain-cycle.t` and
`tests/target-libc.t` say whether the toolchain needs itself, and whether a
package would still be built from goonix's glibc.

### Guests with all open requests

`operating-system-on-hurdkit` takes `#:guest`: `'development` (default: pins plus upstream's fixes), `'released` (pins alone) or `'open-requests` (branch `open-requests` of our forks plus upstream's fixes).

`guix/hurd64-open-requests.scm` is the Haskell daemon guest on these parts for up to four processors (`default_pset_cpus=4`).

Build and boot it with:
```sh
GUIX_OS=$PWD/guix/hurd64-open-requests.scm GUIX_CPUS=2 GUIX_ROOT_DISK=virtio-blk GUIX_NIC=virtio bash scripts/guix_vm.sh image
GUIX_OS=$PWD/guix/hurd64-open-requests.scm GUIX_CPUS=2 GUIX_ROOT_DISK=virtio-blk GUIX_NIC=virtio bash scripts/guix_vm.sh start
```

Move a pin in `guix/modules/hurdkit/packages/open-requests.scm` (commit and hash together); which requests are open is in hurdkit/hurdkit#62.

### Release images

The released image is `guix/hurd64-hurdkit-release.scm`: the guest of
`guix/hurd64-release.scm` on Hurdkit's parts (see "Hurdkit's glibc"), with
the kernel for one processor `gnumach-hurdkit-vm` and a virtio disk and
network card. `guix/hurd64-release.scm` is
`guix/hurd64-base.scm`, the guest without a way in, with the login of
upstream Guix's bare-hurd64 template
(`gnu/system/examples/bare-hurd64.tmpl` in goonix): root has an empty
password, and sshd on port 2222 accepts it. Whoever reaches that port is
root, so the port may only be forwarded from `127.0.0.1`. Neither reads
anything of the building machine, no key of `img/keys/` and no archive
signing key, so any machine builds the same system. The login is
`%release-sshd` in `guix/hurd64-release.scm`; its comment says how to make
it key-only.

The plain guest is not released: it has none of Hurdkit's parts.
`RELEASE_SYSTEMS=guix/hurd64-release.scm` makes the commands below build
and check it all the same.

`scripts/guix_release.sh` builds the image, in `nix develop` on a machine
whose daemon is goonix:

```sh
bash scripts/guix_release.sh check
RELEASE_TAG=TAG bash scripts/guix_release.sh build img/release
bash scripts/guix_release.sh smoke img/release/hurd64-hurdkit-TAG.qcow2 img/release/hurd64-hurdkit.manifest
RELEASE_TAG=TAG bash scripts/guix_release.sh notes img/release > img/release/notes.md
```

- `check` lists what a build would build and fails when that includes a
  package other than goonix, this repository's own and what is built from
  them, such as the packages of the guest on Hurdkit's glibc: a build farm
  does not answer, or the goonix pin left the commits that the farms built
  (G2).
  With every package in the store it builds with `--no-substitutes`, so a
  filled store does not need the farms.
- `prefetch` builds or downloads everything the images need, but not the
  images.
- `build` writes `NAME-TAG.qcow2` (the compressed image as Guix writes it),
  `NAME.manifest` and `SHA256SUMS`. It refuses a system that authorizes an
  SSH key or trusts an archive key that goonix does not ship, a root
  partition that contains a key of `img/keys/` or of
  `/etc/guix/signing-key.pub`, and a partition built without its
  translators (G4).
- `smoke` boots an image the way the release notes say, logs in as root
  with the empty password, and checks that the guest's Guix is goonix, that
  every translator comes from the image's Hurd, that the guest has no C
  library but the image's, and that it uses the processors its kernel is
  built for. A downloaded image boots with `guix_vm.sh` the same way: link
  it as `hurd64.base.qcow2` into a new `GUIX_DIR` and set
  `GUIX_LOGIN=empty-password GUIX_ROOT_DISK=virtio-blk GUIX_NIC=virtio`.
- `notes` writes the release notes: the pins, the QEMU command and the
  login.

The workflow `.github/workflows/images.yml` runs these on GitHub's hosted
runners:

1. Job `goonix` (`.github/workflows/goonix.yml`, which `guests.yml` calls
   too) builds goonix with Nix once per `flake.nix` and `flake.lock`, and
   keeps the paths of the development shell that cache.nixos.org lacks,
   with their closures, as a Nix binary cache in the Actions cache. When
   that entry is there already it only looks it up, and GitHub can evict
   the entry before the jobs after it restore it: when the repository's
   cache space is full, the entries read least recently go first. A job
   that does not find it builds goonix itself in its development shell and
   says so in a warning; `tests/ci-goonix-cache.t` checks that every
   restore of goonix goes on that way.
2. Job `images`: `scripts/ci_runner.sh` puts `/gnu`, `/var/guix` and the
   daemon's build directory on an ext4 disk (G4), opens `/dev/kvm`,
   installs Nix at the version and checksum it pins, and starts goonix's
   guix-daemon with the keys of the build farms and no signing key.
   The Guix store comes from the Actions cache. `check` and `prefetch`
   follow; the store is saved again when it changed, also after a failure
   or a timeout, so that the next run goes on from there. Then `build`,
   `smoke` for each image, and `notes`.
3. Job `release`, for a tag `v*` only and the only job that may write:
   `guix_release.sh publish` creates the release with the images,
   `SHA256SUMS` and the notes, as a pre-release when the tag has a hyphen
   (`v1.0-rc.1`).

It runs for a pushed tag `v*` (a release), for pushes to `main` that touch
the build, by hand (`workflow_dispatch`: the images as an artifact of the
run), and on the schedule in the workflow. A run of a tag reads only the
caches of its tag and of `main`, so the runs of `main` are what fill them.
The scheduled run reads them before GitHub evicts caches that nobody read
(GitHub's documentation on dependency caching says when), and shows a
broken farm or pin before a release. With the caches filled, a run needs
the build farms only for what the cached store lacks. A run without them
downloads from the farms, cross-builds goonix again and compiles the guest
on Hurdkit's glibc from its toolchain on; the same happens after a pin of
that toolchain moved. That can take longer than the time limit of the
`prefetch` step. The store is saved then too: run the workflow again on
`main` until it passes, and only then push the tag, whose run finds
everything in the cache.

`.github/workflows/test.yml` runs `make guix-test` and shellcheck of the
scripts that CI runs, for pull requests and pushes to `main`; it builds
nothing, and the tests that need goonix skip there (`guests.yml` runs them
with goonix).

To release: push to `main`, wait for the `images` run of that commit to
pass, then push a tag whose name starts with `v`: `git tag TAG && git push
origin TAG`.

### Guest tests in CI

`.github/workflows/guests.yml` runs the checks of the test guests on
GitHub's hosted runners, each check in its own job, as `make` runs it on a
workstation:

- `make guix-test` with goonix and its daemon, so that the tests that
  `test.yml` skips run;
- the plain guest (`guix/hurd64.scm`): `make guix-image`, then
  `guix-start guix-ssh-peon guix-stop`, then `stage0-check` with
  `STAGE0_GPUS` empty;
- `make stage1-check` and `make stage2-check`;
- `make guix-virtio-test`, `guix-virtio-balloon-test`,
  `guix-virtio-blk-test` and `guix-virtio-net-test`.

It runs for every pull request, for pushes to `main` that touch the
flake, the `Makefile`, `guix/`, `scripts/`, `tests/` or these workflows
(the path filter of its push trigger), by hand, and on the schedule in the
workflow, for the same reasons as `images.yml`.

1. Job `changes` decides whether the guests are to be checked: for a pull
   request, when a file that it changes against its base matches the path
   filter of the push trigger (`scripts/ci_guests.sh touches`); for the
   other events, always. The jobs that follow run only then.
2. Job `goonix`, as for the images.
3. Job `store`, not for pull requests: the newest saved store of the test
   guests comes from the Actions cache (the store of `images.yml` the first
   time), `guix_vm.sh keys` makes the accounts' keys that the declarations
   read, and `guix_release.sh prefetch` with the declarations of the test
   guests builds what they need but their images. Its gate is the one of
   the images (G2): the farms have to provide every package but goonix,
   this repository's own and their sources. The host side of the checks
   (the driver matrices, the programs that render `stage2-check`'s
   reference) is built too. The store is saved when it changed, also after
   a failure or a timeout.
4. Job `check`, one per check: the runner as for the images, but it fails
   without a usable `/dev/kvm` (`ci_runner.sh kvm --require`); the store
   that `store` saved; `prefetch` for the check's guest; then the check.
   A failed check keeps the serial logs, QEMU traces and frames of its
   guests as an artifact of the run; never `img/keys/`, whose keys are
   made on the runner and go with it.
5. Job `guests` runs last, whatever happened before it
   (`scripts/ci_guests.sh verdict`): it fails when a job failed, was
   cancelled, or did not run although the guests are touched, and passes
   when every job passed or none had to run.

Branch protection requires two checks: `guests`, this last job, and
`test`, the job of `test.yml`, which has no path filter. It must not
require the checks of the matrix by their names: when the pull request
does not touch the guests, the matrix is skipped and GitHub reports one
check under the unexpanded name of the job, so a required check named
after one of them would wait forever.

A pull request saves no store: its checks start from the store of `main`
and each builds what the pull request changes. The caches of pull requests
would push those of `main` out of the repository's cache space.

What CI does not run:

- the Linux reference half of `stage0-check`: it renders through virgl and
  Venus on an AMD or NVIDIA GPU of the host, and the hosted runners have no
  GPU;
- a clean halt after 9pfs (G20): `guix_virtio_test.sh` exits with status 3
  when the matrix passed but the guest did not halt cleanly, and the
  `guix-virtio-test` job reports that as a warning. A failed matrix fails
  the job.

### niri platform guest

`make stage1-check` builds `guix/hurd64-platform.scm` into
`img/guix-platform/`, boots it on its own port and runs the platform's test
programs in it; `scripts/stage1_check.sh` lists them. The guest has:

- `tmpfs-shm DIRECTORY`, the shared memory test. Its source is
  `tests/hurd/tmpfs-shm.c` of Hurdkit, built from the checkout that
  `(hurdkit packages virtio)` pins. When the last reference to an unlinked
  file goes away, the tmpfs of `hurd-hurdkit` does not shrink the file's
  memory object to zero, so its mappings keep working. The test checks
  that on `/dev/shm`, and on ext2 as the control; it also runs on Linux.
  Its truncation and `msync` cases need `gnumach-hurdkit` (G22).
- `hurd-epoll-shim`, the epoll, eventfd, timerfd and signalfd library for
  the libwayland port, with its TAP suites (`hurd-epoll-shim-test-NAME`).
  It lives in its own repository, github.com/hurdkit/hurd-epoll-shim, and
  `(hurdkit packages base)` pins the commit.
- `hurdkit-rust-hello` and the `hurdkit-rust-evloop` TAP test (calloop and
  polling on the Hurd), built by goonix's cargo build system once the Rust
  standard library builds for the Hurd (`(hurdkit packages rust)`).

### Wayland guest

`make stage2-check` is the gate of the niri plan's stage 2: libwayland and
a software Mesa on the Hurd, without a GPU device. It

1. builds the test programs of `tests/graphics` for this machine and
   renders the reference frames with them (`make stage2-reference` does
   only this);
2. builds `guix/hurd64-wayland.scm` into `img/guix-wayland/` and boots it
   on its own port;
3. runs `stage2_guest.sh` in the guest: libwayland's own tests
   (`wayland_tests.sh`), then the same programs;
4. compares the guest's frames with the reference, and checks the
   renderer, the clients' run time and the compositor's CPU time while
   idle. `scripts/stage2_check.sh` names the limits and their variables.

The programs: `egl-triangle` renders a fixed scene with surfaceless EGL;
`wl-test-server` is a small compositor that writes every committed buffer
to a PPM file; `wl-shm-client` draws into shared memory, and
`wl-egl-client` draws the scene through EGL's Wayland platform.

The packages:

- `(hurdkit packages wayland)`: `wayland-hurd` uses `hurd-epoll-shim` for
  its event loop and accepts clients without `SO_PEERCRED`, which pflocal
  does not have: it reports its own user and no pid, so a compositor
  cannot tell clients apart by pid. Its `tests` output holds libwayland's
  test programs; they count their open descriptors by probing each one,
  because the Hurd's `/dev/fd` does not list them.
  `wayland-protocols-hurd`, `libxkbcommon-hurd` and the Cairo and Pango
  variants (no X11, no printing backends) are built against it.
- `(hurdkit packages mesa)`: `mesa-hurd` has softpipe and virgl over vtest,
  EGL with the surfaceless and Wayland platforms, and GLES; no LLVM, GBM,
  GLX or libdrm.
- `(hurdkit packages graphics)`: `hurdkit-graphics-tests`, the programs and
  the guest's scripts.

When one of these is cross-built, `wayland-scanner` and the protocol
descriptions come from goonix's own Wayland for the build machine.

### Driver tests

```sh
make guix-virtio-test          # virtio-9p and 9pfs
make guix-virtio-balloon-test
make guix-virtio-blk-test
make guix-virtio-net-test      # a second card; SSH stays on the e1000
```

Each target runs one test matrix of Hurdkit's virtio drivers against a
separate, disposable guest (`guix/hurd64-drivers.scm`, `img/guix-drivers/`).
Drivers and matrices are Guix packages of `(hurdkit packages virtio)` at
pinned commits: `scripts/guix_virtio_test.sh` runs that snapshot of the
matrices, so work on them in Hurdkit cannot break these targets. To test
newer drivers or matrices, move the pins in the module and adapt
`guix_virtio_test.sh` to what the new matrices expect; `VIRTIO_SRC=DIR` and
`VIRTIO_MATRICES=DIR` try a local checkout first.

The drivers are compiled against the source tree of the Hurd that they link
with, goonix's. One directory of it is replaced: the network driver
compiles `libbpf` in, and `hurd-virtio-headers` takes that from the pinned
`hurd-hurdkit` source, as Hurdkit's own build takes it from its Hurd
checkout.

After a passing matrix the guest has to shut down cleanly. A failed matrix
leaves the guest running and prints how to reach it; `REUSE=1` runs the
matrix again on that guest.

### Graphics harness

`GUIX_GPU` (`none`, `2d`, `virgl`, `venus`, `nctx`) adds a virtio-gpu
device, `GUIX_DISPLAY` (`none`, `egl-headless`, `gtk`) the display, and
`GUIX_HOST_GPU` (`amd`, `nvidia`) the host GPU that renders, found by its
driver in sysfs. For Venus, the host's Vulkan ICD of that GPU is selected
through `VK_DRIVER_FILES`; `GUIX_VK_DEVICE` and `GUIX_VK_ICD_FILE` override
it. `GUIX_TRACE='virtio_gpu_cmd_*'` records QEMU trace events into
`GUIX_TRACE_FILE`, and `GUIX_QEMU_ARGS` adds QEMU options. The defaults
leave the guest as it was.

Every guest has a QMP socket next to its monitor socket. `make guix-qmp
GUIX_QMP_ARGS=...` runs `scripts/qmp.tcl`: `status`, `screenshot FILE
[DEVICE HEAD]`, `key super+t`, `motion X Y`, `button left down`, `trace
on|off PATTERN`, `execute JSON`. `scripts/ppm_check.tcl` checks screenshots:
`dimensions`, `region` (mostly one colour), `differs` (at most N percent of
the pixels differ) and `changed` (at least N percent do).

### Linux niri reference

`guix/linux-reference.scm` is an x86_64 Linux Guix system with niri, foot,
Mesa's tools, glmark2 and the Vulkan tools, logged in as `peon` on tty1
straight into niri. It shows what the Hurd guest should eventually do:

```sh
make linux-ref-image
make linux-ref-start GUIX_GPU=virgl GUIX_DISPLAY=egl-headless GUIX_HOST_GPU=nvidia
make linux-ref-screenshot
make linux-ref-qmp GUIX_QMP_ARGS='key super+t'
make linux-ref-stop
```

It has its own port and `img/guix-linux/`. `linux-ref-screenshot` takes the
picture through niri's IPC, because QMP `screendump` cannot read an
accelerated scanout. `make stage0-check` is the live gate: the Hurd guest
boots and stops cleanly, and for each GPU in `STAGE0_GPUS` and path (virgl,
and Venus for `STAGE0_VENUS_GPUS`) the reference reports that GPU as
renderer, runs glmark2, takes screenshots, opens foot by QMP keys and stops
cleanly. With `STAGE0_GPUS` empty it checks the Hurd guest alone, as CI
does. Artifacts go to `img/stage0/`.

## Pitfalls

**G1. An image built by another Guix is a different system.** Another
`guix` can come first in `PATH`, for example one installed by `guix pull`
into `~/.config/guix/current`. Its package graph differs, so the image
differs from the declared one even with identical files. Check that the
first line of `guix --version` contains `goonix`.

**G2. Substitutes exist only for commits the build farm built.** GNU Mach,
the Hurd, glibc and the cross toolchain of the guest are downloaded
pre-built because goonix has the package definitions of an upstream Guix
commit that the farm built. A goonix commit that changes those definitions
makes Guix build a toolchain and a C library locally, which takes hours.
Check before a long wait: `guix system image --dry-run
--image-type=hurd64-qcow2 guix/hurd64.scm` lists configuration files,
`goonix-…` and nothing named `gcc-…`, `glibc-…`, `hurd-…` or `gnumach-…`.

**G3. Our image itself cannot be downloaded.** Its derivation differs from
the build farm's, so its store path does too. The packages inside are the
same and are downloaded.

**G4. The image build needs `/tmp` on ext4.** Guix records each Hurd
translator as a `gnu.translator` extended attribute in the daemon's build
directory under `/tmp`; Linux accepts `gnu.*` attributes on ext4 only. On
tmpfs or btrfs the build prints `Operation not supported` and `Ignoring...Good
Luck!`, "succeeds", and the guest does not come up. Check `findmnt -no
FSTYPE -T /tmp`.

**G5. sshd in the guest listens on 2222, not 22.** The port forward ends in
`-:2222`. With `-:22` QEMU accepts the connection and the guest resets it,
exactly like a guest that is still booting.

**G6. The 64-bit guest needs `-M q35`.** The default machine type gives the
64-bit Hurd memory problems.

**G8. A kept state is tied to one base image.** `img/guix/state.qcow2`
stores only the blocks that differ from the base. On a new base it
describes a disk that no longer exists and the guest sees a corrupt
filesystem. Copy what you need out with `scp`, then `make guix-reset-state`.

**G9. Nix only sees files that git knows.** After editing `flake.nix`,
`git add` it before `nix develop`. (Guix reads `guix/` from the working
directory, so this does not apply there.)

**G10. The store image is read-only and compressed.** `guix_vm.sh image`
keeps it from the garbage collector with `--root=` (the link
`img/guix/hurd64.store-image`) and converts it into the base image. Never
boot the store file without `-snapshot`.

**G11. The guest has little free disk space.** The image is sized to its
content. Set `GUIX_IMAGE_OPTS=--image-size=8G` when you need room.

**G13. Parallel heavy jobs make everything look hung.** Building goonix or
an image while a guest runs saturates the disk, and `nix develop` waits
silently on a store lock. Run heavy steps one after another; `cat
/proc/pressure/io` shows whether the disk is the bottleneck.

**G14. An open port is not a ready guest.** QEMU accepts the forwarded port
at once. Only a successful login proves the guest is up.

**G15. The guest sometimes hangs at boot, in the network setup.** Such a
boot sits idle after `Service file-systems has been started.`; sshd never
starts and SSH fails with `Connection timed out during banner exchange`. A
good boot prints `irq handler [11]: new delivery port … for
/hurd/netdde(…)` right after that line (netdde, the network card driver,
starting when `pfinet` opens `eth0`); a hung boot never does. The cause is
not known. `guix_vm.sh start` stops a boot without SSH after
`GUIX_BOOT_TIMEOUT` seconds and tries again, `GUIX_BOOT_ATTEMPTS` times in
all.

**G16. Whether `halt` powers the virtual machine off depends on the kernel.**
Hurdkit's GNU Mach does it through ACPI, and QEMU ends, often before the last
line has reached the serial log. Another GNU Mach prints
`Shutdown completed successfully, now in tight loop.` on its console, which
the declaration puts on the serial line (`console=com0`), and QEMU keeps
running. `guix_vm.sh stop` waits for either, then stops a QEMU that still runs.

**G17. Ignore "Consider running 'guix pull'".** goonix has no channel
information, so `guix` prints it every time. See G1.

**G18. `guix system image --root=LINK` does not replace a link.** It fails
with `failed to create GC root`, so `guix_vm.sh image` removes the old link
first. A link renamed after the build no longer protects the image.

**G19. A Unix socket path has at most 107 bytes.** The sockets that talk
to QEMU therefore live in `$XDG_RUNTIME_DIR`, named after the SSH port.

**G20. After 9pfs has been used, `halt` may not finish.** In guests in
which a 9pfs translator ran, sshd stops on `halt` but GNU Mach's shutdown
marker often never comes, also after `settrans -g`. The cause is not known.
`guix_vm.sh stop` then stops QEMU and exits nonzero, so `make
guix-virtio-test` fails at that point even when its matrix passed
(`guix_virtio_test.sh` exits with status 3 then); with a kept state, run
`make guix-repair` before the next persistent boot.

**G22. The guest has no swap.** Pages that GNU Mach evicts under memory
pressure go to the default pager, which has nowhere to write them: the
serial log shows `(default pager): data_return write error, losing data`,
and every later page-in of that memory object fails (SIGBUS). The same two
lines after a tmpfs file is deleted are harmless: the kernel returns the
dirty pages of an object that is going away. `gnumach-hurdkit` has the
fixes for the two cases that lost shared memory without any memory
pressure: a tmpfs file truncated in the middle of a resident page stopped
GNU Mach in its debugger (`vm_map_copyin_page_list: Assertion
'm->wire_count == 1'`), and `msync` moved the pages of tmpfs files and
anonymous shared memory to the default pager.

**G23. The newer Hurd's `make -j` is racy.** `utils/` fails with `No rule to
make target 'auth_requestUser.stamp'`, often enough that `hurd-hurdkit`
builds serially.

**G24. A release image cannot be logged into with the keys of
`img/keys/`.** Its root has an empty password instead and peon no
password at all; `guix_vm.sh` needs `GUIX_LOGIN=empty-password` for it.

## Verification

Run these in `nix develop`. Each command exits with zero status
when its checks pass and prints what failed otherwise.

| Check | Command |
|---|---|
| Scripts and declarations (boots nothing) | `make guix-test` |
| The guest boots, answers and halts | `make guix-image guix-start guix-ssh-peon guix-stop` |
| The released image | `RELEASE_TAG=test bash scripts/guix_release.sh build DIR`, then `smoke` with the image and its manifest |
| The guest with Hurdkit's GNU Mach and Hurd | `GUIX_DIR=$PWD/img/guix-hurdkit GUIX_SSH_PORT=2225 GUIX_OS=$PWD/guix/hurd64-hurdkit.scm bash scripts/guix_vm.sh image`, then `start`, `ssh root ps -ef` and `stop` the same way |
| The platform guest's tests | `make stage1-check` |
| The Wayland guest's tests | `make stage2-check` |
| netdde keeps a 64-bit BAR above 4 GiB, moves data and outlives a burst of packets | `make netdde-check` |
| The driver matrices | `make guix-virtio-test guix-virtio-balloon-test guix-virtio-blk-test guix-virtio-net-test` (see G20 for the first) |
| The graphics gate | `make stage0-check` |
| The Haskell daemon used as a system uses it (`guix/hurd64-haskell-direct.scm`) | `make haskell-daemon-use-check` (`HASKELL_USE_PARTS` selects parts; see `tests/hurd-haskell-daemon-use/README.md`) |
