;;; Client of the Haskell daemon use gate: run inside the guest with
;;;   guix repl -q -- /tmp/hs-use/client.scm COMMAND [ARGUMENTS]
;;;
;;; Commands
;;;   fod NAME HEX GATE      a fixed-output derivation whose content has the
;;;                          recursive sha256 HEX.  Its builder records that
;;;                          it ran (a file GATE/built-NAME-PID) and fails,
;;;                          so the output can only come from a substitute.
;;;                          Prints shell assignments DRV= and OUT=.
;;;   item GATE NONCE TAG    a derivation that writes "TAG-NONCE"; prints
;;;                          DRV_TAG= and OUT_TAG=.
;;;   hold GATE NONCE        a derivation built by hold-builder.sh, found
;;;                          beside this file: its builder begins the output
;;;                          and waits to be told what to do; prints
;;;                          DRV_HOLD= OUT_HOLD=.
;;;   build DRV              one client: ask for DRV without substitutes.
;;;   build-subst DRV URL    one client: ask for DRV with URL as the only
;;;                          substitute server.
;;;   idle GATE              connect, record it (GATE/idle-connected), wait
;;;                          for GATE/idle-go, then use the connection.
;;;   state PATH             whether PATH is valid and its text, newlines
;;;                          shown as |
;;;   ask                    the daemon's sessions (goonix operation 85)
;;;
;;; Every client is a separate process.  Exit status: 0 success, 1 the daemon
;;; reported a build failure (BUILD-FAILED), 2 anything else.
(use-modules (guix store)
             (guix derivations)
             (guix daemon-sessions)
             ((guix base16) #:select (base16-string->bytevector))
             (srfi srfi-34)
             (srfi srfi-35)
             (ice-9 match)
             (rnrs io ports))

(define (usage)
  (display "usage: client.scm fod NAME HEX GATE | item GATE NONCE TAG | \
hold GATE NONCE | build DRV | build-subst DRV URL | idle GATE | state PATH | ask\n")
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

;; A program of the guest copied into the store: a derivation's builder and
;; its sources must be store paths.
(define (program-in-store store name)
  (add-to-store store name #t "sha256"
                (canonicalize-path (lookup-program name))))

;; The derivations are for the guest's own system name, x86_64-gnu.
(define* (script-derivation store name script arguments
                            #:key (programs '()) (hash #f))
  (let* ((bash (program-in-store store "bash"))
         (extra (map (lambda (p) (program-in-store store p)) programs))
         (builder (add-text-to-store store (string-append name ".sh")
                                     script (list bash))))
    (derivation store name bash
                (append (list "-e" builder) arguments extra)
                #:sources (append (list bash builder) extra)
                #:hash hash
                #:hash-algo (and hash 'sha256)
                #:recursive? (and hash #t)
                #:system "x86_64-gnu")))

(define (print-derivation suffix drv)
  (format #t "DRV~a='~a'~%" suffix (derivation-file-name drv))
  (format #t "OUT~a='~a'~%" suffix (derivation->output-path drv)))

(define (cmd-fod name hex gate)
  (with-store store
    (print-derivation
     ""
     (script-derivation store name "\
: > \"$1/built-$2-$$\"
echo 'this derivation must be substituted, not built' >&2
exit 1
"
                        (list gate name)
                        #:hash (base16-string->bytevector hex)))))

(define (cmd-item gate nonce tag)
  (with-store store
    (print-derivation
     (string-append "_" (string-upcase tag))
     (script-derivation store (string-append "hs-use-" tag "-" nonce)
                        "printf '%s-%s\\n' \"$1\" \"$2\" > \"$out\"\n"
                        (list tag nonce)))))

(define (cmd-hold gate nonce)
  (with-store store
    (print-derivation
     "_HOLD"
     (script-derivation store (string-append "hs-use-hold-" nonce)
                        (call-with-input-file
                            (string-append (dirname (car (command-line)))
                                           "/hold-builder.sh")
                          get-string-all)
                        (list gate nonce)
                        #:programs '("sleep")))))

(define (connect substitute-urls)
  (let ((store (open-connection)))
    (set-build-options store
                       #:use-substitutes? (pair? substitute-urls)
                       #:substitute-urls (if (pair? substitute-urls)
                                             substitute-urls
                                             '(""))
                       #:fallback? #f
                       #:offload? #f)
    store))

(define (cmd-build drv substitute-urls)
  (format #t "CLIENT pid=~a drv=~a~%" (getpid) drv)
  (force-output)
  (let ((outcome
         (guard (c ((store-protocol-error? c)
                    (cons 'failed (store-protocol-error-message c)))
                   ((store-connection-error? c)
                    (cons 'connection (format #f "~a" c)))
                   (else
                    (cons 'error (format #f "~a" c))))
           (build-derivations (connect substitute-urls) (list drv))
           (cons 'ok drv))))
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

(define (cmd-idle gate)
  (let ((store (open-connection)))
    ;; One round trip, so that the session exists in the daemon.
    (valid-path? store (string-append (%store-prefix) "/none"))
    (call-with-output-file (string-append gate "/idle-connected")
      (lambda (port) (display (getpid) port)))
    (let wait ((n 0))
      (unless (file-exists? (string-append gate "/idle-go"))
        (when (> n 900)
          (format #t "IDLE-ERROR never told to go on~%")
          (exit 2))
        (sleep 1)
        (wait (+ n 1))))
    (let ((outcome
           (guard (c (#t (cons 'error (format #f "~a" c))))
             (add-text-to-store store "hs-use-idle" "idle\n")
             (cons 'ok ""))))
      (if (eq? (car outcome) 'ok)
          (begin (format #t "IDLE-OK~%") (exit 0))
          (begin (format #t "IDLE-ERROR ~a~%" (cdr outcome)) (exit 2))))))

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
           (let* ((store (connect '()))
                  (valid (valid-path? store path))
                  (text (if (and (file-exists? path)
                                 (eq? 'regular (stat:type (stat path))))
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

(match (command-line)
  ((_ "fod" name hex gate) (cmd-fod name hex gate))
  ((_ "item" gate nonce tag) (cmd-item gate nonce tag))
  ((_ "hold" gate nonce) (cmd-hold gate nonce))
  ((_ "build" drv) (cmd-build drv '()))
  ((_ "build-subst" drv url) (cmd-build drv (list url)))
  ((_ "idle" gate) (cmd-idle gate))
  ((_ "state" path) (cmd-state path))
  ((_ "ask") (cmd-ask))
  (_ (usage)))
