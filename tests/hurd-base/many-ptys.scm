;; Run as root in a guest: hold 40 pseudo terminals open at once and write
;; through each.  The image's boot makes ten pairs (goonix
;; gnu/build/hurd-boot.scm, "iota 10 0").  The C library walks the names it
;; tries (sysdeps/unix/bsd/getpt.c: PTYNAME1 "pqrsPQRS" with PTYNAME2
;; "0123456789abcdefghijklmnopqrstuv", 256 of them, "p" with each suffix first)
;; and stops at the first that does not exist, so a program which wants an
;; eleventh terminal finds none - Haskeline's tests do that (tests/Pty.hs).
;; (hurdkit system ptys) makes the first sixty-four pairs; this check opens 40
;; of them the way openpty does (the master first, then the slave) and writes
;; through each.
(use-modules (srfi srfi-1))

(define positions (string->list "0123456789abcdefghijklmnopqrstuv"))

;; The names, in the order the C library looks for them.
(define names
  (append (map (lambda (position) (string #\p position)) positions)
          (map (lambda (position) (string #\q position)) positions)))

(define want 40)

(define (fail message . arguments)
  (format (current-error-port) "FAIL: ~a\n"
          (apply format #f message arguments))
  (exit 1))

(define (pass message . arguments)
  (format #t "PASS: ~a\n" (apply format #f message arguments)))

(define (open-name path)
  (catch 'system-error
    (lambda () (open path (logior O_RDWR O_NOCTTY)))
    (lambda (key . arguments)
      (fail "open ~a: ~a" path
            (strerror (system-error-errno (cons key arguments)))))))

(define (read-byte port what)
  "Read one byte from PORT, waiting up to five seconds for it."
  (let loop ((tries 5))
    (if (null? (car (select (list (port->fdes port)) '() '() 1)))
        (if (zero? tries)
            (fail "~a: no byte within five seconds" what)
            (loop (- tries 1)))
        (let ((byte (read-char port)))
          (if (eof-object? byte)
              (fail "~a: end of file" what)
              byte)))))

(define (write-through name master slave)
  "Write through the pair NAME: a byte to the slave arrives at the master.
That is what a program which holds many pairs open needs, and it shows the
pair is a working pseudo terminal and not only a node."
  (write-char #\S slave)
  (force-output slave)
  (let ((byte (read-byte master (string-append name ": slave to master"))))
    (unless (char=? byte #\S)
      (fail "~a: the master read ~s, not S" name byte)))
  (pass "~a written through" name))

;; openpty opens the master before the slave, so this does too.
(define (open-pair name)
  (let ((master (open-name (string-append "/dev/pty" name))))
    (list master (open-name (string-append "/dev/tty" name)))))

(define held '())
(for-each
 (lambda (name)
   (let ((pair (open-pair name)))
     (set! held (cons pair held))
     (write-through name (car pair) (cadr pair))))
 (take names want))

(pass "~a pseudo terminals held open at once, each written through" (length held))
(exit 0)
