;;; Fixes which upstream's Hurd and glibc have and Hurdkit's pins do not yet.
;;; They are for the guests for development and tests; the released guest has
;;; exactly the versions of the pins and none of these
;;; (guix/hurd64-hurdkit-release.scm asks for #:guest 'released).  Each patch
;;; is one upstream commit, named in its header, and goes when the pin has it:
;;; it then no longer applies.
;;;
;;; The Hurd with them is the guest's Hurd, its servers and commands; what
;;; only links its libraries keeps the Hurd of the pin, the fixes are all in
;;; programs.  glibc comes in by a graft, so that what is built with it is not
;;; built again; a program linked statically keeps the C library of the pin.
(define-module (hurdkit packages upstream-fixes)
  #:use-module (guix gexp)
  #:use-module (guix packages)
  #:use-module (hurdkit packages libc)
  #:use-module (hurdkit utils)
  #:export (hurd-hurdkit/upstream-fixes
            with-glibc-upstream-fixes
            hurd-upstream-fixes-patches
            glibc-upstream-fixes-patches))

(define %hurd-fixes
  '(;; any user could power the machine off
    "hurd-upstream-shutdown-root.patch"
    ;; pfinet and connections which wait to be accepted: accept answers
    ;; ECONNABORTED for a reset one; no SYN-ACK while the backlog is full; a
    ;; BSD workaround goes; those never accepted get a reset
    "hurd-upstream-pfinet-econnaborted.patch"
    "hurd-upstream-pfinet-backlog-full.patch"
    "hurd-upstream-pfinet-bsdism.patch"
    "hurd-upstream-pfinet-unaccepted-rst.patch"
    ;; core files carried bytes of the crash server's memory in their notes
    "hurd-upstream-elfcore-padding.patch"))

(define %glibc-fixes
  '(;; signals faster than a timed wait's limit kept it from ever timing out
    "glibc-upstream-hurd-timedblock-signal.patch"
    ;; setreuid and setregid left the saved ID wrong (BZ 34505)
    "glibc-upstream-hurd-setreuid-saved-id.patch"
    ;; SA_RESETHAND for SIGILL and SIGTRAP
    "glibc-upstream-hurd-sa-resethand.patch"
    ;; a very long timeout wrapped to a short one
    "glibc-upstream-htl-timedblock-cap.patch"
    ;; sigtimedwait left the signal it returned pending
    "glibc-upstream-hurd-sigtimedwait-pending.patch"
    ;; realloc of a block with a mapping of its own lost its last bytes
    ;; (BZ 34697)
    "glibc-upstream-realloc-mmap-copy.patch"
    ;; regexec out of memory left the caller a pointer to freed memory
    ;; (BZ 35136)
    "glibc-upstream-regexec-regs-double-free.patch"
    ;; tanhf64 and tanhf32x ran the FMA code on a processor without it
    ;; (BZ 34465)
    "glibc-upstream-x86-64-tanh-aliases.patch"
    ;; SIGKILL to a process that is just ending failed with EINVAL (BZ 35083)
    "glibc-upstream-hurd-kill-exiting.patch"
    ;; posix_spawnp without PATH looked in the current directory first
    ;; (BZ 34932)
    "glibc-upstream-hurd-spawnp-path.patch"
    ;; pthread_once hung after its function had thrown an exception
    ;; (BZ 35066)
    "glibc-upstream-htl-once-exception.patch"
    ;; setgroups and seteuids changed the effective ID; the first two are
    ;; what the third is written on
    "glibc-upstream-hurd-seteuids-size.patch"
    "glibc-upstream-hurd-seteuids-copy-send.patch"
    "glibc-upstream-hurd-setgroups-effective.patch"
    ;; readlinkat believed a length beyond its buffer (BZ 34504)
    "glibc-upstream-hurd-readlinkat-length.patch"
    ;; servers of sockets got a flag that is glibc's to handle
    "glibc-upstream-hurd-msg-nosignal.patch"))

(define (hurd-upstream-fixes-patches)
  "Files of patches of (hurdkit packages upstream-fixes) for the Hurd, as
file-like objects, to append to a source's own patches."
  (map (lambda (name) (local-file (hurdkit-patch name))) %hurd-fixes))

(define (glibc-upstream-fixes-patches)
  "Files of patches of (hurdkit packages upstream-fixes) for glibc, as
file-like objects, to append to a source's own patches."
  (map (lambda (name) (local-file (hurdkit-patch name))) %glibc-fixes))

(define hurd-hurdkit/upstream-fixes
  (hurd-hurdkit/hk-libc-with (map hurdkit-patch %hurd-fixes)))

(define glibc-hurdkit-cross/upstream-fixes
  (package
    (inherit glibc-hurdkit-cross)
    (source
     (let ((source (package-source glibc-hurdkit-cross)))
       (origin
         (inherit source)
         (patches (append (origin-patches source)
                          (map (lambda (name)
                                 (local-file (hurdkit-patch name)))
                               %glibc-fixes))))))
    (replacement #f)))

;; An operating system passes its transformation every file-like object, not
;; only packages: the rest stays as it is.
(define with-glibc-upstream-fixes
  (let* ((grafted (package
                    (inherit (hurdkit-mark-built glibc-hurdkit-cross))
                    (replacement glibc-hurdkit-cross/upstream-fixes)))
         ;; The copies which the graft makes of the toolchain must stay as
         ;; they are when the system's transformation meets them again.
         (graft (package-mapping (lambda (p)
                                   (hurdkit-mark-built
                                    (if (eq? p glibc-hurdkit-cross) grafted p)))
                                 #:deep? #t)))
    (lambda (obj)
      (if (package? obj) (graft obj) obj))))
