(defpackage #:repl-backend-shell
  (:use #:cl #:repl-protocol)
  (:export #:shell-backend
           #:make-shell-backend
           #:shell-backend-program
           #:shell-connection
           #:*session-root*
           #:shell-refused
           #:shell-refused-text
           #:shell-refused-reason
           #:shell-quote))
