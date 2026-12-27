;;; Print Guix expressions of the packages the GHC testsuite gate uses:
;;;   guix repl -q -L guix/modules -- tests/hurd-ghc-suite/inputs.scm [hurd|linux]
;;; Pure package expressions only: this script never opens a store connection
;;; and never lowers or builds anything, so running it cannot start a build.
;;; The caller builds them with `guix build -L guix/modules -e "<expr>"'
;;; where builds are allowed to run.
(define mode (or (cadr (command-line)) "hurd"))
(define (emit name expr)
  (format #t "~a='~a'~%" name expr))

(emit "GHC_PKG"
      (if (string=? mode "linux")
          "(@ (hurdkit packages haskell) ghc-with-rts-fixes)"
          "(@ (hurdkit packages haskell) ghc-for-hurd)"))
(emit "TESTS_PKG" "(@ (hurdkit packages ghc-testsuite) ghc-testsuite-source)")
;; Host GHC of the same series: supplies hpc and hp2ps when a cross
;; compiler's bin/ has none.
(emit "HOST_GHC_PKG" "(@ (gnu packages haskell) ghc-9.10)")
(emit "TOOLCHAIN_PKG"
      (if (string=? mode "linux")
          "(@ (gnu packages commencement) gcc-toolchain)"
          "(@@ (hurdkit packages haskell) %hurd-cross-gcc)"))
;; Outside a Guix build the cross C compiler finds stdio.h in its own search
;; path, but GNU Mach's and the Hurd's headers come from this package.
(emit "HEADERS_PKG"
      (if (string=? mode "linux")
          "(@ (gnu packages linux) linux-libre-headers)"
          "(cadr (car ((@ (guix packages) package-propagated-inputs) (@@ (hurdkit packages haskell) %hurd-cross-libc))))"))
