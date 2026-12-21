;;; Client of the Haskell daemon gate: run inside the guest with
;;;   guix repl -q -- /tmp/hs-gate/client.scm COMMAND [ARGUMENTS]
;;;
;;; Commands
;;;   setup GATE NONCE   build the gate derivations; print shell assignments
;;;   build DRV          one Guix client: connect, ask for DRV, wait
;;;   state PATH         print whether PATH is valid and its file contents
;;;   ask                ask the daemon for its sessions (goonix operation 85,
;;;                      (guix daemon-sessions)); print them
;;;
;;; Every build is a separate process: the gate runs several of these at
;;; once.  Exit status: 0 success, 1 the daemon reported a build failure
;;; (BUILD-FAILED), 2 anything else (BUILD-ERROR / ASK-ERROR / STATE-ERROR).
(use-modules (guix store)
             (guix derivations)
             (guix daemon-sessions)
             (srfi srfi-34)
             (srfi srfi-35)
             (ice-9 match)
             (ice-9 textual-ports))

(define (usage)
  (display "usage: client.scm setup GATE NONCE | build DRV | state PATH | ask\n")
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

;; The guest's bash and sleep copied into the store: a derivation's builder,
;; its sources and its text-file references must be store paths.
(define (program-in-store store name)
  (add-to-store store name #t "sha256"
                (canonicalize-path (lookup-program name))))

;; The builder is the same bash script for every derivation, told by its
;; first arguments what to do.  It records its own PID first, so a gate
;; that sees two start markers in a mutual wait knows both builders ran
;; at the same time; the waits are bounded and a timeout exits 3 with a
;; line of its own.
(define builder-text
  "mode=$1; name=$2; gate=$3; slp=$4; peer=$5; nonce=$6
echo \"started-$$\" > \"$gate/starts-$name-$$\"
waited=0
wait_for() {
  while [ ! -e \"$1\" ]; do
    waited=$((waited + 1))
    if [ \"$waited\" -gt 120 ]; then
      echo \"GATE-WAIT-TIMEOUT waiting for $1\" >&2
      exit 3
    fi
    \"$slp\" 1
  done
}
wait_glob() {
  while :; do
    # Keep the wildcard OUTSIDE the quotes: ls would otherwise receive a
    # literal "*" path, never match the peer's marker, and always time out.
    for f in \"$1\"; do
      if [ -e \"$f\" ]; then return 0; fi
    done
    waited=$((waited + 1))
    if [ \"$waited\" -gt 120 ]; then
      echo \"GATE-WAIT-TIMEOUT waiting for $1\" >&2
      exit 3
    fi
    \"$slp\" 1
  done
}
case \"$mode\" in
  hold) wait_for \"$gate/release-$name\" ;;
  both)
    wait_glob \"$gate/starts-$peer-*\"
    wait_for \"$gate/release-$name\" ;;
  fail-once)
    if [ ! -e \"$gate/failed-$name\" ]; then
      : > \"$gate/failed-$name\"
      echo \"gate deliberate failure of $name\" >&2
      exit 1
    fi ;;
  *) echo \"GATE-BAD-MODE $mode\" >&2; exit 2 ;;
esac
printf 'built-%s-%s\\n' \"$name\" \"$nonce\" > \"$out\"
")

(define (cmd-setup gate nonce)
  (with-store store
    (let* ((bash (program-in-store store "bash"))
           (sleep (program-in-store store "sleep"))
           (builder (add-text-to-store
                     store (string-append "hs-gate-builder-" nonce ".sh")
                     builder-text (list bash)))
             (make (lambda (name mode peer)
                     (derivation
                      store (string-append "hs-gate-" name "-" nonce)
                      bash
                      (list "-e" builder mode name gate sleep peer nonce)
                      #:sources (list bash builder)
                      #:system "x86_64-gnu")))
             (S (make "S" "hold" ""))
             (X (make "X" "both" "Y"))
             (Y (make "Y" "both" "X"))
             (F (make "F" "fail-once" ""))
             (C (make "C" "hold" ""))
             (H (make "H" "hold" "")))
        (format #t "GATE_DIR='~a'~%" gate)
        (format #t "GATE_NONCE='~a'~%" nonce)
        (for-each
         (match-lambda
           ((name . drv)
            (format #t "DRV_~a='~a'~%" name (derivation-file-name drv))
            (format #t "OUT_~a='~a'~%" name (derivation->output-path drv))))
         `(("S" . ,S) ("X" . ,X) ("Y" . ,Y)
           ("F" . ,F) ("C" . ,C) ("H" . ,H))))))

(define (connect)
  (let ((store (open-connection)))
    ;; An empty substitute URL list keeps this client from asking the
    ;; guest's resolvers for substitutes (the guest has no network).
    ;; build-max-jobs 2 raises the daemon's shared limit to two builders.
    (set-build-options store
                       #:use-substitutes? #f
                       #:substitute-urls '("")
                       #:offload? #f
                       #:max-build-jobs 2)
    store))

(define (cmd-build drv)
  (format #t "CLIENT pid=~a drv=~a~%" (getpid) drv)
  (force-output)
  ;; The guard returns; it exits nothing, so its handler stays inside it.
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
             (list 'ok (if valid "yes" "no")
                   (string-trim-both text (char-set #\newline #\space #\tab)))))))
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
                     (length (reported-session-children session)))
             (for-each (lambda (lock)
                         (format #t "LOCK ~a~%" lock))
                       (reported-session-locks session))
             (for-each (lambda (child)
                         (format #t "CHILD ~a~%" child))
                       (reported-session-children session)))
           sessions)
          (exit 0)))))

(match (command-line)
  ((_ "setup" gate nonce) (cmd-setup gate nonce))
  ((_ "build" drv) (cmd-build drv))
  ((_ "state" path) (cmd-state path))
  ((_ "ask") (cmd-ask))
  (_ (usage)))
