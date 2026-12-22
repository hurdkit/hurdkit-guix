;;; Hurdkit's GNU Mach and a newer Hurd, at pinned commits.
(define-module (hurdkit packages hurd)
  #:use-module (gnu packages)
  #:use-module (gnu packages hurd)
  #:use-module (guix git-download)
  #:use-module (guix packages)
  #:use-module (guix utils)
  #:use-module (hurdkit utils)
  #:use-module (srfi srfi-1))

;; Both come from the "hurdkit" branch of Hurdkit's copy of the project.
;; Guix needs fixed commits and hashes: these two are pins of this module
;; alone, moved forward by hand (commit and base32 hash together).
(define %gnumach-hurdkit-commit "afcfe382e0427fbebde16a44deb919ba003ee5a7")
(define %hurd-hurdkit-commit "8c97f6435dbf2b60c103bed02a89b0903e086a6e")

(define-public gnumach-hurdkit
  (package
    (inherit gnumach)
    (name "gnumach-hurdkit")
    (version (git-version "1.8" "2" %gnumach-hurdkit-commit))
    (source
     (origin
       (inherit (package-source gnumach))
       (uri (git-reference
             (url "https://github.com/hurdkit/gnumach.git")
             (commit %gnumach-hurdkit-commit)))
       (file-name (git-file-name "gnumach-hurdkit" version))
       (sha256
        (base32 "0gqbs991187bnv723a325gs14a9dznxmpc3xyrzca0zh1vp6ax9l"))
       ;; This branch already has the upstream i386_set_ldt ACC_CALL_GATE
       ;; fix (4859d6ef), which Guix also applies as a patch; drop that one
       ;; backport only and keep the other inherited patches.
       (patches
        (remove (lambda (patch)
                  (string=? (basename patch)
                            "gnumach-dont-accept-ACC_CALL_GATE.patch"))
                (origin-patches (package-source gnumach))))))
    (synopsis "GNU Mach from Hurdkit's branch, at a pinned commit")))

;; The same source built for several processors. The number is a
;; compile-time upper bound; Hurdkit's own harness builds and boots this
;; kernel with as many processors as the bound, and so do our guests
;; (GUIX_CPUS in the Makefile). Tickless idle (--enable-tickless) is an
;; option of the same source and is left off.
(define %gnumach-smp-cpus 2)

(define-public gnumach-hurdkit-smp
  (package
    (inherit gnumach-hurdkit)
    (name "gnumach-hurdkit-smp")
    (arguments
     (substitute-keyword-arguments (package-arguments gnumach-hurdkit)
       ((#:configure-flags flags ''())
        `(cons ,(string-append "--enable-ncpus="
                               (number->string %gnumach-smp-cpus))
               ,flags))))
    (synopsis "GNU Mach from Hurdkit's branch, for several processors")))

;; The Hurd servers and libraries.  The local patches adapt this newer
;; source to the older rumpkernel and GNU Mach headers that goonix builds
;; it against, and give proc a MIG client stub for the task_max_priority
;; RPC that the pinned gnumach-headers mach_host.defs does not declare;
;; goonix's own libports patch still applies.
(define-public hurd-hurdkit
  (package
    (inherit hurd)
    (name "hurd-hurdkit")
    (version (git-version "0.9" "2" %hurd-hurdkit-commit))
    (source
     (origin
       (method git-fetch)
       (uri (git-reference
             (url "https://github.com/hurdkit/hurd.git")
             (commit %hurd-hurdkit-commit)))
       (file-name (git-file-name "hurd-hurdkit" version))
       (sha256
        (base32 "1jd3gri7ssav5a88ib6sjawl8b9b73ibpxb206rccww3nw4xpzwl"))
       (patches
        (append (search-patches "hurd-refcounts-assert.patch")
                (map hurdkit-patch
                     '("hurd-rumpdisk-compat.patch"
                       "hurd-bpf-opcodes.patch"
                       "hurd-task-max-priority.patch"))))))
    (arguments
     (substitute-keyword-arguments (package-arguments hurd)
       ;; With make -j, utils/ of this source intermittently fails: "No
       ;; rule to make target 'auth_requestUser.stamp'".
       ((#:parallel-build? _ #t) #f)))
    (synopsis "The Hurd from Hurdkit's branch, at a pinned commit")))
