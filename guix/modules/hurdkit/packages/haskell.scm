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
;;; WORK IN PROGRESS: evaluates, not yet built.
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
  #:use-module (srfi srfi-13)
  #:use-module (hurdkit packages libc)
  #:use-module (hurdkit utils))

(define %hurd-triplet "x86_64-pc-gnu")

;; Runtime system fixes, from GHC upstream unless said otherwise (origin
;; headers in the patch files).  The compiler for the Hurd takes them, and
;; so does the one on Linux whose results the Hurd's are compared with.
(define %ghc-rts-patches
  (list (local-file (hurdkit-patch "ghc-rts-setnumcapabilities-ticker.patch"))
        ;; hurdkit-guix's own: the runtime's loops which wait for another OS
        ;; thread give up the processor.
        (local-file (hurdkit-patch "ghc-rts-waiting-loops.patch"))
        ;; "+RTS -Di" does not read an operand of a bytecode instruction as a
        ;; pointer.
        (local-file (hurdkit-patch "ghc-rts-disassembler-brk-fun.patch"))
        ;; hurdkit-guix's own: with the non-moving collector, a program does not
        ;; stand forever at its end or in rts_pause, and the children of
        ;; forkProcess have a collector as well.
        (local-file (hurdkit-patch "ghc-rts-nonmoving-exit.patch"))
        (local-file (hurdkit-patch "ghc-rts-nonmoving-start.patch"))
        (local-file (hurdkit-patch "ghc-rts-nonmoving-block.patch"))
        (local-file (hurdkit-patch "ghc-rts-nonmoving-fork.patch"))
        ;; hurdkit-guix's own: the same collector does not follow the invalid
        ;; copy of a thread that has ended.
        (local-file (hurdkit-patch "ghc-rts-nonmoving-copies.patch"))
        ;; hurdkit-guix's own: a program ends while another thread stops all
        ;; capabilities, or the ticker does to flush the event log, and a child
        ;; of forkProcess does not wait for a thread that only its parent has.
        (local-file (hurdkit-patch "ghc-rts-exit-capabilities.patch"))
        (local-file (hurdkit-patch "ghc-rts-fork-child.patch"))
        (local-file (hurdkit-patch "ghc-rts-exit-flush.patch"))))

;; Debian's three hurd-amd64 patches for GHC 9.10 (origin headers in the
;; patch files): getExecutablePath on gnu_HOST_OS, the "gnu" OS encoding,
;; and libm link order.
(define %ghc-hurd-patches
  (list (local-file (hurdkit-patch "ghc-gnu-hurd.patch"))
        (local-file (hurdkit-patch "ghc-hurd-gnu.patch"))
        (local-file (hurdkit-patch "ghc-linklm.patch"))
        ;; hurdkit-guix's own (not Debian's): the cross build's RTS
        ;; configure rejects the derived "x86_64-hurd" host string.
        (local-file (hurdkit-patch "ghc-config-sub-hurd.patch"))
        ;; hurdkit-guix's own: madvise is a stub on the Hurd, so the RTS
        ;; does not name it (the linker warned about every program).
        (local-file (hurdkit-patch "ghc-hurd-madvise-stub.patch"))
        ;; hurdkit-guix's own: the RTS ticks with a thread, as on Linux;
        ;; glibc's timer_create refuses CLOCK_MONOTONIC.
        (local-file (hurdkit-patch "ghc-hurd-pthread-ticker.patch"))
        ;; hurdkit-guix's own: Cabal builds foreign libraries on the
        ;; Hurd as on Linux.
        (local-file (hurdkit-patch "ghc-cabal-hurd-foreign-libraries.patch"))
        ;; hurdkit-guix's own: the thread id in the eventlog was 0.
        (local-file (hurdkit-patch "ghc-hurd-thread-id.patch"))
        ;; hurdkit-guix's own: mmap(MAP_FIXED) over a mapping is not atomic
        ;; on the Hurd, so commit heap memory with mprotect.
        (local-file (hurdkit-patch "ghc-hurd-commit-mprotect.patch"))
        ;; hurdkit-guix's own: select takes 256 descriptors on the Hurd, so
        ;; the non-threaded RTS waits with poll.
        (local-file (hurdkit-patch "ghc-hurd-io-wait-poll.patch"))
        ;; hurdkit-guix's own: O_RDWR is O_RDONLY|O_WRONLY on the Hurd, so read a
        ;; descriptor's mode under the access mask.
        (local-file (hurdkit-patch "ghc-hurd-fd-mode.patch"))
        ;; hurdkit-guix's own: assembly without .note.GNU-stack gave every
        ;; program an executable stack.
        (local-file (hurdkit-patch "ghc-hurd-noexecstack.patch"))
        ;; hurdkit-guix's own: getExecutablePath names the file, as on Linux,
        ;; not the path exec was given.
        (local-file (hurdkit-patch "ghc-hurd-executable-path.patch"))
        ;; hurdkit-guix's own: a compiler which runs on the Hurd passes
        ;; -rdynamic to the linker.
        (local-file (hurdkit-patch "ghc-hurd-rdynamic.patch"))
        ;; hurdkit-guix's own: the runtime's linker finds atexit, which glibc
        ;; does not export from its shared object.
        (local-file (hurdkit-patch "ghc-hurd-linker-atexit.patch"))
        ;; hurdkit-guix's own: on the Hurd the runtime's yield also lets a
        ;; thread of worse priority run.
        (local-file (hurdkit-patch "ghc-hurd-yield.patch"))
        ;; hurdkit-guix's own: the I/O manager's poll part, which the Hurd
        ;; uses, serves every ready descriptor and ends waits for bad ones.
        (local-file (hurdkit-patch "ghc-hurd-event-poll.patch"))))

