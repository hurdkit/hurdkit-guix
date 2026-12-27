;; The plain GNU/Hurd (x86_64-gnu) guest without a way in: no SSH server
;; and nothing from the machine that builds it. Two declarations add one:
;;
;; - guix/hurd64.scm, the guest of this repository's targets: key-based SSH
;;   with the keys of img/keys/, and the building machine's archive signing
;;   key;
;; - guix/hurd64-release.scm, the guest without anything of the building
;;   machine: the login of upstream Guix's bare-hurd64 template.
;;
;; The guests with another Hurd or GNU Mach load one of those two.

(use-modules (gnu) (gnu system hurd) (gnu system locale)
             (guix packages) (guix utils))
(use-package-modules base bash compression linux ssh)

;; The build shell can get into scripts at configure time.  Give the
;; patch-shebangs phase a shell among the target inputs to replace it.
;; Transform the packages as they enter the system, including the copy
;; of OpenSSH installed by the service, without changing build tools.
(define (with-target-shell pkg)
  (package
    (inherit pkg)
    (inputs (modify-inputs (package-inputs pkg)
              (prepend bash-minimal)))))

(define %guest-grep (with-target-shell grep))

;; zstdgrep also records the grep found on the build PATH.
(define %guest-zstd
  (package
    (inherit (with-target-shell zstd))
    (inputs (modify-inputs inputs (prepend %guest-grep)))
    (arguments
     (substitute-keyword-arguments (package-arguments zstd)
       ((#:phases phases)
        #~(modify-phases #$phases
            (add-after 'patch-command-file-names 'use-target-grep
              (lambda* (#:key inputs #:allow-other-keys)
                (substitute* "programs/zstdgrep"
                  (("/gnu/store/[^/]+/bin/grep")
                   (search-input-file inputs "/bin/grep")))))))))))

(define %guest-commands
  (list (cons grep %guest-grep)
        (cons zstd %guest-zstd)
        (cons findutils (with-target-shell findutils))
        (cons e2fsprogs (with-target-shell e2fsprogs))
        (cons openssh-sans-x (with-target-shell openssh-sans-x))))

;; The guest's guix command and guix-daemon are goonix, like the host's
;; (see goonix.scm), not the upstream Guix package.
(define %goonix
  (load "goonix.scm"))

;; The guest's own archive key pair is RSA-4096, not the Ed25519 default
;; of `guix archive --generate-key'.  The pinned Guix's guix-service-type
;; activation generates the key with no parameters, so we suppress that
;; and run the same command with the RSA parameters ourselves when the
;; key is missing.
(define (hurdkit-archive-key-activation guix)
  #~(begin
      (unless (file-exists? "/etc/guix/signing-key.pub")
        (mkdir-p "/etc/guix")
        (system* #$guix "archive"
                 "--generate-key=(genkey (rsa (nbits 4:4096)))"))))

(operating-system
  (inherit %hurd-default-operating-system)
  (transformation (lambda (obj) (or (assq-ref %guest-commands obj) obj)))
  (host-name "hurdkit")
  (timezone "Etc/UTC")

  ;; C.UTF-8 among the system's locales.  A glibc built natively carries it,
  ;; installed with the localedef it has just built; a cross-built one, which
  ;; these guests run on, cannot run that and has none.  Here the building
  ;; machine's localedef of the same version compiles it.
  (locale-definitions
   (cons (locale-definition (name "C.UTF-8")
                            (source "C")
                            (charset "UTF-8"))
         %default-locale-definitions))

  ;; The Mach console goes to the first serial line, so that the boot
  ;; messages are visible in a headless QEMU ("-serial file:...").
  (kernel-arguments '("console=com0"))

  (bootloader (bootloader-configuration
               (bootloader grub-minimal-bootloader)
               (targets '("/dev/sdX"))
               (timeout 0)
               (terminal-outputs '(console serial))
               (terminal-inputs '(console serial))
               (serial-unit 0)
               (serial-speed 115200)))

  (file-systems (cons (file-system
                        (device (file-system-label "my-root"))
                        (mount-point "/")
                        (type "ext2"))
                      %base-file-systems))

  (users (cons (user-account
                (name "peon")
                (comment "peon")
                (group "users")
                (supplementary-groups '("wheel")))
               %base-user-accounts))

  (packages (cons openssh-sans-x %base-packages/hurd))

  (services
   (cons (simple-service 'hurdkit-rsa-archive-key activation-service-type
                         (hurdkit-archive-key-activation
                          (file-append %goonix "/bin/guix")))
         (modify-services %base-services+qemu-networking/hurd
           (guix-service-type
            config => (guix-configuration
                       (inherit config)
                       (guix %goonix)
                       ;; We generate the guest's own RSA-4096 key above.
                       (generate-substitute-key? #f)))))))
