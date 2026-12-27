;; GNU/Hurd (x86_64-gnu) system for hurdkit, built with Guix (goonix).
;;
;; Build a disk image:
;;
;;     guix system image --image-type=hurd64-qcow2 guix/hurd64.scm
;;
;; The system is guix/hurd64-base.scm with key-based SSH. The public SSH
;; keys of the accounts are read from img/keys/ (root_rsa.pub and
;; peon_rsa.pub). guix/hurd64-release.scm is the variant that has nothing of
;; the building machine.

(use-modules (gnu))
(use-service-modules ssh)
(use-package-modules ssh)

(define %base
  (load "hurd64-base.scm"))

;; The host's archive signing key, if it has one (make guix-authorize-host
;; creates it). The guest trusts it, so "guix copy" from the host works.
(define %host-signing-key "/etc/guix/signing-key.pub")

;; sshd has one host key, an RSA-4096 one, and offers only the RSA
;; signature algorithms. The openssh-service-type has no field for the
;; host key types: its activation runs "ssh-keygen -A", which makes every
;; type it knows (RSA, ECDSA, ED25519, MLDSA44-ED25519). Turn that off
;; (generate-host-keys? #f) and make the one key here. The HostKey and
;; HostKeyAlgorithms lines are openssh-configuration's declared
;; extra-content field.
(define %sshd
  (openssh-configuration
   (openssh (guest-command openssh-sans-x))
   (use-pam? #f)
   (port-number 2222)
   ;; Keys only: no password login over the network.
   (permit-root-login 'prohibit-password)
   (password-authentication? #f)
   (generate-host-keys? #f)
   (extra-content
    "HostKey /etc/ssh/ssh_host_rsa_key
HostKeyAlgorithms rsa-sha2-512,rsa-sha2-256")
   (authorized-keys
    `(("root" ,(local-file "../img/keys/root_rsa.pub"))
      ("peon" ,(local-file "../img/keys/peon_rsa.pub"))))))

(define %rsa-host-key-service
  (simple-service 'hurdkit-rsa-ssh-host-key activation-service-type
    (with-imported-modules '((guix build utils))
      #~(begin
          (use-modules (guix build utils))
          ;; ssh-keygen -A would make the other types too; make the one RSA
          ;; key. An existing key is kept: the host identity must not rotate
          ;; at every reconfigure. sshd's directory is made by the openssh
          ;; activation; only the key is ours.
          (mkdir-p "/etc/ssh")
          (unless (file-exists? "/etc/ssh/ssh_host_rsa_key")
            (invoke #$(file-append (guest-command openssh-sans-x) "/bin/ssh-keygen")
                    "-q" "-t" "rsa" "-b" "4096" "-N" ""
                    "-f" "/etc/ssh/ssh_host_rsa_key"))
          ;; The other types are not ours: a leftover of an older boot is
          ;; removed, so sshd cannot offer them.
          (for-each (lambda (name)
                      (let ((private (string-append "/etc/ssh/" name)))
                        (when (file-exists? private)
                          (delete-file private))
                        (let ((public (string-append private ".pub")))
                          (when (file-exists? public)
                            (delete-file public)))))
                    '("ssh_host_ecdsa_key" "ssh_host_ed25519_key"
                      "ssh_host_mldsa44_ed25519_key"))))))

;; The flake loads this file for several guests before evaluating their
;; services. Keep each guest's SSH configuration with its own profile:
;; Guix removes duplicate packages by identity, and each load constructs
;; a fresh OpenSSH variant.
(let ((sshd %sshd)
      (host-key-service %rsa-host-key-service)
      (guest %base))
  (operating-system
    (inherit guest)
    (services
     (cons* (service openssh-service-type sshd)
            host-key-service
            (modify-services (operating-system-user-services guest)
              (guix-service-type
               config => (guix-configuration
                          (inherit config)
                          (authorized-keys
                           (if (file-exists? %host-signing-key)
                               (cons (local-file %host-signing-key
                                                 "host-signing-key.pub")
                                     (guix-configuration-authorized-keys config))
                               (guix-configuration-authorized-keys config))))))))))
