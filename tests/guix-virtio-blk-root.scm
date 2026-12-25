;; The body of tests/guix-virtio-blk-root.t: what the default menu entry of a
;; virtio-blk root guest boots, after the system has been changed by
;; inheriting from it.  Nothing is lowered and no daemon is asked.
(use-modules (gnu)
             (gnu packages base)
             (gnu system uuid)
             (guix gexp)
             (guix packages)
             (hurdkit packages hurd)
             (hurdkit system)
             (hurdkit system virtio-blk)
             (srfi srfi-1))

(define %root (getenv "REPO_ROOT"))

(define virtio
  (hurd-virtio-blk-root-operating-system
   (operating-system-with-hurd
    (load (string-append %root "/guix/hurd64-base.scm"))
    hurd-hurdkit #:kernel gnumach-hurdkit-smp)))

(define marker-kernel
  (package (inherit gnumach-hurdkit-smp) (version "0-marker")))

(define later
  (operating-system
    (inherit virtio)
    (kernel marker-kernel)
    (packages (cons hello (operating-system-packages virtio)))
    (services (cons (simple-service 'marker etc-service-type
                                    `(("marker" ,(plain-file "marker" ""))))
                    (operating-system-user-services virtio)))))

;; What goonix's image builder does to it: a UUID for the root.
(define imaged
  (operating-system
    (inherit later)
    (file-systems (cons (file-system
                          (device (uuid "01234567-89ab-cdef-0123-456789abcdef"
                                        'ext2))
                          (mount-point "/")
                          (type "ext2"))
                        %base-file-systems))))

;; The menu entry that boots when no key is pressed.
(define (default-entry-of os)
  (let* ((bootloader (operating-system-bootloader os))
         (number (bootloader-configuration-default-entry bootloader)))
    (if (zero? number)
        (boot-parameters->menu-entry
         ((@@ (gnu system) operating-system-boot-parameters)
          os (file-system-device (operating-system-root-file-system os))
          #:system-kernel-arguments? #t))
        (list-ref (bootloader-configuration-menu-entries bootloader)
                  (- number 1)))))

;; The system that the entry's gnu.system and gnu.load arguments name.
(define (system-of entry)
  (any (lambda (argument)
         (and (gexp? argument)
              (any (lambda (input)
                     (let ((thing (gexp-input-thing input)))
                       (and (operating-system? thing) thing)))
                   ((@@ (guix gexp) gexp-inputs) argument))))
       (menu-entry-multiboot-arguments entry)))

(define (kernel-of entry)
  (file-append-base (menu-entry-multiboot-kernel entry)))

;; The program of the boot module that serves the root disk, as a
;; <file-append>.
(define (disk-server entry)
  (car (find (lambda (command)
               (member (cadr command) '("rumpdisk" "virtio-blk")))
             (menu-entry-multiboot-modules entry))))

(define (virtio-blk? entry)
  (let ((program (disk-server entry)))
    (or (equal? (file-append-suffix program) '("/bin/virtio-blk.static"))
        (equal? (assq-ref (package-properties (file-append-base program))
                          'hurdkit-disk-server)
                "virtio-blk"))))

(define number 0)
(define failures 0)
(define (check description passed)
  (set! number (+ number 1))
  (unless passed
    (set! failures (+ failures 1)))
  (format #t "~a ~a - ~a~%" (if passed "ok" "not ok") number description))

(format #t "1..7~%")
(let ((entry (default-entry-of later)))
  (check "the default entry boots the inheriting system"
         (eq? (system-of entry) later))
  (check "with its kernel" (eq? (kernel-of entry) marker-kernel))
  (check "its package" (memq hello (operating-system-packages
                                    (system-of entry))))
  (check "and its service"
         (find (lambda (service)
                 (eq? (service-type-name (service-kind service)) 'marker))
               (operating-system-user-services (system-of entry))))
  (check "on virtio-blk" (virtio-blk? entry)))
(check "and the same once the image builder has given the root a UUID"
       (let ((entry (default-entry-of imaged)))
         (and (eq? (system-of entry) imaged) (virtio-blk? entry))))
(check "the second entry boots with rumpdisk"
       (let ((entry (first (bootloader-configuration-menu-entries
                            (operating-system-bootloader later)))))
         (and (not (virtio-blk? entry))
              (equal? (file-append-suffix (disk-server entry))
                      '("/hurd/rumpdisk.static")))))
(exit (if (zero? failures) 0 1))
