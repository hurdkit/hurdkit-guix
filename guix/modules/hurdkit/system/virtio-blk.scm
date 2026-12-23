;;; Guest-side support for a root disk served by Hurdkit's virtio-blk instead
;;; of rumpdisk: the statically linked virtio-blk (virtio-blk.static, with the
;;; libmachdev bootstrap adapter) takes rumpdisk's slot in the bootstrap
;;; module chain.  Such a guest needs its root disk attached as
;;; virtio-blk-pci: GUIX_ROOT_DISK=virtio-blk for scripts/guix_vm.sh.
;;;
;;; No goonix edit: the image builder honours the extra menu entry and
;;; default-entry through operating-system-bootcfg.
(define-module (hurdkit system virtio-blk)
  #:use-module (gnu)
  #:use-module (guix gexp)
  #:use-module (guix packages)
  #:use-module (hurdkit packages virtio)
  #:use-module (ice-9 match)
  #:export (hurd-virtio-blk-root-operating-system))

;; Neither procedure is exported by (gnu system).
(define hurd-multiboot-modules
  (@@ (gnu system) hurd-multiboot-modules))
(define operating-system-boot-parameters
  (@@ (gnu system) operating-system-boot-parameters))

(define (virtio-blk-modules os)
  "Return the multiboot module chain of OS with virtio-blk.static in
rumpdisk's slot, every other command as goonix builds it."
  (match (hurd-multiboot-modules os)
    ((pci-arbiter acpi _ ext2fs exec)
     (list pci-arbiter
           acpi
           ;; The boot modules are lowered outside the operating system's
           ;; transformation: apply it to the driver here.
           (list (file-append ((operating-system-transformation os)
                               hurdkit-virtio)
                              "/bin/virtio-blk.static")
                 "virtio-blk"
                 "--next-task='${fs-task}'"
                 "'$(disk-task=task-create)'")
           ext2fs
           exec))))

;; The menu entry is built from OS's own boot parameters so it carries the
;; same root device, mount point and full kernel arguments (root, gnu.load,
;; gnu.system) as the stock entry: hand-written arguments would drop gnu.load
;; and leave /rc unstarted.  Only the module chain differs.
(define (menu-entry-for os)
  (let* ((root-device (file-system-device
                       (operating-system-root-file-system os)))
         (parameters (operating-system-boot-parameters
                      os root-device #:system-kernel-arguments? #t)))
    (menu-entry
     (inherit (boot-parameters->menu-entry parameters))
     (label "GNU/Hurd with the virtio-blk root disk")
     ;; An image gives its root file system a UUID instead of the declared
     ;; label, and GRUB would stop at the label it cannot find until a key is
     ;; pressed or its time is up.  Without a device it looks for the file of
     ;; the kernel.
     (device #f)
     (multiboot-modules (virtio-blk-modules os)))))

(define (hurd-virtio-blk-root-operating-system os)
  "Return OS booting, by default, a menu entry whose root disk is served by
virtio-blk; OS's own entry, with rumpdisk, stays first in the menu as a
fallback.  Apply it last: the new entry boots the system that OS describes,
so changes made to the returned operating system are not in it."
  (let* ((present (operating-system-packages os))
         (os (operating-system
              (inherit os)
              (packages (if (memq hurdkit-virtio present)
                            present
                            (cons hurdkit-virtio present)))))
         (stock (operating-system-bootloader os))
         (entries (bootloader-configuration-menu-entries stock)))
    (operating-system
     (inherit os)
     (bootloader
      (bootloader-configuration
       (inherit stock)
       (menu-entries (append entries (list (menu-entry-for os))))
       ;; OS's own entry is 0, then 'menu-entries' in order.
       (default-entry (+ 1 (length entries))))))))
