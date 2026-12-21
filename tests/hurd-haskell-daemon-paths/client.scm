;;; Client of the Haskell daemon paths gate: run inside the guest with
;;;   guix repl -q -- /tmp/hs-paths/client.scm COMMAND [ARGUMENTS]
;;;
;;; Commands
;;;   setup GATE NONCE        build the gate derivations; print shell
;;;                           assignments (DRV_*, OUT_*)
;;;   build DRV               one Guix client: connect, ask for DRV, wait
;;;   state PATH              print whether PATH is valid and its text,
;;;                           newlines shown as |
;;;   ask                     ask the daemon for its sessions (goonix
;;;                           operation 85, (guix daemon-sessions))
;;;   unauth-archive FILE NONCE
;;;                           write an archive signed by a fresh RSA-4096 key that is
;;;                           not in the guest's ACL; print its fake path
;;;
;;; Every client is a separate process.  Exit status: 0 success, 1 the daemon
;;; reported a build failure (BUILD-FAILED), 2 anything else (BUILD-ERROR /
;;; STATE-ERROR / ASK-ERROR).
(use-modules (guix store)
             (guix derivations)
             (guix daemon-sessions)
             ((guix serialization)
              #:select (write-int write-string write-string-list
                                  write-file-tree))
             (guix pki)
             ((gcrypt hash) #:prefix gcrypt:)
             ((gcrypt pk-crypto) #:prefix gcrypt:)
             (srfi srfi-34)
             (srfi srfi-35)
             (ice-9 match)
             (ice-9 binary-ports)
             (rnrs io ports)
             (rnrs bytevectors))

(define (usage)
  (display "usage: client.scm setup GATE NONCE | build DRV | state PATH | ask | unauth-archive FILE NONCE\n")
  (exit 2))

(define (lookup-program name)
  (define (try dirs)
    (and (pair? dirs)
         (let ((p (string-append (car dirs) "/" name)))
           (if (file-exists? p) p (try (cdr dirs))))))
  (or (try (append (string-split (or (getenv "PATH") "") #\:)
                   '("/run/current-system/profile/bin"
                     "/run/current-system/bin" "/bin")))
      (error "program not found in the guest" name)))

;; The guest's bash copied into the store: a derivation's builder, its
;; sources and its text-file references must be store paths.
(define (program-in-store store name)
  (add-to-store store name #t "sha256"
                (canonicalize-path (lookup-program name))))

;; One builder script for every gate derivation, told by its first argument
;; what to write.  Only bash builtins are used: printf, read, $RANDOM and
;; $EPOCHREALTIME are the shell's own and need nothing from the profile.
(define builder-text
  "mode=$1; nonce=$2; in=$3
case \"$mode\" in
  two) printf 'first-%s\\n' \"$nonce\" > \"$out\"; printf 'doc-%s\\n' \"$nonce\" > \"$doc\" ;;
  dep) { IFS= read -r line < \"$in\"; printf '%s\\n%s\\n' \"$line\" \"$in\"; } > \"$out\" ;;
  det) printf 'det-%s\\n' \"$nonce\" > \"$out\" ;;
  nondet) printf 'nondet-%s\\n' \"$RANDOM-$$-$EPOCHREALTIME\" > \"$out\" ;;
  arch) printf 'arch-%s\\n' \"$nonce\" > \"$out\" ;;
  *) echo \"PATHS-BAD-MODE $mode\" >&2; exit 2 ;;
esac
")

