;; Loaded into the running Shepherd ("herd load root"): a service which says on
;; the console that it was stopped.
(register-services
 (list (service '(stop-line)
         #:requirement '(user-processes)
         #:start (const #t)
         #:stop (lambda _
                  (call-with-output-file "/dev/console"
                    (lambda (port)
                      (display "stop-line: stopped\n" port)))
                  #f))))

(start-service (lookup-service 'stop-line))
