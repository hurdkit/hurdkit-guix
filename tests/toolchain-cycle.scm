;;; Compute the derivation of a package built for the Hurd with Hurdkit's
;;; toolchain, under a transformation that asks for the variant of every
;;; package, and stop as soon as a derivation is asked for while it is still
;;; being computed: guix would recurse until memory ran out.  toolchain-cycle.t
;;; runs it.
;;;
;;; Usage: guix repl -L guix/modules -- tests/toolchain-cycle.scm
(use-modules (guix derivations)
             (guix gexp)
             (guix packages)
             (guix store)
             (gnu packages base)
             (hurdkit packages libc)
             (ice-9 format)
             (srfi srfi-1))

(define %stack '())                     ;(package . target), newest first

(define (same? a b)
  (and (eq? (car a) (car b))
       (equal? (cdr a) (cdr b))))

(define (guard original target-of)
  (lambda (package . rest)
    (let ((entry (cons package (target-of rest)))
          (computation (apply original package rest)))
      (lambda (store)
        (when (member entry %stack same?)
          (format #t "CYCLE:~{ ~a~}~%"
                  (map (compose package-full-name car)
                       (reverse (cons entry %stack))))
          (force-output)
          (primitive-exit 1))
        (set! %stack (cons entry %stack))
        (call-with-values (lambda () (computation store))
          (lambda results
            (set! %stack (cdr %stack))
            (apply values results)))))))

;; goonix 'set!'s these two, so the calls made inside their module go through
;; the guards as well.
(let ((packages (resolve-module '(guix packages))))
  (module-set! packages 'package->derivation
               (guard (module-ref packages 'package->derivation)
                      (const #f)))
  (module-set! packages 'package->cross-derivation
               (guard (module-ref packages 'package->cross-derivation)
                      car)))

(define (variant obj)
  (if (package? obj)
      (hurdkit-target-variant obj)
      obj))

(parameterize ((%graft? #f))
  (with-store store
    (let ((drv (run-with-store store
                 (with-transformation variant
                   (lower-object (hurdkit-target-variant coreutils)
                                 (%current-system)
                                 #:target "x86_64-pc-gnu")))))
      (format #t "DERIVATION=~a~%" (derivation-file-name drv)))))
