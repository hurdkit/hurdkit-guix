;;; Print what of goonix's own Hurd a guest on Hurdkit's Hurd would get.
;;; one-hurd.t runs it.
;;;
;;; Usage: guix repl -L guix/modules -- tests/one-hurd.scm
(use-modules (gnu system)
             (gnu system hurd)
             (guix packages)
             (hurdkit packages hurd)
             (hurdkit system)
             (ice-9 format)
             (srfi srfi-1))

;; The system profile's packages of an operating system moved to another Hurd.
(let ((names (map package-name
                  (filter package?
                          (operating-system-packages
                           (operating-system-with-hurd
                            %hurd-default-operating-system hurd-hurdkit))))))
  (format #t "PROFILE-HURD=~{~a ~}~%"
          (filter (lambda (name) (member name '("hurd" "hurd-hurdkit")))
                  names)))
