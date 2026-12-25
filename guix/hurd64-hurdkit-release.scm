;; The released guest on Hurdkit's parts: guix/hurd64-release.scm with its
;; GNU Mach, its Hurd and its glibc, the root disk on virtio-blk and the
;; network card on virtio-net ((hurdkit system base)). The kernel has the
;; options of the one in Hurdkit's image, and is built with Hurdkit's MIG like
;; the rest. The Hurd and the glibc are exactly the pinned ones, without the
;; fixes of (hurdkit packages upstream-fixes). Build it with -L guix/modules:
;;
;;     guix system image -L guix/modules --image-type=hurd64-qcow2 \
;;         guix/hurd64-hurdkit-release.scm
;;
;; scripts/guix_release.sh boots it with a virtio disk and card, and its
;; release notes give the QEMU command.
(use-modules (hurdkit packages hurd)
             (hurdkit packages libc)
             (hurdkit system base))

(operating-system-on-hurdkit (load "hurd64-release.scm")
                             #:kernel (hurdkit-target-variant
                                       gnumach-hurdkit-vm)
                             #:upstream-fixes? #f)
