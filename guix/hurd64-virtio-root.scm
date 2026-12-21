;; A Hurdkit Guix guest whose root disk is served by virtio-blk, not
;; rumpdisk: the statically linked virtio-blk (virtio-blk.static, with the
;; libmachdev bootstrap adapter) takes rumpdisk's slot in the bootstrap
;; module chain, so SMP runs avoid the rumpdisk path entirely.
;;
;; It is opt-in: the default Guix Hurd guest is unchanged.  The stock SMP
;; kernel and Hurdkit's Hurd are used, and the virtio driver comes from the
;; pinned hurdkit-virtio package.  Boot it with GUIX_ROOT_DISK=virtio-blk so
;; scripts/guix_vm.sh attaches the root disk as virtio-blk-pci:
;;
;;   GUIX_ROOT_DISK=virtio-blk GUIX_DIR=$PWD/img/guix-virtio-root \
;;     GUIX_OS=$PWD/guix/hurd64-virtio-root.scm GUIX_CPUS=2 \
;;     bash scripts/guix_vm.sh image
;;
;; The declaration adds its own Hurd menu entry (the virtio-blk module
;; chain) and makes it the default; the stock rumpdisk entry is kept as a
;; fallback.  No goonix edit: the extra menu entry and default-entry are
;; honoured by the image builder through operating-system-bootcfg.

(use-modules (gnu)
             (gnu bootloader)
             (gnu system)
             (guix gexp)
             (guix packages)
             (hurdkit packages hurd)
             (hurdkit packages virtio)
             (hurdkit system))

(define %os (load "hurd64.scm"))

;; The multiboot module chain, with virtio-blk.static in rumpdisk's slot.
;; hurd-multiboot-modules (gnu/system.scm) returns
;;   (pci-arbiter acpi rumpdisk ext2fs exec)
;; as gexp file-append + template-string commands.  Replace the rumpdisk
;; command (index 2) with the virtio-blk.static one; keep every other
;; command's gexp exactly as goonix builds it.
;; hurd-multiboot-modules is not exported by (gnu system); use @@.
(define hurd-multiboot-modules
  (@@ (gnu system) hurd-multiboot-modules))

(define (virtio-root-multiboot-modules os)
  (let* ((modules (hurd-multiboot-modules os))
         (virtio-blk-command
          (list (file-append hurdkit-virtio "/bin/virtio-blk.static")
                "virtio-blk"
                "--next-task='${fs-task}'"
                "'$(disk-task=task-create)'")))
    (list (list-ref modules 0)         ; pci-arbiter
          (list-ref modules 1)         ; acpi
          virtio-blk-command           ; the disk server, instead of rumpdisk
          (list-ref modules 3)         ; ext2fs (root store)
          (list-ref modules 4))))      ; exec

(define %virtio-root-os
  (operating-system-with-hurd %os hurd-hurdkit
                              #:kernel gnumach-hurdkit-smp))

;; The custom Hurd menu entry: the virtio-blk module chain, made the default.
;; Build it from the OS's own boot-parameters so it carries the SAME root
;; device, mount point and full kernel arguments (root, gnu.load, gnu.system)
;; as the stock entry -- hand-rolled arguments would drop gnu.load and leave
;; /rc unstarted.  Only the module chain is replaced (virtio-blk.static in
;; rumpdisk's slot).  The OS's own entry (rumpdisk) stays at index 0 as a
;; fallback, so this one is index 1.
(define (virtio-root-menu-entry os)
  (let* ((root-device (file-system-device
                       (operating-system-root-file-system os)))
         (params ((@@ (gnu system) operating-system-boot-parameters)
                  os root-device #:system-kernel-arguments? #t))
         (entry (boot-parameters->menu-entry params)))
    (menu-entry
      (inherit entry)
      (label "GNU/Hurd with the virtio-blk root disk")
      (multiboot-modules (virtio-root-multiboot-modules os)))))

(operating-system
  (inherit %virtio-root-os)
  (packages (cons hurdkit-virtio
                  (operating-system-packages %virtio-root-os)))
  (bootloader
   (bootloader-configuration
     (inherit (operating-system-bootloader %virtio-root-os))
     (menu-entries
      (append (bootloader-configuration-menu-entries
               (operating-system-bootloader %virtio-root-os))
              (list (virtio-root-menu-entry %virtio-root-os))))
     ;; The OS's own entry (rumpdisk) is index 0; the virtio-root entry is
     ;; the first of our menu-entries, so index 1.
     (default-entry 1))))
