(in-package #:repl-backend-shell)

;;; Everything else is a repl-protocol condition.

(define-condition shell-refused (repl-error)
  ((text :initarg :text :reader shell-refused-text
         :documentation "The name or code the backend would not act on.")
   (reason :initarg :reason :reader shell-refused-reason))
  (:report (lambda (c s)
             (format s "The shell backend refused ~S: ~A"
                     (shell-refused-text c) (shell-refused-reason c))))
  (:documentation "A look-up or expansion the backend will not run: it could
change the session, run a command, or names something that is not there."))

(defun refuse (text reason &rest arguments)
  (error 'shell-refused :text text :reason (apply #'format nil reason arguments)))
