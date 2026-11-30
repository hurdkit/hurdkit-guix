(flake
 (format 1)
 (description "Guix GNU/Hurd guests for Hurdkit")
 (modules "guix/modules")
 (inputs)
 (options
  (root-public-key string "" "Public SSH key for root")
  (peon-public-key string "" "Public SSH key for peon")
  (host-signing-key string "" "Public host archive signing key"))
 (outputs
  (lambda (in)
    (use-modules (gnu)
                 (ice-9 match)
                 (guix gexp)
                 (gnu system image)
                 (gnu services ssh)
                 (gnu services base)
                 ((gnu image) #:select (image-type-constructor))
                 ((gnu system images hurd) #:select (hurd64-qcow2-image-type))
                 ((gnu packages base)
                  #:select (coreutils gnu-make grep sed tar))
                 ((gnu packages gawk) #:select (gawk))
                 ((gnu packages imagemagick) #:select (imagemagick))
                 ((gnu packages linux) #:select (e2fsprogs util-linux))
                 ((gnu packages networking) #:select (socat))
                 ((gnu packages python) #:select (python-wrapper))
                 ((gnu packages python-xyz) #:select (python-pexpect))
                 ((gnu packages ssh) #:select (openssh))
                 ((gnu packages storage) #:select (libnbd))
                 ((gnu packages tcl) #:select (tcl tcllib))
                 ((gnu packages version-control) #:select (git))
                 ((gnu packages virtualization) #:select (qemu)))
    (define (option-value name)
      (let ((value (option in name)))
        (and (not (string-null? value)) value)))
    ;; The store item that the declaration's local-file of the key gives: a
    ;; file of that name and these contents, added as it is. A value read
    ;; with $(cat FILE) has lost the final newline of FILE: it is put back.
    (define key-directory
      (delay (mkdtemp (string-append (or (getenv "TMPDIR") "/tmp")
                                     "/hurdkit-guix-keys.XXXXXX"))))
    (define (public-key-file name value)
      (let ((file (string-append (force key-directory) "/" name ".pub")))
        (unless (file-exists? file)
          (call-with-output-file file
            (lambda (port)
              (display value port)
              (unless (string-suffix? "\n" value)
                (newline port)))))
        (local-file file)))
    (define (required-key file option-name)
      (match (option-value option-name)
        (#f (error (string-append "the flake has no " file "; set the "
                                  (symbol->string option-name) " option")))
        (value (public-key-file file value))))
    ;; The declarations read the accounts' public keys from img/keys/, which
    ;; the flake does not see: the options give them. The services of an
    ;; operating system are computed when they are used, so the shell of a
    ;; flake without these options still evaluates.
    (define (with-keys os host?)
      (operating-system
        (inherit os)
        (services
         (let ((root (required-key "root_ed25519" 'root-public-key))
               (peon (required-key "peon_ed25519" 'peon-public-key))
               (host (and host? (option-value 'host-signing-key))))
           (modify-services (operating-system-user-services os)
             (openssh-service-type
              config => (openssh-configuration
                         (inherit config)
                         (authorized-keys `(("root" ,root) ("peon" ,peon)))))
             (guix-service-type
              config => (guix-configuration
                         (inherit config)
                         (authorized-keys
                          (if host
                              (cons (public-key-file "host-signing-key" host)
                                    (guix-configuration-authorized-keys config))
                              (guix-configuration-authorized-keys
                               config))))))))))
    (define (declared-system name host?)
      (with-keys (load (self-file in (string-append "guix/" name ".scm")))
                 host?))
    (define hurd-systems
      (map (lambda (name)
             (cons (string->symbol name) (declared-system name #t)))
           '("hurd64" "hurd64-hurdkit" "hurd64-drivers" "hurd64-platform"
             "hurd64-wayland")))
    ;; The Hurd guests are images only. An image names its target; an
    ;; operating system does not, so "guix flake show" and "check" would
    ;; lower a Hurd system for this host.
    `((systems
       ;; Its declaration does not trust the host's signing key.
       (linux-reference . ,(declared-system "linux-reference" #f)))
      (images
       ,@(map (match-lambda
                ((name . os)
                 (cons name
                       ((image-type-constructor hurd64-qcow2-image-type) os))))
              hurd-systems))
      ;; The host tools of the make targets, those of flake.nix; the guix
      ;; command is the one that enters the shell.
      (shells
       (default
        . ,(shell
            (packages
             (list gnu-make qemu openssh util-linux e2fsprogs libnbd git gawk
                   sed grep tar coreutils python-wrapper python-pexpect
                   tcl tcllib socat imagemagick)))))))))
