;; A Hurdkit Guix guest whose root disk is served by virtio-blk, not
;; rumpdisk, so SMP runs avoid the rumpdisk path entirely: guix/hurd64.scm
;; on Hurdkit's SMP GNU Mach and Hurd, with the virtio-blk root of
;; (hurdkit system virtio-blk).  The network card stays e1000; (hurdkit
;; system base) also moves it to virtio-net.
;;
;; It is opt-in: the default Guix Hurd guest is unchanged.  Boot it with
;; GUIX_ROOT_DISK=virtio-blk so scripts/guix_vm.sh attaches the root disk as
;; virtio-blk-pci:
;;
;;   GUIX_ROOT_DISK=virtio-blk GUIX_DIR=$PWD/img/guix-virtio-root \
;;     GUIX_OS=$PWD/guix/hurd64-virtio-root.scm GUIX_CPUS=2 \
;;     bash scripts/guix_vm.sh image
(use-modules (hurdkit packages hurd)
             (hurdkit system)
             (hurdkit system virtio-blk))

(hurd-virtio-blk-root-operating-system
 (operating-system-with-hurd (load "hurd64.scm") hurd-hurdkit
                             #:kernel gnumach-hurdkit-smp))
