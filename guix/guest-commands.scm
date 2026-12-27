;; Loaded by hurd64-base.scm so the plain guest also works without -L.
;; Keep the names literal for own_packages in scripts/guix_release.sh.
(use-modules (gnu) (guix packages) (guix utils))
(use-package-modules base bash compression linux ssh)

;; Give patch-shebangs a target shell to replace the build shell.
(define (with-target-shell pkg)
  (package
    (inherit pkg)
    (inputs (modify-inputs (package-inputs pkg)
              (prepend bash-minimal)))))

(define %guest-grep
  (package
    (inherit (with-target-shell grep))
    (name "grep-hurdkit")))

;; zstdgrep also records the grep found on the build PATH.
(define %guest-zstd
  (package
    (inherit (with-target-shell zstd))
    (name "zstd-hurdkit")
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

;; Replace only commands in the profile and the SSH service. A system
;; transformation would also rewrite inputs of other packages.
(let ((commands
       (list (cons grep %guest-grep)
             (cons zstd %guest-zstd)
             (cons findutils
                   (package
                     (inherit (with-target-shell findutils))
                     (name "findutils-hurdkit")))
             (cons e2fsprogs
                   (package
                     (inherit (with-target-shell e2fsprogs))
                     (name "e2fsprogs-hurdkit")))
             (cons openssh-sans-x
                   (package
                     (inherit (with-target-shell openssh-sans-x))
                     (name "openssh-sans-x-hurdkit"))))))
  (lambda (pkg) (or (assq-ref commands pkg) pkg)))
