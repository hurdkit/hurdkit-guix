;; Run as root: a process that has become a build user ends that user's other
;; processes with kill(-1, SIGKILL), and nobody else's.  The Haskell daemon
;; relies on this to end what a builder left behind.
(define (become name)
  (let ((entry (getpwnam name)))
    (setgid (passwd:gid entry))
    (setuid (passwd:uid entry))))

(define (spawn thunk)
  (let ((pid (primitive-fork)))
    (when (zero? pid)
      (catch #t thunk (lambda _ (primitive-_exit 3)))
      (primitive-_exit 0))
    pid))

(define (sleeper name)
  (spawn (lambda () (when name (become name)) (sleep 60))))

(define (ended pid)
  ;; #f while PID runs, else the signal that ended it, or its exit status.
  (let ((result (waitpid pid WNOHANG)))
    (and (not (zero? (car result)))
         (or (status:term-sig (cdr result))
             (status:exit-val (cdr result))))))

(define failed 0)
(define (check what ok)
  (format #t "~a: ~a~%" (if ok "PASS" "FAIL") what)
  (unless ok (set! failed 1)))

(define victims (list (sleeper "guixbuilder01") (sleeper "guixbuilder01")))
(define others (list (sleeper "guixbuilder02") (sleeper #f)))
(sleep 2)
(define killer
  (spawn (lambda ()
           (become "guixbuilder01")
           ;; Never signal everything with any other uid than the builder's.
           (if (= (getuid) (passwd:uid (getpwnam "guixbuilder01")))
               (kill -1 SIGKILL)
               (primitive-_exit 4)))))
(define killer-status (cdr (waitpid killer)))
(check "the caller of kill(-1) survives it and it succeeds"
       (eqv? 0 (status:exit-val killer-status)))
(sleep 2)
(check "kill(-1) ends the user's other processes"
       (equal? (map ended victims) (list SIGKILL SIGKILL)))
(check "kill(-1) spares other users' processes and root's"
       (equal? (map ended others) (list #f #f)))
(for-each (lambda (pid) (false-if-exception (kill pid SIGKILL))) others)
(exit failed)
