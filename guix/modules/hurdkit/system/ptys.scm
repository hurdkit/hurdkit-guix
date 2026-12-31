;;; More pseudo terminals in the guests than the ten their boot makes, so
;;; that a program which wants an eleventh finds one.
(define-module (hurdkit system ptys)
  #:use-module (gnu)
  #:use-module (gnu services base)
  #:use-module (guix gexp)
  #:use-module (guix modules)
  #:use-module (guix packages)
  #:export (hurd-more-ptys-operating-system))

(define %pty-names
  ;; The first sixty-four of the names the C library looks for a free pseudo
  ;; terminal under, in the order it looks.  sysdeps/unix/bsd/getpt.c has
  ;; PTYNAME1 "pqrsPQRS" and PTYNAME2 "0123456789abcdefghijklmnopqrstuv", so it
  ;; walks 256 names, "p" with each of the 32 suffixes first, and stops at the
  ;; first that does not exist.  The image's boot makes the first ten (goonix
  ;; gnu/build/hurd-boot.scm, "iota 10 0"); this makes the rest of the first
  ;; sixty-four.
  (append (map (lambda (position) (string #\p position))
               (string->list "0123456789abcdefghijklmnopqrstuv"))
          (map (lambda (position) (string #\q position))
               (string->list "0123456789abcdefghijklmnopqrstuv"))))

(define (more-ptys-activation)
  "Return an activation snippet which makes the pseudo terminal nodes of
%PTY-NAMES that are not there, each as a passive translator on /hurd/term with
the arguments, owner and mode the image's boot gives the ten."
  (with-imported-modules (source-module-closure '((guix build syscalls)))
    #~(begin
        (use-modules (guix build utils)
                     ((guix build syscalls) #:hide (file-system-type)))

        (define (names-in directory)
          ;; The names in DIRECTORY, without looking any of them up: a lookup
          ;; of a node with a passive translator starts it.
          (let ((stream (opendir directory)))
            (let loop ((names '()))
              (let ((name (readdir stream)))
                (if (eof-object? name)
                    (begin (closedir stream) names)
                    (loop (cons name names)))))))

        (define (make-translator node command)
          ;; The file first, so that setting its translator does not have to
          ;; create it; its own name as the contents, as the boot does, to
          ;; avoid hard-linking.
          (call-with-output-file node
            (lambda (port)
              (display node port)
              (chmod port #o666)))
          (setxattr node "gnu.translator" (string-join command "\0" 'suffix)))

        (let ((there (names-in "/dev")))
          (for-each
           (lambda (name)
             (for-each
              (lambda (side)
                (let* ((master (string=? side "pty"))
                       (node (string-append "/dev/" side name))
                       (peer (string-append "/dev/"
                                            (if master "tty" "pty") name)))
                  (unless (member (string-append side name) there)
                    (make-translator node
                                     (list "/hurd/term" node
                                           (if master "pty-master" "pty-slave")
                                           peer)))))
              '("pty" "tty")))
           '#$%pty-names)))))

(define (hurd-more-ptys-operating-system os)
  "Return OS with sixty-four pseudo terminal pairs, not only the ten the image's
boot makes: the library walks 256 names and stops at the first that is missing,
so what a program needs past its tenth terminal are the names past the tenth."
  (operating-system
   (inherit os)
   (services
    (cons (simple-service 'hurdkit-more-ptys activation-service-type
                          (more-ptys-activation))
          (operating-system-user-services os)))))
