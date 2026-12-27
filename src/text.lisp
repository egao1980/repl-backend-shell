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

;; The scanner is top-level functions over a COMMAND-TEXT. They call each other
;; in a cycle, and a cycle of LABELS closures is allocated anew at every entry
;; (egao1980/cl-stack#1359).
(defstruct (command-text (:constructor make-command-text (string &key zsh &aux (end (length string)))))
  "The command CHECK-EXPANDABLE scans, and how far it got."
  (string "" :type string :read-only t)
  (end 0 :type fixnum :read-only t)
  (zsh nil :read-only t)
  (pos 0 :type fixnum)
  (variables '() :type list))

(declaim (inline peek skip))

(defun peek (command &optional (offset 0))
  "The character OFFSET places ahead, or NIL past the end."
  (let ((pos (+ (command-text-pos command) offset)))
    (and (< pos (command-text-end command)) (char (command-text-string command) pos))))

(defun skip (command &optional (count 1))
  (incf (command-text-pos command) count))

(defun fail (command reason &rest arguments)
  (apply #'refuse (command-text-string command) reason arguments))

(defun skip-past (command char unbalanced)
  "Go past the next CHAR; without one, fail with UNBALANCED. → the text before it."
  (let* ((start (command-text-pos command))
         (end (position char (command-text-string command) :start start)))
    (unless end (fail command unbalanced))
    (setf (command-text-pos command) (1+ end))
    (subseq (command-text-string command) start end)))

(defun skip-name (command)
  (loop while (and (peek command) (name-char-p (peek command))) do (skip command)))

(defun skip-ansi-quoted (command)
  "The rest of $'…'."
  (loop
    (let ((c (peek command)))
      (cond ((null c) (fail command "unbalanced $'…' quote"))
            ((char= c #\\) (skip command 2))
            ((char= c #\') (skip command) (return))
            (t (skip command))))))

(defun note-arithmetic-variables (command expression)
  "Collect the variables of EXPRESSION; fail when it would change one."
  (when (or (search "++" expression) (search "--" expression))
    (fail command "$((…)) with ++ or -- would change a variable"))
  (loop for k = (position #\= expression) then (position #\= expression :start (1+ k))
        while k
        do (let ((before (and (plusp k) (char expression (1- k))))
                 (before2 (and (> k 1) (char expression (- k 2))))
                 (after (and (< (1+ k) (length expression)) (char expression (1+ k)))))
             (unless (or (eql after #\=)
                         (eql before #\=)
                         (eql before #\!)
                         (and (member before '(#\< #\>)) (not (eql before2 before))))
               (fail command "$((…)) with an assignment would change a variable"))))
  (loop with k = 0
        while (< k (length expression))
        do (let ((end (or (position-if-not #'name-char-p expression :start k)
                          (length expression))))
             (cond ((= end k) (incf k))
                   (t (unless (digit-char-p (char expression k))
                        (pushnew (subseq expression k end) (command-text-variables command) :test #'string=))
                      (setf k end))))))

(defun skip-arithmetic (command)
  "A whole $((…))."
  (skip command 3)
  (let ((start (command-text-pos command)) (depth 0))
    (loop
      (let ((c (peek command)))
        (cond ((null c) (fail command "unbalanced $(("))
              ((char= c #\() (incf depth))
              ((and (char= c #\)) (plusp depth)) (decf depth))
              ((char= c #\)) (return))
              ((not (or (name-char-p c) (find c " +-*/%<>&|^!~?:,=")))
               (fail command "arithmetic may hold only numbers, plain variables and operators")))
        (skip command)))
    (unless (eql (peek command 1) #\)) (fail command "unbalanced $(("))
    (note-arithmetic-variables command (subseq (command-text-string command) start (command-text-pos command)))
    (skip command 2)))

(defun skip-active (command)
  "A character that expands inside double quotes and ${…} words too."
  (case (peek command)
    (#\\ (skip command 2))
    (#\` (fail command "command substitution `…` would run a command"))
    (#\$ (skip-dollar command))
    (t (skip command))))

(defun skip-active-until (command char unbalanced)
  "Active text up to and past CHAR; without one, fail with UNBALANCED."
  (loop
    (let ((c (peek command)))
      (cond ((null c) (fail command unbalanced))
            ((char= c char) (skip command) (return))
            (t (skip-active command))))))

(defun skip-dollar (command)
  "What starts at a $."
  (case (peek command 1)
    (#\( (if (eql (peek command 2) #\()
             (skip-arithmetic command)
             (fail command "command substitution $(…) would run a command")))
    (#\[ (fail command "$[…] arithmetic"))
    (#\{ (skip command 2) (skip-braced command))
    ((nil) (skip command))
    (t (skip command)
       ;; zsh takes a subscript without braces, and evaluates it
       (when (command-text-zsh command)
         (skip-name command)
         (when (eql (peek command) #\[)
           (fail command "$name[…] is not expanded: write ${name[N]}"))))))

(defun skip-braced (command)
  "The rest of ${…}."
  (when (eql (peek command) #\!) (fail command "indirect expansion ${!…}"))
  (when (and (eql (peek command) #\#) (not (eql (peek command 1) #\}))) (skip command))
  (let ((start (command-text-pos command)))
    (if (and (peek command) (find (peek command) "@*#?-$!"))
        (skip command)
        (skip-name command))
    (when (= start (command-text-pos command)) (fail command "bad substitution")))
  (when (eql (peek command) #\[)
    (skip command)
    (let ((subscript (skip-past command #\] "unbalanced [")))
      (unless (or (member subscript '("@" "*") :test #'string=)
                  (and (plusp (length subscript)) (every #'digit-char-p subscript)))
        (fail command "an array subscript must be a number, @ or *"))))
  (let ((c (peek command)) (next (peek command 1)))
    (cond ((null c) (fail command "unbalanced ${"))
          ((char= c #\}) (skip command))
          ((or (char= c #\=) (and (char= c #\:) (eql next #\=)))
           (fail command "${name:=word} would assign a variable"))
          ((or (char= c #\?) (and (char= c #\:) (eql next #\?)))
           (fail command "${name:?word} can end the shell"))
          ((and (char= c #\:) (member next '(#\- #\+)))
           (skip command 2)
           (skip-active-until command #\} "unbalanced ${"))
          ((char= c #\:)
           (unless (every (lambda (c) (or (digit-char-p c) (find c ": -")))
                          (skip-past command #\} "unbalanced ${"))
             (fail command "substring offsets must be numbers")))
          ((find c "-+#%/^,")
           (skip command)
           (skip-active-until command #\} "unbalanced ${"))
          (t (fail command "${name~A…} is not expanded" c)))))

(defun check-expandable (text &key zsh)
  "Check that TEXT is one simple command that is safe to expand.
→ (values FIRST-WORD ARITHMETIC-VARIABLES); FIRST-WORD is NIL unless it could
be an alias. Signals SHELL-REFUSED otherwise."
  (let ((command (make-command-text text :zsh zsh)) (first-end nil))
    (when (zerop (length text)) (fail command "nothing to expand"))
    (loop for c = (peek command)
          while c
          do (cond ((char= c #\Newline) (fail command "more than one line"))
                   ((find c ";&|") (fail command "~A makes it more than one simple command" c))
                   ((find c "<>") (fail command "redirection"))
                   ((find c "()") (fail command "parentheses make it more than one simple command"))
                   ((and (char= c #\#)
                         (or (zerop (command-text-pos command)) (find (peek command -1) '(#\Space #\Tab))))
                    (fail command "comment"))
                   ((char= c #\\)
                    (when (or (null (peek command 1)) (eql (peek command 1) #\Newline))
                      (fail command "line continuation"))
                    (skip command 2))
                   ((char= c #\') (skip command) (skip-past command #\' "unbalanced single quote"))
                   ((char= c #\") (skip command) (skip-active-until command #\" "unbalanced double quote"))
                   ((and (char= c #\$) (eql (peek command 1) #\')) (skip command 2) (skip-ansi-quoted command))
                   ((find c '(#\Space #\Tab))
                    (unless first-end (setf first-end (command-text-pos command)))
                    (skip command))
                   (t (skip-active command))))
    (let ((first (subseq text 0 (or first-end (length text)))))
      (when (or (member first *reserved-words* :test #'string=)
                (and zsh (member first *zsh-reserved-words* :test #'string=)))
        (fail command "~A starts a compound command" first))
      (values (and (plain-word-p first) first) (reverse (command-text-variables command))))))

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
