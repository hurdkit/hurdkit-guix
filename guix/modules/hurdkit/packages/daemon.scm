;;; The goonix Haskell daemon for the Hurd guests, cross-built with
;;; ghc-for-hurd from the same goonix source the guest's `guix' package
;;; is built from (guix/goonix.scm), and the guest `guix' package with
;;; that daemon in place of the C++ one (kept alongside as the fallback).
(define-module (hurdkit packages daemon)
  #:declarative? #f
  #:use-module (gnu packages)
  #:use-module (gnu packages backup)
  #:use-module (gnu packages compression)
  #:use-module (gnu packages gnupg)
  #:use-module (gnu packages guile)
  #:use-module (gnu packages sqlite)
  #:use-module (guix build-system gnu)
  #:use-module (guix build-system trivial)
  #:use-module (guix gexp)
  #:use-module ((guix licenses) #:prefix license:)
  #:use-module (guix packages)
  #:use-module (guix utils)
  #:use-module (hurdkit packages haskell)
  #:use-module (hurdkit packages libc)
  #:use-module (hurdkit utils))
;;; Code:

;; The guest's `guix' package (guix/goonix.scm): its source is the pinned
;; goonix tree the daemon is built from, and its `guix' program is the one
;; the daemon spawns for builtins.
(define %goonix
  (load (hurdkit-file "guix" "goonix.scm")))

(define %gnu-triplet "x86_64-pc-gnu")

;; Guix's name of the system the daemon runs on: the value the configure
;; script's --with-system would give (x86_64-gnu), not the GNU triplet.
;; The daemon's generated Config.systemType takes this name; the
;; derivation field #:system it is compared with uses it.
(define %hurd-system "x86_64-gnu")

;; Target (Hurd) builds of the daemon's C libraries, following
;; ghc-for-hurd's target libraries: store paths for gexp splicing into
;; the cross compiler's flags, not inputs of this native package (as
;; inputs they would be built for the host system, and their dirs would
;; land in the host compiler's search paths).
(define-syntax-rule (define-hurd-library name library)
  ;; LIBRARY built for the Hurd on the libc of ghc-for-hurd's toolchain.
  (define name
    (with-parameters ((%current-target-system %gnu-triplet))
      (hurdkit-target-variant library))))
(define-hurd-library %hurd-libgcrypt libgcrypt)
(define-hurd-library %hurd-sqlite sqlite)
(define-hurd-library %hurd-zlib zlib)
(define-hurd-library %hurd-bzip2 bzip2)
(define-hurd-library %hurd-libarchive libarchive)

(define %hurd-cross-gcc
  (@@ (hurdkit packages haskell) %hurd-cross-gcc))

;; The cross libc and its propagated kernel headers: the daemon's C
;; sources include <signal.h>, whose bits/sigcontext.h needs
;; <mach/machine/fp_reg.h> from the headers package -- the cross gcc
;; does not search either by itself (ghc-for-hurd's build sets
;; CROSS_C_INCLUDE_PATH for its own compile; consumers name the dirs).
(define %hurd-cross-libc
  (@@ (hurdkit packages haskell) %hurd-cross-libc))
(define %hurd-core-headers
  (car (cdr (assoc "kernel-headers"
                   (package-propagated-inputs %hurd-cross-libc)))))

;; The Haskell daemon, cross-built for x86_64-pc-gnu with ghc-for-hurd:
;; a native x86_64-linux package whose outputs are Hurd binaries, like
;; the runtime probe.  Built the direct way (daemon/local.mk in the
;; goonix tree), not through Cabal: boot libraries and the C libraries
;; only, no Hackage.  Installs bin/guix-daemon, the guix-sandbox stub
;; (the daemon never spawns it on the Hurd), libexec/goonix-ca-scan, and
;; a `guix' symlink to the guest package's program (the daemon resolves
;; its builtins through its configured bindir).
(define-public goonix-hurd-haskell-daemon
  (package
    (name "goonix-hurd-haskell-daemon")
    (version (package-version %goonix))
    ;; The daemon sources at the pinned goonix commit.
    (source (package-source %goonix))
    (build-system gnu-build-system)
    (arguments
     (list #:tests? #f
           #:modules '((guix build gnu-build-system)
                       (guix build utils)
                       (ice-9 regex)
                       (ice-9 textual-ports))
           #:phases
           #~(modify-phases %standard-phases
               ;; The git source has no configure script and none is
               ;; needed: the configuration below is generated directly.
               (delete 'bootstrap)
               (replace 'configure
                 (lambda* (#:key inputs outputs #:allow-other-keys)
                   ;; Same generated configuration as the standalone daemon
                   ;; package (guix/goonix-package.scm), with this package's
                   ;; own bin/libexec baked in and no slirp4netns (a Linux
                   ;; facility; the daemon treats "" as none).
                   (let ((out (assoc-ref outputs "out")))
                     (mkdir-p "daemon/src/Goonix")
                     (invoke (search-input-file inputs "bin/guile")
                             "--no-auto-compile" "daemon/make-config.scm"
                             "daemon/src/Goonix/Config.hs"
                             (%store-directory)
                             "/var/guix" "/var/log/guix" "/etc/guix"
                             (string-append out "/bin")
                             (string-append out "/libexec")
                             (string-append out "/share/locale")
                             #$%hurd-system
                             "https://bordeaux.guix.gnu.org https://ci.guix.gnu.org"
                             "guix/store/schema.sql"
                             ""))))
               (replace 'build
                 (lambda* (#:key inputs native-inputs outputs
                           #:allow-other-keys)
                   (let* ((ghc (search-input-file
                                (or native-inputs inputs)
                                "bin/x86_64-pc-gnu-ghc"))
                          (gcc (search-input-file
                                (or native-inputs inputs)
                                "bin/x86_64-pc-gnu-gcc"))
                          (g++ (search-input-file
                                (or native-inputs inputs)
                                "bin/x86_64-pc-gnu-g++"))
                          (out (assoc-ref outputs "out"))
                          ;; The runtime options goonix gives its own daemon,
                          ;; read from the file which builds that one.
                          (rtsopts
                           (match:substring
                            (string-match
                             "\"(-with-rtsopts=[^\"]*)\""
                             (call-with-input-file "daemon/local.mk"
                               get-string-all))
                            1))
                          (lib-dirs (list #+(file-append %hurd-libgcrypt "/lib")
                                          #+(file-append %hurd-sqlite "/lib")
                                          #+(file-append %hurd-zlib "/lib")
                                          #+(file-append %hurd-bzip2 "/lib")
                                          #+(file-append %hurd-libarchive "/lib")))
                          (inc-dirs (list #+(file-append %hurd-core-headers "/include")
                                          #+(file-append %hurd-cross-libc "/include")
                                          #+(file-append %hurd-libgcrypt "/include")
                                          #+(file-append %hurd-sqlite "/include")
                                          #+(file-append %hurd-zlib "/include")
                                          #+(file-append %hurd-bzip2 "/include")
                                          #+(file-append %hurd-libarchive "/include"))))
                     ;; The daemon itself (daemon/local.mk's direct build).
                     (apply invoke ghc "--make"
                            "-O2" "-Wall" "-Wcompat" "-Widentities"
                            "-Wredundant-constraints"
                            "-threaded" "-rtsopts" rtsopts
                            "-XGHC2024" "-XStrictData"
                            "-package" "process" "-package" "directory"
                            "-idaemon/src"
                            "-outputdir" "daemon-obj"
                            "-o" "guix-daemon"
                            "daemon/cbits/sockets.c"
                            "daemon/cbits/files.c"
                            "daemon/cbits/helpers.c"
                            "daemon/cbits/logs.c"
                            "daemon/cbits/hurd.c"
                            "daemon/app/Main.hs"
                            (append (map (lambda (dir)
                                           (string-append "-L" dir))
                                         lib-dirs)
                                    (map (lambda (dir)
                                           (string-append "-I" dir))
                                         inc-dirs)
                                    (list "-lgcrypt" "-lsqlite3"
                                          "-lz" "-lbz2")))
                     ;; The out-of-process CA decoder, against the same
                     ;; libutil sources; the fake config.h defines only
                     ;; what the Hurd libc has (no statx, close_range or
                     ;; sched affinity there).
                     (mkdir-p "ca-scan-build")
                     (call-with-output-file "ca-scan-build/config.h"
                       (lambda (port)
                         (for-each (lambda (macro)
                                     (format port "#define ~a 1~%" macro))
                                   '("HAVE_SCHED_H" "HAVE_STRSIGNAL"
                                     "HAVE_POSIX_FALLOCATE"))))
                     (invoke g++ "-O2" "-std=c++20" "-DHAVE_CONFIG_H"
                             "-Ica-scan-build" "-Idaemon/../nix/libutil"
                             "-Inix/libutil"
                             (string-append "-I" #+(file-append %hurd-libarchive "/include"))
                             (string-append "-I" #+(file-append %hurd-zlib "/include"))
                             (string-append "-I" #+(file-append %hurd-core-headers "/include"))
                             (string-append "-I" #+(file-append %hurd-cross-libc "/include"))
                             "nix/goonix-ca-scan.cc" "nix/libutil/util.cc"
                             "nix/libutil/affinity.cc"
                             (string-append "-L" #+(file-append %hurd-libarchive "/lib"))
                             (string-append "-L" #+(file-append %hurd-zlib "/lib"))
                             "-lz" "-larchive"
                             "-o" "goonix-ca-scan")
                     ;; The sandbox helper: a refusing stub on this target.
                     (invoke gcc "-O2"
                             (string-append "-I" #+(file-append %hurd-core-headers "/include"))
                             (string-append "-I" #+(file-append %hurd-cross-libc "/include"))
                             "-c" "daemon/cbits/helpers.c"
                             "-o" "sandbox-helpers.o")
                     (invoke g++ "-O2" "-std=c++17"
                             "daemon/sandbox/guix-sandbox.cc"
                             "sandbox-helpers.o"
                             "-o" "guix-sandbox"))))
               (replace 'install
                 (lambda* (#:key outputs #:allow-other-keys)
                   (let* ((out (assoc-ref outputs "out"))
                          (bin (string-append out "/bin"))
                          (libexec (string-append out "/libexec")))
                     (mkdir-p bin)
                     (mkdir-p libexec)
                     (install-file "guix-daemon" bin)
                     (install-file "guix-sandbox" bin)
                     (install-file "goonix-ca-scan" libexec)
                     ;; The daemon's configured bindir must hold `guix':
                     ;; guest builtins spawn it from there.  It must be
                     ;; the HURD build of %goonix: file-append in this
                     ;; native package's context otherwise names the
                     ;; Linux build, whose libexec/guix/guile interpreter
                     ;; the Hurd exec server kills on sight (guest iters
                     ;; 9-19: every helper spawn died Terminated 9).
                     (symlink #+(file-append
                                 (with-parameters
                                     ((%current-target-system
                                       %gnu-triplet))
                                   %goonix)
                                 "/bin/guix")
                              (string-append bin "/guix"))))))))
    (native-inputs (list ghc-for-hurd %hurd-cross-gcc guile-3.0))
    (supported-systems '("x86_64-linux"))
    (home-page "https://github.com/hurdkit/goonix")
    (synopsis "The goonix Haskell daemon, cross-built for GNU/Hurd")
    (description "guix-daemon written in Haskell (the daemon/ project of
the goonix tree), cross-built for x86_64-pc-gnu with ghc-for-hurd, with
the sandbox helper stub and the out-of-process CA decoder.  Run through
vm-limit-launcher by the guest's guix package (goonix-with-haskell-daemon).")
    (license license:gpl3+)))

;; The guest's `guix' package with the Haskell daemon in place of the
;; C++ one: bin/guix-daemon becomes a launcher through vm-limit-launcher
;; (the GHC runtime's heap reservation exceeds GNU Mach's default
;; per-task size limit), falling back to the C++ daemon kept alongside
;; as bin/guix-daemon.cxx when either is missing.  Everything else --
;; the `guix' program above all -- is the guest package unchanged.
(define-public goonix-with-haskell-daemon
  (package
    (inherit %goonix)
    ;; Named for the variable, so `guix build goonix-with-haskell-daemon'
    ;; resolves it (the inherited name "goonix" would not).
    (name "goonix-with-haskell-daemon")
    (arguments
     (substitute-keyword-arguments (package-arguments %goonix)
       ((#:phases phases)
        #~(modify-phases #$phases
            (add-after 'install 'haskell-daemon
              (lambda* (#:key outputs #:allow-other-keys)
                (let* ((bin (string-append (assoc-ref outputs "out") "/bin"))
                       (daemon (string-append bin "/guix-daemon")))
                  (rename-file daemon (string-append bin "/guix-daemon.cxx"))
                  (call-with-output-file daemon
                    (lambda (port)
                      (format port "#!/bin/sh
# The Haskell daemon, through the VM-limit launcher; the C++ daemon
# alongside (guix-daemon.cxx) when either is unavailable.
HS=~a
LAUNCHER=~a
if [ -x \"$HS\" ] && [ -x \"$LAUNCHER\" ]; then
  exec \"$LAUNCHER\" 8G \"$HS\" \"$@\"
fi
exec \"$(dirname \"$0\")/guix-daemon.cxx\" \"$@\"
"
                              #+(file-append goonix-hurd-haskell-daemon
                                             "/bin/guix-daemon")
                              #+(file-append vm-limit-launcher
                                             "/bin/vm-limit-launcher"))))
                  (chmod daemon #o755))))))))))

;; The guest's `guix' package with the Haskell daemon as bin/guix-daemon
;; itself: no VM-limit launcher and no C++ daemon kept beside it. For the
;; Hurdkit GNU Mach and Hurd guests, whose kernel leaves the per-task VM
;; size limit off unless a task sets one (vm_map.c), so the runtime needs
;; no raise before exec and nothing falls back to the C++ daemon.
;;
;; A trivial build: a tree of symbolic links to the Hurd build of the
;; guest's guix (%goonix), with bin/guix-daemon naming the Haskell daemon
;; binary instead of the C++ one; no C++ daemon is installed beside it.
(define-public goonix-with-haskell-daemon-direct
  (package
    (inherit %goonix)
    (name "goonix-with-haskell-daemon-direct")
    (source #f)
    (build-system trivial-build-system)
    (inputs '())
    (native-inputs '())
    (propagated-inputs '())
    (arguments
     (list #:modules '((guix build utils) (ice-9 ftw))
           #:builder
           #~(begin
               (use-modules (guix build utils)
                            (ice-9 ftw))
               (define (entries dir)
                 (filter (lambda (n) (not (member n '("." ".."))))
                         (scandir dir)))
               (let* ((guest #$(with-parameters
                                 ((%current-target-system %gnu-triplet))
                               %goonix))
                      (hs #$(with-parameters
                              ((%current-target-system #f))
                            (file-append goonix-hurd-haskell-daemon
                                         "/bin/guix-daemon")))
                      (out #$output))
                 (mkdir-p out)
                 (for-each
                  (lambda (name)
                    (let ((entry (string-append guest "/" name))
                          (target (string-append out "/" name)))
                      (if (and (string=? name "bin")
                               (directory-exists? entry))
                          (begin
                            (mkdir-p target)
                            (for-each
                             (lambda (n)
                               (unless (string=? n "guix-daemon")
                                 (symlink (string-append entry "/" n)
                                          (string-append target "/" n))))
                             (entries entry))
                            (symlink hs (string-append target "/guix-daemon")))
                          (symlink entry target))))
                  (entries guest))))))
    (synopsis "The guest's Guix with the Haskell daemon directly as guix-daemon")))
