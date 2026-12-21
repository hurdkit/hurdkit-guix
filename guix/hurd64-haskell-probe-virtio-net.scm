;; The SMP wedge-probe guest, using virtio-net instead of netdde.
;; It runs Hurdkit's GNU Mach bound for two processors and Hurdkit's Hurd,
;; like the boot server chain of the other probe guests.  Boot it with
;; GUIX_CPUS=2 and GUIX_NIC=virtio so QEMU presents two vCPUs and
;; virtio-net-pci rather than e1000.  The passive /dev/vnet0 translator
;; starts when pfinet opens it.

(use-modules (gnu)
             (hurdkit packages hurd)
             (hurdkit system)
             (hurdkit system virtio-net))

(define %os (load "hurd64-haskell-probe.scm"))

(hurd-virtio-net-operating-system
 (operating-system-with-hurd %os hurd-hurdkit
                             #:kernel gnumach-hurdkit-smp)
 #:hurd hurd-hurdkit)