;; The derivations are all for the guest's own system name, x86_64-gnu (the
;; daemon's Config.systemType), and input-addressed.
(define (cmd-setup gate nonce)
  (with-store store
    (let* ((bash (program-in-store store "bash"))
           (builder (add-text-to-store
                     store (string-append "hs-paths-builder-" nonce ".sh")
                     builder-text (list bash)))
           (mk (lambda (name args outputs inputs env-vars)
                 (derivation store (string-append "hs-paths-" name "-" nonce)
                             bash
                             (append (list "-e" builder) args)
                             #:sources (list bash builder)
                             #:outputs outputs
                             #:inputs inputs
                             #:env-vars env-vars
                             #:system "x86_64-gnu")))
           (two (mk "two" (list "two" nonce "") '("out" "doc") '() '()))
           (out-one (derivation->output-path two "out"))
           (doc-one (derivation->output-path two "doc"))
           ;; The dependent derivation reads its input's output through the
           ;; "in" environment variable and writes that output's path into
           ;; its own output, so its store reference is discovered.
           (dep (mk "dep" (list "dep" nonce out-one) '("out")
                    (list (derivation-input two '("out")))
                    `(("in" . ,out-one))))
           (det (mk "det" (list "det" nonce "") '("out") '() '()))
           (nondet (mk "nondet" (list "nondet" nonce "") '("out") '() '()))
           (arch (mk "arch" (list "arch" nonce "") '("out") '() '())))
      (format #t "DRV_TWO='~a'~%" (derivation-file-name two))
      (format #t "OUT_TWO='~a'~%" out-one)
      (format #t "OUT_TWO_DOC='~a'~%" doc-one)
      (format #t "DRV_DEP='~a'~%" (derivation-file-name dep))
      (format #t "OUT_DEP='~a'~%" (derivation->output-path dep))
      (format #t "DRV_DET='~a'~%" (derivation-file-name det))
      (format #t "OUT_DET='~a'~%" (derivation->output-path det))
      (format #t "DRV_NONDET='~a'~%" (derivation-file-name nondet))
      (format #t "OUT_NONDET='~a'~%" (derivation->output-path nondet))
      (format #t "DRV_ARCH='~a'~%" (derivation-file-name arch))
      (format #t "OUT_ARCH='~a'~%" (derivation->output-path arch)))))

(define (connect)
  (let ((store (open-connection)))
    ;; An empty substitute URL list keeps this client from asking the
    ;; guest's resolvers for substitutes (the guest has no network we rely
    ;; on).  The service's max-jobs limit is the daemon's own.
    (set-build-options store
                       #:use-substitutes? #f
                       #:substitute-urls '("")
                       #:offload? #f)
    store))

(define (cmd-build drv)
  (format #t "CLIENT pid=~a drv=~a~%" (getpid) drv)
  (force-output)
  (let ((outcome
         (guard (c ((store-protocol-error? c)
                    (cons 'failed (store-protocol-error-message c)))
                   ((store-connection-error? c)
                    (cons 'connection (format #f "~a" c)))
                   (else
                    (cons 'error (format #f "~a" c))))
           (let ((store (connect)))
             (build-derivations store (list drv))
             (cons 'ok drv)))))
    (case (car outcome)
      ((ok)
       (format #t "BUILD-OK ~a~%" (cdr outcome))
       (exit 0))
      ((failed)
       (format #t "BUILD-FAILED ~a~%" (cdr outcome))
       (exit 1))
      (else
       (format #t "BUILD-ERROR ~a ~a~%" (car outcome) (cdr outcome))
       (exit 2)))))

(define (one-line text)
  (list->string
   (map (lambda (c) (if (char=? c #\newline) #\| c))
        (string->list text))))

(define (cmd-state path)
  (let ((outcome
         (guard (c ((store-protocol-error? c)
                    (cons 'error (store-protocol-error-message c)))
                   (else
                    (cons 'error (format #f "~a" c))))
           (let* ((store (connect))
                  (valid (valid-path? store path))
                  (text (if (file-exists? path)
                            (call-with-input-file path get-string-all)
                            "")))
             (list 'ok (if valid "yes" "no") (one-line text))))))
    (if (eq? (car outcome) 'ok)
        (begin
          (format #t "STATE path=~a valid=~a text=~a~%"
                  path (list-ref outcome 1) (list-ref outcome 2))
          (exit 0))
        (begin
          (format #t "STATE-ERROR ~a~%" (cdr outcome))
          (exit 2)))))

(define (cmd-ask)
  (let ((report (query-daemon-report)))
    (if (not report)
        (begin
          (display "ASK-NO-REPORT\n")
          (exit 2))
        (let ((pid (daemon-report-pid report))
              (sessions (daemon-report-sessions report)))
          (format #t "DAEMON_PID=~a~%" pid)
          (format #t "SESSIONS=~a~%" (length sessions))
          (for-each
           (lambda (session)
             (format #t "SESSION ~a CLIENT=~a LOCKS=~a CHILDREN=~a~%"
                     (reported-session-id session)
                     (reported-session-client session)
                     (length (reported-session-locks session))
                     (length (reported-session-children session))))
           sessions)
          (exit 0)))))

;; An export archive of a store item that does not exist: signed with a
;; freshly generated key that is not in the guest's ACL.  The archive is the
;; export format (mark 1, NAR, export magic, path, references, deriver,
;; signed flag, signature, mark 0); the signature covers the same hash the
;; daemon computes for an import.  The path is an input-addressed output path
;; with no references and content that does not match content addressing, so
;; the daemon must reject the archive on the signature, not accept it as
;; content-addressed.
(define (cmd-unauth-archive file nonce)
  (let* ((key (gcrypt:generate-key
               (gcrypt:string->canonical-sexp
                "(genkey (rsa (nbits 4:4096)))")))
         (name (string-append "paths-fake-" nonce))
         (path (output-path "out" (gcrypt:sha256 #vu8()) name))
         (content (string-append "unauth-" nonce "\n"))
         (nar (call-with-bytevector-output-port
               (lambda (port)
                 (write-file-tree name port
                                  #:file-type+size
                                  (lambda (_)
                                    (values 'regular (string-length content)))
                                  #:file-port
                                  (lambda (_)
                                    (open-input-string content))))))
         (hash (gcrypt:sha256
                (call-with-bytevector-output-port
                 (lambda (port)
                   (put-bytevector port nar)
                   (write-int #x4558494e port)
                   (write-string path port)
                   (write-string-list '() port)
                   (write-string "" port)))))
         (signature
          (gcrypt:canonical-sexp->string
           (signature-sexp (gcrypt:bytevector->hash-data hash #:key-type 'rsa)
                           (gcrypt:find-sexp-token key 'private-key)
                           (gcrypt:find-sexp-token key 'public-key)))))
    (call-with-output-file file
      (lambda (port)
        (write-int 1 port)
        (put-bytevector port nar)
        (write-int #x4558494e port)
        (write-string path port)
        (write-string-list '() port)
        (write-string "" port)
        (write-int 1 port)
        (write-string signature port)
        (write-int 0 port)))
    (format #t "UNAUTH-ARCHIVE path=~a file=~a~%" path file)
    (exit 0)))

(match (command-line)
  ((_ "setup" gate nonce) (cmd-setup gate nonce))
  ((_ "build" drv) (cmd-build drv))
  ((_ "state" path) (cmd-state path))
  ((_ "ask") (cmd-ask))
  ((_ "unauth-archive" file nonce) (cmd-unauth-archive file nonce))
  (_ (usage)))
