;;; Guest-side support for a root disk served by Hurdkit's virtio-blk instead
;;; of rumpdisk: the statically linked virtio-blk (virtio-blk.static, with the
;;; libmachdev bootstrap adapter) takes the file of rumpdisk.static in the
;;; system's Hurd, so goonix's own boot modules start it.  Such a guest needs
;;; its root disk attached as virtio-blk-pci: GUIX_ROOT_DISK=virtio-blk for
;;; scripts/guix_vm.sh.
;;;
;;; No goonix edit: the menu entry that boots by default is goonix's own,
;;; computed from the system as it is finally built.
(define-module (hurdkit system virtio-blk)
  #:use-module (gnu)
  #:use-module (guix gexp)
  #:use-module (guix packages)
  #:use-module (guix build-system trivial)
  #:use-module (hurdkit packages virtio)
  #:export (hurd-virtio-blk-root-operating-system))

;; Not exported by (gnu system).
(define operating-system-boot-parameters
  (@@ (gnu system) operating-system-boot-parameters))

(define (hurd-with-virtio-blk hurd virtio)
  "Return HURD, a package, with VIRTIO's virtio-blk.static in the place of
rumpdisk.static, the disk server that goonix's boot modules start.  It is a
tree of links: nothing of HURD is built again."
  (package
    (name (package-name hurd))
    (version (package-version hurd))
    (source #f)
    (build-system trivial-build-system)
    (arguments
     (list #:modules '((guix build union))
           #:builder
           #~(begin
               (use-modules (guix build union))
               (union-build #$output (list #$hurd)
                            #:create-all-directories? #t
                            #:log-port (%make-void-port "w"))
               (let ((server (string-append #$output
                                            "/hurd/rumpdisk.static")))
                 (delete-file server)
                 (symlink (string-append #$virtio "/bin/virtio-blk.static")
                          server)))))
    (properties '((hurdkit-disk-server . "virtio-blk")))
    (home-page (package-home-page hurd))
    (synopsis (package-synopsis hurd))
    (description (package-description hurd))
    (license (package-license hurd))))

;; For a disk that is not virtio-blk.  A menu entry is a fixed value, so this
;; one can only boot OS as it is given here.
(define (rumpdisk-entry os)
  (let* ((root-device (file-system-device
                       (operating-system-root-file-system os)))
         (parameters (operating-system-boot-parameters
                      os root-device #:system-kernel-arguments? #t)))
    (menu-entry
     (inherit (boot-parameters->menu-entry parameters))
     (label "GNU/Hurd with rumpdisk, the system as first declared")
     ;; An image gives its root file system a UUID instead of the declared
     ;; label, and GRUB would stop at the label it cannot find until a key is
     ;; pressed or its time is up.  Without a device it looks for the file of
     ;; the kernel.
     (device #f))))

(define* (hurd-virtio-blk-root-operating-system os #:key (virtio hurdkit-virtio))
  "Return OS, a Hurd system, with its root disk served by virtio-blk: its
'hurd' package gets virtio-blk in rumpdisk's place.  The default menu entry
boots the system as it is finally built, so what a system inheriting from the
result changes is in it; a new 'hurd', though, takes virtio-blk out again.
The second entry boots with rumpdisk, for a disk on another controller, and
boots the system as it is given here."
  (let* ((present (operating-system-packages os))
         (os (operating-system
              (inherit os)
              (packages (if (memq virtio present)
                            present
                            (cons virtio present)))))
         (stock (operating-system-bootloader os))
         (default (bootloader-configuration-default-entry stock)))
    (operating-system
     (inherit os)
     ;; The boot modules are lowered outside the operating system's
     ;; transformation: apply it to the driver here.
     (hurd (hurd-with-virtio-blk
            (operating-system-hurd os)
            ((operating-system-transformation os) virtio)))
     (bootloader
      (bootloader-configuration
       (inherit stock)
       (menu-entries (cons (rumpdisk-entry os)
                           (bootloader-configuration-menu-entries stock)))
       ;; OS's own entry is 0, then 'menu-entries' in order: an entry that
       ;; was chosen by its number is one further on now.
       (default-entry (if (> default 0) (+ default 1) default)))))))
