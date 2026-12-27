;;; Sources of GHC's testsuite for the release ghc-for-hurd pins, with the
;;; patches ghc-for-hurd carries.  ghc-for-hurd's testsuite tarball origin
;;; holds testsuite/ (driver, config, tests and timeout); the library tests
;;; and the runtime sources its tests include are in package-source.  Only
;;; tar unpacks them; nothing compiles or runs target code here.
(define-module (hurdkit packages ghc-testsuite)
  #:use-module (gnu packages base)
  #:use-module (gnu packages compression)
  #:use-module (guix build-system trivial)
  #:use-module (guix download)
  #:use-module (guix gexp)
  #:use-module (guix packages)
  #:use-module ((guix licenses) #:prefix license:)
  #:use-module (hurdkit packages haskell)
  #:use-module (srfi srfi-13))

(define %testsuite-input
  (let ((entry (assoc "ghc-testsuite.tar.xz"
                      (package-native-inputs ghc-for-hurd))))
    (and entry (cadr entry))))

(define %testsuite-origin
  (cond ((origin? %testsuite-input) %testsuite-input)
        ((and (package? %testsuite-input)
              (origin? (package-source %testsuite-input)))
         (package-source %testsuite-input))
        (else (error "ghc-for-hurd has no ghc-testsuite.tar.xz origin"))))

(define %version (package-version ghc-for-hurd))

;; The upstream testsuite origin of the release ghc-for-hurd builds, at the
;; same hash and with the same patches, fetched from downloads.haskell.org.
(define ghc-testsuite-origin
  (origin
    (inherit %testsuite-origin)
    (uri (list (string-append "https://downloads.haskell.org/~ghc/"
                              %version "/ghc-" %version "-testsuite.tar.xz")
               (string-append "https://downloads.haskell.org/ghc/"
                              %version "/ghc-" %version "-testsuite.tar.xz")))))

;; One tree ghc-VERSION/{testsuite,libraries/{stm,base}/tests,rts}, the layout
;; the driver and the tests' relative paths (../libraries/...,
;; ../../../rts/...) expect.  Both archives carry a top-level ghc-VERSION/
;; directory, so extracting both into $out merges them without copies.
(define-public ghc-testsuite-source
  (package
    (name "ghc-testsuite-source")
    (version %version)
    (source ghc-testsuite-origin)
    (build-system trivial-build-system)
    (arguments
     (list #:modules '((guix build utils))
           #:builder
           #~(begin
               (use-modules (guix build utils) (srfi srfi-13))
               (let ((tar #+(file-append tar "/bin/tar"))
                     (bindirs (list #+(file-append tar "/bin")
                                    #+(file-append xz "/bin")
                                    #+(file-append zstd "/bin")))
                     (rel (lambda (p) (string-append "ghc-" #$version "/" p))))
                 (setenv "PATH" (string-join bindirs ":"))
                 (mkdir-p #$output)
                 ;; The testsuite archive is already patched by the origin.
                 (invoke tar "-xf" #$source "-C" #$output)
                 ;; Library tests and rts/ from ghc-for-hurd's own source:
                 ;; they only read headers and run the compiler under test.
                 (invoke tar "-xf" #+(package-source ghc-for-hurd) "-C" #$output
                         (rel "libraries/stm/tests")
                         (rel "libraries/base/tests")
                         (rel "rts"))
                 (for-each
                  (lambda (f)
                    (unless (file-exists? (string-append #$output "/" (rel f)))
                      (error "missing from testsuite tree" f)))
                  '("testsuite/driver/runtests.py" "rts/WSDeque.h"
                    "libraries/stm/tests/all.T" "libraries/base/tests/all.T"))))))
    (native-inputs (list tar xz zstd))
    (home-page "https://www.haskell.org/ghc/")
    (synopsis "GHC testsuite sources matching ghc-for-hurd")
    (description
     "Upstream GHC testsuite driver, configuration, tests, timeout script,
library tests and runtime sources for the GHC release ghc-for-hurd pins, with
ghc-for-hurd's testsuite patches applied.")
    (license license:bsd-3)))
