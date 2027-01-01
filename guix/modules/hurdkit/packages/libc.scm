;;; Hurdkit's glibc for the Hurd, the cross toolchain that uses it, and the
;;; Hurd built with that toolchain.
;;;
;;; goonix's glibc, mig and header packages stay as they are: they serve the
;;; Linux (build) side too, so nothing here replaces them by name.  Each
;;; package here has its own name.
;;;
;;; No package transformation is involved.  A package that is to use this
;;; libc goes through 'hurdkit-target-variant', which changes its build
;;; system's implicit cross toolchain and maps its target inputs the same way,
;;; also those that the build system adds by itself.
(define-module (hurdkit packages libc)
  #:use-module (gnu packages)
  #:use-module (gnu packages base)
  #:use-module (gnu packages cross-base)
  #:use-module (gnu packages elf)
  #:use-module (gnu packages hurd)
  #:use-module (guix build-system)
  #:use-module (guix git-download)
  #:use-module (guix gexp)
  #:use-module (guix memoization)
  #:use-module (guix packages)
  #:use-module (guix utils)
  #:use-module (hurdkit packages hurd)
  #:use-module (hurdkit utils)
  #:use-module (ice-9 match)
  #:use-module (srfi srfi-1)
  #:export (glibc-hurdkit-cross
            gcc-hurdkit-cross
            mig-hurdkit-cross
            hurdkit-target-variant
            hurdkit-mark-built
            hurd-hurdkit/hk-libc
            hurd-hurdkit/hk-libc-with
            gnumach-hurdkit-headers
            hurdkit-cross-kernel-headers
            libirqhelp-hurdkit
            hurdkit-built-with))

(define %hurd-triplet "x86_64-pc-gnu")

;; MIG and glibc are pinned here, and so are the GNU Mach headers; the Hurd
;; headers follow the pin of (hurdkit packages hurd), so that they match the
;; servers the guest runs.  The hashes are nar hashes of the git archives
;; (guix hash -S nar -x).
(define %mig-hurdkit-commit "baae7623a174f6007ad731f1698b8ed46a503d6b")
(define %glibc-hurdkit-commit "767cfc9b68cea52023062c5070313f3674849f59")
(define %glibc-hurdkit-hash
  "0bdwmjmsnic3f15wclmbr6n6d87cypj2idmkhws77w4mj1s3dm4y")

;; The GNU Mach headers have a pin of their own, apart from the kernel's: a
;; new kernel then does not rebuild the toolchain and all that is built with
;; it.  Move it when the installed headers or the .defs change;
;; tests/gnumach-headers.t fails then.
(define %gnumach-headers-commit "53523ade63aa6a87dc96b2c018654e6b2682a62e")

(define gnumach-hurdkit-headers
  (package
    (inherit gnumach-headers)
    (name "gnumach-hurdkit-headers")
    (version (git-version "1.8" "2" %gnumach-headers-commit))
    (source
     (origin
       (inherit (package-source gnumach))
       (uri (git-reference
             (url "https://github.com/hurdkit/gnumach.git")
             (commit %gnumach-headers-commit)))
       (file-name (git-file-name "gnumach-hurdkit" version))
       (sha256
        (base32 "02n4fkrc8j0mj43rkbprs4kfw2y8qd0fh77vcy8f77h1g50jf5nl"))
       ;; The kernel's patches do not all apply to a headers-only build;
       ;; take those of the stock headers.
       (patches (origin-patches (package-source gnumach-headers)))))
    (synopsis "GNU Mach headers at a pinned commit")))

;; The pinned Hurd no longer says AC_NO_EXECUTABLES when cross-compiling, so
;; its configure wants a compiler that can link.  The headers and the minimal
;; libraries are built with the cross gcc that has no libc yet: put the guard
;; of the upstream Hurd back for those two.
(define %restore-no-link-guard
  #~(lambda _
      (substitute* "configure.ac"
        (("^AC_PROG_CC\n")
         (string-append "if test \"x$cross_compiling\" = \"xyes\"; then\n"
                        "  AC_NO_EXECUTABLES\n"
                        "  AC_MSG_WARN([cross-compiling, disabling linking])\n"
                        "fi\n"
                        "AC_PROG_CC\n")))))

