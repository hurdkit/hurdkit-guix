;; The Haskell probe and the Haskell daemon together on Hurdkit's parts
;; (hurdkit system base: GNU Mach, Hurd, glibc, virtio-blk, virtio-net), for a
;; guest that checks the threaded runtime without the VM-limit launcher:
;; the kernel leaves each task's VM size limit off unless a task sets one,
;; so the runtime runs plainly as any user and the daemon needs no raise
;; before exec. The daemon is the Haskell one itself, bin/guix-daemon
;; directly (goonix-with-haskell-daemon-direct): no launcher, and no C++
;; daemon beside it to fall back to.
;;
;; It inherits guix/hurd64.scm (key-based SSH and the host's archive key)
;; like guix/hurd64-haskell-probe.scm; the stock declarations are
;; unchanged. Build it with -L guix/modules, as scripts/guix_vm.sh does,
;; in its own GUIX_DIR:
;;
;;   GUIX_DIR=$PWD/img/guix-haskell-direct \
;;     GUIX_OS=$PWD/guix/hurd64-haskell-direct.scm GUIX_CPUS=2 \
;;     GUIX_ROOT_DISK=virtio-blk GUIX_NIC=virtio \
;;     bash scripts/guix_vm.sh image
;;
;; The kernel is compiled for as many processors as gnumach-hurdkit-smp's
;; bound (%gnumach-smp-cpus); start the guest with GUIX_CPUS set to it (-smp).

(use-modules (gnu)
             (gnu services base)
             (hurdkit packages daemon)
             (hurdkit packages haskell)
             (hurdkit system base))

(define %os (load "hurd64.scm"))

(define %probe-os
  (operating-system
    (inherit %os)
    (packages (append (list hurd-haskell-probe
                            vm-limit-launcher
                            hurd-vm-limits-check)
                      (operating-system-packages %os)))
    (services
     (modify-services (operating-system-user-services %os)
       (guix-service-type
        config => (guix-configuration
                   (inherit config)
                   (guix goonix-with-haskell-daemon-direct)))))))

(operating-system-on-hurdkit %probe-os)
