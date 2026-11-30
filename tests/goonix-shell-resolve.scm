;;; Print the profile of the default shell of the flake in DIRECTORY, as
;;; 'guix shell' resolves it (evaluate-flake-shell), without building it.
;;; goonix-shell.t compares it with the profile that 'guix shell' enters.
;;;
;;; Usage: guix repl -- goonix-shell-resolve.scm DIRECTORY
(use-modules (guix store)
             (guix derivations)
             (guix flakes evaluate)
             (ice-9 match)
             (srfi srfi-11))

(match (command-line)
  ((_ directory)
   (with-store store
     (let-values (((derivation environment)
                   (evaluate-flake-shell store directory 'default)))
       (format #t "PROFILE=~a~%" (derivation->output-path derivation)))))
  (_
   (format (current-error-port)
           "usage: guix repl -- goonix-shell-resolve.scm DIRECTORY~%")
   (exit 1)))
