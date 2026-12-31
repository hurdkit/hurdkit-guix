;;; The base of the Hurd guests that run on Hurdkit's parts.
(define-module (hurdkit system base)
  #:use-module (gnu system)
  #:use-module (guix packages)
  #:use-module (hurdkit packages hurd)
  #:use-module (hurdkit packages libc)
  #:use-module (hurdkit packages upstream-fixes)
  #:use-module (hurdkit packages virtio)
  #:use-module (hurdkit system)
  #:use-module (hurdkit system ptys)
  #:use-module (hurdkit system virtio-blk)
  #:use-module (hurdkit system virtio-net)
  #:use-module (ice-9 match)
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

(define (guest-parts guest kernel)
  "Return KERNEL or the one of GUEST, and GUEST's Hurd, virtio drivers and
transformation as four values.  An unknown GUEST is an error by `match'."
  (match guest
    ('development
     (values kernel hurd-hurdkit/upstream-fixes hurdkit-virtio with-glibc-upstream-fixes))
    ('released
     (values kernel hurd-hurdkit/hk-libc hurdkit-virtio identity))
    ('open-requests
     ;; Lazy resolve-interface keeps base.scm from loading open-requests.scm
     ;; (and pulling open forks into the module graph) for other guests.
     (let ((m (resolve-interface '(hurdkit packages open-requests))))
       (values (if (eq? kernel gnumach-hurdkit-smp)
                   (module-ref m 'gnumach-hurdkit-smp/open-requests)
                   kernel)
               (module-ref m 'hurd-hurdkit/open-requests)
               (module-ref m 'hurdkit-virtio/open-requests)
               (module-ref m 'with-open-requests))))))

(define* (operating-system-on-hurdkit os #:key (kernel gnumach-hurdkit-smp)
                                      (guest 'development))
  "Return OS on Hurdkit's parts, according to GUEST:
- 'development (default): KERNEL's GNU Mach for several processors, Hurd and
  glibc, plus upstream's fixes of (hurdkit packages upstream-fixes);
- 'released: the pins alone, without upstream's fixes;
- 'open-requests: GNU Mach, Hurd, glibc and virtio drivers of branch
  open-requests (guix/modules/hurdkit/packages/open-requests.scm), plus
  upstream's fixes.
All three use virtio-blk root and virtio-net; boot with GUIX_ROOT_DISK=virtio-blk
and GUIX_NIC=virtio."
  ;; virtio-blk last: it changes the 'hurd' of what it is given, and its
  ;; rumpdisk entry boots that.  The Hurd is named as built on Hurdkit's
  ;; glibc, since the boot modules are lowered outside the operating system's
  ;; transformation.
  (call-with-values (lambda () (guest-parts guest kernel))
    (lambda (kernel hurd virtio with-fixes)
      (hurd-virtio-blk-root-operating-system
       (hurd-virtio-net-operating-system
        (hurd-more-ptys-operating-system
         (operating-system-on-hurdkit-libc
          (operating-system-with-hurd os hurd #:kernel kernel)
          with-fixes))
        #:hurd hurd
        #:virtio virtio)
       #:virtio virtio))))
