;; guix/hurd64.scm with the Haskell runtime probe in the package
;; set: the probe binary and its closure land in the guest image,
;; so the probe can be run in the guest over SSH.  Build it with
;; -L guix/modules, as scripts/guix_vm.sh does.

(use-modules (gnu)
             (hurdkit packages haskell))

(define %os (load "hurd64.scm"))

(operating-system
  (inherit %os)
  (packages (append (list hurd-haskell-probe
                          vm-limit-launcher
                          hurd-vm-limits-check)
                    (operating-system-packages %os))))
