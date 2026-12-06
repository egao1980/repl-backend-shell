(in-package #:repl-backend-shell/tests)

;;; No shell needed.

(defun expandable (text)
  (multiple-value-list (repl-backend-shell::check-expandable text)))

(deftest quoting
  (ok (equal (shell-quote "a b") "'a b'"))
  (ok (equal (shell-quote "it's") "'it'\\''s'"))
  (ok (equal (shell-quote "") "''")))

(deftest names
  (ok (repl-backend-shell::variable-name-p "a_1"))
  (ok (not (repl-backend-shell::variable-name-p "1a")))
  (ok (not (repl-backend-shell::variable-name-p "a;b")))
  (ok (repl-backend-shell::function-name-p "my-fn.v2"))
  (ok (not (repl-backend-shell::function-name-p "f;rm")))
  (ok (not (repl-backend-shell::function-name-p "$(x)")))
  (ok (not (repl-backend-shell::function-name-p ""))))

(deftest expandable-text
  (testing "simple commands pass; the first word is given when it could be an alias"
    (ok (equal (expandable "ll -a $HOME") '("ll" ())))
    (ok (equal (expandable "echo \"$x\" '$(date)' ${y:-z} ${a[1]} ${#a[@]} ~/x {1,2}") '("echo" ())))
    (ok (equal (expandable "\"quoted cmd\" a") '(nil ())))
    (ok (equal (expandable "echo $'a\\'b' ${x%%.*} ${x/a/b} ${x:1:2}") '("echo" ()))))
  (testing "arithmetic names its variables"
    (ok (equal (expandable "echo $((n + m * 2)) $(( (n) == 3 ? 0x10 : 1 ))") '("echo" ("n" "m")))))
  (testing "refusals"
    (dolist (text '("" "echo $(date)" "echo `date`" "echo \"$(date)\"" "echo \"`date`\""
                    "echo ${x:-$(date)}" "echo $((n++))" "echo $((--n))" "echo $((n = 5))"
                    "echo $((n += 5))" "echo $((n <<= 1))" "echo $((a[1]))" "echo $(($(date)))"
                    "echo ${x:=5}" "echo ${x=5}" "echo ${x:?gone}" "echo ${x?gone}" "echo ${!x}"
                    "echo ${x@P}" "echo ${a[i]}" "echo ${x:n:2}" "echo $[1+2]"
                    "echo a; echo b" "echo a && echo b" "echo a | cat" "echo a &" "echo a > f"
                    "cat < f" "cat <(date)" "(echo a)" "f() { :; }" "if true; then :; fi"
                    "{ echo a; }" "! true" "[[ -n x ]]" "time ls" "echo 'a" "echo \"a" "echo ${x"
                    "echo a # b" "for x in 1"))
      (ok (signals (repl-backend-shell::check-expandable text) 'shell-refused) text))
    (ok (signals (repl-backend-shell::check-expandable (format nil "echo a~%echo b")) 'shell-refused)
        "two lines")))

(deftest helper-output
  (testing "jobs -l"
    (ok (equal (repl-backend-shell::parse-jobs
                (format nil "[1]-  5818 Running                 sleep 5 &~%[2]+  5819 Done                    ( sleep 1; echo x )~%"))
               '((1 5818 "Running" "sleep 5 &") (2 5819 "Done" "( sleep 1; echo x )")))))
  (testing "diagnostics: bash and dash"
    (let ((notes (repl-backend-shell::parse-notes
                  (format nil "/t/1.code: line 2: syntax error near unexpected token `then'~%/t/1.code: line 2: `if then'~%loose text~%")
                  "/t/1.code" :file "/src/a.sh" :base-line 10)))
      (ok (= (length notes) 2))
      (ok (search "syntax error" (compiler-note-message (first notes))))
      (ok (eql (source-location-line (compiler-note-location (first notes))) 11))
      (ok (equal (source-location-file (compiler-note-location (first notes))) "/src/a.sh"))
      (ok (equal (source-location-snippet (compiler-note-location (first notes))) "if then"))
      (ok (null (compiler-note-location (second notes)))))
    (let ((notes (repl-backend-shell::parse-notes
                  (format nil "/t/1.code: 3: Syntax error: \"then\" unexpected~%") "/t/1.code")))
      (ok (eql (source-location-line (compiler-note-location (first notes))) 3))))
  (testing "xtrace lines leave stderr"
    (multiple-value-bind (rest traces)
        (repl-backend-shell::split-trace
         (format nil "++rbsx:/t/1.code:1:: f 2~%plain~%++rbsx:/h.sh:9:__rbs_post: set +x~%+rbsx::3:f: echo hi~%tail")
         "rbsx")
      (ok (equal rest (format nil "plain~%tail")))
      (ok (equal traces '("++ /t/1.code:1:: f 2" "+ :3:f: echo hi"))))))

(deftest zsh-text
  (testing "zsh refusals on top of the common ones"
    (dolist (text '("echo $v[1]" "echo $v[$(date)]" "repeat 2 echo" "noglob echo *" "echo ${(e)v}"))
      (ok (signals (repl-backend-shell::check-expandable text :zsh t) 'shell-refused) text))
    (ok (equal (repl-backend-shell::check-expandable "echo ${v[1]} $w" :zsh t) "echo")))
  (testing "diagnostics of bash, dash and zsh"
    (dolist (line '("f.sh: line 2: bad" "f.sh: 2: bad" "f.sh:2: bad"))
      (ok (equal (multiple-value-list (repl-backend-shell::diagnostic-line line "f.sh")) '(2 "bad")) line))
    (ok (null (repl-backend-shell::diagnostic-line "f.sh: bad" "f.sh"))))
  (testing "the line of a definition"
    (let ((text (format nil "# f() {~%other() { f; }~%  f () {~%function g {~%function h() {~%")))
      (ok (eql (repl-backend-shell::definition-line "f" text) 3))
      (ok (eql (repl-backend-shell::definition-line "g" text) 4))
      (ok (eql (repl-backend-shell::definition-line "h" text) 5))
      (ok (null (repl-backend-shell::definition-line "none" text))))))
