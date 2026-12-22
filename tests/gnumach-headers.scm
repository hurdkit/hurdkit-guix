;;; The headers that glibc and the cross toolchain are built against come from
;;; a pin of GNU Mach of their own.  This is the same headers package made
;;; from the source of the kernel the guests run, for gnumach-headers.t.
;;;
;;; Usage: guix build -L guix/modules -f tests/gnumach-headers.scm
(use-modules (guix packages)
             (hurdkit packages hurd))

(let ((headers (@@ (hurdkit packages libc) %xgnumach-headers)))
  (package
    (inherit headers)
    (name "gnumach-headers-of-the-kernel")
    (source
     (origin
       (inherit (package-source gnumach-hurdkit))
       (patches (origin-patches (package-source headers)))))))
