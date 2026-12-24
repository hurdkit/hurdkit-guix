;; A guest on Hurdkit's parts (hurdkit system base) with a GHC that runs in
;; it (hurdkit packages haskell-native) and the C toolchain it links with,
;; for scripts/ghc_native_check.sh.  The image needs some 16G.
(use-modules (gnu)
             (guix build-system trivial)
             (guix gexp)
             (guix packages)
             (hurdkit packages haskell-native)
             (hurdkit packages hurd-toolchain)
             (hurdkit system base))

;; ghc-on-hurd is built on the build machine, as a cross compiler's output:
;; a package of the guest's system which only points to its programs.
(define ghc-on-hurd-in-profile
  (package
    (name "ghc-on-hurd-in-profile")
    (version (package-version ghc-on-hurd))
    (source #f)
    (build-system trivial-build-system)
    (arguments
     (list #:builder
           #~(begin
               (mkdir #$output)
               (symlink #+(file-append ghc-on-hurd "/bin")
                        (string-append #$output "/bin")))))
    (home-page (package-home-page ghc-on-hurd))
    (synopsis (package-synopsis ghc-on-hurd))
    (description (package-description ghc-on-hurd))
    (license (package-license ghc-on-hurd))))

(define %ghc-native-base (load "hurd64.scm"))

(operating-system-on-hurdkit
 (operating-system
   (inherit %ghc-native-base)
   (packages (append (list ghc-on-hurd-in-profile gcc-toolchain-on-hurd)
                     (operating-system-packages %ghc-native-base)))))
