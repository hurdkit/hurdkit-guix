;; guix/hurd64-haskell-daemon.scm on Hurdkit's parts (hurdkit system base):
;; its GNU Mach, Hurd and glibc, virtio-blk and virtio-net.  The guest's
;; guix-daemon is the same Haskell daemon service.  The kernel is built for
;; two processors: boot with GUIX_CPUS=2, and with the virtio disk and card.
;; Build it in its own directory:
;;   GUIX_DIR=$PWD/img/guix-hs-daemon GUIX_SSH_PORT=2233 GUIX_CPUS=2 \
;;     GUIX_ROOT_DISK=virtio-blk GUIX_NIC=virtio \
;;     GUIX_OS=$PWD/guix/hurd64-haskell-daemon-hurdkit.scm \
;;     bash scripts/guix_vm.sh image
;; scripts/haskell_daemon_check.sh sets the two virtio variables itself.
(use-modules (hurdkit system base))

(operating-system-on-hurdkit (load "hurd64-haskell-daemon.scm"))
