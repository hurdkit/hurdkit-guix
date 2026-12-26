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
;;;   slots-limit GATE       a request with limit 4 ends; afterwards two
;;;                          clients with limit 1 run one builder at a time
;;;                          (the higher limit ended with its request)
;;;   slots-turns GATE       with daemon limit 1, clients holding limit 1
;;;                          connections take turns for build slots: while
;;;                          H's x runs, A (limit 1) asks for V and W, then B
;;;                          (limit 1) for U and C (limit 1) for Z.  After X,
;;;                          V or W comes first, U next, Z next, and A's other
;;;                          build last; never two at once.
;;;   wal-leave DB STORE NAME TEXT READY
;;;                          initialize DB from the store schema, open it
;;;                          with a SQLite VFS which has shared memory,
;;;                          turn write-ahead logging on in exclusive locking
;;;                          mode, register an item whose content is TEXT at
;;;                          STORE/mmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmm-NAME in
;;;                          the log alone, write READY and wait to be
;;;                          killed (leaving the log behind).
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
             (ice-9 threads)
             (srfi srfi-1)
             (srfi srfi-34)
             (srfi srfi-35)
             (ice-9 match)
             (rnrs io ports))

(define (usage)
  (display "usage: client.scm fod NAME HEX GATE | item GATE NONCE TAG | \
hold GATE NONCE | build DRV | build-subst DRV URL | idle GATE | state PATH | ask | \
slots-turns GATE | slots-limit GATE | wal-leave DB STORE NAME TEXT READY\n")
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

(define* (connect substitute-urls #:optional (max-jobs #f))
  (let ((store (open-connection)))
    (set-build-options store
                       #:use-substitutes? (pair? substitute-urls)
                       #:substitute-urls (if (pair? substitute-urls)
                                             substitute-urls
                                             '(""))
                       #:fallback? #f
                       #:offload? #f
                       #:max-build-jobs max-jobs)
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

;; With the daemon's limit at 1 and every client at limit 1, clients waiting
;; for a build slot take turns: after H's x (blocked), A asks for v and w, then
;; B for u, then C for z.  The order after x must be {v or w}, u, z, then the
;; other of A's two, and no two builders run at once.
(define (cmd-slots-turns gate)
  (define (started)
    (filter (lambda (name)
              (file-exists? (string-append gate "/" name "-started")))
            '("v" "w" "u" "z")))
  (define (release name)
    (call-with-output-file (string-append gate "/release-" name)
      (lambda (port) (display "go\n" port))))
  (define (release-all)
    (for-each release '("x" "v" "w" "u" "z")))
  (define (wait-for name seconds)
    (let loop ((n 0))
      (unless (file-exists? (string-append gate "/" name))
        (when (>= n (* seconds 10))
          (release-all)
          (error "timed out waiting for" name))
        (usleep 100000)
        (loop (+ n 1)))))
  (define (next served)
    (let loop ((tries 0))
      (let ((new (lset-difference string=? (started) served)))
        (cond ((= (length new) 1) (car new))
              ((pair? new)
               (error "more than one build started at once" new))
              (else
               (when (> tries 300)
                 (error "no further build started" served))
               (usleep 100000)
               (loop (+ tries 1)))))))
  (define (build-with store drvs)
    (guard (c ((store-protocol-error? c)
               (error "build failed" (store-protocol-error-message c))))
      (build-derivations store drvs)))
  (let* ((warm (connect '() 1))
         (drv-x (blocked-drv warm gate "x"))
         (drv-v (blocked-drv warm gate "v"))
         (drv-w (blocked-drv warm gate "w"))
         (drv-u (blocked-drv warm gate "u"))
         (drv-z (blocked-drv warm gate "z"))
         (h (connect '() 1))
         (a (connect '() 1))
         (b (connect '() 1))
         (c (connect '() 1))
         (threads '()))
    (dynamic-wind
      (lambda () #t)
      (lambda ()
        (let ((t-h (begin-thread (build-with h (list drv-x)))))
          (set! threads (cons t-h threads))
          (wait-for "x-started" 60)
          (let ((t-a (begin-thread (build-with a (list drv-v drv-w)))))
            (set! threads (cons t-a threads))
            (usleep 2000000)
            (let ((t-b (begin-thread (build-with b (list drv-u)))))
              (set! threads (cons t-b threads))
              (usleep 2000000)
              (let ((t-c (begin-thread (build-with c (list drv-z)))))
                (set! threads (cons t-c threads))
                (usleep 2000000)
                (release "x")
                (let loop ((served '()))
                  (if (< (length served) 3)
                      (let ((name (next served)))
                        (format #t "SERVED ~a~%" name)
                        (force-output)
                        (release name)
                        (loop (append served (list name))))
                      (begin
                        (format #t "SERVED-THREE ~s~%" served)
                        (force-output)
                        (unless (and (member (car served) '("v" "w"))
                                     (equal? (cdr served) '("u" "z")))
                          (error "the clients which wait did not take turns"
                                 served))))))
                (release-all)
                (for-each (lambda (t) (join-thread t)) (reverse threads))))))
      (lambda ()
        (release-all)
        (for-each (lambda (t) (false-if-exception (cancel-thread t))) threads)))
    (format #t "SLOTS-TURNS-OK~%")
    (exit 0)))

(define (blocked-drv store gate name)
  (script-derivation
   store (string-append "hs-use-slot-" name)
   (string-append
    "echo $$ > '" gate "/pid-" name "'\n"
    "printf started > '" gate "/" name "-started'\n"
    "while ! test -e '" gate "/release-" name "'; do\n"
    "  '" (lookup-program "sleep") "' 1\n"
    "done\n"
    "printf 'done-" name "\\n' > \"$out\"\n")
   '() #:programs '("sleep")))

;; A client which asked for more jobs and finished does not leave the
;; daemon's limit raised: with B (limit 1) building y and C (limit 1) asking
;; for z, z starts only once y has ended.
(define (cmd-slots-limit gate)
  (define (release name)
    (call-with-output-file (string-append gate "/release-" name)
      (lambda (port) (display "go\n" port))))
  (define (release-all) (for-each release '("y" "z")))
  (define (exists? name) (file-exists? (string-append gate "/" name)))
  (define (wait-for name seconds)
    (let loop ((n 0))
      (unless (exists? name)
        (when (>= n (* seconds 10))
          (release-all)
          (error "timed out waiting for" name))
        (usleep 100000)
        (loop (+ n 1)))))
  (define (build-with store drvs)
    (guard (c ((store-protocol-error? c)
               (error "build failed" (store-protocol-error-message c))))
      (build-derivations store drvs)))
  (let* ((warm (connect '() 1))
         (plain-w (script-derivation warm "hs-use-slot-w" "printf w > \"$out\"\n" '()))
         (drv-y (blocked-drv warm gate "y"))
         (drv-z (blocked-drv warm gate "z"))
         (a (connect '() 4))
         (b (connect '() 1))
         (c (connect '() 1))
         (threads '()))
    (build-with a (list plain-w))
    (dynamic-wind
      (lambda () #t)
      (lambda ()
        (let ((t-b (begin-thread (build-with b (list drv-y)))))
          (set! threads (cons t-b threads))
          (wait-for "y-started" 60)
          (let ((t-c (begin-thread (build-with c (list drv-z)))))
            (set! threads (cons t-c threads))
            (let loop ((n 0))
              (when (exists? "z-started")
                (release-all)
                (error "z started while y held the one build slot"))
              (when (< n 50)
                (usleep 100000)
                (loop (+ n 1))))
            (release "y")
            (wait-for "z-started" 60)
            (release "z")
            (for-each (lambda (t) (join-thread t)) (reverse threads)))))
      (lambda ()
        (release-all)
        (for-each (lambda (t) (false-if-exception (cancel-thread t))) threads)))
    (format #t "SLOTS-LIMIT-OK~%")
    (exit 0)))

;; Leave a store database in write-ahead-log mode as a writer with shared
;; memory which is killed leaves it: initialize dbfile from schema, open it
;; with the default VFS of the client's guile-sqlite3 (which has shared memory
;; and fcntl locks, unlike the daemon's flock VFS on Hurd), put it in
;; write-ahead-log mode in exclusive locking mode, register one item in the
;; log, write ready and wait to be killed.
(define (cmd-wal-leave dbfile store name text ready)
  (use-modules (sqlite3) (guix store database))
  (let* ((schema (or (sql-schema)
                     (search-path %load-path "guix/store/schema.sql")))
         (init (sqlite-open dbfile)))
    (sqlite-exec init (call-with-input-file schema get-string-all))
    (sqlite-close init))
  (let* ((path (string-append store "/" (make-string 32 #\m) "-" name))
         (db (sqlite-open dbfile)))
    (call-with-output-file path (lambda (port) (display text port)))
    (chmod path #o444)
    (sqlite-exec db "pragma busy_timeout=60000;")
    (sqlite-exec db "pragma locking_mode=exclusive;")
    (let* ((statement (sqlite-prepare db "pragma journal_mode=wal;"))
           (row (sqlite-step statement)))
      (sqlite-finalize statement)
      (unless (and (vector? row) (= (vector-length row) 1)
                   (string-ci=? (vector-ref row 0) "wal"))
        (error "the database could not be put in write-ahead-log mode" row)))
    (sqlite-exec db "pragma synchronous=full;")
    (sqlite-exec db "pragma wal_autocheckpoint=0;")
    (sqlite-exec db "begin immediate;")
    (sqlite-exec db (string-append
                     "INSERT INTO ValidPaths (path, hash, registrationTime, narSize, deriver) "
                     "VALUES ('" path "', 'sha256:" (make-string 64 #\0)
                     "', 1700000000, " (number->string (+ 100 (string-length text))) ", NULL)"))
    (sqlite-exec db "commit;")
    (call-with-output-file ready
      (lambda (port) (display path port) (newline)))
    (force-output)
    (let loop () (usleep 100000) (loop))))

(match (command-line)
  ((_ "fod" name hex gate) (cmd-fod name hex gate))
  ((_ "item" gate nonce tag) (cmd-item gate nonce tag))
  ((_ "hold" gate nonce) (cmd-hold gate nonce))
  ((_ "build" drv) (cmd-build drv '()))
  ((_ "build-subst" drv url) (cmd-build drv (list url)))
  ((_ "idle" gate) (cmd-idle gate))
  ((_ "state" path) (cmd-state path))
  ((_ "ask") (cmd-ask))
  ((_ "slots-turns" gate) (cmd-slots-turns gate))
  ((_ "slots-limit" gate) (cmd-slots-limit gate))
  ((_ "wal-leave" dbfile store name text ready)
   (cmd-wal-leave dbfile store name text ready))
  (_ (usage)))
