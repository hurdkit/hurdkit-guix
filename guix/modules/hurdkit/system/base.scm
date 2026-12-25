;;; The base of the Hurd guests that run on Hurdkit's parts.
(define-module (hurdkit system base)
  #:use-module (gnu system)
  #:use-module (guix packages)
  #:use-module (hurdkit packages hurd)
  #:use-module (hurdkit packages libc)
  #:use-module (hurdkit packages upstream-fixes)
  #:use-module (hurdkit system)
  #:use-module (hurdkit system virtio-blk)
  #:use-module (hurdkit system virtio-net)
  #:export (operating-system-on-hurdkit))

;; GNU Mach and its headers link no libc: they stay as they are.  So does the
;; bootloader's GRUB, none of which is in the image (the build machine's GRUB
;; installs it): on Hurdkit's glibc it does not compile, discarding a const
;; which 'strchr' keeps since 2.43, and a system with a graft would build it,
;; to know the references of every output.
(define (on-hurdkit-libc obj)
  (if (and (package? obj)
           (not (string-prefix? "gnumach" (package-name obj)))
           (not (string=? "grub-minimal" (package-name obj))))
      (hurdkit-target-variant obj)
      obj))

(define (operating-system-on-hurdkit-libc os with-fixes)
  "Return OS with every package built on Hurdkit's glibc and then passed to
WITH-FIXES.  Its locale data is compiled by the localedef of that glibc, built
for the build machine."
  (operating-system
   (inherit os)
   (locale-libcs (list glibc-hurdkit))
   (transformation (compose with-fixes
                            on-hurdkit-libc
                            (operating-system-transformation os)))))

(define* (operating-system-on-hurdkit os #:key (kernel gnumach-hurdkit-smp)
                                      (upstream-fixes? #t))
  "Return OS on Hurdkit's parts: KERNEL, by default its GNU Mach for several
processors, its Hurd and its glibc, the root disk on virtio-blk and the network
card on virtio-net.  Unless UPSTREAM-FIXES? is false, the Hurd and the glibc
also have the fixes of (hurdkit packages upstream-fixes).  The guest boots with
the disk and the card attached so: GUIX_ROOT_DISK=virtio-blk and GUIX_NIC=virtio
for scripts/guix_vm.sh."
  ;; virtio-blk last: it changes the 'hurd' of what it is given, and its
  ;; rumpdisk entry boots that.  The Hurd is named as built on Hurdkit's
  ;; glibc, since the boot modules are lowered outside the operating system's
  ;; transformation.
  (let ((hurd (if upstream-fixes?
                  hurd-hurdkit/upstream-fixes
                  hurd-hurdkit/hk-libc))
        (with-fixes (if upstream-fixes? with-glibc-upstream-fixes identity)))
    (hurd-virtio-blk-root-operating-system
     (hurd-virtio-net-operating-system
      (operating-system-on-hurdkit-libc
       (operating-system-with-hurd os hurd #:kernel kernel)
       with-fixes)
      #:hurd hurd))))
