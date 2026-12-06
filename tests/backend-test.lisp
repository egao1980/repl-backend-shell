(in-package #:repl-backend-shell/tests)

;;; Live sessions. A test whose shell is not installed is skipped.

(defun installed-p (program)
  (nth-value 1 (find-program program)))

(defun posix-shell ()
  "A shell that is not bash, when there is one."
  (if (installed-p "dash") "dash" "sh"))

(defun call-with-session (program function)
  (process-backend-uiop:use-uiop-process-backend)
  (let ((conn (repl-spawn (make-shell-backend :program program))))
    (unwind-protect (funcall function conn)
      (repl-disconnect conn :kill t))))

(defmacro with-session ((conn &optional (program "bash")) &body body)
  "Run BODY with a fresh session of PROGRAM, or skip when it is not installed."
  (let ((name (gensym "PROGRAM")))
    `(let ((,name ,program))
       (if (installed-p ,name)
           (call-with-session ,name (lambda (,conn) ,@body))
           (skip (format nil "~A is not installed" ,name))))))

(defun bash-session-p (conn)
  (equal (connection-info-implementation (repl-connection-info conn)) "bash"))

(defun out (conn code &rest keys)
  (eval-result-output (apply #'repl-eval conn code keys)))

(defun status (conn code &rest keys)
  (first (eval-result-values (apply #'repl-eval conn code keys))))

(defun write-file (path &rest lines)
  (with-open-file (stream path :direction :output :if-exists :supersede)
    (format stream "~{~A~%~}" lines))
  (uiop:native-namestring path))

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

;;; Conformance

(defun load-unit-phrase (conn directory)
  (declare (ignore conn))
  (list (write-file (merge-pathnames "unit.sh" directory)
                    "# a unit"
                    "conformance_unit_f() { echo unit-loaded; }")
        "conformance_unit_f" "unit-loaded" "conformance_unit_f"))

(defparameter *sh-phrases*
  (list :value '("true" "0")
        :output '("echo hi" "hi")
        :state '("conformance_s=41" "echo $((conformance_s + 1))" "42")
        :long "while :; do sleep 0.1; done"
        :context '("/usr" "pwd" "/usr")
        :load-unit 'load-unit-phrase
        :redefine '("conformance_r() { echo one; }" "conformance_r() { echo two; }" "conformance_r"
                    "one" "two")
        :bad-code "conformance_b() { if then; }"
        :describe '("cd" "builtin"))
  "Phrases any POSIX shell passes.")

(defparameter *bash-phrases*
  (append (list :state '("conformance_s=41; conformance_arr=(a b c)" "echo $((conformance_s + 1))" "42")
                :inspect '("conformance_arr" "array")
                :documentation '("cd" "directory")
                :arglist '("cd" "dir")
                :completions '("ech" "echo")
                :apropos '("conformance_r" "conformance_r")
                :macroexpand '("echo $conformance_s" "echo 41")
                :trace '("conformance_r" "conformance_r" "> conformance_r"))
          *sh-phrases*))

(deftest bash-conformance
  (with-session (conn)
    (testing "capabilities of bash"
      (ok (null (set-difference '(:eval :output :interrupt :eval-context :load-unit :reload-unit
                                  :compile-string :compile-file :compiler-notes :redefine-function
                                  :inspect :describe :documentation :arglist :completions :apropos
                                  :find-definitions :macroexpand :trace-function :trace-all
                                  :trace-values :threads :kill-thread)
                                (repl-capabilities conn))))
      (ok (null (intersection '(:break-on-error :backtrace :step :restarts :namespaces :xref :channels)
                              (repl-capabilities conn)))))
    (repl-protocol/conformance:run-capability-conformance conn *bash-phrases*)))

(deftest posix-shell-session
  (with-session (conn (posix-shell))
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
    (if (bash-session-p conn)
        (skip "this sh is bash: no smaller shell to check")
        (testing "a plain sh has the smaller capability set"
          (ok (null (intersection '(:interrupt :inspect :documentation :arglist :completions :apropos
                                    :find-definitions :macroexpand :trace-function :threads :kill-thread)
                                  (repl-capabilities conn))))
          (ok (null (set-difference '(:eval :output :eval-context :load-unit :compile-string
                                      :compiler-notes :describe :trace-all)
                                    (repl-capabilities conn))))
          (ok (signals (repl-macroexpand conn "echo $HOME") 'repl-not-supported))
          (ok (signals (repl-trace conn "posix_f") 'repl-not-supported))
          (ok (null (connection-info-version (repl-connection-info conn))))))
    (repl-protocol/conformance:run-capability-conformance conn *sh-phrases*)))

(deftest sh-session
  ;; sh is bash in POSIX mode on some systems, dash or another shell on others
  (with-session (conn "sh")
    (let ((info (repl-connection-info conn)))
      (if (bash-session-p conn)
          (ok (member "posix-mode" (connection-info-features info) :test #'string=))
          (ok (not (repl-capability-p conn :interrupt)))))
    (testing "a syntax error does not end the session"
      (ok (not (equal (status conn "if then") "0")))
      (ok (equal (status conn "true") "0")))
    (repl-protocol/conformance:run-capability-conformance
     conn (if (bash-session-p conn) *bash-phrases* *sh-phrases*))))

;;; What conformance does not cover

(deftest connection-info
  (with-session (conn)
    (let ((info (repl-connection-info conn)))
      (ok (eq (connection-info-language info) :shell))
      (ok (equal (connection-info-implementation info) "bash"))
      (ok (stringp (connection-info-version info)))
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

(deftest eval-results
  (with-session (conn)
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
  (with-session (conn)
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
      (repl-eval conn "set -u; set -f")
      (ok (search "builtin" (repl-describe conn "cd")))
      (ok (equal (first (repl-completions conn "ech")) "echo"))
      (ok (equal (repl-macroexpand conn "echo ${state_unset_variable-none}") "echo none"))
      (let ((options (out conn "echo $-")))
        (ok (find #\u options))
        (ok (find #\f options)))
      (ok (equal (out conn "set +u +f; echo \"[${state_unset_variable}]\"") (format nil "[]~%"))))))

(deftest eval-context
  (with-session (conn)
    (repl-eval conn "cd /usr; pushd /bin >/dev/null; pushd /etc >/dev/null")
    (let ((stack (out conn "dirs")))
      (testing "the context is the directory of one call"
        (ok (equal (out conn "pwd" :context "/tmp") (format nil "/tmp~%")))
        (ok (equal (out conn "pwd" :context #p"/tmp/") (format nil "/tmp~%")) "a pathname")
        (ok (equal (out conn "pwd" :package "/usr" :context "/tmp") (format nil "/usr~%"))
            ":package wins"))
      (testing "the directory and the directory stack come back, whatever the code did"
        (repl-eval conn "cd /var; pushd /usr/bin >/dev/null; pushd /usr/lib >/dev/null" :context "/tmp")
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
  (with-session (conn)
    (flet ((interrupted (code)
             (let* ((result nil)
                    (worker (bt2:make-thread (lambda () (setf result (repl-eval conn code :timeout 30))))))
               (sleep 0.7)
               (ok (repl-interrupt conn))
               (bt2:join-thread worker)
               result)))
      (repl-eval conn "int_v=before; int_f() { echo \"f:$1\"; }")
      (testing "a program in nested functions: every frame is left"
        (let ((r (interrupted "int_in() { while :; do sleep 0.1; done; echo in-after; }
int_out() { int_in; echo out-after; }
echo started; int_out; echo top-after")))
          (ok (eval-result-aborted-p r))
          (ok (equal (eval-result-reason r) "interrupted"))
          (ok (equal (eval-result-output r) (format nil "started~%")))))
      (testing "the session is usable and kept its state"
        (ok (equal (out conn "echo $int_v; int_f x") (format nil "before~%f:x~%")))
        (ok (search "off" (out conn "shopt extdebug")))
        (ok (equal (out conn "trap -p DEBUG") "")))
      (testing "a loop of builtins"
        (ok (eval-result-aborted-p (interrupted "while :; do :; done; echo no")))
        (ok (equal (out conn "echo $int_v") (format nil "before~%"))))
      (testing "the context comes back after an interrupt"
        (repl-eval conn "cd /usr")
        (let* ((result nil)
               (worker (bt2:make-thread
                        (lambda ()
                          (setf result (repl-eval conn "cd /var; sleep 30" :context "/tmp" :timeout 30))))))
          (sleep 0.7)
          (repl-interrupt conn)
          (bt2:join-thread worker)
          (ok (eval-result-aborted-p result)))
        (ok (equal (out conn "pwd") (format nil "/usr~%"))))
      (testing "a background job is not interrupted"
        (repl-eval conn "sleep 20 & int_job=$!")
        (ok (eval-result-aborted-p (interrupted "sleep 30")))
        (ok (equal (status conn "kill -0 $int_job") "0"))
        (repl-eval conn "kill $int_job"))
      (testing "nothing running: nothing to interrupt"
        (ok (null (repl-interrupt conn)))
        (ok (equal (status conn "true") "0"))))))

(deftest timeout
  (with-session (conn)
    (testing "the INTERRUPT restart stops the command"
      (let ((r (handler-bind ((repl-timeout (lambda (c) (invoke-restart (find-restart 'interrupt c)))))
                 (repl-eval conn "while :; do sleep 0.1; done" :timeout 0.5))))
        (ok (eval-result-aborted-p r)))
      (ok (equal (status conn "true") "0")))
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
  (with-session (conn)
    (repl-output conn :clear t)
    (let ((r (repl-eval conn "(sleep 0.5; echo from-the-job) & echo started")))
      (ok (equal (eval-result-output r) (format nil "started~%"))))
    (ok (wait-for (lambda () (search "from-the-job" (repl-output conn)))))
    (testing "the job's files go away once no job is left"
      (repl-eval conn "wait")
      (repl-eval conn "true")
      (ok (null (repl-backend-shell::shell-watched conn))))))

(deftest concurrent-evaluations
  (with-session (conn)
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
  (with-session (conn)
    (with-temporary-directory (directory)
      (testing "bad code: nothing runs, the note has the line"
        (let* ((r (repl-compile-string conn (format nil "compile_ran=yes~%compile_bad() { if then; }")))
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
               (r (repl-compile-string conn (format nil "compile_at() {~%  :~%}~%compile_bad2() { if then; }")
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
               (bad (write-file (merge-pathnames "bad.sh" directory) "compile_file_ran=yes" "if then"))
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
                    (repl-compile-file conn (namestring (merge-pathnames "missing.sh" directory))))))))
      (testing "load a unit again: its changes are picked up"
        (let ((unit (write-file (merge-pathnames "unit.sh" directory) "unit_f() { echo v1; }")))
          (ok (equal (eval-result-values (repl-load-system conn unit)) '("0")))
          (ok (equal (out conn "unit_f") (format nil "v1~%")))
          (write-file (merge-pathnames "unit.sh" directory) "unit_f() { echo v2; }")
          (repl-load-system conn unit)
          (ok (equal (out conn "unit_f") (format nil "v2~%")))
          (testing "by a name relative to the directory"
            (repl-eval conn (format nil "cd ~A" (shell-quote (uiop:native-namestring directory))))
            (write-file (merge-pathnames "unit.sh" directory) "unit_f() { echo v3; }")
            (ok (equal (eval-result-values (repl-load-system conn "unit.sh")) '("0")))
            (ok (equal (out conn "unit_f") (format nil "v3~%"))))
          (testing "a missing unit is a failed result"
            (let ((r (repl-load-system conn "no-such-unit.sh")))
              (ok (equal (eval-result-values r) '("1")))
              (ok (search "no-such-unit.sh" (eval-result-output r))))))))))

(deftest find-definitions
  (with-session (conn)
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
            (ok (uiop:file-exists-p (source-location-file (xref-entry-location (first found))))))
          (ok (search "builtin" (xref-entry-name (first (repl-find-definitions conn "cd")))))
          (ok (null (repl-find-definitions conn "defs_no_such_name"))))))))

(deftest look-up
  (with-session (conn)
    (repl-eval conn "look_v='a value'; look_f() { echo \"$1\"; }; alias look_a='ls -l'")
    (testing "describe"
      (ok (search "look_v" (repl-describe conn "look_v")))
      (ok (search "a value" (repl-describe conn "look_v")))
      (ok (search "function" (repl-describe conn "look_f")))
      (ok (search "ls -l" (repl-describe conn "look_a")))
      (ok (search "keyword" (repl-describe conn "if")))
      (ok (search "/" (repl-describe conn "ls")))
      (ok (null (repl-describe conn "look_no_such_name"))))
    (testing "documentation and arglist"
      (ok (search "exit" (repl-documentation conn "exit") :test #'char-equal))
      (ok (null (repl-documentation conn "look_f")))
      (ok (search "look_f" (repl-arglist conn "look_f")))
      (ok (search "$@" (repl-arglist conn "look_f")))
      (ok (not (search "cd:" (repl-arglist conn "cd"))))
      (ok (null (repl-arglist conn "ls"))))
    (testing "completions and apropos"
      (ok (equal (repl-completions conn "look_") '("look_a" "look_f")))
      (ok (equal (repl-completions conn "$look_") '("$look_v")))
      (ok (null (repl-completions conn "look_no_such")))
      (ok (subsetp '("look_a" "look_f" "look_v") (repl-apropos conn "OOK_") :test #'string=)))))

(deftest macroexpand
  (with-session (conn)
    (with-temporary-directory (directory)
      (repl-eval conn "mx_v='a b'; mx_n=41; alias mx_ll='ls -l'")
      (testing "words after expansion"
        (ok (equal (repl-macroexpand conn "echo $mx_v \"$mx_v\" {x,y}") "echo a b a\\ b x y"))
        (ok (equal (repl-macroexpand conn "echo $((mx_n + 1)) ${mx_none:-fallback}") "echo 42 fallback"))
        (ok (equal (repl-macroexpand conn "echo '$(date)'") "echo \\$\\(date\\)"))
        (write-file (merge-pathnames "mx-1.txt" directory) "x")
        (write-file (merge-pathnames "mx-2.txt" directory) "x")
        (ok (equal (repl-macroexpand conn "ls mx-*.txt" :context directory) "ls mx-1.txt mx-2.txt")))
      (testing "an alias shows its text"
        (ok (equal (repl-macroexpand conn "mx_ll $mx_n") "ls -l 41"))
        (ok (equal (repl-macroexpand conn "mx_ll") "ls -l")))
      (testing "refusals"
        (dolist (text '("echo $(date)" "echo `date`" "echo $((mx_n++))" "echo $((mx_n = 5))"
                        "echo ${mx_new:=5}" "echo ${mx_none:?gone}" "echo a; echo b" "echo a | cat"
                        "if true; then :; fi" "echo a > mx-out.txt"))
          (ok (signals (repl-macroexpand conn text :context directory) 'shell-refused) text))
        (ok (typep (nth-value 1 (ignore-errors (repl-macroexpand conn "echo $(date)"))) 'repl-error)))
      (testing "a variable whose value is code is not evaluated by arithmetic"
        (let ((marker (uiop:native-namestring (merge-pathnames "mx-ran" directory))))
          (repl-eval conn (format nil "mx_evil='mx_a[$(touch ~A)]'" marker))
          (ok (signals (repl-macroexpand conn "echo $((mx_evil + 1))") 'shell-refused))
          (ok (not (uiop:file-exists-p marker)))))
      (testing "nothing ran and nothing changed"
        (ok (not (uiop:file-exists-p (merge-pathnames "mx-out.txt" directory))))
        (ok (equal (out conn "echo $mx_n ${mx_new-unset} $mx_v") (format nil "41 unset a b~%")))
        (ok (equal (status conn "true") "0"))))))

(deftest trace
  (with-session (conn)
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
      (ok (equal (out conn "trace_f w; echo \"$PS4\"") (format nil "f:w~%+ ~%")))
      (ok (null (trace-events conn))))))

(deftest inspector
  (with-session (conn)
    (repl-eval conn "insp_s='some text'; declare -i insp_i=7; insp_a=(one 'two words' three); export INSP_E=1")
    (testing "a string, an integer, an exported variable"
      (let ((view (repl-inspect conn "insp_s")))
        (ok (search "string insp_s" (inspector-view-title view)))
        (ok (equal (inspector-part-text (first (inspector-view-parts view))) "some text")))
      (ok (search "integer" (inspector-view-title (repl-inspect conn "$insp_i"))))
      (ok (search "exported" (inspector-view-title (repl-inspect conn "${INSP_E}")))))
    (testing "an array: its elements open"
      (let* ((view (repl-inspect conn "insp_a"))
             (values (remove :value (inspector-view-parts view) :key #'inspector-part-kind :test-not #'eq)))
        (ok (search "indexed array insp_a, 3 elements" (inspector-view-title view)))
        (ok (equal (mapcar #'inspector-part-text values) '("[0]=one" "[1]=two words" "[2]=three")))
        (let ((element (repl-inspect-part conn (inspector-part-index (second values)))))
          (ok (search "insp_a[1]" (inspector-view-title element)))
          (ok (equal (inspector-part-text (first (inspector-view-parts element))) "two words")))
        (ok (eq (repl-inspector-pop conn) view))
        (ok (null (repl-inspector-pop conn)) "nothing above the first view")
        (ok (search "insp_a[1]" (inspector-view-title (repl-inspector-next conn))))
        (ok (signals (repl-inspect-part conn 99) 'shell-refused))))
    (testing "a result"
      (ok (search "exit status 3" (inspector-view-title (repl-inspect-result conn (repl-eval conn "(exit 3)"))))))
    (testing "only variable names"
      (ok (signals (repl-inspect conn "insp_no_such_variable") 'shell-refused))
      (ok (signals (repl-inspect conn "$(date)") 'shell-refused))
      (ok (signals (repl-inspect conn "a; b") 'shell-refused)))))

(deftest jobs
  (with-session (conn)
    (testing "the shell is entry 0"
      (let ((threads (repl-list-threads conn)))
        (ok (= (length threads) 1))
        (ok (eql (thread-info-index (first threads)) 0))
        (ok (eql (thread-info-id (first threads)) (connection-info-pid (repl-connection-info conn))))))
    (repl-eval conn "sleep 30 & sleep 31 &")
    (let ((jobs (rest (repl-list-threads conn))))
      (testing "jobs are listed"
        (ok (equal (mapcar #'thread-info-index jobs) '(1 2)))
        (ok (every #'integerp (mapcar #'thread-info-id jobs)))
        (ok (search "sleep 30" (thread-info-name (first jobs))))
        (ok (search "Running" (thread-info-status (first jobs)))))
      (testing "kill one"
        (ok (repl-kill-thread conn 1))
        (ok (wait-for (lambda ()
                        (not (equal (status conn (format nil "kill -0 ~D" (thread-info-id (first jobs))))
                                    "0")))))
        (ok (equal (status conn (format nil "kill -0 ~D" (thread-info-id (second jobs)))) "0"))
        (ok (signals (repl-kill-thread conn 0) 'shell-refused))
        (ok (signals (repl-kill-thread conn 57) 'shell-refused))))
    (repl-eval conn "kill %2")))

(deftest disconnect
  (testing "disconnect ends the shell and removes its directory"
    (with-session (conn)
      (let ((directory (repl-backend-shell::shell-directory conn))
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
  (testing "without :kill too"
    (with-session (conn)
      (let ((directory (repl-backend-shell::shell-directory conn))
            (process (connection-process conn)))
        (repl-disconnect conn)
        (ok (not (uiop:directory-exists-p directory)))
        (ok (wait-for (lambda () (not (process-protocol:alive-p process))))))))
  (testing "user code that exits the shell: a connection error, not a hang"
    (with-session (conn)
      (ok (signals (repl-eval conn "exit 3" :timeout 20) 'repl-connection-error))
      (ok (not (repl-connected-p conn)))
      (ok (signals (repl-eval conn "true") 'repl-connection-error)))))
