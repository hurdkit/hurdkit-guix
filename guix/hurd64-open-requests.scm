;; The Haskell daemon guest (guix/hurd64-haskell-daemon-hurdkit.scm) with
;; every open request of ours: GNU Mach, Hurd, glibc and the virtio drivers
;; of branch open-requests (guix/modules/hurdkit/packages/open-requests.scm)
;; plus upstream's fixes, for up to four processors, with default_pset_cpus=4 in
;; the kernel arguments.
;;
;; Build it with -L guix/modules:
;;   GUIX_OS=$PWD/guix/hurd64-open-requests.scm GUIX_CPUS=2 \
;;     GUIX_ROOT_DISK=virtio-blk GUIX_NIC=virtio \
;;     bash scripts/guix_vm.sh image

(use-modules (gnu)
             (hurdkit system base)
             (hurdkit packages hurd))

;; Not %os and not the name loaded by hurd64-haskell-daemon.scm or hurd64.scm:
;; load shares this module's bindings with the loaded file, and a variable
;; named like theirs is overwritten by them and then inherited from itself.
(define %open-requests-os (load "hurd64-haskell-daemon.scm"))

(operating-system-on-hurdkit
 (operating-system
   (inherit %open-requests-os)
   (kernel-arguments
    (append (operating-system-user-kernel-arguments %open-requests-os)
            '("default_pset_cpus=4"))))
 #:guest 'open-requests)
