;;; Haskell for the 64-bit Hurd: a stage-1 cross compiler (x86_64-linux
;;; host, x86_64-pc-gnu target) built from goonix's GHC 9.10 source, so
;;; that boot-library-only programs (the runtime probe, and in time the
;;; goonix Haskell daemon) can be built for the Hurd guests.
;;;
;;; This is a NATIVE x86_64-linux package: it is built with no --target,
;;; configured with --target=x86_64-pc-gnu and no --host, so the compiler
;;; it produces runs on Linux and emits Hurd code (hadrian stage1).  The
;;; cross toolchain (x86_64-pc-gnu-gcc/-ld/-ar/-nm from goonix's
;;; (gnu packages cross-base)) is a native input, on PATH under the
;;; triplet prefix where hadrian's ghc-toolchain looks for it.
;;;
;;; DRAFT (stage HS-9): evaluates, not yet built.  See
;;; tmp-plans/hurd-haskell/NOTES.md for the open questions.
(define-module (hurdkit packages haskell)
  #:use-module (gnu packages)
  #:use-module (gnu packages bash)
  #:use-module (gnu packages base)
  #:use-module (gnu packages cross-base)
  #:use-module (gnu packages gcc)
  #:use-module (gnu packages haskell)
  #:use-module (gnu packages multiprecision)
  #:use-module (gnu packages ncurses)
  #:use-module (gnu packages libffi)
  #:use-module (guix build-system gnu)
  #:use-module (guix gexp)
  #:use-module ((guix licenses) #:prefix license:)
  #:use-module (guix packages)
  #:use-module (guix utils)
  #:use-module (hurdkit utils))

(define %hurd-triplet "x86_64-pc-gnu")

;; Debian's three hurd-amd64 patches for GHC 9.10 (origin headers in the
;; patch files): getExecutablePath on gnu_HOST_OS, the "gnu" OS encoding,
;; and libm link order.
(define %ghc-hurd-patches
  (list (local-file (hurdkit-patch "ghc-gnu-hurd.patch"))
        (local-file (hurdkit-patch "ghc-hurd-gnu.patch"))
        (local-file (hurdkit-patch "ghc-linklm.patch"))))

;; The target libraries the cross GHC links into Hurd programs, as Hurd
;; builds obtained with %current-target-system (the virtio.scm precedent,
;; used the other way round).  These are store paths for gexp splicing,
;; not inputs of this native package.
(define %hurd-gmp
  (with-parameters ((%current-target-system %hurd-triplet)) gmp))
(define %hurd-libffi
  (with-parameters ((%current-target-system %hurd-triplet)) libffi))

