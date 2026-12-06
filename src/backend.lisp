(in-package #:repl-backend-shell)

;;; The repl-protocol operations.

(defmethod repl-capabilities ((conn shell-connection))
  (shell-capabilities conn))

(defun context-directory (package context)
  "The directory of a call: :PACKAGE is the other name of :CONTEXT and wins."
  (let ((context (or package context)))
    (etypecase context
      (null nil)
      (string context)
      (pathname (shell-path (uiop:native-namestring context))))))

(defun current-directory (conn)
  "The shell's directory after its last evaluation."
  (let ((text (read-text (session-path conn "pwd"))))
    (and (plusp (length text)) text)))

(defmethod repl-connection-info ((conn shell-connection))
  (let ((info (shell-info conn)))
    (make-instance 'connection-info
                   :pid (getf info :pid)
                   :language :shell
                   :implementation (getf info :implementation)
                   :version (getf info :version)
                   :features (getf info :features)
                   :context (current-directory conn))))

;;; Evaluation

(defmethod repl-eval ((conn shell-connection) string &key package context (timeout *repl-timeout*))
  (values (run-code conn string :context (context-directory package context) :timeout timeout)))

(defmethod repl-interrupt ((conn shell-connection) &key thread)
  (declare (ignore thread))
  (require-capability conn :interrupt 'repl-interrupt)
  (and (busy-p conn) (interrupt-shell conn)))

(defun load-code (name)
  (format nil "__rbs_resolve ~A && . \"$__rbs_unit\"" (shell-quote name)))

(defun unit-name (name)
  (etypecase name
    (string name)
    (pathname (shell-path (uiop:native-namestring name)))))

(defmethod repl-load-system ((conn shell-connection) name)
  (values (run-code conn (load-code (unit-name name)))))

(defun base-line (filename position)
  "Line of FILENAME that character POSITION is on; 1 when that cannot be told."
  (or (and filename position (plusp position)
           (ignore-errors
            (let ((text (alexandria:read-file-into-string filename :external-format :utf-8)))
              (1+ (count #\Newline text :end (min position (length text)))))))
      1))

(defun elapsed-since (start)
  (/ (- (get-internal-real-time) start) (float internal-time-units-per-second)))

(defmethod repl-compile-string ((conn shell-connection) string
                                &key package context filename position)
  (let* ((start (get-internal-real-time))
         (file (and filename (unit-name filename)))
         (line (base-line file position))
         (notes '())
         (success nil))
    (flet ((notes-of (text id severity)
             (parse-notes text (request-path conn id "code")
                          :file file :base-line line :severity severity)))
      ;; syntax first: nothing runs when the code does not parse
      (multiple-value-bind (status out err id)
          (call-helper conn "__rbs_syntax_id" :code string
                                              :arguments (lambda (id) (list (princ-to-string id))))
        (declare (ignore out))
        (cond ((/= status 0) (setf notes (notes-of err id :error)))
              (t (multiple-value-bind (result status err id)
                     (run-code conn string :context (context-directory package context))
                   (when file
                     (setf (gethash (request-path conn id "code") (shell-origins conn))
                           (list file line string)))
                   (setf notes (notes-of err id :warning)
                         success (and (= status 0) (not (eval-result-aborted-p result))))
                   (unless (= status 0)
                     (setf notes (append notes
                                         (list (make-instance
                                                'compiler-note
                                                :severity :warning
                                                :message (format nil "exit status ~D" status)))))))))))
    (make-instance 'compile-result :success success :notes notes
                                   :duration (elapsed-since start))))

(defmethod repl-compile-file ((conn shell-connection) pathname &key (load t))
  (let ((start (get-internal-real-time))
        (name (unit-name pathname)))
    (multiple-value-bind (status out err) (call-helper conn "__rbs_check_file" :arguments (list name))
      (let* ((file (trim out))
             (ok (= status 0))
             (notes (parse-notes err file :file file))
             (loaded nil))
        (when (and ok load)
          (multiple-value-bind (result status err) (run-code conn (load-code name))
            (setf loaded (not (eval-result-aborted-p result))
                  ok (and loaded (= status 0))
                  notes (parse-notes err file :file file :severity :warning))))
        (let ((result (make-instance 'compile-result :success ok :notes notes
                                                     :duration (elapsed-since start))))
          (setf (compile-result-loaded-p result) loaded)
          result)))))

;;; Look-up

(defun look-up (conn capability operation function name package context)
  "Helper FUNCTION on NAME. → its output, or NIL when it found nothing."
  (require-capability conn capability operation)
  (multiple-value-bind (status out)
      (call-helper conn function :arguments (list name)
                                 :context (context-directory package context))
    (and (= status 0) (plusp (length (trim out))) (string-right-trim '(#\Newline) out))))

(defmethod repl-describe ((conn shell-connection) name &key package context)
  (look-up conn :describe 'repl-describe "__rbs_describe" name package context))

(defmethod repl-documentation ((conn shell-connection) name &key package context)
  (look-up conn :documentation 'repl-documentation "__rbs_doc" name package context))

(defmethod repl-arglist ((conn shell-connection) name &key package context)
  (let ((text (look-up conn :arglist 'repl-arglist "__rbs_arglist" name package context))
        (prefix (concatenate 'string name ": ")))
    ;; `help -s` prints "name: synopsis"
    (if (and text (prefixp prefix text))
        (subseq text (length prefix))
        text)))

(defmethod repl-completions ((conn shell-connection) prefix &key package context)
  (split-lines (or (look-up conn :completions 'repl-completions "__rbs_complete" prefix package context)
                   "")))

(defmethod repl-apropos ((conn shell-connection) pattern &key package context external-only)
  (declare (ignore external-only))
  (split-lines (or (look-up conn :apropos 'repl-apropos "__rbs_apropos" pattern package context)
                   "")))

(defun function-location (conn name text)
  "TEXT is `LINE FILE` from the shell; LINE is `?` when the shell keeps only
the file (zsh): then the definition is looked for in the file. → SOURCE-LOCATION."
  (let* ((space (position #\Space text))
         (line (and space (parse-integer text :end space :junk-allowed t)))
         (file (and space (subseq text (1+ space))))
         (origin (and file (gethash file (shell-origins conn)))))
    (cond (origin
           (destructuring-bind (source base code) origin
             (let ((line (or line (definition-line name code))))
               (make-instance 'source-location :file source
                                               :line (and line (+ base line -1))))))
          ((and file (find-if (lambda (c) (find c "/\\")) file)
                (not (prefixp (session-path conn "") file)))
           (make-instance 'source-location
                          :file file
                          :line (or line
                                    (definition-line
                                        name
                                        (handler-case (alexandria:read-file-into-string
                                                       (native-file file) :external-format :utf-8)
                                          ((or file-error stream-error) () nil))))))
          (t (make-instance 'source-location :error "defined in an evaluation, not in a file")))))

(defmethod repl-find-definitions ((conn shell-connection) name &key package context)
  (require-capability conn :find-definitions 'repl-find-definitions)
  (multiple-value-bind (status out)
      (call-helper conn "__rbs_whereis" :arguments (list name)
                                        :context (context-directory package context))
    (declare (ignore status))
    (loop for line in (split-lines out)
          for tab = (position #\Tab line)
          when tab
            collect (let ((kind (subseq line 0 tab))
                          (data (subseq line (1+ tab))))
                      (make-instance
                       'xref-entry
                       :name (format nil "~A ~A" kind name)
                       :location (cond ((equal kind "function") (function-location conn name data))
                                       ((equal kind "file") (make-instance 'source-location :file data))
                                       (t (make-instance 'source-location
                                                         :error (format nil "~A: no file" kind)))))))))

(defmethod repl-macroexpand ((conn shell-connection) string &key package context all)
  (declare (ignore all))
  (require-capability conn :macroexpand 'repl-macroexpand)
  (let ((text (trim string)))
    (multiple-value-bind (first-word variables) (check-expandable text :zsh (eq (getf (shell-info conn) :kind) :zsh))
      (multiple-value-bind (status out err)
          (call-helper conn "__rbs_expand" :code text
                                           :context (context-directory package context)
                                           :arguments (lambda (id)
                                                        (list* (princ-to-string id) (or first-word "")
                                                               variables)))
        (unless (= status 0)
          (refuse text "~A" (if (plusp (length (trim err))) (trim err) "the expansion failed")))
        (string-right-trim '(#\Newline #\Space) out)))))

;;; Trace

(defun traced-names (conn)
  (append (shell-traced conn) (when (shell-trace-all-p conn) (list ":all"))))

(defun call-trace-helper (conn function name)
  (multiple-value-bind (status out err)
      (call-helper conn function :arguments (and name (list name)))
    (declare (ignore out))
    (unless (= status 0)
      (refuse (or name ":all") "~A" (trim err)))))

(defun trace-name (conn spec operation)
  (require-capability conn :trace-function operation)
  (unless (and (stringp spec) (function-name-p spec))
    (refuse spec "not a function name the backend can trace"))
  spec)

(defmethod repl-trace ((conn shell-connection) spec &key)
  (cond ((eq spec :all)
         (require-capability conn :trace-all 'repl-trace)
         (call-trace-helper conn "__rbs_xtrace_on" nil)
         (setf (shell-trace-all-p conn) t))
        (t (let ((name (trace-name conn spec 'repl-trace)))
             (call-trace-helper conn "__rbs_trace_on" name)
             (pushnew name (shell-traced conn) :test #'string=))))
  (traced-names conn))

(defmethod repl-untrace ((conn shell-connection) spec &key)
  (cond ((eq spec :all)
         (require-capability conn :trace-all 'repl-untrace)
         (call-trace-helper conn "__rbs_trace_off_all" nil)
         (setf (shell-trace-all-p conn) nil
               (shell-traced conn) '()))
        (t (let ((name (trace-name conn spec 'repl-untrace)))
             (call-trace-helper conn "__rbs_trace_off" name)
             (setf (shell-traced conn) (remove name (shell-traced conn) :test #'string=)))))
  (traced-names conn))

;;; Inspector: variables. An entry is (VIEW . CHILDREN); CHILDREN are the
;;; (TITLE . VALUE) behind the view's :VALUE parts.

(defun text-part (text)
  (make-instance 'inspector-part :kind :text :text text))

(defun open-view (conn view children)
  (push (cons view children) (shell-inspector conn))
  (setf (shell-inspector-forward conn) '())
  view)

(defun variable-entry (name fields)
  "FIELDS: the attributes from `declare -p`, then the value or KEY VALUE pairs."
  (let* ((attributes (first fields))
         (kind (cond ((find #\A attributes) "associative array")
                     ((find #\a attributes) "indexed array")
                     ((find #\i attributes) "integer")
                     (t "string")))
         (marks (append (when (find #\r attributes) '("readonly"))
                        (when (find #\x attributes) '("exported")))))
    (if (search "array" kind)
        (let ((pairs (loop for (key value) on (rest fields) by #'cddr collect (cons key value))))
          (cons (make-instance
                 'inspector-view
                 :title (format nil "~A ~A~@[ (~{~A~^, ~})~], ~D element~:P" kind name marks (length pairs))
                 :parts (loop for (key . value) in pairs
                              for index from 0
                              collect (make-instance 'inspector-part
                                                     :kind :value :index index
                                                     :text (format nil "[~A]=~A" key value))
                              collect (text-part (string #\Newline))))
                (loop for (key . value) in pairs
                      collect (cons (format nil "string ~A[~A]" name key) value))))
        (list (make-instance 'inspector-view
                             :title (format nil "~A ~A~@[ (~{~A~^, ~})~]" kind name marks)
                             :parts (list (text-part (or (second fields) ""))))))))

(defmethod repl-inspect ((conn shell-connection) string &key package context)
  (declare (ignore package context))
  (require-capability conn :inspect 'repl-inspect)
  (let ((name (string-trim "{}" (string-left-trim "$" (trim string)))))
    (unless (variable-name-p name)
      (refuse string "the inspector takes a variable name"))
    (multiple-value-bind (status out) (call-helper conn "__rbs_inspect" :arguments (list name))
      (unless (= status 0)
        (refuse name "not a variable"))
      (let ((entry (variable-entry name (butlast (uiop:split-string out :separator (list (code-char 0)))))))
        (setf (shell-inspector conn) '())
        (open-view conn (car entry) (cdr entry))))))

(defmethod repl-inspect-result ((conn shell-connection) result &optional (index 0))
  (declare (ignore index))
  (require-capability conn :inspect 'repl-inspect-result)
  (setf (shell-inspector conn) '())
  (open-view conn
             (make-instance 'inspector-view
                            :title (format nil "exit status ~{~A~^ ~}~:[~; (interrupted)~]"
                                           (eval-result-values result) (eval-result-aborted-p result))
                            :parts (list (text-part (eval-result-output result))))
             '()))

(defmethod repl-inspect-part ((conn shell-connection) index)
  (require-capability conn :inspect 'repl-inspect-part)
  (let ((child (nth index (cdr (first (shell-inspector conn))))))
    (unless child
      (refuse (princ-to-string index) "the inspector has no such part"))
    (open-view conn
               (make-instance 'inspector-view :title (car child)
                                              :parts (list (text-part (cdr child))))
               '())))

(defmethod repl-inspector-pop ((conn shell-connection))
  (require-capability conn :inspect 'repl-inspector-pop)
  (when (rest (shell-inspector conn))
    (push (pop (shell-inspector conn)) (shell-inspector-forward conn))
    (car (first (shell-inspector conn)))))

(defmethod repl-inspector-next ((conn shell-connection))
  (require-capability conn :inspect 'repl-inspector-next)
  (when (shell-inspector-forward conn)
    (push (pop (shell-inspector-forward conn)) (shell-inspector conn))
    (car (first (shell-inspector conn)))))

;;; Jobs as threads. Index 0 is the shell itself.

(defmethod repl-list-threads ((conn shell-connection))
  (require-capability conn :threads 'repl-list-threads)
  (multiple-value-bind (status out) (call-helper conn "__rbs_jobs")
    (declare (ignore status))
    (cons (make-instance 'thread-info :index 0 :id (getf (shell-info conn) :pid)
                                      :name (getf (shell-info conn) :implementation)
                                      :status "shell")
          (loop for (number pid status command) in (parse-jobs out)
                collect (make-instance 'thread-info :index number :id pid
                                                    :name command :status status)))))

(defmethod repl-kill-thread ((conn shell-connection) index)
  (require-capability conn :kill-thread 'repl-kill-thread)
  (check-type index (integer 0))
  (when (zerop index)
    (refuse "0" "job 0 is the shell itself: use repl-disconnect"))
  (multiple-value-bind (status out err)
      (call-helper conn "__rbs_kill" :arguments (list (princ-to-string index)))
    (declare (ignore out))
    (unless (= status 0)
      (refuse (princ-to-string index) "~A" (trim err)))
    t))
