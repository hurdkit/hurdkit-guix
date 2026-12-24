;; The Haskell daemon and the runtime probe on Hurdkit's parts (hurdkit
;; system base), for scripts/guest_base_check.sh and, with
;; HASKELL_PROBE_POLICY=hurdkit and this file as GUIX_OS, for
;; scripts/haskell_probe_check.sh.  Build it with -L guix/modules, as
;; scripts/guix_vm.sh does, in its own directory.
(use-modules (gnu)
             (hurdkit packages haskell)
             (hurdkit system base))

;; Not %os: the loaded file has its own %os in this same module, and its
;; services field reads it later.
(define %daemon-os (load "hurd64-haskell-daemon.scm"))

(operating-system-on-hurdkit
 (operating-system
   (inherit %daemon-os)
   (packages (append (list hurd-haskell-probe
                           vm-limit-launcher
                           hurd-vm-limits-check)
                     (operating-system-packages %daemon-os)))))