;; The cross toolchain for the target, from goonix's cross-base: programs
;; named x86_64-pc-gnu-gcc, -ld, -ar, -nm, ... on PATH in the build.
(define %hurd-cross-binutils (cross-binutils %hurd-triplet))
(define %hurd-cross-gcc
  (cross-gcc %hurd-triplet
             #:xbinutils %hurd-cross-binutils
             #:libc (cross-libc %hurd-triplet
                                #:xbinutils %hurd-cross-binutils)))
(define %hurd-cross-libc
  (cross-libc %hurd-triplet #:xbinutils %hurd-cross-binutils))

(define-public ghc-for-hurd
  (package
    (inherit ghc-9.10)
    (name "ghc-for-hurd")
    (version "9.10.2")
    (source
     (origin
       (inherit (package-source ghc-9.10))
       ;; Debian's patches apply to 9.10.3; they must still apply to
       ;; goonix's 9.10.2 (same series).  The goonix cabal patch stays.
       (patches (append (origin-patches (package-source ghc-9.10))
                        %ghc-hurd-patches))))
    ;; A native x86_64-linux package (built with no --target).  The
    ;; inherited supported-systems of ghc-9.10 lists linux only.
    (supported-systems '("x86_64-linux"))
    (arguments
     (substitute-keyword-arguments (package-arguments ghc-9.10)
       ;; Configure as a cross compiler: --target only, no --host (gnu-
       ;; build-system adds --host itself only under a Guix --target,
       ;; which this package must not use).  The GMP and libffi flags
       ;; point at the HURD builds: those are the libraries the stage-1
       ;; compiler links into Hurd programs.  ncurses stays the host
       ;; build (the stage-1 compiler's own host library, as in
       ;; ghc-9.10) -- do not swap it for a Hurd build.
       ;; Bignum backend: GMP (the default), not native.  The Hurd gmp
       ;; above evaluates as a derivation; if its build fails, the
       ;; native backend (hadrian transformer native_bignum) removes
       ;; this input entirely and is the fallback.  The daemon does no
       ;; bignum-heavy work, so this is about build risk, not speed.
       ((#:configure-flags flags)
        #~(cons* (string-append "--target=" #$%hurd-triplet)
                 (map (lambda (flag)
                        (cond
                         ((string-prefix? "--with-gmp-libraries=" flag)
                          (string-append "--with-gmp-libraries="
                                         #+(file-append %hurd-gmp "/lib")))
                         ((string-prefix? "--with-gmp-includes=" flag)
                          (string-append "--with-gmp-includes="
                                         #+(file-append %hurd-gmp "/include")))
                         ((string-prefix? "--with-ffi-libraries=" flag)
                          (string-append "--with-ffi-libraries="
                                         #+(file-append %hurd-libffi "/lib")))
                         ((string-prefix? "--with-ffi-includes=" flag)
                          (string-append "--with-ffi-includes="
                                         #+(file-append %hurd-libffi "/include")))
                         (else flag)))
                      #$flags)))
       ;; Programs: this is a native build, so no #:native-inputs is
       ;; passed to the phases and `inputs` holds native inputs too
       ;; (guix/build-system/gnu.scm lower: build-inputs = native-inputs
       ;; + (target ? '() : inputs)).  The cross programs are found with
       ;; search-input-file over `inputs' (it raises when missing) by
       ;; their triplet-prefixed names -- the same names hadrian's
       ;; ghc-toolchain searches for on PATH.
       ((#:phases phases)
        #~(modify-phases #$phases
            (replace 'set-target-programs
              (lambda* (#:key inputs #:allow-other-keys)
                (define (program name)
                  (search-input-file inputs
                                     (string-append "bin/" #$%hurd-triplet
                                                    "-" name)))
                (setenv "CC" (program "gcc"))
                (setenv "CXX" (program "g++"))
                (setenv "LD" (program "ld"))
                (setenv "NM" (program "nm"))
                (setenv "RANLIB" (program "ranlib"))
                (setenv "STRIP" (program "strip"))
                (setenv "fp_prog_ar" (program "ar"))))
            ;; Stage-1 only: never run a target binary on the host.
            ;; Hadrian's binary-dist-dir target builds stage1 packages
            ;; (Settings/Default.hs stage1Packages) and, when
            ;; CrossCompiling, copies stage0 programs into stage1/bin
            ;; and installs no iserv/docs (Rules/BinaryDist.hs).  The
            ;; inherited install phase then runs hadrian install,
            ;; which installs that bindist.  The quick-cross flavour
            ;; keeps dynamic GHC programs off and threaded RTS ways on
            ;; for the target; hpc/haddock/iserv/runGhc are excluded
            ;; from stage1Packages when cross-compiling.
            (replace 'build
              (lambda* (#:key (parallel-build? #f) (make-flags '())
                       #:allow-other-keys)
                (apply invoke "_build/bin/hadrian"
                       `("--flavour=quick-cross"
                         ,@(if parallel-build?
                             (list (string-append
                                    "-j" (number->string
                                          (parallel-job-count)))))
                         ,@make-flags
                         "binary-dist-dir"))))
            ;; No testsuite runs: target binaries cannot run on the
            ;; host under a cross build.
            (replace 'check
              (lambda* (#:key #:allow-other-keys)
                (format #t "test suite not run (cross compiler)~%")))))))
    ;; Host libraries of the stage-1 compiler itself (native, as in
    ;; ghc-9.10): bash-minimal, gmp, ncurses, libffi.  The Hurd gmp/
    ;; libffi above are referenced only from the configure flags.
    (inputs (list bash-minimal gmp ncurses libffi))
    ;; The cross toolchain on PATH: x86_64-pc-gnu-gcc/-ld/-ar/-nm and
    ;; the cross libc headers/libraries, from (gnu packages cross-base).
    (native-inputs
     (modify-inputs (package-native-inputs ghc-9.10)
       (prepend %hurd-cross-gcc          ;gcc-cross-x86_64-pc-gnu
                %hurd-cross-binutils     ;binutils-cross-x86_64-pc-gnu
                %hurd-cross-libc)))      ;glibc-cross-x86_64-pc-gnu
    (home-page "https://www.haskell.org/ghc")
    (synopsis "The Glasgow Haskell Compiler, cross for the Hurd")
    (description
     "A stage-1 cross compiler from goonix's GHC 9.10: a native
x86_64-linux package that runs on Linux and produces x86_64-pc-gnu
code, with Debian's hurd-amd64 patches.  Enough to build
boot-library-only programs for the Hurd guests; the daemon needs no
Template Haskell.")
    (license license:bsd-3)))

;; The Hurd Haskell runtime probe (tests/hurd-haskell), built with the
;; cross GHC above.  A native x86_64-linux package whose output is a
;; Hurd (x86_64-pc-gnu) binary.
;;
;; Installed program names (hadrian Rules/BinaryDist.hs, Packages.hs):
;; programName prepends crossPrefix ("x86_64-pc-gnu-") under a cross
;; build, so the bindist bin/ holds x86_64-pc-gnu-ghc-<version> as the
;; real file and x86_64-pc-gnu-ghc as the symlink; COPY of stage0
;; programs under cross (Rules/Program.hs:100) means the stage1 bin
;; programs are the prefixed names.  The bindist install (bindist/
;; Makefile install_wrappers) installs wrapper scripts named by
;; pkgToWrappers: for ghc, map (prefix++) ["ghc","ghci"], i.e.
;; $prefix/bin/x86_64-pc-gnu-ghc.  So the probe invokes
;; x86_64-pc-gnu-ghc.  ghc-pkg is likewise x86_64-pc-gnu-ghc-pkg
;; (bindist Makefile update_package_db uses $(CrossCompilePrefix)ghc-pkg).
(define-public hurd-haskell-probe
  (package
    (name "hurd-haskell-probe")
    (version "0.1.0")
    (source (local-file (hurdkit-file "tests" "hurd-haskell")
                        "hurd-haskell" #:recursive? #t))
    (build-system gnu-build-system)
    (arguments
     (list #:tests? #f
           #:phases
           #~(modify-phases %standard-phases
               (delete 'configure)
               (replace 'build
                 (lambda* (#:key inputs #:allow-other-keys)
                   (invoke (search-input-file
                            inputs "bin/x86_64-pc-gnu-ghc")
                           "-threaded" "-rtsopts" "-with-rtsopts=-N"
                           "-O2" "-o" "HurdProbe"
                           "HurdProbe.hs" "probe.c")))
               (replace 'install
                 (lambda* (#:key outputs #:allow-other-keys)
                   (let ((bin (string-append (assoc-ref outputs "out")
                                             "/bin")))
                     (mkdir-p bin)
                     (install-file "HurdProbe" bin)))))))
    (native-inputs (list ghc-for-hurd))
    (supported-systems '("x86_64-linux"))
    (home-page "https://github.com/hurdkit/hurdkit-guix")
    (synopsis "Haskell threaded-runtime probe for the Hurd")
    (description "A boot-library-only Haskell program that checks the
threaded runtime facilities the goonix Haskell daemon needs on
GNU/Hurd.  Built with the cross GHC; the output is a Hurd binary.")
    (license license:gpl3+)))
