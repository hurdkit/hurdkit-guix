# Guix GNU/Hurd (x86_64-gnu) guests.
#
# The plain guest is declared in guix/hurd64.scm. Run these targets inside
# "nix develop": the guix command has to be the pinned goonix.
# See skills/GUIX.md.

.DEFAULT_GOAL := help
.PHONY: help

# Print the names of the targets.
help:
	@sed -n 's/^\([a-z][a-z0-9-]*\):.*/\1/p' Makefile

# The command that runs guix-authorize-host as root.
GUIX_SUDO        ?= sudo

.PHONY: guix-authorize-host guix-test

# Generate the host's archive-signing key if it has none. On NixOS without
# /run/wrappers/bin in PATH: GUIX_SUDO=/run/wrappers/bin/sudo
guix-authorize-host:
	@bash scripts/guix_authorize_host.sh "$(GUIX_SUDO)"

# The TAP tests of the scripts; no guest is booted.
guix-test:
	@set -e; for test in tests/*.t; do echo "# $$test"; bash "$$test"; done

# --- The guest: scripts/guix_vm.sh builds, boots and manages it. ---

# The system declaration that guix-image builds, or a flake reference.
GUIX_OS          ?= guix/hurd64.scm
ifneq ($(findstring #,$(GUIX_OS)),)
GUIX_OS_SOURCE   := $(GUIX_OS)
else
GUIX_OS_SOURCE   := $(abspath $(GUIX_OS))
endif
# The port on the host that is forwarded to the sshd of the guest.
GUIX_SSH_PORT    ?= 2223
# Memory of the guest in MiB.
GUIX_MEMORY      ?= 2048
# Virtual CPUs; empty means QEMU's default of one.
GUIX_CPUS        ?=
# Extra options for "guix system image", for example --image-size=8G
GUIX_IMAGE_OPTS  ?=
# Extra QEMU arguments for guix-start, as a shell word list.
GUIX_QEMU_ARGS   ?=
# One remote command for guix-ssh; pipe a script into it for more.
GUIX_SSH_COMMAND ?=

GUIX_VM = env GUIX_OS="$(GUIX_OS_SOURCE)" \
	GUIX_SSH_PORT=$(GUIX_SSH_PORT) GUIX_MEMORY=$(GUIX_MEMORY) \
	GUIX_CPUS=$(GUIX_CPUS) GUIX_IMAGE_OPTS="$(GUIX_IMAGE_OPTS)" \
	bash scripts/guix_vm.sh

.PHONY: guix-image guix-start guix-start-persist guix-status guix-ssh \
	guix-ssh-peon guix-stop guix-run guix-repair guix-reset-state \
	guix-screenshot

# Build guix/hurd64.scm into img/guix/hurd64.base.qcow2
guix-image:
	@$(GUIX_VM) image

# Boot in the background from a throw-away overlay and wait for SSH
guix-start:
	@$(GUIX_VM) start -- $(GUIX_QEMU_ARGS)

# The same, but the disk state is kept in img/guix/state.qcow2
guix-start-persist:
	@$(GUIX_VM) start persist -- $(GUIX_QEMU_ARGS)

guix-status:
	@$(GUIX_VM) status

guix-ssh:
	@$(GUIX_VM) ssh root $(if $(GUIX_SSH_COMMAND),"$(GUIX_SSH_COMMAND)")

guix-ssh-peon:
	@$(GUIX_VM) ssh peon $(if $(GUIX_SSH_COMMAND),"$(GUIX_SSH_COMMAND)")

guix-stop:
	@$(GUIX_VM) stop

# Boot in the foreground, console on this terminal, throw-away overlay
guix-run:
	@$(GUIX_VM) run

# Check and repair the root filesystem of the kept state (guest stopped)
guix-repair:
	@$(GUIX_VM) repair

guix-reset-state:
	@$(GUIX_VM) reset-state

# Save the guest's screen as img/guix/screen.ppm
guix-screenshot:
	@$(GUIX_VM) screenshot

# --- The Haskell daemon guest (guix/hurd64-haskell-daemon-hurdkit.scm):
# builds the image, boots it, runs the Haskell guix-daemon gate: service
# identity, simultaneous clients, failed build and retry, client
# cancellation, store and daemon survival, clean halt. ---

.PHONY: haskell-daemon-check

haskell-daemon-check:
	@bash scripts/haskell_daemon_check.sh

# --- The Haskell daemon used as a system uses it (guix/hurd64-haskell-direct.scm):
# substitutes, a package built from source, garbage collection, a service
# restart, build slots and a store database left in write-ahead-log mode.
# See tests/hurd-haskell-daemon-use/README.md. ---

.PHONY: haskell-daemon-use-check

haskell-daemon-use-check:
	@bash scripts/haskell_daemon_use_check.sh

# --- GHC's own test suites: cross-built by ghc-for-hurd, run in the guest of
# guix/hurd64-haskell-direct.scm (or on the host for ghc-suite-linux).  See
# tests/hurd-ghc-suite/README.md. ---

.PHONY: ghc-suite-check ghc-suite-linux ghc-suite-full

ghc-suite-check:
	@bash scripts/ghc_suite_check.sh

ghc-suite-linux:
	@bash scripts/ghc_suite_check.sh linux

ghc-suite-full:
	@GHC_SUITES=all GHC_WAYS=all GHC_GROUP_TIMEOUT=43200 bash scripts/ghc_suite_check.sh

# --- The Haskell probe guest (guix/hurd64-haskell-probe.scm): builds
# the image, boots it and runs the runtime probe under the VM-limit
# launcher. ---

.PHONY: haskell-probe-check

haskell-probe-check:
	@bash scripts/haskell_probe_check.sh

# --- netdde on a Hurd guest with a 64-bit BAR above 4 GiB: the BARs
# keep their addresses, data moves over e1000, and the network outlives more
# packets than the guest can take. ---

.PHONY: netdde-check

netdde-check:
	@bash scripts/netdde_check.sh

# --- The niri platform guest (guix/hurd64-platform.scm) and its tests. ---

.PHONY: stage1-check

stage1-check:
	@bash scripts/stage1_check.sh

# --- The Wayland guest (guix/hurd64-wayland.scm): libwayland and a
# software Mesa. stage2-reference renders the frames on this machine only. ---

.PHONY: stage2-check stage2-reference

stage2-check:
	@bash scripts/stage2_check.sh

stage2-reference:
	@bash scripts/stage2_check.sh reference

# --- Driver tests in a separate, disposable guest (guix/hurd64-drivers.scm,
# img/guix-drivers/). The drivers and the test matrices are Guix packages
# at pinned commits ((hurdkit packages virtio)). REUSE=1 reruns a matrix on
# the guest that a failed run left running. ---

.PHONY: guix-virtio-test guix-virtio-balloon-test guix-virtio-blk-test \
	guix-virtio-net-test

guix-virtio-test:
	@bash scripts/guix_virtio_test.sh 9p

guix-virtio-balloon-test:
	@bash scripts/guix_virtio_test.sh balloon

guix-virtio-blk-test:
	@bash scripts/guix_virtio_test.sh blk

guix-virtio-net-test:
	@bash scripts/guix_virtio_test.sh net

# --- Graphics (skills/GUIX.md). The defaults leave the guest headless. ---

# GUIX_GPU: none, 2d, virgl, venus or nctx; GUIX_DISPLAY: none,
# egl-headless or gtk; GUIX_HOST_GPU: amd or nvidia, the host GPU that
# renders for egl-headless and Venus.
GUIX_GPU         ?= none
GUIX_DISPLAY     ?= none
GUIX_HOST_GPU    ?=
GUIX_VK_DEVICE   ?=
GUIX_VENUS_MEMFD ?= 0
# QEMU trace event pattern and file, e.g. GUIX_TRACE='virtio_gpu_cmd_*'
GUIX_TRACE       ?=
GUIX_TRACE_FILE  ?=
# Arguments of guix-qmp, e.g. GUIX_QMP_ARGS=status (see scripts/qmp.tcl).
GUIX_QMP_ARGS    ?=

# scripts/guix_vm.sh reads them from its environment.
export GUIX_GPU GUIX_DISPLAY GUIX_HOST_GPU GUIX_VK_DEVICE GUIX_VENUS_MEMFD \
	GUIX_TRACE GUIX_TRACE_FILE

.PHONY: guix-qmp

# Send a QMP command to the running guest
guix-qmp:
	@$(GUIX_VM) qmp $(GUIX_QMP_ARGS)

# --- The Linux niri reference guest (guix/linux-reference.scm): the same
# lifecycle with its own image, directory and SSH port. ---

LINUX_REF_VM = env GUIX_OS="$(abspath guix/linux-reference.scm)" \
	GUIX_GUEST_KIND=linux GUIX_IMAGE_TYPE=qcow2 \
	GUIX_IMAGE_BASENAME=linux-reference GUIX_IMAGE_OPTS="--image-size=8G" \
	GUIX_DIR="$(abspath img/guix-linux)" GUIX_SSH_PORT=2224 \
	GUIX_MEMORY=4096 GUIX_CPUS=4 GUIX_ROOT_PARTITION=2 \
	bash scripts/guix_vm.sh

.PHONY: linux-ref-image linux-ref-start linux-ref-stop linux-ref-status \
	linux-ref-ssh linux-ref-ssh-peon linux-ref-screenshot linux-ref-qmp \
	stage0-check

linux-ref-image:
	@$(LINUX_REF_VM) image
linux-ref-start:
	@$(LINUX_REF_VM) start -- $(GUIX_QEMU_ARGS)
linux-ref-stop:
	@$(LINUX_REF_VM) stop
linux-ref-status:
	@$(LINUX_REF_VM) status
linux-ref-ssh:
	@$(LINUX_REF_VM) ssh root $(if $(GUIX_SSH_COMMAND),"$(GUIX_SSH_COMMAND)")
linux-ref-ssh-peon:
	@$(LINUX_REF_VM) ssh peon $(if $(GUIX_SSH_COMMAND),"$(GUIX_SSH_COMMAND)")
linux-ref-screenshot:
	@$(LINUX_REF_VM) screenshot
linux-ref-qmp:
	@$(LINUX_REF_VM) qmp $(GUIX_QMP_ARGS)

# The live graphics gate of the niri plan's stage 0 (Hurd and Linux
# reference guests, both host GPUs; STAGE0_GPUS=nvidia for one, and an
# empty STAGE0_GPUS for the Hurd guest alone).
stage0-check:
	@bash scripts/stage0_check.sh
