;; guix/hurd64.scm with the Haskell daemon: the guest's guix-daemon is
;; the goonix Haskell daemon cross-built with ghc-for-hurd, run through
;; the VM-limit launcher (goonix-with-haskell-daemon).  The C++ daemon
;; stays in that package as bin/guix-daemon.cxx, the fallback when the
;; Haskell daemon or the launcher is unavailable, and guix/hurd64.scm
;; itself is unchanged and keeps the C++ daemon alone.  Build it with
;; -L guix/modules, as scripts/guix_vm.sh does.

(use-modules (gnu services base)
             (hurdkit packages daemon))

(define %os (load "hurd64.scm"))

(operating-system
  (inherit %os)
  (services
   (modify-services (operating-system-user-services %os)
     (guix-service-type
      config => (guix-configuration
                 (inherit config)
                 (guix goonix-with-haskell-daemon))))))
