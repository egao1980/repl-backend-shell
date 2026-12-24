(defsystem "repl-backend-shell"
  :version "0.4.0"
  :description "Shell session backend for repl-protocol: bash, zsh (or a POSIX sh) through the same API as a live Lisp image"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "repl-protocol" "0.11.1")
               (:version "process-protocol" "0.4.0")
               "alexandria" "bordeaux-threads" "babel")
  :serial t
  :components ((:module "shell"
                :components ((:static-file "session.sh")
                             (:static-file "session-bash.sh")
                             (:static-file "session-zsh.sh")))
               (:module "src"
                :serial t
                :components ((:file "package")
                             (:file "conditions")
                             (:file "text")
                             (:file "session")
                             (:file "backend"))))
  :in-order-to ((test-op (test-op "repl-backend-shell/tests"))))

(defsystem "repl-backend-shell/tests"
  :depends-on ("repl-backend-shell" "repl-protocol/conformance" "process-backend-uiop" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "text-test")
               (:file "backend-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
