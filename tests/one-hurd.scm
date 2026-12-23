;;; Print what of goonix's own Hurd a guest on Hurdkit's Hurd would get: in its
;;; system profile, and in the virtio drivers, one of which is linked
;;; statically and so tells a running guest nothing.  one-hurd.t runs it.
;;;
;;; Usage: guix repl -L guix/modules -- tests/one-hurd.scm
(use-modules (gnu system)
             (gnu system hurd)
             (guix derivations)
             (guix packages)
             (guix store)
             (hurdkit packages hurd)
             (hurdkit packages libc)
             (hurdkit packages virtio)
             (hurdkit system)
             (ice-9 format)
             (ice-9 regex)
             (srfi srfi-1))

;; The system profile's packages of an operating system moved to another Hurd.
(let ((names (map package-name
                  (filter package?
                          (operating-system-packages
                           (operating-system-with-hurd
                            %hurd-default-operating-system hurd-hurdkit))))))
  (format #t "PROFILE-HURD=~{~a ~}~%"
          (filter (lambda (name) (member name '("hurd" "hurd-hurdkit")))
                  names)))

;; goonix's Hurd, its headers and libraries and their sources, by store name.
(define %goonix-hurd
  (make-regexp (string-append "^(hurd(-core)?(-minimal|-headers)?"
                              "(-cross-x86_64-pc-gnu)?-[0-9]"
                              "|libirqhelp-[0-9.]*\\.git)")
               regexp/extended))

(define (report what drv)
  "Print what DRV, the derivation of WHAT, is built from directly, of
goonix's Hurd and of Hurdkit's."
  (let ((names (map store-path-package-name
                    (append (map derivation-input-path (derivation-inputs drv))
                            (derivation-sources drv)))))
    (format #t "~a-OUTPUT=~a~%" what (derivation->output-path drv))
    (format #t "~a-GOONIX=~{~a ~}~%" what
            (filter (lambda (name) (regexp-exec %goonix-hurd name)) names))
    (format #t "~a-HURDKIT=~{~a ~}~%" what
            (filter (lambda (name) (string-prefix? "hurd-hurdkit" name))
                    names))))

;; The driver as the guests on Hurdkit's glibc build it, and its headers.
(parameterize ((%graft? #f))
  (with-store store
    (report "DRIVER" (package-cross-derivation
                      store (hurdkit-target-variant hurdkit-virtio)
                      "x86_64-pc-gnu"))
    (report "HEADERS" (package-derivation store hurd-virtio-headers))))
