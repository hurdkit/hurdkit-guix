;; The hurd64 guest with the Hurd Haskell runtime probe in its
;; package set (stage HS-9): the probe binary and its closure (the
;; cross glibc, the Hurd gmp) land in the guest image, so the probe
;; can be run in the guest over SSH with nothing copied in by hand.
;;
;; Build:
;;     guix system image --image-type=hurd64-qcow2 \
;;         --load-path=guix/modules guix/hurd64-haskell-probe.scm
;; or: GUIX_OS=guix/hurd64-haskell-probe.scm make guix-image

(use-modules (gnu)
             (hurdkit packages haskell))

(define %os (primitive-load
            (string-append (dirname (current-filename))
                           "/hurd64.scm")))

(operating-system
  (inherit %os)
  (packages (cons hurd-haskell-probe
                  (operating-system-packages %os))))