;; The cross toolchain for the target: programs named x86_64-pc-gnu-gcc,
;; -ld, -ar, -nm, ... on PATH in the build.  Its libc is Hurdkit's glibc,
;; the one the guests run.
(define %hurd-cross-binutils (cross-binutils %hurd-triplet))
(define %hurd-cross-gcc gcc-hurdkit-cross)
(define %hurd-cross-libc glibc-hurdkit-cross)

;; Target libraries (rts, ghc-bignum and base are TARGET libraries of a
;; cross GHC): Hurd builds of gmp, libffi and ncurses on the same libc,
;; following
;; nixpkgs' cross GHC (common-hadrian.nix: targetLibs from
;; targetPackages; --with-ffi-*/--with-curses-* name the target
;; builds; --with-gmp-* names the Hurd gmp too, so the installed
;; ghc-bignum package conf carries the target libgmp dir itself:
;; FP_GMP only substitutes the flags into the target configure and
;; no host-side test links gmp).  These are store paths for gexp
;; splicing and for the CROSS_* search paths in the phases below,
;; not inputs
;; of this native package: as inputs their lib/include dirs would
;; land in the host gcc's LIBRARY_PATH/C_INCLUDE_PATH (set-paths runs
;; over `inputs', and for a native package the cross toolchain IS an
;; input) - as inputs they leak Hurd dirs into the host gcc's
;; search paths (a host link then sees libc.so.0.3 beside a Linux
;; libgmp needing libc.so.6).  Their derivations appear in
;; `guix gc --references' of this package's .drv.
(define %hurd-gmp
  (with-parameters ((%current-target-system %hurd-triplet))
    (hurdkit-target-variant gmp)))
(define %hurd-libffi
  (with-parameters ((%current-target-system %hurd-triplet))
    (hurdkit-target-variant libffi)))
(define %hurd-ncurses
  (with-parameters ((%current-target-system %hurd-triplet))
    (hurdkit-target-variant ncurses)))

