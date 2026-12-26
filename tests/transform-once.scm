;;; Apply the transformation of a guest's packages to its own result, as a
;;; gexp of a grafted copy does, and walk what the copies are built from, which
;;; their build systems rewrite again.  Print what comes out changed the second
;;; time, and whose source gets a patch twice.  transform-once.t runs it.
;;;
;;; Usage: guix repl -L guix/modules -- tests/transform-once.scm
(use-modules (gnu packages)
             (gnu system)
             (gnu system file-systems)
             (gnu system hurd)
             (guix gexp)
             (guix packages)
             (guix build-system)
             (hurdkit system base)
             (ice-9 format)
             (ice-9 match)
             (srfi srfi-1))

(define %triplet "x86_64-pc-gnu")

(define transform
  (operating-system-transformation
   (operating-system-on-hurdkit
    (operating-system
      (inherit %hurd-default-operating-system)
      (file-systems (cons (file-system
                            (device (file-system-label "root"))
                            (mount-point "/")
                            (type "ext2"))
                          %base-file-systems))))))

;; Names with an entry among the patched sources (libc.scm), and a package
;; which is built from them.
(define %packages
  (map specification->package '("libxcrypt" "mit-krb5" "openssh")))

(for-each (lambda (p)
            (let ((once (transform p)))
              (format #t "AGAIN-~a=~a~%" (package-name p)
                      (if (eq? once (transform once)) "same" "new"))))
          %packages)

(define (patch-name patch)
  (match patch
    ((? local-file?) (local-file-name patch))
    ((? string?) (basename patch))
    (_ patch)))

;; What the bag of a package for the guest is built from, recursively.
(define seen (make-hash-table))
(define patched '())
(define twice '())

(define (check-source p source)
  (let ((names (map patch-name (origin-patches source))))
    (when (pair? names)
      (set! patched (cons (package-name p) patched))
      (unless (= (length names) (length (delete-duplicates names)))
        (set! twice (cons (package-name p) twice))))))

(define (walk p)
  (unless (hashq-ref seen p)
    (hashq-set! seen p #t)
    (let ((bag (package->bag p "x86_64-linux" %triplet)))
      (match (assoc-ref (bag-build-inputs bag) "source")
        (((? origin? source)) (check-source p source))
        (_ #f))
      (for-each (match-lambda
                  ((_ (? package? input) . _) (walk input))
                  (_ #f))
                (bag-host-inputs bag)))))

(walk (transform (specification->package "openssh")))

(format #t "PATCHED-TWICE=~{~a ~}~%" (delete-duplicates (reverse twice)))
(format #t "PATCHED=~{~a ~}~%"
        (filter (lambda (name) (member name patched))
                '("libxcrypt" "mit-krb5")))
