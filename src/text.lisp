(in-package #:repl-backend-shell)

;;; Text going to the shell and coming back: quoting, names, the check of
;;; what REPL-MACROEXPAND may expand, parsers for helper output.

(declaim (ftype (function (string) (values string &optional)) shell-quote))
(defun shell-quote (string)
  "STRING as one single-quoted shell word."
  (with-output-to-string (out)
    (write-char #\' out)
    (loop for c across string
          do (if (char= c #\')
                 (write-string "'\\''" out)
                 (write-char c out)))
    (write-char #\' out)))

(defun name-char-p (c)
  (or (char= c #\_) (and (char< c (code-char 128)) (alphanumericp c))))

(defun variable-name-p (string)
  (and (plusp (length string))
       (every #'name-char-p string)
       (not (digit-char-p (char string 0)))))

(defun function-name-p (string)
  "A function name the helpers can put in generated code."
  (and (plusp (length string))
       (every (lambda (c) (or (name-char-p c) (find c ".:-"))) string)
       (char/= (char string 0) #\-)))

(defun split-lines (text)
  (let ((lines (uiop:split-string text :separator '(#\Newline))))
    (if (equal (car (last lines)) "") (butlast lines) lines)))

(defun trim (text)
  (string-trim '(#\Space #\Tab #\Newline #\Return) text))

(defun prefixp (prefix string &optional (start 0))
  (let ((end (+ start (length prefix))))
    (and (<= end (length string)) (string= prefix string :start2 start :end2 end))))

;;; REPL-MACROEXPAND runs `eval "set -- TEXT"` in a subshell. TEXT must be one
;;; simple command whose expansion starts no program and reads no variable as
;;; an expression.

(defparameter *reserved-words*
  '("if" "then" "else" "elif" "fi" "for" "while" "until" "do" "done" "case" "esac"
    "function" "select" "time" "coproc" "in" "{" "}" "!" "[[" "]]"))

(defparameter *zsh-reserved-words* '("repeat" "foreach" "end" "nocorrect" "noglob"))

(defun plain-word-p (word)
  (and (plusp (length word))
       (every (lambda (c) (or (name-char-p c) (find c "-.:+@%,/"))) word)))

(defun check-expandable (text &key zsh)
  "Check that TEXT is one simple command that is safe to expand.
→ (values FIRST-WORD ARITHMETIC-VARIABLES); FIRST-WORD is NIL unless it could
be an alias. Signals SHELL-REFUSED otherwise."
  (let ((i 0) (n (length text)) (first-end nil) (variables '()))
    (labels ((peek (&optional (k 0))
               (and (< (+ i k) n) (char text (+ i k))))
             (fail (reason &rest arguments)
               (apply #'refuse text reason arguments))
             (single ()
               (let ((end (position #\' text :start i)))
                 (unless end (fail "unbalanced single quote"))
                 (setf i (1+ end))))
             (ansi ()
               (loop
                 (let ((c (peek)))
                   (cond ((null c) (fail "unbalanced $'…' quote"))
                         ((char= c #\\) (incf i 2))
                         ((char= c #\') (incf i) (return))
                         (t (incf i))))))
             (active (c)
               ;; characters that expand inside double quotes and ${…} words too
               (cond ((char= c #\\) (incf i 2))
                     ((char= c #\`) (fail "command substitution `…` would run a command"))
                     ((char= c #\$) (dollar))
                     (t (incf i))))
             (double ()
               (loop
                 (let ((c (peek)))
                   (cond ((null c) (fail "unbalanced double quote"))
                         ((char= c #\") (incf i) (return))
                         (t (active c))))))
             (word ()
               ;; the word of ${name<op>word}
               (loop
                 (let ((c (peek)))
                   (cond ((null c) (fail "unbalanced ${"))
                         ((char= c #\}) (incf i) (return))
                         (t (active c))))))
             (dollar ()
               (let ((next (peek 1)))
                 (cond ((null next) (incf i))
                       ((char= next #\()
                        (if (eql (peek 2) #\()
                            (arithmetic)
                            (fail "command substitution $(…) would run a command")))
                       ((char= next #\[) (fail "$[…] arithmetic"))
                       ((char= next #\{) (incf i 2) (braced))
                       (t (incf i)
                          ;; zsh takes a subscript without braces, and evaluates it
                          (when zsh
                            (loop while (and (peek) (name-char-p (peek))) do (incf i))
                            (when (eql (peek) #\[)
                              (fail "$name[…] is not expanded: write ${name[N]}")))))))
             (arithmetic ()
               (incf i 3)
               (let ((start i) (depth 0))
                 (loop
                   (let ((c (peek)))
                     (cond ((null c) (fail "unbalanced $(("))
                           ((char= c #\() (incf depth))
                           ((and (char= c #\)) (plusp depth)) (decf depth))
                           ((char= c #\)) (return))
                           ((not (or (name-char-p c) (find c " +-*/%<>&|^!~?:,=")))
                            (fail "arithmetic may hold only numbers, plain variables and operators")))
                     (incf i)))
                 (unless (eql (peek 1) #\)) (fail "unbalanced $(("))
                 (check-arithmetic (subseq text start i))
                 (incf i 2)))
             (check-arithmetic (expression)
               (when (or (search "++" expression) (search "--" expression))
                 (fail "$((…)) with ++ or -- would change a variable"))
               (loop for k = (position #\= expression) then (position #\= expression :start (1+ k))
                     while k
                     do (let ((before (and (plusp k) (char expression (1- k))))
                              (before2 (and (> k 1) (char expression (- k 2))))
                              (after (and (< (1+ k) (length expression)) (char expression (1+ k)))))
                          (unless (or (eql after #\=)
                                      (eql before #\=)
                                      (eql before #\!)
                                      (and (member before '(#\< #\>)) (not (eql before2 before))))
                            (fail "$((…)) with an assignment would change a variable"))))
               (loop with k = 0
                     while (< k (length expression))
                     do (let ((end (or (position-if-not #'name-char-p expression :start k)
                                       (length expression))))
                          (cond ((= end k) (incf k))
                                (t (unless (digit-char-p (char expression k))
                                     (pushnew (subseq expression k end) variables :test #'string=))
                                   (setf k end))))))
             (braced ()
               (when (eql (peek) #\!) (fail "indirect expansion ${!…}"))
               (when (and (eql (peek) #\#) (not (eql (peek 1) #\}))) (incf i))
               (let ((start i))
                 (cond ((and (peek) (find (peek) "@*#?-$!")) (incf i))
                       (t (loop while (and (peek) (name-char-p (peek))) do (incf i))))
                 (when (= start i) (fail "bad substitution")))
               (when (eql (peek) #\[)
                 (let ((close (position #\] text :start i)))
                   (unless close (fail "unbalanced ["))
                   (let ((subscript (subseq text (1+ i) close)))
                     (unless (or (member subscript '("@" "*") :test #'string=)
                                 (and (plusp (length subscript)) (every #'digit-char-p subscript)))
                       (fail "an array subscript must be a number, @ or *")))
                   (setf i (1+ close))))
               (let ((c (peek)) (next (peek 1)))
                 (cond ((null c) (fail "unbalanced ${"))
                       ((char= c #\}) (incf i))
                       ((or (char= c #\=) (and (char= c #\:) (eql next #\=)))
                        (fail "${name:=word} would assign a variable"))
                       ((or (char= c #\?) (and (char= c #\:) (eql next #\?)))
                        (fail "${name:?word} can end the shell"))
                       ((and (char= c #\:) (member next '(#\- #\+))) (incf i 2) (word))
                       ((char= c #\:)
                        (let ((close (position #\} text :start i)))
                          (unless close (fail "unbalanced ${"))
                          (unless (every (lambda (c) (or (digit-char-p c) (find c ": -")))
                                         (subseq text i close))
                            (fail "substring offsets must be numbers"))
                          (setf i (1+ close))))
                       ((find c "-+#%/^,") (incf i) (word))
                       (t (fail "${name~A…} is not expanded" c))))))
      (when (zerop n) (fail "nothing to expand"))
      (loop while (< i n)
            do (let ((c (peek)))
                 (cond ((char= c #\Newline) (fail "more than one line"))
                       ((find c ";&|") (fail "~A makes it more than one simple command" c))
                       ((find c "<>") (fail "redirection"))
                       ((find c "()") (fail "parentheses make it more than one simple command"))
                       ((and (char= c #\#) (or (zerop i) (find (char text (1- i)) '(#\Space #\Tab))))
                        (fail "comment"))
                       ((char= c #\\)
                        (when (or (null (peek 1)) (eql (peek 1) #\Newline)) (fail "line continuation"))
                        (incf i 2))
                       ((char= c #\') (incf i) (single))
                       ((char= c #\") (incf i) (double))
                       ((and (char= c #\$) (eql (peek 1) #\')) (incf i 2) (ansi))
                       ((find c '(#\Space #\Tab))
                        (unless first-end (setf first-end i))
                        (incf i))
                       (t (active c)))))
      (let ((first (subseq text 0 (or first-end n))))
        (when (or (member first *reserved-words* :test #'string=)
                  (and zsh (member first *zsh-reserved-words* :test #'string=)))
          (fail "~A starts a compound command" first))
        (values (and (plain-word-p first) first) (nreverse variables))))))

;;; Helper output

(defun parse-jobs (text)
  "Lines of `jobs -l` → list of (NUMBER PID STATUS COMMAND)."
  (loop for line in (split-lines text)
        for close = (position #\] line)
        when (and (prefixp "[" line) close)
          collect (let* ((number (parse-integer line :start 1 :end close :junk-allowed t))
                         (pid-start (position-if #'digit-char-p line :start close))
                         (pid-end (and pid-start
                                       (or (position-if-not #'digit-char-p line :start pid-start)
                                           (length line))))
                         (rest (if pid-end (string-left-trim " " (subseq line pid-end)) ""))
                         (gap (search "  " rest)))
                    (list number
                          (and pid-start (parse-integer line :start pid-start :end pid-end))
                          (if gap (subseq rest 0 gap) rest)
                          (if gap (string-left-trim " " (subseq rest gap)) "")))))

(defun diagnostic-line (line prefix)
  "→ (values LINE-NUMBER MESSAGE) when LINE is `PREFIX: line N: MESSAGE` (bash),
`PREFIX: N: MESSAGE` (dash) or `PREFIX:N: MESSAGE` (zsh)."
  (when (and (prefixp prefix line) (prefixp ":" line (length prefix)))
    (let* ((rest (string-left-trim " " (subseq line (1+ (length prefix)))))
           (rest (if (prefixp "line " rest) (subseq rest 5) rest))
           (colon (position #\: rest)))
      (when (and colon (plusp colon) (every #'digit-char-p (subseq rest 0 colon)))
        (values (parse-integer rest :end colon)
                (string-left-trim " " (subseq rest (1+ colon))))))))

(defun definition-line (name text)
  "Line of TEXT (1-based) where function NAME is defined, or NIL. For shells
that keep the file of a function but not its line."
  (flet ((defines-p (line)
           (let* ((line (string-left-trim '(#\Space #\Tab) line))
                  (keyword (prefixp "function " line))
                  (line (if keyword (string-left-trim " " (subseq line 9)) line)))
             (and (prefixp name line)
                  (let ((rest (string-left-trim " " (subseq line (length name)))))
                    (or (prefixp "(" rest)
                        (and keyword (or (zerop (length rest)) (prefixp "{" rest)))))))))
    (and text
         (loop for line in (split-lines text)
               for number from 1
               when (defines-p line) return number))))

(defun parse-notes (text prefix &key file (base-line 1) (severity :error))
  "Shell diagnostics in TEXT → COMPILER-NOTEs. Lines that start with PREFIX (the
file the shell read) carry a line number, counted from BASE-LINE of FILE."
  (let ((entries '()))
    (dolist (line (split-lines text))
      (multiple-value-bind (number message) (diagnostic-line line prefix)
        (cond ((and number entries (eql number (first (first entries)))
                    (prefixp "`" message))
               ;; bash repeats the line of a syntax error
               (setf (third (first entries)) (string-trim "`'" message)))
              (number (push (list number message nil) entries))
              ((plusp (length (trim line))) (push (list nil line nil) entries)))))
    (loop for (number message snippet) in (nreverse entries)
          collect (make-instance 'compiler-note
                                 :severity severity
                                 :message message
                                 :location (and number
                                                (make-instance 'source-location
                                                               :file file
                                                               :line (+ base-line number -1)
                                                               :snippet snippet))))))

;;; xtrace lines carry the session's PS4: `+TAG:FILE:LINE:FUNCTION: COMMAND`.

(defun trace-line-text (line tag)
  "LINE written by xtrace → the text of its :TRACE event, :DROP for a helper's
own command, NIL when LINE is not xtrace."
  (let ((plus (or (position #\+ line :test-not #'char=) (length line)))
        (marker (concatenate 'string tag ":")))
    (when (and (plusp plus) (prefixp marker line plus))
      (let* ((rest (subseq line (+ plus (length marker))))
             (command (let ((at (search ": " rest))) (and at (subseq rest (+ at 2))))))
        (if (or (search "__rbs_" rest)
                (and command (prefixp ". " command) (alexandria:ends-with-subseq ".code" command)))
            :drop
            (format nil "~A ~A" (subseq line 0 plus) rest))))))

(defun split-trace (text tag)
  "Take the xtrace lines out of TEXT. → (values REST TRACE-TEXTS)."
  (if (not (search tag text))
      (values text '())
      (let ((kept (make-string-output-stream)) (traces '()) (start 0) (n (length text)))
        (loop while (< start n)
              do (let* ((newline (position #\Newline text :start start))
                        (next (if newline (1+ newline) n))
                        (event (trace-line-text (subseq text start (or newline n)) tag)))
                   (cond ((null event) (write-string text kept :start start :end next))
                         ((stringp event) (push event traces)))
                   (setf start next)))
        (values (get-output-stream-string kept) (nreverse traces)))))
