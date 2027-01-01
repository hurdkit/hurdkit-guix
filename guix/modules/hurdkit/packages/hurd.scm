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
(define %gnumach-hurdkit-commit "196f6605852908f169beb002908144463ad48b68")
(define %hurd-hurdkit-commit "bcfe21ba90b0cfd010040182659efa37e3f4bc37")

;; The DDE sources come from the "dde" branch of the Hurd incubator:
;; libddekit, which the Hurd builds, and the Linux glue that netdde
;; builds.  goonix has an older commit of it, whose netdde writes 0 into every
;; 64-bit BAR above 4 GiB, which takes that device away from its driver, and can
;; go to sleep with received packets left.  The patch brings both directories to
;; the state of the branch.
(define dde-sources-hurdkit
  (origin
    (inherit (car (assoc-ref (package-native-inputs hurd) "dde-sources")))
    (patches (list (hurdkit-patch "dde-upstream.patch")))))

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
        (base32 "1hy33vkxbqja5hsns5fjy87jgj28lpxpg2bclcr045jl4xxnn38v"))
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
;; compile-time upper bound: a guest can be started with fewer processors
;; (GUIX_CPUS in the Makefile).  Tickless idle (--enable-tickless) is an
;; option of the same source and is left off.
(define %gnumach-smp-cpus 4)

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

;; The same source with the options that the Makefile of Hurdkit gives the
;; kernel of its virtual machine image by default: one processor, tickless
;; idle, no device drivers in the kernel (the virtio drivers and rumpdisk are
;; programs) and no kernel debugger.
(define-public gnumach-hurdkit-vm
  (package
    (inherit gnumach-hurdkit)
    (name "gnumach-hurdkit-vm")
    (arguments
     (substitute-keyword-arguments (package-arguments gnumach-hurdkit)
       ((#:configure-flags _ ''())
        ''("--enable-tickless" "--enable-device-drivers=none"))))
    (synopsis "GNU Mach from Hurdkit's branch, as in Hurdkit's image")))

;; The Hurd servers and libraries.  The local patches adapt this newer
;; source to the older rumpkernel and GNU Mach headers that goonix builds
;; it against, and give proc and ext2fs MIG client stubs for the RPCs
;; task_max_priority and vm_page_read_if_present, which goonix's
;; gnumach-headers do not declare, and link the test programs with
;; libpthread, which goonix's older glibc has as a library of its own;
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
        (base32 "0fvb5bfy15428xq05l2nj2wiyrq5540v2h316g7jhrwwld7r10fs"))
       (patches
        (append (search-patches "hurd-refcounts-assert.patch")
                (map hurdkit-patch
                     '("hurd-rumpdisk-compat.patch"
                       "hurd-bpf-opcodes.patch"
                       "hurd-task-max-priority.patch"
                       "hurd-vm-page-read-if-present.patch"
                       "hurd-fstests-libpthread.patch"))))))
    (native-inputs
     (modify-inputs (package-native-inputs hurd)
       (replace "dde-sources" dde-sources-hurdkit)))
    (arguments
     (substitute-keyword-arguments (package-arguments hurd)
       ;; With make -j, utils/ of this source intermittently fails: "No
       ;; rule to make target 'auth_requestUser.stamp'".
       ((#:parallel-build? _ #t) #f)))
    (synopsis "The Hurd from Hurdkit's branch, at a pinned commit")))

(define-public (netdde-with-hurd new-hurd)
  "Return netdde linked with NEW-HURD's libddekit and built from the DDE
sources NEW-HURD was built from, so that the two halves match."
  (package
    (inherit netdde)
    (name "netdde-hurdkit")
    (source
     (origin
       (inherit (package-source netdde))
       (patches (append (origin-patches (package-source netdde))
                        ;; Without it a burst of packets ends the e1000's
                        ;; network until the next boot.
                        (list (hurdkit-patch "netdde-e1000-overrun.patch"))))))
    (inputs
     (modify-inputs (package-inputs netdde)
       (replace "hurd" new-hurd)))
    (native-inputs
     (modify-inputs (package-native-inputs netdde)
       (replace "dde-sources"
         (car (assoc-ref (package-native-inputs new-hurd)
                         "dde-sources")))))))
