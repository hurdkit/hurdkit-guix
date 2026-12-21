;; guix/hurd64-haskell-daemon.scm on Hurdkit's GNU Mach and Hurd
;; (hurd-hurdkit, gnumach-hurdkit-smp) instead of goonix's.  The guest's
;; guix-daemon is the same Haskell daemon service.  The kernel is built
;; for two processors: boot with GUIX_CPUS=2.  Build it in its own
;; directory:
;;   GUIX_DIR=$PWD/img/guix-hs-daemon GUIX_SSH_PORT=2233 GUIX_CPUS=2 \
;;     GUIX_OS=$PWD/guix/hurd64-haskell-daemon-hurdkit.scm \
;;     bash scripts/guix_vm.sh image
(use-modules (hurdkit packages hurd)
             (hurdkit system))

(operating-system-with-hurd (load "hurd64-haskell-daemon.scm") hurd-hurdkit
                            #:kernel gnumach-hurdkit-smp)