;; goonix's GHC with the runtime system fixes of ghc-for-hurd, for Linux.
;; Its own test suite is left to goonix's package.
(define-public ghc-with-rts-fixes
  (package
    (inherit ghc-9.10)
    (name "ghc-with-rts-fixes")
    (source
     (origin
       (inherit (package-source ghc-9.10))
       (patches (append (origin-patches (package-source ghc-9.10))
                        %ghc-rts-patches))))
    (arguments
     (substitute-keyword-arguments (package-arguments ghc-9.10)
       ((#:tests? _ #t) #f)))))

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
                        %ghc-rts-patches
                        %ghc-hurd-patches))))
    ;; A native x86_64-linux package (built with no --target).  The
    ;; inherited supported-systems of ghc-9.10 lists linux only.
    (supported-systems '("x86_64-linux"))
    (arguments
     (substitute-keyword-arguments (package-arguments ghc-9.10)
       ;; Configure as a cross compiler: --target only, no --host (gnu-
       ;; build-system adds --host itself only under a Guix --target,
       ;; which this package must not use).  The --with-ffi-*,
       ;; --with-curses-* and --with-gmp-* flags name the TARGET
       ;; (Hurd) builds, so the installed compiler's own package confs
       ;; carry the target library dirs and consumers need nothing in
       ;; their environment.  Naming host libraries here would be
       ;; wrong for a cross GHC: rts/ghc-bignum/base are target
       ;; libraries.  The gmp flags are safe for configure's host-side
       ;; ghc-toolchain test: m4/fp_gmp.m4 only records them
       ;; (AC_SUBST into hadrian cfg/system.config for ghc-bignum's
       ;; target configure) and configure.ac runs no gmp link test
       ;; (FP_GMP at configure.ac:330 is the only consumption).
       ;; Bignum backend: GMP (the default), not native.  Note the
       ;; direction of the classic failure here: a Linux libgmp
       ;; needing libc.so.6 pulled INTO a link that already had
       ;; Hurd libc.so.0.3 from LIBRARY_PATH (the cross libc input's
       ;; search paths, set by set-paths over all inputs).  The
       ;; phases below scrub the host paths and move Hurd dirs to
       ;; CROSS_* only.
       ((#:configure-flags flags)
        #~(append (list (string-append "--target=" #$%hurd-triplet)
                        (string-append "--with-ffi-includes="
                                       #+(file-append %hurd-libffi
                                                      "/include"))
                        (string-append "--with-ffi-libraries="
                                       #+(file-append %hurd-libffi
                                                      "/lib"))
                        (string-append "--with-curses-includes="
                                       #+(file-append %hurd-ncurses
                                                      "/include"))
                        (string-append "--with-curses-libraries="
                                       #+(file-append %hurd-ncurses
                                                      "/lib"))
                        (string-append "--with-gmp-includes="
                                       #+(file-append %hurd-gmp
                                                      "/include"))
                        (string-append "--with-gmp-libraries="
                                       #+(file-append %hurd-gmp
                                                      "/lib")))
                  ;; Drop the INHERITED --with-gmp-*, --with-ffi-* and
                  ;; --with-curses-* flags entirely: merely prepending
                  ;; target pairs leaves the host pairs in force -
                  ;; autoconf takes the last occurrence - and configure
                  ;; then tests the host libffi with the cross
                  ;; compiler.  Mine are the only ones that remain.
                  (filter (lambda (flag)
                            (not (or (string-prefix?
                                      "--with-gmp-libraries=" flag)
                                     (string-prefix?
                                      "--with-gmp-includes=" flag)
                                     (string-prefix?
                                      "--with-ffi-libraries=" flag)
                                     (string-prefix?
                                      "--with-ffi-includes=" flag)
                                     (string-prefix?
                                      "--with-curses-libraries=" flag)
                                     (string-prefix?
                                      "--with-curses-includes=" flag)
                                     (string=? "--with-system-libffi"
                                               flag))))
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
            ;; The inherited phase points every shell at the build
            ;; machine's Bash.  Keep it for Hadrian and the testsuite,
            ;; but let target libraries use the guest's /bin/sh.
            (add-after 'fix-/bin/sh-references 'restore-target-shell
              (lambda* (#:key inputs #:allow-other-keys)
                (let ((build-shell
                       ((@ (ice-9 regex) regexp-quote)
                        (search-input-file inputs "/bin/sh"))))
                  (substitute* '("libraries/process/System/Process/Posix.hs"
                                 "libraries/unix/cbits/execvpe.c")
                    ((build-shell) "/bin/sh")))))
            ;; Search-path hygiene: set-paths has
            ;; put every input's lib/include into LIBRARY_PATH and
            ;; C_INCLUDE_PATH; for this native package the cross libc
            ;; and cross gcc are inputs, so Hurd dirs sit in the HOST
            ;; gcc's paths.  Scrub: host variables keep only entries
            ;; that are not under the cross/Hurd store paths, and the
            ;; Hurd dirs (cross libc, Hurd/Mach headers via the cross
            ;; libc, Hurd gmp/libffi/ncurses) go only into
            ;; CROSS_LIBRARY_PATH / CROSS_C_INCLUDE_PATH, which only
            ;; x86_64-pc-gnu-gcc reads.  Print all six: this is the
            ;; record of which variable carried what.
            (add-before 'configure 'scrub-search-paths
              (lambda* (#:key #:allow-other-keys)
                ;; Hurd-side test: an entry is
                ;; Hurd-side when its store item name contains
                ;; "-cross-x86_64-pc-gnu" or "-hurdkit-cross-" - that
                ;; covers the cross libc AND its propagated inputs (Hurd,
                ;; Mach and core headers), whose dirs set-paths also put
                ;; in the host paths.
                ;; (search-input-directory is NOT an input-name
                ;; lookup; it searches inputs for a subdirectory of
                ;; that name and raises when absent - the spliced
                ;; package below is the correct way to name it.)
                (define (split-path var)
                  (filter (lambda (s) (not (string-null? s)))
                          (string-split (or (getenv var) "") #\:)))
                (define (toolchain-dir? dir)
                  ;; The cross toolchain packages' OWN directories
                  ;; (the cross gcc's include/c++ among them) are
                  ;; neither host dirs nor target-library dirs: the
                  ;; cross gcc already carries its own paths, and
                  ;; sweeping them into CROSS_C_INCLUDE_PATH makes a
                  ;; C compile find <stdatomic.h> under include/c++/
                  ;; (then dying on bits/c++config.h) instead of in
                  ;; gcc's fixed headers.  Scrub them out of the host
                  ;; variables and do not add them to CROSS_*.
                  (or (string-prefix? #+(file-append %hurd-cross-gcc
                                                      "")
                                      dir)
                      (string-prefix?
                       #+(file-append %hurd-cross-binutils "")
                       dir)))
                (define (hurd-side? dir)
                  (and (or (string-contains dir (string-append "-cross-"
                                                               #$%hurd-triplet))
                           (string-contains dir "-hurdkit-cross-"))
                       (not (toolchain-dir? dir))))
                (define (print-paths tag)
                  (for-each (lambda (var)
                              (format #t "SEARCHPATH-~a ~a=~a~%"
                                      tag var (or (getenv var) "")))
                            '("LIBRARY_PATH" "C_INCLUDE_PATH"
                              "CPLUS_INCLUDE_PATH" "CPATH"
                              "CROSS_LIBRARY_PATH"
                              "CROSS_C_INCLUDE_PATH")))
                (print-paths "before")
                (define hurd-lib-entries
                  (append (filter hurd-side?
                                  (split-path "LIBRARY_PATH"))
                          (filter hurd-side?
                                  (split-path "CROSS_LIBRARY_PATH"))
                          (list #+(file-append %hurd-cross-libc "/lib")
                                #+(file-append %hurd-gmp "/lib")
                                #+(file-append %hurd-libffi "/lib")
                                #+(file-append %hurd-ncurses "/lib"))))
                (define hurd-inc-entries
                  (append (append (filter hurd-side?
                                          (split-path "C_INCLUDE_PATH"))
                                  (filter hurd-side?
                                          (split-path
                                           "CPLUS_INCLUDE_PATH"))
                                  (filter hurd-side?
                                          (split-path "CPATH")))
                          (filter hurd-side?
                                  (split-path "CROSS_C_INCLUDE_PATH"))
                          (list #+(file-append %hurd-cross-libc
                                               "/include")
                                #+(file-append %hurd-gmp "/include")
                                #+(file-append %hurd-libffi "/include")
                                #+(file-append %hurd-ncurses
                                               "/include"))))
                (define (dedupe ls)
                  ;; Plain Guile recursion, not SRFI-1 fold-right:
                  ;; ghc-9.10 keeps gnu-build-system's default
                  ;; #:modules ((guix build gnu-build-system)
                  ;; (guix build utils)), without (srfi srfi-1).
                  (let loop ((xs ls) (seen '()) (out '()))
                    (cond
                     ((null? xs) (reverse out))
                     ((member (car xs) seen)
                      (loop (cdr xs) seen out))
                     (else (loop (cdr xs)
                                 (cons (car xs) seen)
                                 (cons (car xs) out))))))
                (define (host-only var)
                  ;; Host variables keep neither Hurd-side entries
                  ;; nor the cross toolchain's own directories.
                  (setenv var (string-join
                               (filter (lambda (d)
                                         (not (or (hurd-side? d)
                                                  (toolchain-dir? d))))
                                       (split-path var))
                               ":")))
                (host-only "LIBRARY_PATH")
                (host-only "C_INCLUDE_PATH")
                (host-only "CPLUS_INCLUDE_PATH")
                (host-only "CPATH")
                (setenv "CROSS_LIBRARY_PATH"
                        (string-join (dedupe hurd-lib-entries) ":"))
                (setenv "CROSS_C_INCLUDE_PATH"
                        (string-join (dedupe hurd-inc-entries) ":"))
                (print-paths "after")))
            ;; Prove the target libraries resolve BEFORE the long
            ;; hadrian build.  Three-line C program, linked with the
            ;; cross gcc against the Hurd gmp/ffi/ncurses through
            ;; CROSS_* only; NEEDED must list libc.so.0.3 (Hurd
            ;; libc) and no libc.so.6 (Linux libc - the wrong-library
            ;; leak signature).  Two compile probes pin the include
            ;; search paths: a C file including <stdatomic.h> (must
            ;; find gcc's fixed header, not libstdc++'s under
            ;; include/c++/ - putting the cross gcc's own include
            ;; dir on CROSS_C_INCLUDE_PATH breaks exactly this),
            ;; and a C++ file including <atomic> (must find
            ;; libstdc++ through the cross g++'s built-in
            ;; gxx-include-dir).  Fails the build in seconds.
            (add-after 'scrub-search-paths 'target-link-check
              (lambda* (#:key inputs #:allow-other-keys)
                (define (program name)
                  (search-input-file inputs
                                     (string-append "bin/" #$%hurd-triplet
                                                    "-" name)))
                (call-with-output-file "tl-main.c"
                  (lambda (p)
                    (display "#include <gmp.h>\n" p)
                    (display "int main(void){return (int)mpz_sizeinbase(0,2);}\n" p)))
                (call-with-output-file "tl-atomic.c"
                  (lambda (p)
                    (display "#include <stdatomic.h>\n" p)
                    (display "int main(void){atomic_int x; return (int)x;}\n" p)))
                (call-with-output-file "tl-atomic.cc"
                  (lambda (p)
                    (display "#include <atomic>\n" p)
                    (display "int main(){std::atomic<int> x; return x.load();}\n" p)))
                (invoke (program "gcc") "-c" "tl-atomic.c"
                        "-o" "tl-atomic-c.o")
                (format #t "TARGETLINK C stdatomic.h OK~%")
                (invoke (program "g++") "-c" "tl-atomic.cc"
                        "-o" "tl-atomic-cpp.o")
                (format #t "TARGETLINK C++ atomic OK~%")
                (invoke (program "gcc") "-o" "tl-probe" "tl-main.c"
                        "-lgmp" "-lffi" "-lncurses")
                ;; NOTE: (with-output-to-string (invoke ...)) captures
                ;; NOTHING - invoke's child writes to fd 1 (the build
                ;; log), not to Guile's string port; system* only
                ;; passes the current port to the child when it is a
                ;; FILE port.  Let the shell do it: tee puts the
                ;; readelf output in the log AND in tl-needed.txt,
                ;; sed prefixes the TARGETLINK lines, grep -q decides.
                ;; sh/tee/sed/grep come from the build's
                ;; coreutils/grep inputs.
                (invoke "sh" "-c"
                        (string-append (program "readelf")
                                       " -d tl-probe"
                                       " | tee tl-needed.txt"
                                       " | sed 's/^/TARGETLINK /'"))
                (unless (zero? (system* "grep" "-q"
                                        "libc\\.so\\.0\\.3"
                                        "tl-needed.txt"))
                  (error "target-link-check: libc.so.0.3 not in NEEDED"))
                (when (zero? (system* "grep" "-q"
                                      "libc\\.so\\.6"
                                      "tl-needed.txt"))
                  (error "target-link-check: libc.so.6 in NEEDED (Linux libc leak)"))))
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
            ;; which installs that bindist.  Threaded RTS ways stay on
            ;; for the target; hpc/haddock/iserv/runGhc are excluded
            ;; from stage1Packages when cross-compiling.
            ;;
            ;; Flavour: hadrian's default one, which a GHC on Linux is
            ;; built with as well, so that the libraries for the target get
            ;; the same optimization and the same cost centres.  "quick"
            ;; compiles them with -O instead of -O2 and has no profiling
            ;; way.  "+profiled_ghc" adds that way, but gives every function
            ;; which a library exports a cost centre of its own, and these
            ;; turn up in the profile and the call stacks of every program.
            ;; "quick-cross" adds -fllvm; the native code generator supports
            ;; x86_64 whatever the OS, and it is the backend Debian's
            ;; hurd-amd64 ghc uses.
            ;; +no_dynamic_ghc: the programs of a cross compiler are for the
            ;; build machine, and need no dynamic libraries there.
            (replace 'build
              (lambda* (#:key (parallel-build? #f) (make-flags '())
                       #:allow-other-keys)
                (apply invoke "_build/bin/hadrian"
                       `("--flavour=default+no_dynamic_ghc"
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
                (format #t "test suite not run (cross compiler)~%")))
            ;; Install: do NOT use hadrian's "install" rule.  It runs
            ;; the bindist's configure with only --prefix; with no
            ;; aliases given, FPTOOLS_SET_PLATFORMS_VARS overrides
            ;; build/host/target from the bootstrap platform and
            ;; autoconf canonicalizes all three to the build machine,
            ;; so configure tries to RUN the cross-compiled conftest
            ;; ("cannot run C compiled programs").  Following
            ;; nixpkgs' cross GHC: run binary-dist-dir (the build
            ;; phase), then run the bindist configure ourselves with
            ;; the SAME flags as the main configure - --target only,
            ;; no --host.  The stage-1 compiler runs on Linux and
            ;; targets the Hurd, so --host=<triplet> would tell the
            ;; bindist configure the installed ghc runs on the Hurd
            ;; (host == target: empty cross prefix, NotCrossCompiling,
            ;; unprefixed binary names the bindist does not hold).
            ;; With --target only, host != target in the bindist
            ;; configure's CrossCompiling test, cross_compiling=yes
            ;; is set, and autoconf does not run conftests - as in
            ;; the main configure with the same CC.  The cross
            ;; toolchain is already in CC/CXX/LD/... from
            ;; set-target-programs, and CROSS_* from
            ;; scrub-search-paths.  Then make install, and print what
            ;; the installed settings name for the C compiler, ld
            ;; and ar.  The inherited remove-unnecessary-references
            ;; phase after install still applies.
            (replace 'install
              (lambda* (#:key inputs outputs #:allow-other-keys)
                (define bindist
                  (string-append "_build/bindist/ghc-9.10.2-"
                                 #$%hurd-triplet))
                (define (tool name)
                  (search-input-file
                   inputs
                   (string-append "bin/" #$%hurd-triplet "-" name)))
                (with-directory-excursion bindist
                  ;; Absolute tool paths, and --disable-distro-toolchain:
                  ;; the bindist configure defaults EnableDistroToolchain
                  ;; to hadrian's substituted value, under which
                  ;; fp_settings.m4 records only the BASENAME of each
                  ;; tool ("C compiler command" = "x86_64-pc-gnu-gcc"),
                  ;; so the installed compiler cannot find its tools
                  ;; without them on PATH.  With the distro toolchain
                  ;; disabled the settings keep the full paths (CC from
                  ;; the argument, AR via FP_PROG_AR/$AR, ...).  The
                  ;; absolute paths reference the cross toolchain in
                  ;; the store closure - intended: Guix scans for
                  ;; references, so ghc-for-hurd keeps its cross gcc
                  ;; and binutils alive for every consumer.
                  (invoke "sh" "configure"
                          (string-append "--prefix="
                                         (assoc-ref outputs "out"))
                          (string-append "--target="
                                         #$%hurd-triplet)
                          "--disable-distro-toolchain"
                          (string-append "CC=" (tool "gcc"))
                          (string-append "CXX=" (tool "g++"))
                          (string-append "LD=" (tool "ld"))
                          (string-append "AR=" (tool "ar"))
                          (string-append "RANLIB=" (tool "ranlib"))
                          (string-append "NM=" (tool "nm")))
                  (invoke "make" "install"))
                ;; Belt and braces: any tool the configure still
                ;; recorded by bare triplet-prefixed name (in the
                ;; settings file or the installed target files) is
                ;; rewritten to its absolute store path.
                (let ((out (assoc-ref outputs "out"))
                      (bare-pattern
                       (string-append (string (integer->char 34))
                                      #$%hurd-triplet
                                      "-(gcc|g\\+\\+|ld|ar|ranlib|nm|strip)"
                                      (string (integer->char 34)))))
                  (for-each
                   (lambda (file)
                     (substitute* file
                       ((bare-pattern _ prog)
                        (string-append (string (integer->char 34))
                                       (tool prog)
                                       (string (integer->char 34))))))
                   (append (find-files out "^settings$")
                           (find-files out "\\.target$"))))))
            ;; Replace the inherited remove-unnecessary-references
            ;; phase except its settings basenaming (see the
            ;; settings check below).
            (replace 'remove-unnecessary-references
              (lambda* (#:key outputs #:allow-other-keys)
                (let ((doc (assoc-ref outputs "doc"))
                      (out (assoc-ref outputs "out")))
                  (with-fluids ((%default-port-encoding #f))
                    (for-each (lambda (config-file)
                                (substitute* config-file
                                  (("^haddock-html: .*") "\n")
                                  (((format #f "^haddock-interfaces: ~a" doc))
                                   (string-append "haddock-interfaces: " out))))
                              (find-files (string-append out "/lib") ".conf")))
                  (for-each (lambda (haddock-file)
                              (let* ((subdir (string-drop haddock-file (string-length doc)))
                                     (new    (string-append out subdir)))
                                (mkdir-p (dirname new))
                                (rename-file haddock-file new)))
                            (find-files doc "\\.haddock$")))))
            ;; The settings check, as the last word: it runs after
            ;; strip, on the files as they will be stored, so no
            ;; later phase can undo what it verified.
            (add-after 'strip 'check-settings-tools
              (lambda* (#:key outputs #:allow-other-keys)
                (let ((out (assoc-ref outputs "out")))
                  ;; The check: the eight target-toolchain command
                  ;; entries in the settings file must each be
                  ;; present and name an absolute path to an existing
                  ;; file.  This fails the phase if the installed
                  ;; compiler would need its tools on PATH.  Plain
                  ;; Guile only (no regex/read-line modules in the
                  ;; builder's default imports): split the file into
                  ;; lines, take each entry's VALUE (the last quoted
                  ;; span on the line - the first quoted span is the
                  ;; entry's name).
                  (define (file-lines path)
                    (call-with-input-file path
                      (lambda (p)
                        (let loop ((chars '()) (lines '()))
                          (let ((c (read-char p)))
                            (cond
                             ((eof-object? c)
                              (reverse (if (null? chars)
                                           lines
                                           (cons (list->string
                                                  (reverse chars))
                                                 lines))))
                             ((char=? c #\newline)
                              (loop '() (cons (list->string
                                               (reverse chars))
                                              lines)))
                             (else (loop (cons c chars) lines))))))))
                  (define (find-line pred lines)
                    ;; find(3) is SRFI-1, not in the builder's
                    ;; default imports: plain recursion.
                    (cond
                     ((null? lines) #f)
                     ((pred (car lines)) (car lines))
                     (else (find-line pred (cdr lines)))))
                  (define (settings-value line)
                    ;; The last quoted span on the line: its closing
                    ;; quote is the last quote; its opening quote is
                    ;; the previous quote before it.
                    (let ((q-end (string-index-right
                                  line (integer->char 34))))
                      (and q-end
                           (let ((q-start (string-index-right
                                           (substring line 0 q-end)
                                           (integer->char 34))))
                             (and q-start
                                  (substring line (+ q-start 1)
                                             q-end))))))
                  ;; The entries checked by name.  Every other
                  ;; "... command" entry in a 9.10 settings file is
                  ;; an explicit exception, for one of these reasons:
                  ;;   JavaScript CPP command "" - JS backend only,
                  ;;     unused here;
                  ;;   otool / install_name_tool commands - Darwin only;
                  ;;   windres command "/bin/false" - Windows only,
                  ;;     and /bin/false does not exist in the build
                  ;;     chroot;
                  ;;   LLVM llc/opt/as commands - only used with -fllvm,
                  ;;     which this build does not use;
                  ;;   unlit command - checked separately below
                  ;;     ($topdir-relative, see the unlit check).
                  (define required-commands
                    '("C compiler command"
                      "C++ compiler command"
                      "CPP command"
                      "Haskell CPP command"
                      "C-- CPP command"
                      "Merge objects command"
                      "ar command"
                      "ranlib command"))
                  (define (check-settings file)
                    (format #t "SETTINGS-FILE ~a~%" file)
                    (let ((lines (file-lines file))
                          (topdir (dirname file)))
                      (for-each
                       (lambda (name)
                         (let* ((entry (find-line (lambda (line)
                                                 (string-contains line
                                                                  (string-append (string (integer->char 34))
                                                                                 name
                                                                                 (string (integer->char 34)))))
                                               lines))
                                (value (and entry (settings-value entry))))
                           (format #t "SETTINGS ~a = ~a~%" name value)
                           (unless (and value
                                        (string-prefix? "/" value)
                                        (file-exists? value))
                             (error "settings entry ~a is not an absolute existing path: ~s in ~a"
                                    name value file))))
                       required-commands)
                      ;; unlit: "$topdir/../bin/<triplet>-unlit" with
                      ;; $topdir = the settings file's directory
                      ;; (lib/<triplet>-ghc-<version>/lib), so check
                      ;; that relative path resolves to a real file.
                      (let* ((entry (find-line (lambda (line)
                                            (string-contains
                                             line "\"unlit command\""))
                                          lines))
                             (value (and entry (settings-value entry)))
                             (resolved
                              (and value
                                   (string-prefix? "$topdir/" value)
                                   (string-append
                                    topdir)
                                   (string-append
                                    topdir "/../bin/"
                                    (substring value
                                               (string-length
                                                "$topdir/../bin/"))))))
                        (format #t "SETTINGS unlit command = ~a (~a)~%"
                                value resolved)
                        (unless (and resolved (file-exists? resolved))
                          (error "settings unlit does not resolve: ~s in ~a"
                                 value file)))))
                  ;; Target library dirs in the installed package
                  ;; confs.  ghc-bignum's conf must name a directory
                  ;; holding the target libgmp (extra-libraries: gmp
                  ;; links against it; an empty library-dirs is the
                  ;; "cannot find -lgmp" failure consumers hit).  rts's
                  ;; conf gets the same check for libffi, but only
                  ;; when its extra-libraries names ffi (the cross
                  ;; rts conf does not).  Both confs live beside the
                  ;; settings file in package.conf.d/; ${pkgroot}
                  ;; resolves to that directory's parent.
                  (define (split-space s)
                    ;; Split on spaces/tabs, dropping empties.  Plain
                    ;; Guile: string-split/string-join are not in the
                    ;; builder's default imports.
                    (define (go i acc cur)
                      (cond
                       ((>= i (string-length s))
                        (let ((acc2 (if (null? cur)
                                        acc
                                        (cons (list->string
                                               (reverse cur))
                                              acc))))
                          (reverse acc2)))
                       ((or (char=? (string-ref s i) #\space)
                            (char=? (string-ref s i) #\tab))
                        (go (+ i 1)
                            (if (null? cur)
                                acc
                                (cons (list->string (reverse cur))
                                      acc))
                            '()))
                       (else (go (+ i 1) acc
                                 (cons (string-ref s i) cur)))))
                    (go 0 '() '()))
                  (define (list-any? pred ls)
                    (cond ((null? ls) #f)
                          ((pred (car ls)) #t)
                          (else (list-any? pred (cdr ls)))))
                  (define (conf-value lines key)
                    ;; Tokens of a conf field "key: v1 v2 ..." which
                    ;; may wrap onto indented continuation lines.
                    (define (cont ls)
                      (cond
                       ((null? ls) '())
                       ((and (> (string-length (car ls)) 0)
                             (char=? (string-ref (car ls) 0)
                                     #\space))
                        (append (split-space (car ls))
                                (cont (cdr ls))))
                       (else '())))
                    (define (go ls)
                      (cond
                       ((null? ls) '())
                       ((string-prefix? (string-append key ":")
                                        (car ls))
                        (append (split-space
                                 (substring (car ls)
                                            (+ (string-length key) 1)))
                                (cont (cdr ls))))
                       (else (go (cdr ls)))))
                    (go lines))
                  (define (check-libdir conf-file
                                        package library extra-name)
                    ;; The dir check applies only when the conf's
                    ;; extra-libraries actually names the library:
                    ;; the cross rts conf has no ffi entry at all
                    ;; (settings "Use LibFFI" is NO), and demanding a
                    ;; libffi dir there would fail a correct build.
                    ;; ghc-bignum names gmp, so its library-dirs must
                    ;; hold libgmp - the empty-dirs failure consumers
                    ;; hit as "cannot find -lgmp".
                    (let* ((dir (dirname conf-file))
                          (lines (file-lines conf-file))
                          (extras (conf-value lines "extra-libraries"))
                          (dirs (conf-value lines "library-dirs"))
                          (resolved
                           (map (lambda (d)
                                  (if (string-prefix? "${pkgroot}"
                                                      d)
                                      (string-append
                                       (dirname dir)
                                       (substring d
                                                  (string-length
                                                   "${pkgroot}")))
                                      d))
                                dirs)))
                      (format #t "CONFD ~a extra-libraries = ~s library-dirs = ~s~%"
                              package extras resolved)
                      (when (list-any? (lambda (e)
                                         (string-ci=? e extra-name))
                                       extras)
                        (unless (and (pair? resolved)
                                     (list-any? (lambda (d)
                                                  (and (file-exists? d)
                                                       (pair?
                                                        (find-files d
                                                                    (string-append
                                                                     "^"
                                                                     library)))))
                                                resolved))
                          (error "~a conf library-dirs names no existing dir holding ~a: ~s in ~a"
                                 package library resolved conf-file)))))
                  (for-each check-settings
                            (find-files out "^settings$"))
                  (for-each (lambda (conf)
                              (check-libdir conf "ghc-bignum"
                                            "libgmp" "gmp"))
                            (find-files out
                                        "^ghc-bignum-.*\\.conf$"))
                  (for-each (lambda (conf)
                              (check-libdir conf "rts"
                                            "libffi" "ffi"))
                            (find-files out "^rts-.*\\.conf$"))
                  ;; The profiling way of the target's libraries and
                  ;; run-time systems: without these files a program
                  ;; cannot be linked with -prof.
                  (for-each
                   (lambda (pattern)
                     (let ((found (find-files out pattern)))
                       (format #t "PROFILING ~a: ~a file(s)~%"
                               pattern (length found))
                       (when (null? found)
                         (error "no installed file matches" pattern))))
                   '("^libHSbase-[^_]*_p\\.a$"
                     "^libHSrts-[^_]*_p\\.a$"
                     "^libHSrts-[^_]*_thr_p\\.a$")))))
            ;; A program linked by the installed compiler has a stack which is
            ;; not executable, and the linker has nothing to say about the
            ;; runtime.
            (add-after 'check-settings-tools 'check-linked-program
              (lambda* (#:key inputs outputs #:allow-other-keys)
                (define ghc
                  (string-append (assoc-ref outputs "out") "/bin/"
                                 #$%hurd-triplet "-ghc"))
                (define readelf
                  (search-input-file
                   inputs (string-append "bin/" #$%hurd-triplet "-readelf")))
                (call-with-output-file "hello.hs"
                  (lambda (p)
                    (display "main :: IO ()\nmain = putStrLn \"hello\"\n" p)))
                (for-each
                 (lambda (way)
                   (invoke "sh" "-c"
                           (string-append
                            ghc " " way " -fforce-recomp -o hello hello.hs"
                            " > link.log 2>&1; status=$?; cat link.log;"
                            " exit $status"))
                   (when (zero? (system* "grep" "-E" "madvise|GNU-stack"
                                         "link.log"))
                     (error "the linker complains about the runtime" way))
                   (invoke "sh" "-c"
                           (string-append readelf " -lW hello > headers.log"))
                   (unless (zero? (system* "grep" "-E" "GNU_STACK.* RW +0x"
                                           "headers.log"))
                     (error "the program's stack is executable" way)))
                 (list "" "-threaded"))))))))

    ;; Host libraries of the stage-1 compiler itself (native, as in
    ;; ghc-9.10): bash-minimal, gmp, ncurses, libffi.  The Hurd builds
    ;; above are NOT inputs of this package: they are reached through
    ;; gexp splices (configure flags, CROSS_* paths), so their dirs
    ;; never enter this build's host search paths (see
    ;; scrub-search-paths).
    (inputs (list bash-minimal gmp ncurses libffi))
    ;; Target libraries are NOT propagated.  Propagation would put
    ;; the Hurd lib dirs into every consumer's LIBRARY_PATH, which
    ;; only the host gcc reads (the cross gcc reads
    ;; CROSS_LIBRARY_PATH, defined only for consumers carrying the
    ;; cross gcc as an input) - and it puts Hurd and Linux libraries
    ;; on one host search path, the mixed-libc hazard the scrub
    ;; exists to prevent.  Instead the installed compiler names its
    ;; target libraries itself: --with-gmp-* feeds ghc-bignum's
    ;; package conf (see the configure flags), and libffi/ncurses
    ;; come via --with-ffi-*/--with-curses-*.  The settings check
    ;; phase verifies the confs name existing dirs.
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
                 (lambda* (#:key inputs native-inputs
                           #:allow-other-keys)
                   ;; In a cross (OS image) build gnu-build-system
                   ;; passes the host tools as native-inputs and
                   ;; inputs holds only target inputs; in a native
                   ;; build native-inputs is #f and inputs holds
                   ;; everything.  The compiler is a native-input.
                   (invoke (search-input-file
                            (or native-inputs inputs)
                            "bin/x86_64-pc-gnu-ghc")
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

;; Cross-compile one C file with the Hurd cross gcc.  The Mach
;; headers (mach/mach_types.h) live in the cross libc's propagated
;; hurd-core-headers, found through the inputs.
(define (hurd-cross-c-program name source-file)
  (package
    (name name)
    (version "0.1")
    (source (local-file source-file (string-append name ".c")))
    (build-system gnu-build-system)
    (arguments
     (list #:tests? #f
           #:phases
           #~(modify-phases %standard-phases
               (delete 'configure)
               (replace 'build
                 (lambda* (#:key inputs native-inputs
                           #:allow-other-keys)
                   (let* ((gcc (search-input-file
                                (or native-inputs inputs)
                                "bin/x86_64-pc-gnu-gcc"))
                          (mach-types (search-input-file
                                       (or native-inputs inputs)
                                       "include/mach/mach_types.h"))
                          (minc (dirname (dirname mach-types))))
                     (invoke gcc "-O2" "-Wall" "-Wextra"
                             (string-append "-I" minc)
                             "-o" #$name
                             (string-append #$name ".c")
                             "-lmachuser" "-lhurduser"))))
               (replace 'install
                 (lambda* (#:key outputs #:allow-other-keys)
                   (let ((bin (string-append (assoc-ref outputs "out")
                                             "/bin")))
                     (mkdir-p bin)
                     (install-file #$name bin)))))))
    (native-inputs (list %hurd-cross-gcc %hurd-cross-libc))
    (supported-systems '("x86_64-linux"))
    (home-page "https://github.com/hurdkit/hurdkit-guix")
    (synopsis (string-append "Hurd cross-compiled program: " name))
    (description "See the source file for what this program does.
Built with the cross gcc; the output is a Hurd binary.")
    (license license:gpl3+)))

;; Raises the Mach per-task VM size limit, then execs its
;; arguments.  The goonix Haskell daemon runs through this on
;; the Hurd: GNU Mach caps a task's committed address space at
;; the physical memory size, and the GHC runtime's heap
;; reservation plus thread stacks exceed that on a small guest.
;; The exec'd program keeps the default RLIMIT_AS on the Hurd
;; (see the launcher's header comment).
(define-public vm-limit-launcher
  (hurd-cross-c-program
   "vm-limit-launcher"
   (hurdkit-file "guix" "compat" "vm-limit-launcher.c")))

;; Prints the Mach size limit and RLIMIT_AS, then tries to
;; reserve 3 GiB (more than a small guest's RAM).
(define-public hurd-vm-limits-check
  (hurd-cross-c-program
   "hurd-vm-limits-check"
   (hurdkit-file "tests" "hurd-haskell" "limits-check.c")))
