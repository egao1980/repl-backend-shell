(in-package #:repl-backend-shell/tests)

;;; Live sessions. Most tests run once per shell that is installed: the bash
;;; on PATH, /bin/bash when it is another version, zsh. A test whose shell is
;;; not installed is skipped; a check of a capability runs when the
;;; connection has it.

(defun installed-p (program)
  (nth-value 1 (find-program program)))

(defun shell-version (program)
  "What PROGRAM says its version is, or NIL when it does not run."
  (handler-case
      (trim-text (nth-value 1 (process-protocol:run
                               (list program "-c" "echo \"${BASH_VERSION-}${ZSH_VERSION-}\"")
                               :output :string :error-output nil :timeout 20)))
    (error () nil)))

(defun trim-text (text)
  (string-trim '(#\Space #\Newline #\Return) text))

(defun bash-programs ()
  "The bash on PATH, and /bin/bash when it is another version."
  (let* ((path (and (installed-p "bash") "bash"))
         (system (and (not (uiop:os-windows-p)) (uiop:file-exists-p "/bin/bash") "/bin/bash")))
    (cond ((and path system (not (equal (shell-version path) (shell-version system))))
           (list path system))
          (path (list path))
          (system (list system))
          (t '()))))

(defun posix-shell ()
  "A shell that is not bash, when there is one."
  (if (installed-p "dash") "dash" "sh"))

(defun shell-programs (kind)
  (ecase kind
    (:bash (bash-programs))
    (:zsh (and (installed-p "zsh") (list "zsh")))
    (:posix (and (installed-p (posix-shell)) (list (posix-shell))))
    (:sh (and (installed-p "sh") (list "sh")))))

(defun call-with-session (program function)
  (let ((conn (repl-spawn (make-shell-backend :program program))))
    (unwind-protect (funcall function conn)
      (repl-disconnect conn :kill t))))

(defun call-with-sessions (kinds function)
  (process-backend-uiop:use-uiop-process-backend)
  (let ((programs (loop for kind in kinds append (shell-programs kind))))
    (if programs
        (dolist (program programs)
          (testing (format nil "~A ~@[~A~]" program (shell-version program))
            (call-with-session program function)))
        (skip (format nil "no shell of ~{~(~A~)~^, ~} is installed" kinds)))))

(defmacro with-sessions ((conn &rest kinds) &body body)
  "Run BODY with a fresh session of every installed shell of KINDS (default: bash and zsh)."
  `(call-with-sessions ',(or kinds '(:bash :zsh)) (lambda (,conn) ,@body)))

(defun kind (conn)
  (getf (repl-backend-shell::shell-info conn) :kind))

(defun feature-p (conn feature)
  (and (member feature (connection-info-features (repl-connection-info conn)) :test #'string=) t))

(defmacro when-capable ((conn capability) &body body)
  `(if (repl-capability-p ,conn ,capability)
       (progn ,@body)
       (skip (format nil "this session has no ~(~S~)" ,capability))))

(defun out (conn code &rest keys)
  (eval-result-output (apply #'repl-eval conn code keys)))

(defun status (conn code &rest keys)
  (first (eval-result-values (apply #'repl-eval conn code keys))))

(defun shell-namestring (path)
  (repl-backend-shell::shell-path (uiop:native-namestring path)))

(defun write-file (path &rest lines)
  (with-open-file (stream path :direction :output :if-exists :supersede :external-format :utf-8)
    (format stream "~{~A~%~}" lines))
  (shell-namestring path))

(defmacro with-temporary-directory ((directory) &body body)
  `(let ((,directory (uiop:ensure-directory-pathname
                      (uiop:merge-pathnames*
                       (format nil "repl-shell-test-~36R/" (random (expt 36 8) (make-random-state t)))
                       (uiop:temporary-directory)))))
     (ensure-directories-exist ,directory)
     (unwind-protect (progn ,@body)
       (uiop:delete-directory-tree ,directory :validate t :if-does-not-exist :ignore))))

(defun wait-for (predicate &optional (seconds 5))
  (loop with deadline = (+ (get-internal-real-time) (* seconds internal-time-units-per-second))
        thereis (funcall predicate)
        until (> (get-internal-real-time) deadline)
        do (sleep 0.05)))

(defun trace-events (conn)
  (loop for event in (repl-events conn :clear t)
        when (eq (repl-event-kind event) :trace)
          collect (repl-event-data event)))

(defun interrupted (conn code &rest keys)
  "Evaluate CODE in another thread, interrupt it. → the result."
  (let* ((result nil)
         (worker (bt2:make-thread
                  (lambda () (setf result (apply #'repl-eval conn code :timeout 30 keys))))))
    (sleep 0.7)
    (ok (repl-interrupt conn))
    (bt2:join-thread worker)
    result))

;;; Conformance

(defun load-unit-phrase (conn directory)
  (declare (ignore conn))
  (list (write-file (merge-pathnames "unit.sh" directory)
                    "# a unit"
                    "conformance_unit_f() { echo unit-loaded; }")
        "conformance_unit_f" "unit-loaded" "conformance_unit_f"))

(defparameter *bad-code* "conformance_b() { echo ) ; }"
  "A parse error in bash, zsh and dash.")

(defparameter *sh-phrases*
  (list :value '("true" "0")
        :output '("echo hi" "hi")
        :state '("conformance_s=41" "echo $((conformance_s + 1))" "42")
        :long "while :; do sleep 0.1; done"
        :context '("/usr" "pwd" "/usr")
        :load-unit 'load-unit-phrase
        :redefine '("conformance_r() { echo one; }" "conformance_r() { echo two; }" "conformance_r"
                    "one" "two")
        :bad-code (list *bad-code* 1)
        :describe '("cd" "builtin")
        :concurrent
        (lambda (i)
          (list (format nil "echo c~D-out; (exit ~D)" i (mod i 200))
                (format nil "~D" (mod i 200))
                (format nil "c~D-out" i)))
        :compile-file
        (lambda (conn directory)
          (declare (ignore conn))
          (list (write-file (merge-pathnames "file.sh" directory) "conformance_file_f() { echo from-file; }")
                "conformance_file_f" "from-file"))
        :reload-unit
        (lambda (conn directory version)
          (declare (ignore conn))
          (list (write-file (merge-pathnames "reload.sh" directory)
                            (format nil "conformance_reload_f() { echo version-~D; }" version))
                "conformance_reload_f" (format nil "version-~D" version)))
        :kill-thread
        '("sleep 600 &" "sleep 600"))
  "Phrases any POSIX shell passes.")

(defparameter *full-phrases*
  (append (list :state '("conformance_s=41; conformance_arr=(a b c)" "echo $((conformance_s + 1))" "42")
                :inspect '("conformance_arr" "array")
                :documentation '("cd" "directory")
                :arglist '("cd" "dir")
                :completions '("ech" "echo")
                :apropos '("conformance_r" "conformance_r")
                :macroexpand '("echo $conformance_s" "echo 41")
                :trace '("conformance_r" "conformance_r" "> conformance_r")
                :inspect-result
                '("(exit 3)" "exit status 3")
                :trace-values
                '("conformance_r" "conformance_r 4 five" "> conformance_r 4 five" "< conformance_r = 0"))
          *sh-phrases*)
  "Phrases for bash and zsh; a check runs when the session has its capability.")

(defparameter *common-capabilities*
  '(:eval :output :eval-context :load-unit :reload-unit :compile-string :compile-file
    :compiler-notes :redefine-function :inspect :describe :completions :apropos
    :find-definitions :macroexpand :trace-function :trace-all :trace-values :threads :kill-thread)
  "What bash and zsh both have. :INTERRUPT comes on top where signals reach the shell.")

(deftest shell-conformance
  (with-sessions (conn)
    (testing "capabilities"
      (let ((capabilities (repl-capabilities conn)))
        (ok (null (set-difference *common-capabilities* capabilities)))
        (ok (null (intersection '(:break-on-error :backtrace :step :restarts :namespaces :xref :channels)
                                capabilities)))
        (unless (uiop:os-windows-p)
          (ok (member :interrupt capabilities)))
        (if (eq (kind conn) :bash)
            (ok (subsetp '(:documentation :arglist) capabilities))
            (ok (null (intersection '(:documentation :arglist) capabilities))
                "zsh has no help text outside its line editor"))))
    (repl-protocol/conformance:run-capability-conformance conn *full-phrases*)))

(deftest posix-shell-session
  (with-sessions (conn :posix)
    (testing "it evaluates and keeps state"
      (ok (equal (status conn "true") "0"))
      (ok (equal (status conn "(exit 3)") "3"))
      (repl-eval conn "posix_v=5; posix_f() { echo \"f:$posix_v\"; }")
      (ok (equal (out conn "posix_f") (format nil "f:5~%"))))
    (testing "a syntax error does not end the session"
      (let ((r (repl-eval conn "if then")))
        (ok (not (equal (first (eval-result-values r)) "0")))
        (ok (search "yntax" (eval-result-output r))))
      (ok (equal (out conn "echo $posix_v") (format nil "5~%"))))
    (testing "trace-all: xtrace lines are events"
      (repl-events conn :clear t)
      (ok (equal (repl-trace conn :all) '(":all")))
      (let ((r (repl-eval conn "posix_f; echo plain >&2")))
        (ok (equal (eval-result-output r) (format nil "f:5~%plain~%")) "the output has no trace lines")
        (ok (some (lambda (text) (search "posix_f" text)) (trace-events conn))))
      (ok (null (repl-untrace conn :all)))
      (repl-eval conn "posix_f")
      (ok (null (trace-events conn))))
    (if (eq (kind conn) :sh)
        (testing "a plain sh has the smaller capability set"
          (ok (null (intersection '(:interrupt :inspect :documentation :arglist :completions :apropos
                                    :find-definitions :macroexpand :trace-function :threads :kill-thread)
                                  (repl-capabilities conn))))
          (ok (null (set-difference '(:eval :output :eval-context :load-unit :compile-string
                                      :compiler-notes :describe :trace-all)
                                    (repl-capabilities conn))))
          (ok (signals (repl-macroexpand conn "echo $HOME") 'repl-not-supported))
          (ok (signals (repl-trace conn "posix_f") 'repl-not-supported))
          (ok (signals (repl-interrupt conn) 'repl-not-supported))
          (ok (equal "unknown" (connection-info-version (repl-connection-info conn))) "#2")
          (testing "a timeout offers no INTERRUPT restart, and the session answers afterwards"
            (let* ((offered :unset)
                   (r (handler-bind ((repl-timeout (lambda (c)
                                                     (setf offered (find-restart 'interrupt c))
                                                     (invoke-restart (find-restart 'keep-waiting c)))))
                        (repl-eval conn "sleep 1; echo finished" :timeout 0.3))))
              (ok (null offered))
              (ok (equal (eval-result-output r) (format nil "finished~%"))))))
        (skip "this sh is bash: no smaller shell to check"))
    (repl-protocol/conformance:run-capability-conformance conn *sh-phrases*)))

(deftest sh-session
  ;; sh is bash in POSIX mode on some systems, dash or another shell on others
  (with-sessions (conn :sh)
    (if (eq (kind conn) :bash)
        (ok (feature-p conn "posix-mode"))
        (ok (not (repl-capability-p conn :interrupt))))
    (testing "a syntax error does not end the session"
      (ok (not (equal (status conn "if then") "0")))
      (ok (equal (status conn "true") "0")))
    (repl-protocol/conformance:run-capability-conformance
     conn (if (eq (kind conn) :sh) *sh-phrases* *full-phrases*))))

;;; What conformance does not cover

(deftest connection-info
  (with-sessions (conn)
    (let ((info (repl-connection-info conn)))
      (ok (eq (connection-info-language info) :shell))
      (ok (equal (connection-info-implementation info) (if (eq (kind conn) :zsh) "zsh" "bash")))
      (ok (equal (trim-text (out conn "echo \"${BASH_VERSION-}${ZSH_VERSION-}\""))
                 (connection-info-version info)))
      (ok (integerp (connection-info-pid info)))
      (ok (equal (out conn "echo $$") (format nil "~D~%" (connection-info-pid info))))
      (ok (stringp (connection-info-context info))))
    (repl-eval conn "cd /usr")
    (ok (equal (connection-info-context (repl-connection-info conn)) "/usr"))
    (ok (signals (repl-connect (make-shell-backend)) 'repl-not-supported))))

(deftest spawn-errors
  (process-backend-uiop:use-uiop-process-backend)
  (ok (signals (repl-spawn (make-shell-backend :program "no-such-shell-program")) 'repl-spawn-error))
  (ok (signals (repl-spawn (make-shell-backend) :command '("/no/such/dir/shell")) 'repl-spawn-error)))

(deftest odd-session-directory
  ;; a space, a tilde, a quote and a dollar in the path of every session file
  (with-temporary-directory (root)
    (let* ((odd (ensure-directories-exist
                 (uiop:merge-pathnames* (uiop:parse-unix-namestring "sp ace ~tilde 'q $d/") root)))
           (*session-root* odd))
      (with-sessions (conn :bash :zsh :posix)
        (ok (search "sp ace ~tilde 'q $d" (repl-backend-shell::shell-directory conn)))
        (testing "eval, context, state"
          (ok (equal (out conn "odd_v=1; echo out; echo err >&2") (format nil "out~%err~%")))
          (ok (equal (out conn "pwd" :context "/usr") (format nil "/usr~%")))
          (ok (equal (out conn "echo $odd_v") (format nil "1~%"))))
        (testing "a unit and a context in the odd directory"
          (let ((unit (write-file (merge-pathnames "unit.sh" odd) "odd_f() { echo from-odd; }")))
            (ok (equal (eval-result-values (repl-load-system conn unit)) '("0")))
            (ok (equal (out conn "odd_f") (format nil "from-odd~%")))
            (ok (equal (out conn "cat unit.sh" :context odd)
                       (format nil "odd_f() { echo from-odd; }~%")))
            (when (repl-capability-p conn :find-definitions)
              (ok (equal (source-location-file
                          (xref-entry-location (first (repl-find-definitions conn "odd_f"))))
                         unit)))))
        (testing "notes of code that does not parse"
          (let ((r (repl-compile-string conn (format nil "odd_ran=1~%~A" *bad-code*))))
            (ok (not (compile-result-success-p r)))
            (ok (eql (source-location-line (compiler-note-location (first (compile-result-notes r)))) 2))))
        (testing "trace"
          (repl-events conn :clear t)
          (repl-trace conn :all)
          (ok (equal (out conn "odd_f; echo plain >&2") (format nil "from-odd~%plain~%")))
          (ok (some (lambda (text) (search "odd_f" text)) (trace-events conn)))
          (repl-untrace conn :all)
          (when (repl-capability-p conn :trace-function)
            (repl-trace conn "odd_f")
            (repl-eval conn "odd_f")
            (ok (equal (trace-events conn) '("> odd_f" "< odd_f = 0")))
            (repl-untrace conn "odd_f")))
        (when (repl-capability-p conn :macroexpand)
          (ok (equal (repl-macroexpand conn "echo $odd_v") "echo 1")))
        (when (repl-capability-p conn :interrupt)
          (testing "interrupt"
            (ok (eval-result-aborted-p (interrupted conn "while :; do sleep 0.1; done")))
            (ok (equal (out conn "echo $odd_v") (format nil "1~%")))))
        (testing "background output"
          (repl-output conn :clear t)
          (repl-eval conn "(sleep 0.3; echo odd-job) & true")
          (ok (wait-for (lambda () (search "odd-job" (repl-output conn))))))
        (let ((directory (repl-backend-shell::shell-directory conn)))
          (repl-disconnect conn :kill t)
          (ok (not (uiop:directory-exists-p
                    (uiop:ensure-directory-pathname (uiop:parse-native-namestring directory))))))))))

(deftest eval-results
  (with-sessions (conn)
    (testing "the value is the exit status; a failing command is a normal result"
      (let ((r (repl-eval conn "echo out; echo err >&2; (exit 3)")))
        (ok (equal (eval-result-values r) '("3")))
        (ok (not (eval-result-aborted-p r)))
        (ok (equal (eval-result-output r) (format nil "out~%err~%")) "stdout, then stderr")))
    (testing "user code has no stdin to wait on"
      (ok (equal (status conn "read -r line") "1")))
    (testing "a syntax error is a result too"
      (ok (not (equal (status conn "if then") "0")))
      (ok (equal (status conn "true") "0")))
    (testing "large output"
      (let ((text (out conn "i=0; while [ $i -lt 20000 ]; do echo \"line $i of a large output, padded to some length\"; i=$((i+1)); done")))
        (ok (= (count #\Newline text) 20000))
        (ok (search "line 19999 of" text))))
    (testing "no trailing newline, bytes that are not UTF-8, other alphabets"
      (ok (equal (out conn "printf 'no newline'") "no newline"))
      (let ((text (out conn "printf 'a\\377b'")))
        (ok (= (length text) 3))
        (ok (char= (char text 0) #\a))
        (ok (char= (char text 2) #\b)))
      (ok (equal (out conn "printf '%s' 'привет ≠ 日本'") "привет ≠ 日本"))
      (ok (equal (out conn "printf 'a\\tb\\r\\n\\033[0m'")
                 (coerce (list #\a #\Tab #\b #\Return #\Newline (code-char 27) #\[ #\0 #\m) 'string))))))

(deftest session-state
  (with-sessions (conn)
    (testing "variables, functions, aliases, options, positional parameters and cwd stay"
      (repl-eval conn "state_v='a b'; export STATE_E=exported; state_f() { echo \"f:$1\"; }")
      (repl-eval conn "alias state_a='echo aliased'; set -- p1 p2; cd /usr")
      (ok (equal (out conn "echo \"$state_v\"") (format nil "a b~%")))
      (ok (equal (out conn "sh -c 'echo $STATE_E'") (format nil "exported~%")))
      (ok (equal (out conn "state_f x") (format nil "f:x~%")))
      (ok (equal (out conn "state_a") (format nil "aliased~%")))
      (ok (equal (out conn "echo \"$2 $#\"") (format nil "p2 2~%")))
      (ok (equal (out conn "pwd") (format nil "/usr~%"))))
    (testing "a function is redefined in place: its callers see the new body"
      (repl-eval conn "state_inner() { echo one; }; state_outer() { state_inner; }")
      (ok (equal (out conn "state_outer") (format nil "one~%")))
      (ok (compile-result-success-p (repl-compile-string conn "state_inner() { echo two; }")))
      (ok (equal (out conn "state_outer") (format nil "two~%"))))
    (testing "options set by user code stay, and the helpers still work under them"
      (repl-eval conn "set -u")
      (ok (search "builtin" (repl-describe conn "cd")))
      (ok (equal (first (repl-completions conn "ech")) "echo"))
      (ok (equal (repl-macroexpand conn "echo ${state_unset_variable-none}") "echo none"))
      (ok (find #\u (out conn "echo $-")))
      (ok (equal (out conn "set +u; echo \"[${state_unset_variable}]\"") (format nil "[]~%"))))))

(deftest eval-context
  (with-sessions (conn)
    (repl-eval conn "cd /usr; pushd /bin >/dev/null; pushd /etc >/dev/null")
    (let ((stack (out conn "dirs")))
      (testing "the context is the directory of one call"
        (ok (equal (out conn "pwd" :context "/tmp") (format nil "/tmp~%")))
        (ok (equal (out conn "pwd" :context #p"/tmp/") (format nil "/tmp~%")) "a pathname")
        (ok (equal (out conn "pwd" :package "/usr" :context "/tmp") (format nil "/usr~%"))
            ":package wins"))
      (testing "the directory and the directory stack come back, whatever the code did"
        (repl-eval conn "cd /usr/share; pushd /usr/bin >/dev/null; pushd /usr/lib >/dev/null" :context "/tmp")
        (ok (equal (out conn "pwd") (format nil "/etc~%")))
        (ok (equal (out conn "dirs") stack))
        (repl-eval conn "popd >/dev/null; popd >/dev/null; cd /" :context "/tmp")
        (ok (equal (out conn "dirs") stack))
        (ok (equal (out conn "cd - >/dev/null; pwd; cd - >/dev/null") (format nil "/bin~%"))
            "OLDPWD too"))
      (testing "variables set under a context stay"
        (repl-eval conn "context_v=kept" :context "/tmp")
        (ok (equal (out conn "echo $context_v") (format nil "kept~%"))))
      (testing "a context that is not a directory fails the call and runs nothing"
        (let ((r (repl-eval conn "context_ran=yes" :context "/no/such/directory")))
          (ok (not (equal (first (eval-result-values r)) "0")))
          (ok (search "/no/such/directory" (eval-result-output r))))
        (ok (equal (out conn "echo \"${context_ran-no}\"") (format nil "no~%")))
        (ok (equal (out conn "dirs") stack)))
      (testing "without a context cd is session state"
        (repl-eval conn "cd /usr/bin")
        (ok (equal (out conn "pwd") (format nil "/usr/bin~%"))))
      (testing "look-ups take the context"
        (with-temporary-directory (directory)
          (write-file (merge-pathnames "context-file-a.txt" directory) "x")
          (ok (equal (repl-completions conn "./context-file" :context directory)
                     '("./context-file-a.txt"))))))))

(deftest interrupt
  (with-sessions (conn)
    (when-capable (conn :interrupt)
      (repl-eval conn "int_v=before; int_f() { echo \"f:$1\"; }")
      (testing "a program in nested functions: every frame is left"
        (let ((r (interrupted conn "int_in() { while :; do sleep 0.1; done; echo in-after; }
int_out() { int_in; echo out-after; }
echo started; int_out; echo top-after")))
          (ok (eval-result-aborted-p r))
          (ok (equal (eval-result-reason r) "interrupted"))
          (ok (equal (eval-result-output r) (format nil "started~%")))))
      (testing "the session is usable and kept its state"
        (ok (equal (out conn "echo $int_v; int_f x") (format nil "before~%f:x~%")))
        (when (eq (kind conn) :bash)
          (ok (search "off" (out conn "shopt extdebug")))
          (ok (equal (out conn "trap -p DEBUG") ""))))
      (testing "a loop of builtins"
        (ok (eval-result-aborted-p (interrupted conn "while :; do :; done; echo no")))
        (ok (equal (out conn "echo $int_v") (format nil "before~%"))))
      (testing "the context comes back after an interrupt"
        (repl-eval conn "cd /usr")
        (ok (eval-result-aborted-p (interrupted conn "cd /etc; sleep 30" :context "/tmp")))
        (ok (equal (out conn "pwd") (format nil "/usr~%"))))
      (testing "a background job is not interrupted"
        (repl-eval conn "sleep 20 & int_job=$!")
        (ok (eval-result-aborted-p (interrupted conn "sleep 30")))
        (ok (equal (status conn "kill -0 $int_job") "0"))
        (repl-eval conn "kill $int_job"))
      (testing "nothing running: nothing to interrupt"
        (ok (null (repl-interrupt conn)))
        (ok (equal (status conn "true") "0"))))))

(deftest timeout
  (with-sessions (conn)
    (when-capable (conn :interrupt)
      (testing "the INTERRUPT restart stops the command"
        (let ((r (handler-bind ((repl-timeout (lambda (c) (invoke-restart (find-restart 'interrupt c)))))
                   (repl-eval conn "while :; do sleep 0.1; done" :timeout 0.5))))
          (ok (eval-result-aborted-p r)))
        (ok (equal (status conn "true") "0"))))
    (testing "KEEP-WAITING waits for the result"
      (let* ((timeouts 0)
             (r (handler-bind ((repl-timeout (lambda (c)
                                               (incf timeouts)
                                               (invoke-restart (find-restart 'keep-waiting c)))))
                  (repl-eval conn "sleep 1; echo finished" :timeout 0.3))))
        (ok (>= timeouts 2))
        (ok (equal (eval-result-output r) (format nil "finished~%")))))
    (testing "a caller that gives up leaves a session that answers after the command"
      (ok (signals (repl-eval conn "sleep 1; echo late; give_up=1" :timeout 0.2) 'repl-timeout))
      (ok (equal (out conn "echo $give_up" :timeout 10) (format nil "1~%")))
      (ok (wait-for (lambda () (search "late" (repl-output conn))))
          "the abandoned output is background output"))))

(deftest background-output
  (with-sessions (conn)
    (repl-output conn :clear t)
    (let ((r (repl-eval conn "(sleep 0.5; echo from-the-job) & echo started")))
      (ok (equal (eval-result-output r) (format nil "started~%"))))
    (ok (wait-for (lambda () (search "from-the-job" (repl-output conn)))))
    (testing "the job's files go away once no job is left"
      (repl-eval conn "wait")
      (repl-eval conn "true")
      (ok (null (repl-backend-shell::shell-watched conn))))))

(deftest concurrent-evaluations
  (with-sessions (conn)
    (repl-eval conn "shared=0")
    (let* ((failures (list 0))
           (lock (bt2:make-lock))
           (workers (loop for worker below 2
                          collect (let ((worker worker))
                                    (bt2:make-thread
                                     (lambda ()
                                       (dotimes (i 25)
                                         (let ((expect (format nil "w~D-~D~%" worker i))
                                               (text (out conn (format nil "shared=$((shared + 1)); echo w~D-~D"
                                                                       worker i))))
                                           (unless (equal text expect)
                                             (bt2:with-lock-held (lock) (incf (first failures))))))))))))
      (mapc #'bt2:join-thread workers)
      (ok (zerop (first failures)) "every evaluation got its own output")
      (ok (equal (out conn "echo $shared") (format nil "50~%")) "none was lost or run twice"))))

(deftest compile-and-load
  (with-sessions (conn)
    (with-temporary-directory (directory)
      (testing "bad code: nothing runs, the note has the line"
        (let* ((r (repl-compile-string conn (format nil "compile_ran=yes~%compile_bad() { echo ) ; }")))
               (note (first (compile-result-notes r))))
          (ok (not (compile-result-success-p r)))
          (ok note)
          (ok (eq (compiler-note-severity note) :error))
          (ok (eql (source-location-line (compiler-note-location note)) 2))
          (ok (equal (out conn "echo \"${compile_ran-no}\"") (format nil "no~%")))))
      (testing "code that parses and fails: a warning with the status"
        (let ((r (repl-compile-string conn "compile_ok=1; (exit 4)")))
          (ok (not (compile-result-success-p r)))
          (ok (some (lambda (note) (search "exit status 4" (compiler-note-message note)))
                    (compile-result-notes r)))
          (ok (equal (out conn "echo $compile_ok") (format nil "1~%")))))
      (testing "a position in a file moves the lines"
        (let* ((file (write-file (merge-pathnames "source.sh" directory) "# one" "# two" "placeholder"))
               (r (repl-compile-string conn (format nil "compile_at() {~%  :~%}~%compile_bad2() { echo ) ; }")
                                       :filename file :position 12)))
          (ok (not (compile-result-success-p r)))
          (let ((location (compiler-note-location (first (compile-result-notes r)))))
            (ok (equal (source-location-file location) file))
            (ok (eql (source-location-line location) 6)))
          (ok (compile-result-success-p
               (repl-compile-string conn (format nil "~%compile_at() {~%  :~%}") :filename file :position 12)))
          (let ((location (xref-entry-location (first (repl-find-definitions conn "compile_at")))))
            (ok (equal (source-location-file location) file))
            (ok (eql (source-location-line location) 4)))))
      (testing "compile-file checks, then sources"
        (let* ((good (write-file (merge-pathnames "good.sh" directory) "compile_file_f() { echo from-file; }"))
               (bad (write-file (merge-pathnames "bad.sh" directory) "compile_file_ran=yes" "echo )"))
               (r (repl-compile-file conn good)))
          (ok (compile-result-success-p r))
          (ok (compile-result-loaded-p r))
          (ok (equal (out conn "compile_file_f") (format nil "from-file~%")))
          (let ((r (repl-compile-file conn bad)))
            (ok (not (compile-result-success-p r)))
            (ok (not (compile-result-loaded-p r)))
            (ok (eql (source-location-line (compiler-note-location (first (compile-result-notes r)))) 2))
            (ok (equal (source-location-file (compiler-note-location (first (compile-result-notes r)))) bad)))
          (ok (equal (out conn "echo \"${compile_file_ran-no}\"") (format nil "no~%")))
          (ok (not (compile-result-loaded-p (repl-compile-file conn good :load nil))))
          (ok (not (compile-result-success-p
                    (repl-compile-file conn (shell-namestring (merge-pathnames "missing.sh" directory))))))))
      (testing "load a unit again: its changes are picked up"
        (let ((unit (write-file (merge-pathnames "unit.sh" directory) "unit_f() { echo v1; }")))
          (ok (equal (eval-result-values (repl-load-system conn unit)) '("0")))
          (ok (equal (out conn "unit_f") (format nil "v1~%")))
          (write-file (merge-pathnames "unit.sh" directory) "unit_f() { echo v2; }")
          (repl-load-system conn unit)
          (ok (equal (out conn "unit_f") (format nil "v2~%")))
          (testing "by a name relative to the directory"
            (repl-eval conn (format nil "cd ~A" (shell-quote (shell-namestring directory))))
            (write-file (merge-pathnames "unit.sh" directory) "unit_f() { echo v3; }")
            (ok (equal (eval-result-values (repl-load-system conn "unit.sh")) '("0")))
            (ok (equal (out conn "unit_f") (format nil "v3~%"))))
          (testing "a missing unit is a failed result"
            (let ((r (repl-load-system conn "no-such-unit.sh")))
              (ok (equal (eval-result-values r) '("1")))
              (ok (search "no-such-unit.sh" (eval-result-output r))))))))))

(deftest find-definitions
  (with-sessions (conn)
    (with-temporary-directory (directory)
      (let ((file (write-file (merge-pathnames "defs.sh" directory)
                              "# line 1" "" "defs_f() {" "  echo f" "}" "defs_g() { :; }")))
        (repl-load-system conn file)
        (testing "a function from a file: file and line"
          (let ((found (repl-find-definitions conn "defs_f")))
            (ok (= (length found) 1))
            (ok (search "function" (xref-entry-name (first found))))
            (ok (equal (source-location-file (xref-entry-location (first found))) file))
            (ok (eql (source-location-line (xref-entry-location (first found))) 3)))
          (ok (eql (source-location-line (xref-entry-location (first (repl-find-definitions conn "defs_g"))))
                   6)))
        (testing "a function from an evaluation has no file"
          (repl-eval conn "defs_e() { :; }")
          (let ((location (xref-entry-location (first (repl-find-definitions conn "defs_e")))))
            (ok (null (source-location-file location)))
            (ok (source-location-error location))))
        (testing "a program: its path; a builtin; an unknown name"
          (let ((found (repl-find-definitions conn "ls")))
            (ok (plusp (length found)))
            (ok (equal (status conn (format nil "test -x ~A"
                                            (shell-quote (source-location-file
                                                          (xref-entry-location (first found))))))
                       "0")))
          (ok (search "builtin" (xref-entry-name (first (repl-find-definitions conn "cd")))))
          (ok (null (repl-find-definitions conn "defs_no_such_name"))))))))

(deftest look-up
  (with-sessions (conn)
    (repl-eval conn "look_v='a value'; look_f() { echo \"$1\"; }; alias look_a='ls -l'")
    (testing "describe"
      (ok (search "look_v" (repl-describe conn "look_v")))
      (ok (search "a value" (repl-describe conn "look_v")))
      (ok (search "function" (repl-describe conn "look_f")))
      (ok (search "ls -l" (repl-describe conn "look_a")))
      (ok (search (if (eq (kind conn) :zsh) "reserved word" "keyword") (repl-describe conn "if")))
      (ok (search "/" (repl-describe conn "ls")))
      (ok (null (repl-describe conn "look_no_such_name"))))
    (testing "documentation and arglist"
      (cond ((repl-capability-p conn :documentation)
             (ok (search "exit" (repl-documentation conn "exit") :test #'char-equal))
             (ok (null (repl-documentation conn "look_f")))
             (ok (search "look_f" (repl-arglist conn "look_f")))
             (ok (search "$@" (repl-arglist conn "look_f")))
             (ok (not (search "cd:" (repl-arglist conn "cd"))))
             (ok (null (repl-arglist conn "ls"))))
            (t (ok (signals (repl-documentation conn "exit") 'repl-not-supported))
               (ok (signals (repl-arglist conn "cd") 'repl-not-supported)))))
    (testing "completions and apropos"
      (ok (equal (repl-completions conn "look_") '("look_a" "look_f")))
      (ok (equal (repl-completions conn "$look_") '("$look_v")))
      (ok (null (repl-completions conn "look_no_such")))
      (ok (subsetp '("look_a" "look_f" "look_v") (repl-apropos conn "OOK_") :test #'string=))
      (ok (null (repl-apropos conn "look_no_such_name_anywhere"))))))

(defparameter *helper-builtins*
  '((:bash "type" "help" "compgen" "declare" "alias" "shopt" "trap" "eval" "shift" "set"
           "unset" "read" "jobs" "kill" "printf" "cd")
    (:zsh "print" "printf" "functions" "whence" "emulate" "setopt" "unfunction" "set" "shift"
          "eval" "trap" "jobs" "kill" "cd"))
  "Builtins the helpers call, per shell. A session function of the same name
must not run on a helper call.")

(defun shadow-code (kind marker)
  "Code that defines a function for every builtin and program the helpers call,
and aliases for some: each one notes its name in MARKER and does its job."
  (format nil "~{~A~%~}"
          (append
           (list (format nil "shadow_m=~A" (shell-quote (shell-namestring marker))))
           (mapcar (lambda (name)
                     (format nil "~A() { echo ~A >>\"$shadow_m\"; builtin ~A \"$@\"; }" name name name))
                   (cdr (assoc kind *helper-builtins*)))
           (mapcar (lambda (name)
                     (format nil "~A() { echo ~A >>\"$shadow_m\"; command ~A \"$@\"; }" name name name))
                   '("sort" "grep" "uname" "ps" "awk"))
           (mapcar (lambda (name)
                     (format nil "alias ~A='echo alias-~A >>\"$shadow_m\"; ~A'" name name name))
                   '("type" "sort" "builtin" "command" "eval" "__rbs_run" "__rbs_pre" "__rbs_post")))))

(defun marker-text (marker)
  (and (uiop:file-exists-p marker) (uiop:read-file-string marker)))

(deftest look-ups-run-no-session-code
  (with-sessions (conn)
    (with-temporary-directory (directory)
      (let ((marker (merge-pathnames "ran" directory)))
        (repl-eval conn "look_s_v='a value'; look_s_f() { :; }")
        (repl-eval conn (shadow-code (kind conn) marker))
        (repl-eval conn "trap 'echo debug-trap >>\"$shadow_m\"' DEBUG; trap 'echo err-trap >>\"$shadow_m\"' ERR")
        (uiop:delete-file-if-exists marker)
        (testing "look-ups give the right answers"
          (ok (search "function" (repl-describe conn "look_s_f")))
          (ok (search "a value" (repl-describe conn "look_s_v")))
          (when (repl-capability-p conn :documentation)
            (ok (search "exit" (repl-documentation conn "exit") :test #'char-equal))
            (ok (search "look_s_f" (repl-arglist conn "look_s_f")))
            (ok (search "[n]" (repl-arglist conn "exit"))))
          (ok (equal (repl-completions conn "look_s_") '("look_s_f")))
          (ok (equal (repl-completions conn "$look_s_") '("$look_s_v")))
          (ok (subsetp '("look_s_f" "look_s_v") (repl-apropos conn "LOOK_S_") :test #'string=))
          (ok (search "function" (xref-entry-name (first (repl-find-definitions conn "look_s_f")))))
          (ok (search "builtin" (xref-entry-name (first (repl-find-definitions conn "exit")))))
          (ok (null (repl-find-definitions conn "look_s_no_such_name")))
          (ok (equal (repl-macroexpand conn "echo \"$look_s_v\"") "echo a\\ value"))
          (ok (equal (inspector-part-text (first (inspector-view-parts (repl-inspect conn "look_s_v"))))
                     "a value"))
          (ok (= (length (repl-list-threads conn)) 1))
          (ok (equal (repl-trace conn "look_s_f") '("look_s_f")))
          (ok (null (repl-untrace conn "look_s_f"))))
        (testing "no session function, alias or trap ran"
          (ok (null (marker-text marker)) (marker-text marker)))
        (testing "the traps still run for the session's own code"
          (repl-eval conn "false")
          (let ((text (marker-text marker)))
            (ok (search "debug-trap" text))
            (ok (search "err-trap" text)))
          (ok (search "err-trap" (out conn "builtin trap"))))
        (testing "traps the code removes stay removed"
          ;; bash: `.` hides the DEBUG trap from the code it reads, so only zsh
          ;; code can remove it
          (repl-eval conn (if (eq (kind conn) :zsh) "builtin trap - DEBUG ERR" "builtin trap - ERR"))
          (uiop:delete-file-if-exists marker)
          (repl-eval conn "false")
          (repl-describe conn "look_s_f")
          ;; the code's own run notes the functions it calls; no trap is left
          (let ((text (or (marker-text marker) "")))
            (ok (not (search "err-trap" text)) text)
            (when (eq (kind conn) :zsh)
              (ok (not (search "debug-trap" text)) text))))))))

(deftest macroexpand
  (with-sessions (conn)
    (with-temporary-directory (directory)
      (repl-eval conn "mx_v='a b'; mx_n=41; alias mx_ll='ls -l'")
      (testing "words after expansion"
        (ok (equal (repl-macroexpand conn "echo \"$mx_v\" {x,y}") "echo a\\ b x y"))
        ;; bash splits an unquoted variable into words, zsh keeps it whole
        (ok (equal (repl-macroexpand conn "echo $mx_v") (if (eq (kind conn) :zsh) "echo a\\ b" "echo a b")))
        (ok (equal (repl-macroexpand conn "echo $((mx_n + 1)) ${mx_none:-fallback}") "echo 42 fallback"))
        (ok (equal (repl-macroexpand conn "echo '$(date)'") "echo \\$\\(date\\)"))
        (write-file (merge-pathnames "mx-1.txt" directory) "x")
        (write-file (merge-pathnames "mx-2.txt" directory) "x")
        (ok (equal (repl-macroexpand conn "ls mx-*.txt" :context directory) "ls mx-1.txt mx-2.txt")))
      (testing "an alias shows its text"
        (ok (equal (repl-macroexpand conn "mx_ll $mx_n") "ls -l 41"))
        (ok (equal (repl-macroexpand conn "mx_ll") "ls -l")))
      (testing "refusals"
        (dolist (text (append '("echo $(date)" "echo `date`" "echo $((mx_n++))" "echo $((mx_n = 5))"
                                "echo ${mx_new:=5}" "echo ${mx_none:?gone}" "echo a; echo b" "echo a | cat"
                                "if true; then :; fi" "echo a > mx-out.txt")
                              (when (eq (kind conn) :zsh)
                                '("echo =(date)" "echo <(date)" "echo ${(e)mx_v}" "echo $mx_v[1]"
                                  "echo *(e:date:)" "echo *(+mx_f)" "echo $[mx_n = 5]"
                                  "repeat 2 echo a"))))
          (ok (signals (repl-macroexpand conn text :context directory) 'shell-refused) text))
        (ok (typep (nth-value 1 (ignore-errors (repl-macroexpand conn "echo $(date)"))) 'repl-error)))
      (testing "a variable whose value is code is not evaluated by arithmetic"
        (let ((marker (shell-namestring (merge-pathnames "mx-ran" directory))))
          (repl-eval conn (format nil "mx_evil='mx_a[$(touch ~A)]'" marker))
          (ok (signals (repl-macroexpand conn "echo $((mx_evil + 1))") 'shell-refused))
          (ok (not (uiop:file-exists-p (merge-pathnames "mx-ran" directory))))))
      (when (eq (kind conn) :zsh)
        (testing "a global alias is not expanded"
          (repl-eval conn "alias -g MXG='$(date)'")
          (ok (equal (repl-macroexpand conn "echo MXG") "echo MXG"))))
      (testing "nothing ran and nothing changed"
        (ok (not (uiop:file-exists-p (merge-pathnames "mx-out.txt" directory))))
        (ok (equal (out conn "echo $mx_n ${mx_new-unset} \"$mx_v\"") (format nil "41 unset a b~%")))
        (ok (equal (status conn "true") "0"))))))

(deftest trace
  (with-sessions (conn)
    (repl-eval conn "trace_f() { echo \"f:$1\"; return 3; }; trace_g() { trace_f \"$1 again\"; }")
    (testing "one function: entries with arguments and the status"
      (ok (equal (repl-trace conn "trace_f") '("trace_f")))
      (repl-events conn :clear t)
      (let ((r (repl-eval conn "trace_g 'a b'; echo status=$?")))
        (ok (equal (eval-result-output r) (format nil "f:a b again~%status=3~%"))
            "the function works as before"))
      (ok (equal (trace-events conn) '("> trace_f a\\ b\\ again" "< trace_f = 3")))
      (ok (signals (repl-trace conn "trace_no_such_function") 'shell-refused))
      (ok (signals (repl-trace conn "x; touch /tmp/owned") 'shell-refused)))
    (testing "the listener gets the entries"
      (let ((seen '()))
        (setf (repl-event-listener conn)
              (lambda (kind data) (when (eq kind :trace) (push data seen))))
        (repl-eval conn "trace_f x")
        (setf (repl-event-listener conn) nil)
        (ok (equal (reverse seen) '("> trace_f x" "< trace_f = 3")))))
    (testing "untrace: the function is back, no entries"
      (ok (null (repl-untrace conn "trace_f")))
      (repl-events conn :clear t)
      (ok (equal (out conn "trace_f y") (format nil "f:y~%")))
      (ok (null (trace-events conn)))
      (ok (not (search "__rbs" (out conn "declare -f trace_f")))))
    (testing "a function redefined while traced keeps its new body after untrace"
      (repl-trace conn "trace_f")
      (repl-eval conn "trace_f() { echo new; }")
      (repl-untrace conn "trace_f")
      (ok (equal (out conn "trace_f") (format nil "new~%"))))
    (testing "trace-all: every command is an entry, apart from the output"
      (repl-eval conn "trace_f() { echo \"f:$1\"; }")
      (let ((prompt (out conn "echo \"$PS4\"")))
        (ok (equal (repl-trace conn :all) '(":all")))
        (repl-events conn :clear t)
        (let ((r (repl-eval conn "trace_f z; echo plain >&2")))
          (ok (equal (eval-result-output r) (format nil "f:z~%plain~%"))))
        (let ((events (trace-events conn)))
          (ok (some (lambda (text) (search "trace_f z" text)) events))
          (ok (some (lambda (text) (and (search "echo f:z" text) (search ":trace_f:" text))) events)
              "an entry names the function it ran in")
          (ok (notany (lambda (text) (search "__rbs" text)) events)))
        (ok (null (repl-untrace conn :all)))
        (repl-events conn :clear t)
        (ok (equal (out conn "trace_f w; echo \"$PS4\"") (format nil "f:w~%~A" prompt))
            "the user's PS4 is back")
        (ok (null (trace-events conn)))
        (ok (equal (status conn "true") "0"))))))

(deftest bash-versions
  ;; what depends on the bash version: both branches run where two versions are installed
  (with-sessions (conn :bash)
    (repl-eval conn "bv_f() { echo \"f:$1\"; }")
    (repl-trace conn :all)
    (repl-events conn :clear t)
    (if (feature-p conn "xtrace-fd")
        (testing "bash 4.1 and newer: xtrace has its own descriptor (BASH_XTRACEFD)"
          (let ((r (repl-eval conn "printf 'no newline' >&2; bv_f z; printf ' more' >&2")))
            (ok (equal (eval-result-output r) (format nil "f:z~%no newline more"))
                "stderr text without a newline stays whole"))
          (let ((events (trace-events conn)))
            (ok (some (lambda (text) (search "bv_f z" text)) events))
            (ok (some (lambda (text) (search "echo f:z" text)) events))
            (ok (notany (lambda (text) (search "__rbs" text)) events)))
          (testing "the xtrace of a background job arrives as events too"
            (repl-eval conn "(sleep 0.3; bv_f late) >/dev/null & true")
            (ok (wait-for (lambda ()
                            (some (lambda (event)
                                    (and (eq (repl-event-kind event) :trace)
                                         (search "bv_f late" (repl-event-data event))))
                                  (repl-events conn)))))
            (repl-eval conn "wait"))
          (testing "user code may use the descriptor number the backend got"
            (ok (equal (out conn "echo \"${BASH_XTRACEFD:+set}\"") (format nil "set~%")))))
        (testing "older bash: trace lines are picked out of stderr by their PS4"
          (let ((r (repl-eval conn "bv_f z; echo plain >&2")))
            (ok (equal (eval-result-output r) (format nil "f:z~%plain~%"))))
          (ok (some (lambda (text) (search "bv_f z" text)) (trace-events conn)))
          (ok (equal (out conn "echo \"${BASH_XTRACEFD-unset}\"") (format nil "unset~%")))))
    (repl-untrace conn :all)
    (repl-events conn :clear t)
    (ok (equal (out conn "bv_f w; echo plain >&2") (format nil "f:w~%plain~%")))
    (ok (null (trace-events conn)))
    (ok (equal (out conn "echo \"${BASH_XTRACEFD-unset}\"") (format nil "unset~%")))
    (if (feature-p conn "associative-arrays")
        (ok (equal (status conn "declare -A bv_m; bv_m[k]=v") "0"))
        (testing "bash before 4: no associative arrays, and the features say so"
          (ok (not (equal (status conn "declare -A bv_m") "0")))))))

(deftest inspector
  (with-sessions (conn)
    (repl-eval conn "insp_s='some text'; declare -i insp_i=7; insp_a=(one 'two words' three); export INSP_E=1")
    (testing "a string, an integer, an exported variable"
      (let ((view (repl-inspect conn "insp_s")))
        (ok (search "string insp_s" (inspector-view-title view)))
        (ok (equal (inspector-part-text (first (inspector-view-parts view))) "some text")))
      (ok (search "integer" (inspector-view-title (repl-inspect conn "$insp_i"))))
      (ok (search "exported" (inspector-view-title (repl-inspect conn "${INSP_E}")))))
    (testing "an array: its elements open"
      (let* ((base (if (eq (kind conn) :zsh) 1 0))
             (view (repl-inspect conn "insp_a"))
             (values (remove :value (inspector-view-parts view) :key #'inspector-part-kind :test-not #'eq)))
        (ok (search "indexed array insp_a, 3 elements" (inspector-view-title view)))
        (ok (equal (mapcar #'inspector-part-text values)
                   (list (format nil "[~D]=one" base) (format nil "[~D]=two words" (+ base 1))
                         (format nil "[~D]=three" (+ base 2)))))
        (let ((element (repl-inspect-part conn (inspector-part-index (second values)))))
          (ok (search (format nil "insp_a[~D]" (+ base 1)) (inspector-view-title element)))
          (ok (equal (inspector-part-text (first (inspector-view-parts element))) "two words")))
        (ok (eq (repl-inspector-pop conn) view))
        (ok (null (repl-inspector-pop conn)) "nothing above the first view")
        (ok (search "insp_a[" (inspector-view-title (repl-inspector-next conn))))
        (ok (signals (repl-inspect-part conn 99) 'shell-refused))))
    (if (feature-p conn "associative-arrays")
        (testing "an associative array"
          (repl-eval conn "declare -A insp_m; insp_k='k 2'; insp_m[k1]=v1; insp_m[$insp_k]='v 2'")
          (let* ((view (repl-inspect conn "insp_m"))
                 (values (remove :value (inspector-view-parts view) :key #'inspector-part-kind :test-not #'eq)))
            (ok (search "associative array insp_m, 2 elements" (inspector-view-title view)))
            (ok (null (set-exclusive-or (mapcar #'inspector-part-text values) '("[k1]=v1" "[k 2]=v 2")
                                        :test #'string=)))
            (let* ((part (find "[k 2]=v 2" values :key #'inspector-part-text :test #'string=))
                   (element (repl-inspect-part conn (inspector-part-index part))))
              (ok (search "insp_m[k 2]" (inspector-view-title element)))
              (ok (equal (inspector-part-text (first (inspector-view-parts element))) "v 2")))))
        (skip "this shell has no associative arrays"))
    (testing "a result"
      (ok (search "exit status 3" (inspector-view-title (repl-inspect-result conn (repl-eval conn "(exit 3)"))))))
    (testing "only variable names"
      (ok (signals (repl-inspect conn "insp_no_such_variable") 'shell-refused))
      (ok (signals (repl-inspect conn "$(date)") 'shell-refused))
      (ok (signals (repl-inspect conn "a; b") 'shell-refused)))))

(deftest jobs
  (with-sessions (conn)
    (testing "the shell is entry 0"
      (let ((threads (repl-list-threads conn)))
        (ok (= (length threads) 1))
        (ok (eql (thread-info-index (first threads)) 0))
        (ok (eql (thread-info-id (first threads)) (connection-info-pid (repl-connection-info conn))))))
    (repl-eval conn "sleep 30 & sleep 31 &")
    (let* ((jobs (rest (repl-list-threads conn)))
           (numbers (mapcar #'thread-info-index jobs)))
      (testing "jobs are listed under the shell's job numbers"
        (ok (= (length jobs) 2))
        ;; zsh starts above 1: the request line takes job slots of its own
        (if (eq (kind conn) :bash)
            (ok (equal numbers '(1 2)))
            (ok (and (every #'integerp numbers) (apply #'< 0 numbers))))
        (ok (search (format nil "[~D]" (first numbers)) (out conn "jobs")))
        (ok (every #'integerp (mapcar #'thread-info-id jobs)))
        (ok (search "sleep 30" (thread-info-name (first jobs))))
        (ok (search "running" (thread-info-status (first jobs)) :test #'char-equal)))
      (testing "kill one"
        (ok (repl-kill-thread conn (first numbers)))
        (ok (wait-for (lambda ()
                        (not (equal (status conn (format nil "kill -0 ~D" (thread-info-id (first jobs))))
                                    "0")))))
        (ok (equal (status conn (format nil "kill -0 ~D" (thread-info-id (second jobs)))) "0"))
        (ok (signals (repl-kill-thread conn 0) 'shell-refused))
        (ok (signals (repl-kill-thread conn 57) 'shell-refused)))
      (repl-eval conn (format nil "kill %~D" (second numbers))))))

(deftest disconnect
  (with-sessions (conn)
    (testing "disconnect ends the shell and removes its directory"
      (let ((directory (uiop:ensure-directory-pathname
                        (uiop:parse-native-namestring (repl-backend-shell::shell-directory conn))))
            (process (connection-process conn)))
        (repl-eval conn "sleep 60 & echo started")
        (ok (uiop:directory-exists-p directory))
        (ok (repl-connected-p conn))
        (repl-disconnect conn :kill t)
        (ok (not (repl-connected-p conn)))
        (ok (not (uiop:directory-exists-p directory)))
        (ok (wait-for (lambda () (not (process-protocol:alive-p process)))))
        (ok (signals (repl-eval conn "true") 'repl-connection-error))
        (ok (repl-disconnect conn) "again is fine"))))
  (with-sessions (conn)
    (testing "without :kill too"
      (let ((directory (uiop:ensure-directory-pathname
                        (uiop:parse-native-namestring (repl-backend-shell::shell-directory conn))))
            (process (connection-process conn)))
        (repl-disconnect conn)
        (ok (not (uiop:directory-exists-p directory)))
        (ok (wait-for (lambda () (not (process-protocol:alive-p process))))))))
  (with-sessions (conn)
    (testing "user code that exits the shell: a connection error, not a hang"
      (ok (signals (repl-eval conn "exit 3" :timeout 20) 'repl-connection-error))
      (ok (not (repl-connected-p conn)))
      (ok (signals (repl-eval conn "true") 'repl-connection-error)))))

(defun closed-events (conn)
  "Record CONN's :CLOSED events. → a function giving the reasons, oldest first."
  (let ((lock (bt2:make-lock)) (seen '()))
    (setf (repl-event-listener conn)
          (lambda (kind data)
            (when (eq kind :closed)
              (bt2:with-lock-held (lock) (push data seen)))))
    (lambda () (bt2:with-lock-held (lock) (reverse seen)))))

(deftest closed-event
  ;; 0.3.0: the shell going away reaches the listener as :CLOSED, once
  (with-sessions (conn)
    (testing "the shell is killed from outside: one :closed with a reason"
      (let ((seen (closed-events conn)))
        (process-protocol:kill (connection-process conn) :force t)
        (ok (wait-for (lambda () (funcall seen)) 10) ":closed within 10 s")
        (ok (not (repl-connected-p conn)))
        (ok (signals (repl-eval conn "true") 'repl-connection-error))
        (sleep 0.2)
        (ok (= 1 (length (funcall seen))))
        (ok (stringp (first (funcall seen))))
        (repl-disconnect conn :kill t)
        (ok (= 1 (length (funcall seen))) "disconnect after it adds none"))))
  (with-sessions (conn)
    (testing "user code exits the shell"
      (let ((seen (closed-events conn)))
        (ok (signals (repl-eval conn "exit 3" :timeout 20) 'repl-connection-error))
        (ok (wait-for (lambda () (funcall seen)) 10))
        (ok (= 1 (length (funcall seen)))))))
  (with-sessions (conn)
    (testing "a deliberate disconnect sends none"
      (let ((seen (closed-events conn)))
        (repl-disconnect conn)
        (sleep 0.3)
        (ok (null (funcall seen))))))
  (with-sessions (conn)
    (testing "nor does disconnect :kill"
      (let ((seen (closed-events conn)))
        (repl-disconnect conn :kill t)
        (sleep 0.3)
        (ok (null (funcall seen)))))))
