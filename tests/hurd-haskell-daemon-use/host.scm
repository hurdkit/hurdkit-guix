;;; Host side of the Haskell daemon use gate: run on the build host with
;;;   guix repl -q -- tests/hurd-haskell-daemon-use/host.scm COMMAND ...
;;;
;;; Commands
;;;   keygen DIR             a fresh RSA-4096 key pair, DIR/publish.pub and
;;;                          DIR/publish.sec, for "guix publish"
;;;   item NAME FILE         add FILE to the store as NAME; print
;;;                          ITEM_PATH= and ITEM_HEX=, the recursive sha256
;;;   inputs PACKAGE LIST [PACKAGE ...]  the outputs that building natively for
;;;                          x86_64-gnu starts from: fetch them as
;;;                          substitutes, write their closure to LIST, one
;;;                          item a line, and print its size.  Nothing is
;;;                          built here: exit status 3, before anything is
;;;                          fetched, when some are neither in the store nor
;;;                          offered by a substitute server, or when getting
;;;                          them would start a build.
(use-modules (guix store)
             (guix derivations)
             (guix packages)
             (guix grafts)
             ((guix base16) #:select (bytevector->base16-string))
             ((gcrypt pk-crypto) #:prefix gcrypt:)
             (gnu packages)
             (srfi srfi-1)
             (srfi srfi-11)
             (srfi srfi-26)
             (ice-9 match))

(define (usage)
  (display "usage: host.scm keygen DIR | item NAME FILE | inputs PACKAGE LIST [PACKAGE ...]\n")
  (exit 2))

(define (cmd-keygen directory)
  (let ((pair (gcrypt:generate-key
               (gcrypt:string->canonical-sexp
                "(genkey (rsa (nbits 4:4096)))"))))
    (for-each
     (match-lambda
       ((file token mode)
        (let ((name (string-append directory "/" file)))
          (call-with-output-file name
            (lambda (port)
              (chmod port mode)
              (display (gcrypt:canonical-sexp->string
                        (gcrypt:find-sexp-token pair token))
                       port))))))
     '(("publish.pub" public-key #o644)
       ("publish.sec" private-key #o600)))))

(define (cmd-item name file)
  (with-store store
    (let ((path (add-to-store store name #t "sha256" file)))
      (format #t "ITEM_PATH='~a'~%" path)
      (format #t "ITEM_HEX='~a'~%"
              (bytevector->base16-string
               (path-info-hash (query-path-info store path)))))))

(define (module-import? path)
  (string-contains path "-module-import"))

(define (cmd-inputs names list-file)
  (with-store store
    (set-build-options store #:use-substitutes? #t #:max-build-jobs 0)
    (parameterize ((%graft? #f))
      (let* ((drvs (map (lambda (name)
                          (package-derivation store (specification->package name)
                                              "x86_64-gnu" #:graft? #f))
                        names))
             (direct (append-map derivation-inputs drvs))
             (outputs (delete-duplicates
                       (append-map derivation-input-output-paths direct)))
             ;; the Guile modules of the builder are compiled from this
             ;; very goonix; the guest makes them itself
             (wanted (remove module-import? outputs))
             (missing (remove (cut valid-path? store <>) wanted))
             (unavailable (lset-difference
                           string=? missing
                           (substitutable-paths store missing)))
             (inputs (remove (lambda (input)
                               (any module-import?
                                    (derivation-input-output-paths input)))
                             direct)))
        (for-each (lambda (name drv)
                    (format #t "PACKAGE=~a~%PACKAGE_DRV=~a~%"
                            name (derivation-file-name drv))
                    (when (pair? (cdr names))
                      (format #t "TARGET ~a ~a ~a~%" name
                              (derivation-file-name drv)
                              (derivation->output-path drv))))
                  names drvs)
        (format #t "DIRECT_INPUTS=~a MISSING=~a UNAVAILABLE=~a~%"
                (length wanted) (length missing) (length unavailable))
        (unless (null? unavailable)
          (for-each (cut format #t "UNAVAILABLE ~a~%" <>) unavailable)
          (exit 3))
        ;; The plan follows the references of the substitutes too.
        (let-values (((builds downloads)
                      (derivation-build-plan store inputs)))
          (unless (null? builds)
            (for-each (lambda (build)
                        (format #t "WOULD-BUILD ~a~%"
                                (derivation-file-name build)))
                      builds)
            (exit 3)))
        (unless (null? missing)
          ;; One job: the daemon takes none to mean that it may not
          ;; download either.  Outputs, not derivations, are asked for,
          ;; which can only be substituted.
          (set-build-options store #:use-substitutes? #t #:max-build-jobs 1)
          (build-things store missing))
        (let* ((closure (requisites store wanted))
               (bytes (fold (lambda (item sum)
                              (+ sum (path-info-nar-size
                                      (query-path-info store item))))
                            0 closure)))
          (call-with-output-file list-file
            (lambda (port)
              (for-each (cut format port "~a~%" <>) closure)))
          (format #t "CLOSURE_PATHS=~a CLOSURE_BYTES=~a~%"
                  (length closure) bytes))))))

(match (command-line)
  ((_ "keygen" directory) (cmd-keygen directory))
  ((_ "item" name file) (cmd-item name file))
  ((_ "inputs" name list-file rest ...) (cmd-inputs (cons name rest) list-file))
  (_ (usage)))
