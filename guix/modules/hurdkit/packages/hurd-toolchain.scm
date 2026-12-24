;;; A C toolchain that runs on the 64-bit Hurd, on Hurdkit's glibc: what a
;;; compiler in the guest, GHC for one, links programs with.
;;;
;;; The compiler is the static GCC that Guix bootstraps the Hurd with.  It is
;;; pointed at one directory with the C library and the kernel headers, the one
;;; the cross toolchain itself uses.  It is built without LTO, plugins and a
;;; shared libgcc.  goonix's GCC recipe is no use for a cross build of a native
;;; compiler: it takes the C library from an input "libc", which cross builds
;;; do not have.
;;;
;;; Build with --target=x86_64-pc-gnu.
(define-module (hurdkit packages hurd-toolchain)
  #:use-module (gnu packages base)
  #:use-module (gnu packages bash)
  #:use-module (gnu packages compression)
  #:use-module (gnu packages gcc)
  #:use-module (gnu packages guile)
  #:use-module (guix build-system trivial)
  #:use-module (guix download)
  #:use-module (guix gexp)
  #:use-module (guix packages)
  #:use-module (hurdkit packages libc))

(define %kernel-headers
  (car (cdr (assoc "kernel-headers"
                   (package-propagated-inputs glibc-hurdkit-cross)))))

;; The C library, its static libraries and the Mach and Hurd headers in one
;; tree: GCC is told of one system header directory and one library directory.
(define %sysroot
  (computed-file
   "hurd-sysroot"
   (with-imported-modules '((guix build union))
     #~(begin
         (use-modules (guix build union))
         (union-build #$output
                      (list #+glibc-hurdkit-cross
                            #+glibc-hurdkit-cross:static
                            #+%kernel-headers))))))

;; The same file as in goonix's %bootstrap-gcc for x86_64-gnu.
(define %gcc-bootstrap-tarball
  (origin
    (method url-fetch)
    (uri (map (lambda (mirror)
                (string-append mirror "/bootstrap/x86_64-gnu/20260302/\
gcc-stripped-14.3.0-x86_64-pc-gnu.tar.xz"))
              '("https://ftpmirror.gnu.org/guix"
                "https://ftp.gnu.org/gnu/guix"
                "https://alpha.gnu.org/gnu/guix")))
    (sha256
     (base32 "1fhi7f5zld08b6qsyv1d48ha7z0vr8pxr4kf8x7aq1a3kbcv5rkz"))))

(define %binutils-on-hurd
  (hurdkit-target-variant binutils))

(define %bash-on-hurd
  (hurdkit-target-variant bash-minimal))

(define-public ld-wrapper-on-hurd
  (hurdkit-target-variant
   (make-ld-wrapper "ld-wrapper-on-hurd"
                    #:binutils %binutils-on-hurd
                    #:guile guile-3.0
                    #:bash bash-minimal)))

(define-public gcc-on-hurd
  (package
    (name "gcc-on-hurd")
    (version "14.3.0")
    (source %gcc-bootstrap-tarball)
    (build-system trivial-build-system)
    (native-inputs (list tar xz))
    (inputs
     (list %bash-on-hurd ld-wrapper-on-hurd %binutils-on-hurd))
    (arguments
     (list
      #:modules '((guix build utils))
      #:builder
      #~(begin
          (use-modules (guix build utils)
                       (ice-9 textual-ports))
          (let* ((bin (string-append #$output "/bin"))
                 (specs (string-append #$output "/lib/hurd.specs"))
                 (libc-lib (string-append #$%sysroot "/lib"))
                 (loader (string-append libc-lib "/ld-x86-64.so.1")))
            (for-each (lambda (file)
                        (unless (file-exists? file)
                          (error "missing from the C library:" file)))
                      (list loader (string-append libc-lib "/crt1.o")))
            (setenv "PATH" (string-append #+tar "/bin:" #+xz "/bin"))
            (mkdir-p #$output)
            (with-directory-excursion #$output
              (invoke "tar" "xf" #$(package-source this-package)))
            (for-each make-file-writable
                      (cons* #$output bin (string-append #$output "/lib")
                             (find-files bin)))
            ;; The bootstrap build saw no C library, so its limits.h does not
            ;; go on to the C library's.  Make it what GCC installs when there
            ;; is one: limitx.h, the file itself and limity.h, with
            ;; syslimits.h.
            (let* ((include (string-append #$output "/lib/gcc/x86_64-pc-gnu/"
                                           #$(package-version this-package)
                                           "/include"))
                   (limits (string-append include "/limits.h"))
                   (alone (call-with-input-file limits get-string-all)))
              (when (string-contains alone "syslimits.h")
                (error "limits.h already goes on to the C library's:" limits))
              (for-each make-file-writable (list include limits))
              (call-with-output-file limits
                (lambda (port)
                  (format port "\
#ifndef _GCC_LIMITS_H_
#define _GCC_LIMITS_H_
#ifndef _LIBC_LIMITS_H_
#include \"syslimits.h\"
#endif
~a#else
#ifdef _GCC_NEXT_LIMITS_H
#include_next <limits.h>
#endif
#endif
" alone)))
              (let ((syslimits (string-append include "/syslimits.h")))
                (when (file-exists? syslimits)
                  (delete-file syslimits))
                (call-with-output-file syslimits
                  (lambda (port)
                    (display "\
#define _GCC_NEXT_LIMITS_H
#include_next <limits.h>
#undef _GCC_NEXT_LIMITS_H
" port)))))
            ;; A spec file, not options on the command line: "gcc -v" with a
            ;; linker option tries to link.
            (call-with-output-file specs
              (lambda (port)
                (format port "*link:~%+ %{!r:-dynamic-linker ~a -rpath ~a}~%~%"
                        loader libc-lib)))
            (for-each
             (lambda (name)
               (let ((program (string-append bin "/" name))
                     (wrapped (string-append bin "/." name "-wrapped")))
                 (unless (file-exists? program)
                   (error "not in the tarball:" name))
                 (rename-file program wrapped)
                 (call-with-output-file program
                   (lambda (port)
                     (format port "#!~a/bin/bash
exec ~a -B~a/bin/ -B~a/bin/ -B~a/ -idirafter ~a/include -specs=~a \"$@\"~%"
                             #$(this-package-input "bash-minimal")
                             wrapped
                             #$(this-package-input "ld-wrapper-on-hurd")
                             #$(this-package-input "binutils")
                             libc-lib #$%sysroot specs)))
                 (chmod program #o555)))
             '("gcc" "g++" "c++" "cpp"))))))
    (synopsis "GCC that runs on the Hurd")
    (description
     "The static GCC of Guix's bootstrap binaries for the 64-bit Hurd, set up
to compile and link against Hurdkit's C library.")
    (home-page (package-home-page gcc-14))
    (license (package-license gcc-14))))

(define-public gcc-toolchain-on-hurd
  (package
    (name "gcc-toolchain-on-hurd")
    (version "14.3.0")
    (source #f)
    (build-system trivial-build-system)
    (arguments
     (list
      #:modules '((guix build union) (guix build utils))
      #:builder
      #~(begin
          (use-modules (guix build union) (guix build utils))
          ;; In this order: the wrapper's "ld" comes before binutils'.
          (union-build #$output
                       (list #$(this-package-input "ld-wrapper")
                             #$(this-package-input "gcc")
                             #$(this-package-input "binutils")
                             #$(this-package-input "libc")))
          (symlink "gcc" (string-append #$output "/bin/cc")))))
    (inputs
     `(("ld-wrapper" ,ld-wrapper-on-hurd)
       ("gcc" ,gcc-on-hurd)
       ("binutils" ,%binutils-on-hurd)
       ("libc" ,%sysroot)))
    (native-search-paths (package-native-search-paths gcc-14))
    (synopsis "C and C++ toolchain that runs on the Hurd")
    (description
     "GCC, GNU Binutils, the linker wrapper and Hurdkit's C library with the
Mach and Hurd headers, built to run on x86_64-pc-gnu.")
    (home-page (package-home-page gcc-14))
    (license (package-license gcc-14))))
