;; The released guest on Hurdkit's parts: guix/hurd64-release.scm with its
;; GNU Mach, its Hurd and its glibc, the root disk on virtio-blk and the
;; network card on virtio-net ((hurdkit system base)). Build it with
;; -L guix/modules:
;;
;;     guix system image -L guix/modules --image-type=hurd64-qcow2 \
;;         guix/hurd64-hurdkit-release.scm
;;
;; scripts/guix_release.sh boots it with a virtio disk and card, and its
;; release notes give the QEMU command.
(use-modules (hurdkit system base))

(operating-system-on-hurdkit (load "hurd64-release.scm"))
