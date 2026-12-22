;;; Compute the derivation of a Perl module built for the Hurd with Hurdkit's
;;; toolchain and print the C libraries for the Hurd that it is built from.
;;; The module names no perl of its own: 'perl-build-system' adds one for the
;;; target, which has to be a variant like any other input.  target-libc.t
;;; runs it.
;;;
;;; Usage: guix repl -L guix/modules -- tests/target-libc.scm
(use-modules (guix derivations)
             (guix packages)
             (guix store)
             (gnu packages perl)
             (hurdkit packages libc)
             (ice-9 format)
             (srfi srfi-1))

(parameterize ((%graft? #f))
  (with-store store
    (let* ((drv (package-cross-derivation
                 store (hurdkit-target-variant perl-text-unidecode)
                 "x86_64-pc-gnu"))
           (names (map store-path-package-name
                       (requisites store (list (derivation-file-name drv))))))
      (define (libcs prefix)
        (filter (lambda (name) (string-prefix? prefix name)) names))
      (format #t "HURDKIT-LIBC=~{~a ~}~%" (libcs "glibc-hurdkit-cross-"))
      (format #t "STOCK-LIBC=~{~a ~}~%" (libcs "glibc-cross-")))))
