(in-package #:repl-backend-shell)

;;; One long-lived shell process. Requests are lines on its stdin; replies
;;; are lines on its stdout, which user code never sees: user output goes to
;;; per-request files in the session directory.

(defclass shell-backend (repl-backend)
  ((program :initarg :program :initform "bash" :reader shell-backend-program
            :type string
            :documentation "Shell to run. The default bash falls back to sh when it is not on PATH."))
  (:documentation "A persistent shell session: bash, or a POSIX sh with fewer capabilities."))

(defun make-shell-backend (&key (program "bash"))
  "A backend that runs PROGRAM (a name on PATH or a path) as the session shell."
  (check-type program string)
  (make-instance 'shell-backend :program program))

(defclass shell-connection (session-connection)
  ((directory :initarg :directory :reader shell-directory :type string
              :documentation "Native namestring of the session's private directory, with the trailing slash.")
   (tag :initarg :tag :reader shell-tag :type string
        :documentation "Prefix of the shell's control lines and of its PS4.")
   (input :initarg :input :accessor shell-input :documentation "The shell's stdin.")
   (group :initarg :group :initform nil :reader shell-group-p
          :documentation "True when the shell leads its own process group.")
   (request-lock :initform (bt2:make-lock :name "shell requests") :reader request-lock)
   (request-cv :initform (bt2:make-condition-variable :name "shell replies") :reader request-cv)
   (pending :initform (make-hash-table) :reader shell-pending
            :documentation "Request id → (:WAITING), (:ABANDONED) or (:DONE reply).")
   (next-id :initform 0 :accessor shell-next-id)
   (ready :initform nil :accessor shell-ready-p)
   (exit-reason :initform nil :accessor shell-exit-reason)
   (info :initform '() :accessor shell-info :documentation "Plist reported by the shell at start.")
   (capabilities :initform '() :accessor shell-capabilities)
   (tail-lock :initform (bt2:make-lock :name "shell background output") :reader tail-lock)
   (tail-cv :initform (bt2:make-condition-variable :name "shell watch") :reader tail-cv)
   (watched :initform '() :accessor shell-watched
            :documentation "(PATH . OFFSET) of output files a background job may still write to.")
   (trace-offset :initform 0 :accessor shell-trace-offset)
   (traced :initform '() :accessor shell-traced :documentation "Names of traced functions.")
   (trace-all :initform nil :accessor shell-trace-all-p)
   (inspector :initform '() :accessor shell-inspector
              :documentation "Inspector entries (VIEW . CHILDREN), innermost first.")
   (inspector-forward :initform '() :accessor shell-inspector-forward)
   (origins :initform (make-hash-table :test 'equal) :reader shell-origins
            :documentation "Code file of a REPL-COMPILE-STRING → (FILENAME . LINE)."))
  (:documentation "A session with one shell process."))

(defmethod print-object ((conn shell-connection) stream)
  (print-unreadable-object (conn stream :type t)
    (format stream "~A~:[~; closed~]" (getf (shell-info conn) :implementation)
            (session-closed-p conn))))

;;; Files of the session directory

(defun session-path (conn name)
  (concatenate 'string (shell-directory conn) name))

(defun request-path (conn id type)
  (session-path conn (format nil "~D.~A" id type)))

(defun native-file (namestring)
  (uiop:parse-native-namestring namestring))

(defun delete-native-file (namestring)
  (ignore-errors (uiop:delete-file-if-exists (native-file namestring))))

(defun read-octets (namestring &optional (start 0))
  "Octets of the file from START; none when it does not exist."
  (or (ignore-errors
       (with-open-file (in (native-file namestring) :element-type '(unsigned-byte 8)
                                                    :if-does-not-exist nil)
         (when in
           (let* ((count (max 0 (- (file-length in) start)))
                  (buffer (make-array count :element-type '(unsigned-byte 8))))
             (file-position in start)
             (subseq buffer 0 (read-sequence buffer in))))))
      (make-array 0 :element-type '(unsigned-byte 8))))

(defun decode (octets)
  "UTF-8 text; bytes that are not UTF-8 become replacement characters."
  (babel:octets-to-string octets :encoding :utf-8 :errorp nil))

(defun read-text (namestring &optional (start 0))
  "→ (values TEXT OCTET-COUNT)."
  (let ((octets (read-octets namestring start)))
    (values (decode octets) (length octets))))

(defun write-text (namestring text)
  (with-open-file (out (native-file namestring) :direction :output :if-exists :supersede
                                                :external-format :utf-8)
    (write-string text out)
    (unless (and (plusp (length text)) (char= (char text (1- (length text))) #\Newline))
      (terpri out))))

;;; Background output: files of finished requests that a job still holds,
;;; and the trace file.

(defun read-trace (conn)
  "New complete lines of the trace file as event texts. Call with the tail lock held."
  (let* ((octets (read-octets (session-path conn "trace") (shell-trace-offset conn)))
         (end (position 10 octets :from-end t)))
    (when end
      (incf (shell-trace-offset conn) (1+ end))
      (loop for line in (split-lines (decode (subseq octets 0 (1+ end))))
            for text = (or (trace-line-text line (shell-tag conn)) line)
            when (stringp text) collect text))))

(defun deliver (conn texts traces)
  (dolist (text texts) (session-note-output conn text))
  (dolist (trace traces) (session-note-event conn :trace trace)))

(defun poll-background (conn &key forget)
  "Deliver what background jobs wrote. With FORGET the watched files are
deleted: no job is left to write to them."
  (let ((texts '()) (traces '()))
    (bt2:with-lock-held ((tail-lock conn))
      (dolist (entry (shell-watched conn))
        (multiple-value-bind (text count) (read-text (car entry) (cdr entry))
          (incf (cdr entry) count)
          (when (plusp count) (push text texts)))
        (when forget (delete-native-file (car entry))))
      (when forget (setf (shell-watched conn) '()))
      (setf traces (read-trace conn)))
    (deliver conn (nreverse texts) traces)))

(defun watch (conn namestring offset)
  (bt2:with-lock-held ((tail-lock conn))
    (setf (shell-watched conn) (append (shell-watched conn) (list (cons namestring offset))))
    (bt2:condition-notify (tail-cv conn))))

(defun tail-loop (conn)
  (loop until (session-closed-p conn)
        do (bt2:with-lock-held ((tail-lock conn))
             (bt2:condition-wait (tail-cv conn) (tail-lock conn)
                                 :timeout (if (shell-watched conn) 0.2 10)))
           (unless (session-closed-p conn)
             (poll-background conn))))

;;; Requests

(defun closed-error (conn)
  (error 'repl-connection-error
         :message (or (shell-exit-reason conn) "the shell session is closed")))

(defun send-request (conn line-function &key code)
  "Queue a request: CODE goes to the request's code file, then the line
\(LINE-FUNCTION id) to the shell. → id."
  (bt2:with-lock-held ((request-lock conn))
    (when (session-closed-p conn) (closed-error conn))
    (let ((id (incf (shell-next-id conn))))
      (when code (write-text (request-path conn id "code") code))
      (setf (gethash id (shell-pending conn)) (list :waiting))
      (handler-case
          (let ((stream (shell-input conn)))
            (write-line (funcall line-function id) stream)
            (finish-output stream))
        (stream-error (e)
          (remhash id (shell-pending conn))
          (error 'repl-connection-error :message "cannot write to the shell" :cause e)))
      id)))

(defun collect-output (conn id reply)
  "Output of finished request ID. → (values STDOUT STDERR)."
  (let ((out-path (request-path conn id "out"))
        (err-path (request-path conn id "err"))
        (jobs (getf reply :jobs)))
    (multiple-value-bind (out out-count) (read-text out-path)
      (multiple-value-bind (err err-count) (read-text err-path)
        (delete-native-file (request-path conn id "code"))
        (cond ((eq jobs t)
               ;; a background job may still write: keep the files
               (watch conn out-path out-count)
               (watch conn err-path err-count))
              (t (delete-native-file out-path)
                 (delete-native-file err-path)))
        ;; trace entries of this request; older files once no job is left
        (poll-background conn :forget (null jobs))
        (values out err)))))

(defun discard-request (conn id reply)
  "Nobody waits for request ID any more: its output is background output."
  (multiple-value-bind (out err) (collect-output conn id reply)
    (multiple-value-bind (err traces) (split-trace err (shell-tag conn))
      (deliver conn (list out err) traces))))

(defun complete-request (conn id reply)
  (let ((abandoned nil))
    (bt2:with-lock-held ((request-lock conn))
      (let ((cell (gethash id (shell-pending conn))))
        (cond ((null cell))
              ((eq (first cell) :abandoned)
               (remhash id (shell-pending conn))
               (setf abandoned t))
              (t (setf (gethash id (shell-pending conn)) (list :done reply)))))
      (bt2:condition-broadcast (request-cv conn)))
    (when abandoned (discard-request conn id reply))))

(defun abandon-request (conn id)
  (let ((reply nil))
    (bt2:with-lock-held ((request-lock conn))
      (let ((cell (gethash id (shell-pending conn))))
        (case (first cell)
          (:waiting (setf (gethash id (shell-pending conn)) (list :abandoned)))
          (:done (remhash id (shell-pending conn))
           (setf reply (second cell))))))
    (when reply (discard-request conn id reply))))

(defun busy-p (conn)
  "True while the shell has a request it has not answered."
  (bt2:with-lock-held ((request-lock conn))
    (plusp (hash-table-count (shell-pending conn)))))

(defun interrupt-shell (conn)
  "SIGINT to the shell's process group; SIGCONT in case a job is stopped."
  (let ((pid (getf (shell-info conn) :group)))
    (process-protocol:run (list (find-program "sh") "-c"
                                (format nil "kill -INT -~D; kill -CONT -~D" pid pid))
                          :output nil :error-output nil :timeout 10)
    t))

(defun deadline-after (seconds)
  (and seconds (+ (get-internal-real-time) (round (* seconds internal-time-units-per-second)))))

(defun await-reply (conn id timeout)
  "Wait for the reply to request ID. → reply plist (:STATUS :INTERRUPTED :JOBS).
After TIMEOUT seconds signals REPL-TIMEOUT with the restarts KEEP-WAITING and
INTERRUPT; a caller that unwinds abandons the request."
  (let ((deadline (deadline-after timeout)) (finished nil))
    (unwind-protect
         (loop
           (multiple-value-bind (state reply)
               (bt2:with-lock-held ((request-lock conn))
                 (loop
                   (let ((cell (gethash id (shell-pending conn))))
                     (cond ((eq (first cell) :done)
                            (remhash id (shell-pending conn))
                            (return (values :done (second cell))))
                           ((session-closed-p conn)
                            (remhash id (shell-pending conn))
                            (return :closed))
                           ((and deadline (>= (get-internal-real-time) deadline))
                            (return :timeout))
                           (t (bt2:condition-wait
                               (request-cv conn) (request-lock conn)
                               :timeout (if deadline
                                            (max 0.01 (/ (- deadline (get-internal-real-time))
                                                         internal-time-units-per-second))
                                            1)))))))
             (ecase state
               (:done (setf finished t)
                (return reply))
               (:closed (setf finished t)
                (closed-error conn))
               (:timeout
                (restart-case (error 'repl-timeout :seconds timeout :request id)
                  (keep-waiting ()
                    :report "Keep waiting for the shell"
                    (setf deadline (deadline-after timeout)))
                  (interrupt ()
                    :report "Interrupt the running command"
                    :test (lambda (condition)
                            (declare (ignore condition))
                            (repl-capability-p conn :interrupt))
                    (interrupt-shell conn)
                    (setf deadline (deadline-after timeout))))))))
      (unless finished (abandon-request conn id)))))

(defun call-helper (conn function &key arguments context code (timeout *repl-timeout*))
  "Run helper FUNCTION in the shell. ARGUMENTS is a list of strings, or a
function of the request id that returns one. → (values STATUS STDOUT STDERR ID)."
  (let* ((id (send-request
              conn
              (lambda (id)
                (format nil "__rbs_run ~D~@[ __rbs_in ~A~] ~A~{ ~A~}" id
                        (and context (shell-quote context))
                        function
                        (mapcar #'shell-quote
                                (if (functionp arguments) (funcall arguments id) arguments))))
              :code code))
         (reply (await-reply conn id timeout)))
    (multiple-value-bind (out err) (collect-output conn id reply)
      (values (or (parse-integer (getf reply :status) :junk-allowed t) -1) out err id))))

(defun run-code (conn code &key context (timeout *repl-timeout*))
  "Source CODE in the session shell, in directory CONTEXT for this call.
→ (values EVAL-RESULT STATUS STDERR ID)."
  (let* ((id (send-request
              conn
              (lambda (id)
                (format nil "__rbs_pre ~D ~A && . \"$__rbs_code\" </dev/null >>\"$__rbs_out\" 2>>\"$__rbs_err\"; __rbs_post $?; eval \"$__rbs_fin\""
                        id (shell-quote (or context ""))))
              :code code))
         (reply (await-reply conn id timeout)))
    (multiple-value-bind (out err) (collect-output conn id reply)
      (multiple-value-bind (err traces) (split-trace err (shell-tag conn))
        (deliver conn '() traces)
        (let ((interrupted (getf reply :interrupted)))
          (values (make-instance 'eval-result
                                 :values (list (getf reply :status))
                                 :output (concatenate 'string out err)
                                 :aborted interrupted
                                 :reason (and interrupted "interrupted"))
                  (or (parse-integer (getf reply :status) :junk-allowed t) -1)
                  err
                  id))))))

;;; The reader thread

(defun handle-control (conn text)
  (let ((fields (uiop:split-string text :separator " ")))
    (cond ((equal (first fields) "ready")
           (bt2:with-lock-held ((request-lock conn))
             (setf (shell-ready-p conn) t)
             (bt2:condition-broadcast (request-cv conn))))
          ((and (equal (first fields) "done") (= (length fields) 5))
           (destructuring-bind (id status interrupted jobs) (rest fields)
             (complete-request conn (or (parse-integer id :junk-allowed t) -1)
                               (list :status status
                                     :interrupted (equal interrupted "1")
                                     :jobs (cond ((equal jobs "1") t)
                                                 ((equal jobs "0") nil)
                                                 (t :unknown))))))
          (t (session-note-output conn (format nil "~A~%" text))))))

(defun note-exit (conn)
  (let ((code (ignore-errors (process-protocol:wait (connection-process conn) :timeout 2))))
    (bt2:with-lock-held ((request-lock conn))
      (unless (session-closed-p conn)
        (setf (shell-exit-reason conn) (format nil "the shell exited~@[ with status ~A~]" code)
              (session-closed-p conn) t))
      (bt2:condition-broadcast (request-cv conn)))))

(defun reader-loop (conn stream)
  (let ((prefix (concatenate 'string (shell-tag conn) " ")))
    (ignore-errors
     (loop for line = (read-line stream nil nil)
           while line
           do (if (prefixp prefix line)
                  (handle-control conn (subseq line (length prefix)))
                  ;; nothing but the helpers should write here
                  (session-note-output conn (format nil "~A~%" line)))))
    (note-exit conn)))

;;; Start and stop

(defun helper-path (name)
  (uiop:native-namestring (asdf:system-relative-pathname "repl-backend-shell" name)))

(defun default-command (backend)
  "The command for BACKEND's program: bash without rc files, or sh when bash is missing."
  (let ((program (shell-backend-program backend)))
    (multiple-value-bind (path found) (find-program program)
      (unless found
        (when (equal program "bash")
          (multiple-value-setq (path found) (find-program "sh")))
        (unless found
          (error 'repl-spawn-error :message (format nil "~A is not on PATH" program))))
      (if (equal (pathname-name (native-file path)) "bash")
          (list path "--noprofile" "--norc")
          (list path)))))

(defun make-session-directory ()
  (let ((directory (uiop:ensure-directory-pathname
                    (uiop:merge-pathnames*
                     (format nil "repl-shell-~36R/" (random (expt 36 10) (make-random-state t)))
                     (uiop:temporary-directory)))))
    (ensure-directories-exist directory)
    (uiop:native-namestring directory)))

(defun remove-session-directory (conn)
  (ignore-errors
   (uiop:delete-directory-tree (uiop:ensure-directory-pathname (native-file (shell-directory conn)))
                               :validate t :if-does-not-exist :ignore)))

(defun file-tail (namestring &optional (max 4000))
  (let ((text (read-text namestring)))
    (subseq text (max 0 (- (length text) max)))))

(defun wait-ready (conn timeout)
  "True once the shell loaded its helpers."
  (let ((deadline (deadline-after timeout)))
    (bt2:with-lock-held ((request-lock conn))
      (loop
        (cond ((shell-ready-p conn) (return t))
              ((session-closed-p conn) (return nil))
              ((and deadline (>= (get-internal-real-time) deadline)) (return nil))
              (t (bt2:condition-wait (request-cv conn) (request-lock conn) :timeout 0.1)))))))

(defun parse-info (text)
  "KEY=VALUE lines → alist."
  (loop for line in (split-lines text)
        for at = (position #\= line)
        when at collect (cons (subseq line 0 at) (subseq line (1+ at)))))

(defun shell-capability-list (bash interrupt)
  (append '(:eval :output :eval-context :load-unit :reload-unit :compile-string :compile-file
            :compiler-notes :redefine-function :describe :trace-all)
          (when bash
            '(:inspect :documentation :arglist :completions :apropos :find-definitions
              :macroexpand :trace-function :trace-values :threads :kill-thread))
          (when (and bash interrupt) '(:interrupt))))

(defun load-info (conn program)
  "Ask the shell what it is; set the connection's info and capabilities."
  (multiple-value-bind (status out) (call-helper conn "__rbs_info" :timeout 30)
    (declare (ignore status))
    (let* ((alist (parse-info out))
           (version (cdr (assoc "bash" alist :test #'string=)))
           (major (parse-integer (or (cdr (assoc "major" alist :test #'string=)) "") :junk-allowed t))
           (minor (parse-integer (or (cdr (assoc "minor" alist :test #'string=)) "") :junk-allowed t))
           (process (connection-process conn))
           (group (and (shell-group-p conn) (process-protocol:pid process))))
      (setf (shell-info conn)
            (list :implementation (if version "bash" (pathname-name (native-file program)))
                  :version version
                  :pid (or (parse-integer (or (cdr (assoc "pid" alist :test #'string=)) "")
                                          :junk-allowed t)
                           (process-protocol:pid process))
                  :group group
                  :features (append (when (assoc "posix" alist :test #'string=) '("posix-mode"))
                                    (when (and major (>= major 4)) '("associative-arrays"))
                                    (when (and major minor (or (> major 4) (and (= major 4) (>= minor 1))))
                                      '("xtrace-fd"))))
            (shell-capabilities conn) (shell-capability-list (and version t) (and group t))))))

(defun start-thread (conn function name)
  (bt2:make-thread function :name (format nil "repl-backend-shell ~A ~A" name (shell-tag conn))))

(defun stop-shell (conn kill)
  "End the shell process: its whole group with KILL, else the shell alone."
  (let ((process (connection-process conn)))
    (ignore-errors (close (shell-input conn)))
    (when process
      (cond (kill (ignore-errors
                   (process-protocol:kill process :force t :tree (and (shell-group-p conn) t))))
            (t (unless (ignore-errors (process-protocol:wait process :timeout 2))
                 (ignore-errors (process-protocol:kill process :force t)))))
      (ignore-errors (process-protocol:wait process :timeout 5)))))

(defmethod repl-spawn ((backend shell-backend) &key command directory env (timeout 30))
  (let* ((command (or command (default-command backend)))
         (session-directory (make-session-directory))
         (tag (format nil "rbs~36,6,'0R" (random (expt 36 6) (make-random-state t))))
         (conn nil))
    (handler-case
        (let* ((group (and (process-protocol:supports-p :process-group) t))
               (process (process-protocol:launch
                         command :directory directory :env env :process-group group
                                 :error-output (native-file
                                                (concatenate 'string session-directory "shell.err")))))
          (setf conn (make-instance 'shell-connection
                                    :backend backend :process process :group group
                                    :directory session-directory :tag tag
                                    :input (process-protocol:stdin process))))
      ;; SBCL's RUN-PROGRAM signals a SIMPLE-ERROR for a missing program
      ((or process-protocol:process-error file-error simple-error) (e)
        (ignore-errors
         (uiop:delete-directory-tree (uiop:ensure-directory-pathname (native-file session-directory))
                                     :validate t :if-does-not-exist :ignore))
        (error 'repl-spawn-error :message (format nil "cannot run ~{~A~^ ~}" command) :cause e)))
    (let ((stream (process-protocol:stdout (connection-process conn)))
          (started nil))
      (start-thread conn (lambda () (reader-loop conn stream)) "reader")
      (unwind-protect
           (progn
             (handler-case
                 (let ((input (shell-input conn)))
                   (format input ". ~A~%__rbs_init ~A ~A ~A ~A~%"
                           (shell-quote (helper-path "shell/session.sh"))
                           (shell-quote (string-right-trim "/" session-directory))
                           tag
                           (shell-quote (first command))
                           (shell-quote (helper-path "shell/session-bash.sh")))
                   (finish-output input))
               (stream-error () nil))
             (unless (wait-ready conn timeout)
               (let ((log (file-tail (session-path conn "shell.err"))))
                 (error 'repl-spawn-error
                        :message (or (shell-exit-reason conn)
                                     (format nil "the shell did not load its helpers within ~D s" timeout))
                        :log (and (plusp (length log)) log))))
             (load-info conn (first command))
             (start-thread conn (lambda () (tail-loop conn)) "tail")
             (setf started t)
             conn)
        (unless started (repl-disconnect conn :kill t))))))

(defmethod repl-connect ((backend shell-backend) &key host port)
  (declare (ignore host port))
  (error 'repl-not-supported :operation 'repl-connect))

(defmethod repl-disconnect ((conn shell-connection) &key kill)
  (let ((was-open nil))
    (bt2:with-lock-held ((request-lock conn))
      (unless (session-closed-p conn)
        (setf was-open t
              (session-closed-p conn) t))
      (bt2:condition-broadcast (request-cv conn)))
    (when (or was-open kill)
      (stop-shell conn kill))
    (bt2:with-lock-held ((tail-lock conn))
      (bt2:condition-notify (tail-cv conn)))
    (remove-session-directory conn)
    t))