;; Hurd headers of the pinned Hurd.
(define hurd-hurdkit-headers
  (package
    (inherit hurd-headers)
    (name "hurd-hurdkit-headers")
    (version (package-version hurd-hurdkit))
    (source
     (origin
       (inherit (package-source hurd-hurdkit))
       (patches '())))
    ;; This source also adds a link test for exec_exec_paths in libhurduser,
    ;; which cannot run without linking; its result is unused here.
    (arguments
     (substitute-keyword-arguments (package-arguments hurd-headers)
       ((#:configure-flags flags)
        #~(cons "ac_cv_lib_hurduser_exec_exec_paths=no" #$flags))
       ((#:phases phases)
        #~(modify-phases #$phases
            (add-after 'unpack 'restore-no-link-guard
              #$%restore-no-link-guard)))))
    (synopsis "GNU Hurd headers of the pinned Hurd")))

(define hurd-hurdkit-minimal
  (package
    (inherit hurd-minimal)
    (name "hurd-hurdkit-minimal")
    (version (package-version hurd-hurdkit-headers))
    (source (package-source hurd-hurdkit-headers))
    (inputs (list glibc-hurdkit-headers gnumach-hurdkit-headers))
    ;; As in hurd-hurdkit-headers; the arguments inherited from goonix's
    ;; hurd-headers carry neither.
    (arguments
     (substitute-keyword-arguments (package-arguments hurd-minimal)
       ((#:configure-flags flags)
        #~(cons "ac_cv_lib_hurduser_exec_exec_paths=no" #$flags))
       ((#:phases phases)
        #~(modify-phases #$phases
            (add-after 'unpack 'restore-no-link-guard
              #$%restore-no-link-guard)))))
    (synopsis "GNU Hurd libraries of the pinned Hurd")))

;; The labels are those the builder of hurd-core-headers looks for.
(define hurd-hurdkit-core-headers
  (package
    (inherit hurd-core-headers)
    (name "hurd-hurdkit-core-headers")
    (version (package-version hurd-hurdkit-headers))
    (inputs `(("gnumach-headers" ,gnumach-hurdkit-headers)
              ("hurd-headers" ,hurd-hurdkit-headers)
              ("hurd-minimal" ,hurd-hurdkit-minimal)))))

;; glibc 2.44 from Hurdkit's branch.  The recipe is goonix's, with the
;; patches that still apply: the 2.41-era cherry-picks are part of 2.44,
;; dl-cache is for Linux, pthread_setcancelstate is for a libpthread
;; outside libc, and of local-clock_gettime_MONOTONIC only the posix_opt.h
;; part is carried (glibc-hurd-no-clock-selection.patch): which clocks there
;; are is up to Hurdkit's branch.
(define %glibc-hurdkit-patches
  (list "glibc-ldd-powerpc.patch"
        "glibc-2.41-ldd-x86_64.patch"
        "glibc-guix-locpath.patch"
        "glibc-reinstate-prlimit64-fallback.patch"
        "glibc-supported-locales.patch"
        "glibc-2.37-hurd-clock_t_centiseconds.patch"
        "glibc-hurd-mach-print.patch"
        "glibc-hurd-gettyent.patch"
        "glibc-hurd-getauxval.patch"
        "glibc-hurd64-gcc-14.2-tls-bug.patch"))

;; Those of guix/patches.
(define %glibc-hurdkit-local-patches
  (list "glibc-2.44-versioned-locpath.patch"
        "glibc-hurd-no-clock-selection.patch"
        "glibc-hurd-clock_t-children.patch"))

;; The source for the Hurd, and for Linux where localedef is to run: locale
;; data for a libc is compiled by the localedef of the same version.
(define-public glibc-hurdkit
  (package
    (inherit glibc)
    (name "glibc-hurdkit")
    (version "2.44")
    (source
     (origin
       (method git-fetch)
       (uri (git-reference
             (url "https://github.com/hurdkit/glibc.git")
             (commit %glibc-hurdkit-commit)))
       (file-name (git-file-name "glibc-hurdkit" version))
       (sha256 (base32 %glibc-hurdkit-hash))
       (patches (append (map search-patch %glibc-hurdkit-patches)
                        (map (lambda (name)
                               (local-file (hurdkit-patch name)))
                             %glibc-hurdkit-local-patches)))))
    (arguments
     (substitute-keyword-arguments (package-arguments glibc)
       ;; The inherited flag names the version of the definition it was
       ;; written in, not the version of this package.
       ((#:configure-flags flags)
        #~(map (lambda (flag)
                 (if (and (string? flag)
                          (string-prefix? "libc_cv_complocaledir=" flag))
                     (string-append
                      "libc_cv_complocaledir=/run/current-system/locale/"
                      #$(version-major+minor (package-version this-package)))
                     flag))
               #$flags))))
    (propagated-inputs
     (if (target-hurd?)
         `(("hurd-core-headers" ,hurd-hurdkit-core-headers))
         (package-propagated-inputs glibc)))
    (synopsis "GNU C Library 2.44 from Hurdkit's branch")))

;; The headers of glibc-hurdkit, as glibc/hurd-headers is the headers of
;; glibc (gnu/packages/base.scm).
(define glibc-hurdkit-headers
  (package
    (inherit glibc-hurdkit)
    (name "glibc-hurdkit-headers")
    (outputs '("out"))
    (propagated-inputs (list gnumach-hurdkit-headers hurd-hurdkit-headers))
    (native-inputs
     (modify-inputs (package-native-inputs glibc-hurdkit)
       (delete "mig")
       (prepend (if (%current-target-system)
                    mig-hurdkit-cross
                    mig))))
    (arguments
     (substitute-keyword-arguments (package-arguments glibc-hurdkit)
       ((#:configure-flags flags) '(list "--enable-add-ons"))
       ((#:phases _)
        '(modify-phases %standard-phases
           (replace 'install
             (lambda* (#:key outputs #:allow-other-keys)
               (invoke "make" "install-headers")
               ;; The stubs.h workaround of the stock definition.
               (let ((out (assoc-ref outputs "out")))
                 (close-port
                  (open-output-file
                   (string-append out "/include/gnu/stubs.h"))))))
           (delete 'build)))))
    (supported-systems %hurd-systems)))

(define mig-hurdkit
  (package
    (inherit mig)
    (name "mig-hurdkit")
    (version (git-version "1.8+git20231217" "1" %mig-hurdkit-commit))
    (source
     (origin
       (inherit (package-source mig))
       (uri (git-reference
             (url "https://github.com/hurdkit/mig.git")
             (commit %mig-hurdkit-commit)))
       (file-name (git-file-name "mig-hurdkit" version))
       (sha256
        (base32 "0arqry8x8f895z2c9pb2qm74l3wg7wfsfldbnbs2v6zjy898jp3m"))
       (patches '())))
    ;; The generator runs on the build side but reads the Mach headers of
    ;; the target it generates for.
    (inputs (modify-inputs (package-inputs mig)
              (replace "gnumach-headers" gnumach-hurdkit-headers)))
    (synopsis "GNU MIG from Hurdkit's branch, at a pinned commit")))

;;;
;;; The cross toolchain.  These mirror cross-base.scm's procedures, which
;;; build from the plain package variables; here they inherit the packages
;;; above.
;;;

(define %gcc-cross-include-paths
  (@@ (gnu packages cross-base) %gcc-cross-include-paths))

(define* (cross-gnumach-headers* target #:key xgcc xbinutils)
  (package
    (inherit gnumach-hurdkit-headers)
    (name (string-append "gnumach-hurdkit-headers-cross-" target))
    (arguments
     (substitute-keyword-arguments (package-arguments gnumach-hurdkit-headers)
       ((#:phases phases #~%standard-phases)
        #~(modify-phases #$phases
            (add-after 'unpack 'substitute-host-cpu
              (lambda _
                (substitute* "configure.ac"
                  (("AC_CANONICAL_HOST")
                   #$(string-append
                      "host_cpu="
                      (match target
                        ((? target-x86-32?) "i386")
                        ((? target-x86-64?) "x86_64")))))))))))
    (supported-systems %supported-systems)
    (native-inputs
     (modify-inputs (package-native-inputs gnumach-hurdkit-headers)
       (prepend xgcc xbinutils)))))

(define* (cross-mig* target #:key xgcc xbinutils xgnumach-headers)
  (package
    (inherit mig-hurdkit)
    (name "mig-hurdkit-cross")
    (arguments
     (substitute-keyword-arguments (package-arguments mig-hurdkit)
       ((#:configure-flags flags #~'())
        #~(list #$(string-append "--target=" target)))
       ((#:tests? _ #f) #f)
       ((#:phases phases #~%standard-phases)
        #~(modify-phases #$phases
            (add-before 'configure 'set-cross-headers-path
              (lambda* (#:key inputs #:allow-other-keys)
                (let* ((mach #+xgnumach-headers)
                       (cpath (string-append mach "/include")))
                  (for-each (lambda (variable)
                              (setenv variable cpath))
                            '#$%gcc-cross-include-paths))))))))
    (propagated-inputs (list xgnumach-headers))
    (inputs (modify-inputs (package-inputs mig-hurdkit)
              (delete "gnumach-headers")))
    (native-inputs
     (modify-inputs (package-native-inputs mig-hurdkit)
       (prepend xgcc xbinutils)))))

(define* (cross-hurd-headers* target #:key xgcc xbinutils xmig)
  (package
    (inherit hurd-hurdkit-headers)
    (name (string-append "hurd-hurdkit-headers-cross-" target))
    (arguments
     (substitute-keyword-arguments (package-arguments hurd-hurdkit-headers)
       ((#:configure-flags flags)
        #~(cons* #$(string-append "--build=" (%current-system))
                 #$(string-append "--host=" target)
                 #$flags))))
    (supported-systems %supported-systems)
    (native-inputs `(("cross-gcc" ,xgcc)
                     ("cross-binutils" ,xbinutils)
                     ("cross-mig" ,xmig)
                     ,@(alist-delete
                        "mig"
                        (package-native-inputs hurd-hurdkit-headers))))
    (synopsis "Cross Hurd headers of the pinned Hurd")))

(define* (cross-glibc-hurd-headers* target #:key xgcc xbinutils xmig
                                    xgnumach-headers xhurd-headers)
  (package
    (inherit glibc-hurdkit-headers)
    (name (string-append "glibc-hurdkit-headers-cross-" target))
    (arguments
     (substitute-keyword-arguments
         `(#:modules ((guix build gnu-build-system)
                      (guix build utils)
                      (srfi srfi-26))
           ,@(package-arguments glibc-hurdkit-headers))
       ((#:phases phases)
        `(modify-phases ,phases
           (add-after 'unpack 'set-cross-headers-path
             (lambda* (#:key inputs #:allow-other-keys)
               (let* ((mach (assoc-ref inputs "gnumach-headers"))
                      (hurd (assoc-ref inputs "hurd-headers"))
                      (cpath (string-append mach "/include:"
                                            hurd "/include")))
                 (for-each (cut setenv <> cpath)
                           ',%gcc-cross-include-paths)
                 #t)))))
       ((#:configure-flags flags)
        `(cons* ,(string-append "--build=" (%current-system))
                ,(string-append "--host=" target)
                ,flags))))
    (supported-systems %supported-systems)
    (propagated-inputs `(("gnumach-headers" ,xgnumach-headers)
                         ("hurd-headers" ,xhurd-headers)))
    (native-inputs `(("cross-gcc" ,xgcc)
                     ("cross-binutils" ,xbinutils)
                     ("cross-mig" ,xmig)
                     ,@(alist-delete "mig"
                                     (package-native-inputs
                                      glibc-hurdkit-headers))))))

(define* (cross-hurd-minimal* target #:key xgcc xbinutils xmig
                              xgnumach-headers xglibc-hurd-headers)
  (package
    (inherit hurd-hurdkit-minimal)
    (name (string-append "hurd-hurdkit-minimal-cross-" target))
    (arguments
     (substitute-keyword-arguments
         `(#:modules ((guix build gnu-build-system)
                      (guix build utils)
                      (srfi srfi-26))
           ,@(package-arguments hurd-hurdkit-minimal))
       ((#:configure-flags flags)
        #~(cons* #$(string-append "--build=" (%current-system))
                 #$(string-append "--host=" target)
                 #$flags))
       ((#:phases phases)
        #~(modify-phases #$phases
            (add-after 'unpack 'delete-shared-target
              ;; Cannot create shared libraries due to missing crt1.o
              (lambda _
                (substitute* "Makeconf"
                  (("(targets := \\$\\(libname\\)\\.a) \\$\\(libname\\)\\.so"
                    all static)
                   static)
                  (("\\$\\(DESTDIR\\)\\$\\(libdir\\)/\\$\\(libname\\)\\.so\\.\\$\\(hurd-version\\)")
                   "")
                  (("^libs: .*\\.so\\..*" all)
                   (string-append "# " all)))))
            (add-before 'configure 'set-cross-headers-path
              (lambda* (#:key inputs #:allow-other-keys)
                (let* ((glibc-headers
                        (assoc-ref inputs "cross-glibc-hurd-headers"))
                       (mach-headers (assoc-ref inputs "cross-gnumach-headers"))
                       (cpath (string-append glibc-headers "/include"
                                             ":" mach-headers "/include")))
                  (for-each (cut setenv <> cpath)
                            '#$%gcc-cross-include-paths)
                  #t)))))))
    (supported-systems %supported-systems)
    (inputs `(("cross-glibc-hurd-headers" ,xglibc-hurd-headers)
              ("cross-gnumach-headers" ,xgnumach-headers)))
    (native-inputs `(("cross-gcc" ,xgcc)
                     ("cross-binutils" ,xbinutils)
                     ("cross-mig" ,xmig)
                     ,@(alist-delete "mig"
                                     (package-native-inputs
                                      hurd-hurdkit-minimal))))
    (synopsis "Cross Hurd libraries of the pinned Hurd")))

(define* (cross-hurd-core-headers* target #:key xgnumach-headers xhurd-headers
                                   xhurd-minimal)
  (package
    (inherit hurd-hurdkit-core-headers)
    (name (string-append "hurd-hurdkit-core-headers-cross-" target))
    (supported-systems %supported-systems)
    (arguments
     `(#:target #f
       ,@(package-arguments hurd-hurdkit-core-headers)))
    (inputs `(("gnumach-headers" ,xgnumach-headers)
              ("hurd-headers" ,xhurd-headers)
              ("hurd-minimal" ,xhurd-minimal)))))

;; goonix's cross-libc* adds the stock cross MIG, with the stock GNU Mach
;; headers, by a direct call: replace that input.
(define* (cross-libc-hurdkit* target #:key xgcc xbinutils xheaders xmig
                              static-bash name)
  (define stock-shape
    ((@@ (gnu packages cross-base) cross-libc*)
     target
     #:libc glibc-hurdkit
     #:xgcc xgcc
     #:xbinutils xbinutils
     #:xheaders xheaders
     #:static-bash static-bash))

  (package
    (inherit stock-shape)
    (name name)
    (native-inputs
     (modify-inputs (package-native-inputs stock-shape)
       (replace "cross-mig" xmig)))))

(define %xbinutils
  (cross-binutils %hurd-triplet))

(define %xgcc-sans-libc
  (cross-gcc %hurd-triplet #:xbinutils %xbinutils))

(define %xgnumach-headers
  (cross-gnumach-headers* %hurd-triplet
                          #:xgcc %xgcc-sans-libc
                          #:xbinutils %xbinutils))

(define mig-hurdkit-cross
  (cross-mig* %hurd-triplet
              #:xgcc %xgcc-sans-libc
              #:xbinutils %xbinutils
              #:xgnumach-headers %xgnumach-headers))

(define %xhurd-headers
  (cross-hurd-headers* %hurd-triplet
                       #:xgcc %xgcc-sans-libc
                       #:xbinutils %xbinutils
                       #:xmig mig-hurdkit-cross))

(define %xglibc-hurd-headers
  (cross-glibc-hurd-headers* %hurd-triplet
                             #:xgcc %xgcc-sans-libc
                             #:xbinutils %xbinutils
                             #:xmig mig-hurdkit-cross
                             #:xgnumach-headers %xgnumach-headers
                             #:xhurd-headers %xhurd-headers))

(define %xhurd-minimal
  (cross-hurd-minimal* %hurd-triplet
                       #:xgcc %xgcc-sans-libc
                       #:xbinutils %xbinutils
                       #:xmig mig-hurdkit-cross
                       #:xgnumach-headers %xgnumach-headers
                       #:xglibc-hurd-headers %xglibc-hurd-headers))

(define %xhurd-core-headers
  (cross-hurd-core-headers* %hurd-triplet
                            #:xgnumach-headers %xgnumach-headers
                            #:xhurd-headers %xhurd-headers
                            #:xhurd-minimal %xhurd-minimal))

;; For what compiles against the kernel's headers itself.
(define hurdkit-cross-kernel-headers %xhurd-core-headers)

;; The intermediate cross libc (for the first cross gcc with a libc), the
;; static bash the final cross libc runs system(3) with, and the final one.
(define glibc-hurdkit-cross-intermediate
  (cross-libc-hurdkit* %hurd-triplet
                       #:xgcc %xgcc-sans-libc
                       #:xbinutils %xbinutils
                       #:xheaders %xhurd-core-headers
                       #:xmig mig-hurdkit-cross
                       #:static-bash #f
                       #:name "glibc-hurdkit-cross-intermediate"))

;; The gcc that builds the static bash of the final glibc.
(define %xgcc-intermediate
  (cross-gcc %hurd-triplet
             #:xbinutils %xbinutils
             #:libc glibc-hurdkit-cross-intermediate))

(define bash-static-hurdkit-cross
  (package
    (inherit ((@@ (gnu packages cross-base) static-bash-for-glibc)
              %hurd-triplet
              #:xbinutils %xbinutils
              #:xlibc glibc-hurdkit-cross-intermediate
              #:xgcc %xgcc-intermediate))
    (name "bash-static-hurdkit-cross")))

(define glibc-hurdkit-cross
  (cross-libc-hurdkit* %hurd-triplet
                       #:xgcc %xgcc-sans-libc
                       #:xbinutils %xbinutils
                       #:xheaders %xhurd-core-headers
                       #:xmig mig-hurdkit-cross
                       #:static-bash bash-static-hurdkit-cross
                       #:name "glibc-hurdkit-cross"))

(define gcc-hurdkit-cross
  (let ((base (cross-gcc %hurd-triplet
                         #:xbinutils %xbinutils
                         #:libc glibc-hurdkit-cross)))
    (package
      (inherit base)
      (name "gcc-hurdkit-cross")
      (arguments
       (substitute-keyword-arguments (package-arguments base)
         ((#:phases phases)
          #~(modify-phases #$phases
              ;; libstdc++ needs libgcc_s, which is beside it in TARGET/lib.
              ;; Its RUNPATH has lib instead, where a native compiler puts
              ;; the two.  Programs which g++ links find libgcc_s themselves;
              ;; those which GHC links with gcc do not start.
              (add-after 'install 'find-libgcc_s-from-libstdc++
                (lambda* (#:key outputs #:allow-other-keys)
                  (let* ((lib (string-append (assoc-ref outputs "lib") "/"
                                             #$%hurd-triplet "/lib"))
                         (files (find-files
                                 lib "^libstdc\\+\\+\\.so\\.[0-9]+\\.[0-9.]+$")))
                    (when (null? files)
                      (error "no libstdc++ in" lib))
                    (for-each (lambda (file)
                                (invoke #+(file-append patchelf "/bin/patchelf")
                                        "--add-rpath" lib file))
                              files)))))))))))

;;;
;;; Building target packages with that toolchain.
;;;

;; The cross tools a build system adds by itself, and the stock cross MIG
;; that goonix's Hurd packages ask for, replaced by the ones above.
(define (hurdkit-cross-tool input)
  (match input
    (("cross-gcc" _ . rest)
     (cons* "cross-gcc" gcc-hurdkit-cross rest))
    (((and label (or "cross-libc" "cross-libc:static")) _ . rest)
     (cons* label glibc-hurdkit-cross rest))
    ((label (? package? p) . rest)
     (if (string=? (package-name p) "mig-cross")
         (cons* label mig-hurdkit-cross rest)
         input))
    (_ input)))

;; Upstream fixes for sources that do not build against Hurdkit's glibc:
;; since 2.43, 'strchr' and the other search functions keep the const of
;; their argument, and these packages make discarding it an error.  Each
;; entry is for one version.
(define %hurdkit-source-patches
  '((("libxcrypt" "4.4.38") "libxcrypt-const-qualifiers.patch")
    (("mit-krb5" "1.21") "mit-krb5-const-qualifiers.patch")))

(define (hurdkit-source-patches p)
  (or (assoc-ref %hurdkit-source-patches
                 (list (package-name p) (package-version p)))
      '()))

(define (with-patches source patches)
  (origin
    (inherit source)
    (patches (append (origin-patches source)
                     (map hurdkit-patch patches)))))

(define* (build-system-with-hurdkit-toolchain system patches #:key
                                              (tool hurdkit-cross-tool)
                                              (input-map hurdkit-target-input))
  "Return SYSTEM, a build system, with Hurdkit's cross toolchain (TOOL) in place
of the implicit one, with variants of the inputs it adds for the target by
itself (INPUT-MAP), and with PATCHES, files of guix/patches, applied to the
source of a cross build.  Native builds stay as they are."
  (build-system
    (inherit system)
    (lower
     (lambda (name . arguments)
       (let ((lowered
              (apply (build-system-lower system) name
                     (if (and (pair? patches)
                              (and=> (memq #:target arguments) cadr))
                         (substitute-keyword-arguments arguments
                           ((#:source source)
                            (with-patches source patches)))
                         arguments))))
         (if (and lowered (bag-target lowered))
             (bag
               (inherit lowered)
               (build-inputs
                (map tool (bag-build-inputs lowered)))
               ;; The package's own inputs are variants already; a build
               ;; system adds more, like the perl of perl-build-system.
               (host-inputs
                (map input-map (bag-host-inputs lowered)))
               (target-inputs
                (map tool (bag-target-inputs lowered))))
             lowered))))))

;; Every target input gets a variant, also the programs that the Hurd's
;; scripts only run by file name: each of them would bring its own libc into
;; the guest.
(define (hurdkit-target-package p)
  (match (package-name p)
    ;; The Hurd and the header packages of the pinned GNU Mach and Hurd.
    ("gnumach-headers" (hurdkit-target-variant gnumach-hurdkit-headers))
    ("hurd-headers" (hurdkit-target-variant hurd-hurdkit-headers))
    ("hurd-minimal" (hurdkit-target-variant hurd-hurdkit-minimal))
    ("libirqhelp" (hurdkit-target-variant libirqhelp-hurdkit))
    ;; goonix's Hurd and Hurdkit's are one package in the guest.
    ((or "hurd" "hurd-hurdkit") hurd-hurdkit/hk-libc)
    (_ (hurdkit-target-variant p))))

(define (hurdkit-target-input input)
  (match input
    ((label (? package? p) . outputs)
     (cons* label (hurdkit-target-package p) outputs))
    (_ input)))

;; The packages that 'hurdkit-target-variant' returns as they are: the
;; variants it made, which carry the mark, and the toolchain, listed here.  A
;; variant of a toolchain package is built with the finished cross gcc, which
;; is built from that very package:
;; under an operating system's transformation, which sees every package that
;; a gexp refers to, its derivation would need itself.  'glibc-hurdkit' is
;; named only where it is built for the build machine, to run localedef.
(define %hurdkit-unchanged (make-weak-key-hash-table))

(for-each (lambda (p)
            (hashq-set! %hurdkit-unchanged p #t))
          (list glibc-hurdkit
                %xbinutils
                %xgcc-sans-libc
                %xgnumach-headers
                mig-hurdkit-cross
                %xhurd-headers
                %xglibc-hurd-headers
                %xhurd-minimal
                %xhurd-core-headers
                glibc-hurdkit-cross-intermediate
                %xgcc-intermediate
                bash-static-hurdkit-cross
                glibc-hurdkit-cross
                gcc-hurdkit-cross))

;; A package with '#:implicit-cross-inputs? #f' names its cross tools itself,
;; as a cross libc and its static bash do.
(define (names-own-toolchain? p)
  (match (memq #:implicit-cross-inputs? (package-arguments p))
    ((_ #f . _) #t)
    (_ #f)))

;; The mark of a package which 'hurdkit-target-variant' leaves as it is.  A
;; copy of the package carries it, unlike its place in the table above: for a
;; graft, 'package-mapping' copies every package, and the copies come back to
;; 'hurdkit-target-variant', as the inputs of a variant's build system and as
;; what a copy's gexps name.
(define %hurdkit-built 'hurdkit-built)

(define (marked? p)
  (assq-ref (package-properties p) %hurdkit-built))

(define (with-mark p)
  (package
    (inherit p)
    (location (package-location p))
    (properties `((,%hurdkit-built . #t) ,@(package-properties p)))))

(define (hurdkit-mark-built p)
  "Return P, with the mark if it is of the toolchain: what a 'package-mapping'
over packages on Hurdkit's glibc is to do to each package before it copies it."
  (if (and (hashq-ref %hurdkit-unchanged p) (not (marked? p)))
      (with-mark p)
      p))

;; One variant object per package: Guix caches bags and derivations by
;; object, so a new object at every reference would be lowered anew.
(define hurdkit-target-variant
  (mlambdaq (p)
    "Return P, a package built for the Hurd, as built with Hurdkit's cross
toolchain, together with its target inputs."
    (if (or (hashq-ref %hurdkit-unchanged p)
            (marked? p)
            (names-own-toolchain? p))
        p
        (package
          (inherit (with-mark p))
          (build-system (build-system-with-hurdkit-toolchain
                         (package-build-system p)
                         (hurdkit-source-patches p)))
          (inputs (map hurdkit-target-input (package-inputs p)))
          (propagated-inputs
           (map hurdkit-target-input (package-propagated-inputs p)))
          (replacement
           (and=> (package-replacement p) hurdkit-target-variant))))))

;; libirqhelp is built from the Hurd source.
(define libirqhelp-hurdkit
  (package
    (inherit libirqhelp)
    (version (package-version hurd-hurdkit))
    (source (package-source hurd-hurdkit-headers))))

;; Patches of hurd-hurdkit for goonix's older GNU Mach headers and glibc; the
;; ones above need none of them.
(define %older-toolchain-patches
  '("hurd-bpf-opcodes.patch"
    "hurd-task-max-priority.patch"
    "hurd-vm-page-read-if-present.patch"
    "hurd-fstests-libpthread.patch"))

;; The Hurd of the guest (hurd-hurdkit), built on Hurdkit's glibc, with
;; MORE-PATCHES, files, applied last.
(define (hurd-hurdkit/hk-libc-with more-patches)
  (hurdkit-target-variant
   (package
     (inherit hurd-hurdkit)
     (name "hurd-hurdkit-hk-libc")
     (source
      (origin
        (inherit (package-source hurd-hurdkit))
        (patches
         (append
          (remove (lambda (patch)
                    (member (basename patch) %older-toolchain-patches))
                  (origin-patches (package-source hurd-hurdkit)))
          more-patches)))))))

(define hurd-hurdkit/hk-libc
  (hurd-hurdkit/hk-libc-with '()))

;; Return P, marked as built so a guest's transformation leaves it alone,
;; built with CROSS-GCC and CROSS-LIBC instead of the pinned cross gcc and
;; glibc, and with HURD-PACKAGE in place of 'hurd'/'hurd-hurdkit' inputs.  For
;; statically linked programs of a guest whose glibc arrives by a graft: a
;; graft does not change what was linked in already.
(define (hurdkit-built-with p cross-gcc cross-libc hurd-package)
  (define (tool input)
    (match (hurdkit-cross-tool input)
      (("cross-gcc" _ . rest)
       (cons* "cross-gcc" cross-gcc rest))
      (((and label (or "cross-libc" "cross-libc:static")) _ . rest)
       (cons* label cross-libc rest))
      (other other)))
  (define (input-map input)
    (match input
      ((label (? package? in) . outputs)
       (if (and hurd-package (member label '("hurd" "hurd-hurdkit")))
           (cons* label hurd-package outputs)
           (hurdkit-target-input input)))
      (_ input)))
  (let ((variant
         (package
           (inherit (with-mark p))
           (build-system
            (build-system-with-hurdkit-toolchain
             (package-build-system p)
             (hurdkit-source-patches p)
             #:tool tool
             #:input-map input-map))
           (inputs (map input-map (package-inputs p)))
           (propagated-inputs
            (map input-map (package-propagated-inputs p))))))
    (hashq-set! %hurdkit-unchanged variant #t)
    variant))
