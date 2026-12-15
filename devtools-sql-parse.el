;;; devtools-sql-parse.el --- The tables and conditions of a query  -*- lexical-binding: t; -*-

;;; Commentary:

;; A light reading of SQL for the result buffer, which shows under the
;; query of each result the tables it uses and its conditions:
;;
;;   `devtools-sql-parse-tables'      the tables after FROM, JOIN,
;;                                    UPDATE, INSERT INTO, DELETE FROM,
;;                                    MERGE INTO and USING, TABLE...
;;   `devtools-sql-parse-conditions'  the WHERE and HAVING clauses, and
;;                                    the ON conditions of joins
;;
;; It is no parser: a tokenizer that knows strings, quoted names,
;; comments and dollar-quoted bodies, then a few rules over the tokens,
;; which get the usual queries right and the others nearly so.  It never
;; signals an error: what it cannot make sense of, it leaves out.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defconst devtools-sql-parse--max-length 20000
  "Characters of a query read at most; the rest is left out.
A huge INSERT ... VALUES names its table at the start.")

;;; Tokens

(defun devtools-sql-parse--tokens (sql)
  "Return the tokens of SQL, in order, comments and blanks left out.
Each is a list (TYPE TEXT START END KEY): TYPE is `word' (a name or a
keyword), `ident' (a \"quoted\" name), `string' (\\='...\\=', E\\='...\\=',
$$...$$), `number' or `punct' (any other character, `::' being one);
TEXT is as written, from START to END (0-based offsets in SQL); KEY is
TEXT in lower case for a word, else TEXT."
  (with-temp-buffer
    (insert (if (> (length sql) devtools-sql-parse--max-length)
                (substring sql 0 devtools-sql-parse--max-length)
              sql))
    (goto-char (point-min))
    (let ((case-fold-search nil)
          tokens)
      (cl-flet ((add (type start)
                  (let ((text (buffer-substring-no-properties start (point))))
                    (push (list type text (1- start) (1- (point))
                                (if (eq type 'word) (downcase text) text))
                          tokens)))
                (quoted (quote escapes)
                  ;; Past the closing QUOTE, a doubled one being part of it.
                  (forward-char 1)
                  (let (done)
                    (while (and (not done) (not (eobp)))
                      (cond ((and escapes (eq (char-after) ?\\))
                             (forward-char (min 2 (- (point-max) (point)))))
                            ((not (eq (char-after) quote)) (forward-char 1))
                            ((eq (char-after (1+ (point))) quote) (forward-char 2))
                            (t (forward-char 1) (setq done t)))))))
        (while (progn (skip-chars-forward " \t\n\r\f") (not (eobp)))
          (let ((start (point)))
            (cond
             ((looking-at "--")
              (end-of-line))
             ((looking-at "/\\*")
              ;; Postgres' block comments nest.
              (forward-char 2)
              (let ((depth 1))
                (while (and (> depth 0) (re-search-forward "/\\*\\|\\*/" nil 'move))
                  (setq depth (if (equal (match-string 0) "/*") (1+ depth) (1- depth))))))
             ((looking-at "\\$\\([[:alpha:]_][[:alnum:]_]*\\)?\\$")
              (let ((tag (match-string 0)))
                (goto-char (match-end 0))
                (unless (search-forward tag nil t)
                  (goto-char (point-max))))
              (add 'string start))
             ((looking-at "\\$[0-9]+")
              (goto-char (match-end 0))
              (add 'word start))
             ;; E'...', B'...', X'...', N'...', U&'...' and U&"...".
             ((looking-at "\\([eEbBxXnN]\\|[uU]&\\)\\(['\"]\\)")
              (let ((escapes (memq (char-after) '(?e ?E)))
                    (quote (string-to-char (match-string 2))))
                (goto-char (match-beginning 2))
                (quoted quote escapes)
                (add (if (eq quote ?\") 'ident 'string) start)))
             ((looking-at "[[:alpha:]_][[:alnum:]_$]*")
              (goto-char (match-end 0))
              (add 'word start))
             ((eq (char-after) ?')
              (quoted ?' nil)
              (add 'string start))
             ((eq (char-after) ?\")
              (quoted ?\" nil)
              (add 'ident start))
             ((looking-at "[0-9]+\\(?:\\.[0-9]*\\)?\\(?:[eE][-+]?[0-9]+\\)?\\|\\.[0-9]+\\(?:[eE][-+]?[0-9]+\\)?")
              (goto-char (match-end 0))
              (add 'number start))
             ((looking-at "::")
              (forward-char 2)
              (add 'punct start))
             (t
              (forward-char 1)
              (add 'punct start))))))
      (vconcat (nreverse tokens)))))

(defsubst devtools-sql-parse--key (token)
  "Return the KEY of TOKEN, nil for no token."
  (nth 4 token))

(defconst devtools-sql-parse--not-names
  '("select" "values" "lateral" "only" "with" "table" "join" "on" "where"
    "group" "order" "having" "limit" "union" "intersect" "except" "as" "set"
    "using" "natural" "cross" "inner" "left" "right" "full" "outer" "rows"
    "default" "returning" "if" "not" "exists")
  "Words that start no table name, where one could come.")

(defun devtools-sql-parse--name-p (token)
  "Return non-nil if TOKEN can start a table name."
  (pcase (car token)
    ('ident t)
    ('word (and (not (string-prefix-p "$" (nth 1 token)))
                (not (member (devtools-sql-parse--key token)
                             devtools-sql-parse--not-names))))))

;;; Structure

(defconst devtools-sql-parse--clause-ends
  '("where" "group" "having" "order" "limit" "offset" "fetch" "for" "window"
    "union" "intersect" "except" "returning" "values" "select" "set" "do"
    "when" "into")
  "Words that end a FROM list or a condition at their level.")

(defconst devtools-sql-parse--join-words
  '("join" "inner" "left" "right" "full" "cross" "natural")
  "Words that start a join, ending the ON condition before them.")

(defconst devtools-sql-parse--from-functions
  '("extract" "substring" "trim" "overlay")
  "Functions whose arguments use FROM, which starts no table list there.")

(defun devtools-sql-parse--levels (tokens)
  "Return, for each of TOKENS, its level: (DEPTH . OPENER).
DEPTH counts the parentheses and brackets around it, OPENER is the index
of the token opening the innermost of them, nil at the top.  A
statement's `;' resets them, in case they did not balance."
  (let ((stack nil)
        (levels (make-vector (length tokens) nil)))
    (dotimes (i (length tokens))
      (let ((token (aref tokens i)))
        (when (and (eq (car token) 'punct) (member (nth 1 token) '(")" "]")))
          (pop stack))
        (aset levels i (cons (length stack) (car stack)))
        (when (eq (car token) 'punct)
          (pcase (nth 1 token)
            ((or "(" "[") (push i stack))
            (";" (setq stack nil))))))
    levels))

(defun devtools-sql-parse--statement-starts (tokens)
  "Return, for each of TOKENS, the key of the first word of its statement.
That is the first word after the last `;' before it, at any depth, or
after the `(' opening a subquery: the word starting what it is in."
  (let ((firsts (make-vector (length tokens) nil))
        (stack nil)
        (first nil)
        (fresh t))
    (dotimes (i (length tokens))
      (let ((token (aref tokens i)))
        (when (and fresh (eq (car token) 'word))
          (setq first (devtools-sql-parse--key token)
                fresh nil))
        (aset firsts i first)
        (when (eq (car token) 'punct)
          (pcase (nth 1 token)
            ("(" (push first stack) (setq fresh t))
            (")" (setq first (pop stack) fresh nil))
            (";" (setq stack nil first nil fresh t))))))
    firsts))

(defun devtools-sql-parse--cte-names (tokens)
  "Return the names of the common table expressions of TOKENS, folded.
That is NAME in WITH [RECURSIVE] NAME [(COLUMNS)] AS [NOT]
[MATERIALIZED] (...), and after a comma in that list."
  (let (names)
    (dotimes (i (length tokens))
      (let ((token (aref tokens i))
            (before (and (> i 0) (devtools-sql-parse--key (aref tokens (1- i))))))
        (when (and (memq (car token) '(word ident))
                   (member before '("with" "recursive" ",")))
          (let ((j (1+ i)))
            ;; Column names: (a, b).
            (when (equal (devtools-sql-parse--key (and (< j (length tokens)) (aref tokens j))) "(")
              (let ((depth 0) done)
                (while (and (not done) (< j (length tokens)))
                  (pcase (devtools-sql-parse--key (aref tokens j))
                    ("(" (cl-incf depth))
                    (")" (when (zerop (cl-decf depth)) (setq done t))))
                  (cl-incf j))))
            (when (equal (devtools-sql-parse--key (and (< j (length tokens)) (aref tokens j))) "as")
              (cl-incf j)
              (while (member (devtools-sql-parse--key (and (< j (length tokens)) (aref tokens j)))
                             '("not" "materialized"))
                (cl-incf j))
              (when (equal (devtools-sql-parse--key (and (< j (length tokens)) (aref tokens j))) "(")
                (push (devtools-sql-parse--fold token) names)))))))
    names))

(defun devtools-sql-parse--fold (token)
  "Return the name TOKEN as Postgres compares it.
A quoted name without its quotes, an unquoted one in lower case."
  (if (eq (car token) 'ident)
      (string-replace "\"\"" "\"" (substring (nth 1 token) 1 (max 1 (1- (length (nth 1 token))))))
    (devtools-sql-parse--key token)))

;;; Tables

(defun devtools-sql-parse--read-name (tokens i)
  "Read the table name starting at token I of TOKENS.
Return (TEXT KEY QUALIFIED NEXT): its text as written, parts joined by
dots, the key it is compared by, non-nil if it has a schema, and the
index of the token after it.  Nil if no name starts at I."
  (when (and (< i (length tokens)) (devtools-sql-parse--name-p (aref tokens i)))
    (let ((parts (list (aref tokens i)))
          (j (1+ i)))
      (while (and (< (1+ j) (length tokens))
                  (equal (nth 1 (aref tokens j)) ".")
                  (memq (car (aref tokens (1+ j))) '(word ident)))
        (push (aref tokens (1+ j)) parts)
        (setq j (+ j 2)))
      (setq parts (nreverse parts))
      (list (mapconcat (lambda (part) (nth 1 part)) parts ".")
            (mapconcat #'devtools-sql-parse--fold parts ".")
            (cdr parts)
            j))))

(defun devtools-sql-parse--table-at (tokens i calls)
  "Return the table named at token I of TOKENS, as `--read-name' does.
ONLY and LATERAL before it are skipped.  A name followed by `(' is a
function, as in FROM generate_series(1, 3), unless CALLS is non-nil:
INSERT INTO t (a, b) names a table."
  (while (member (devtools-sql-parse--key (and (< i (length tokens)) (aref tokens i)))
                 '("only" "lateral"))
    (cl-incf i))
  (when-let* ((name (devtools-sql-parse--read-name tokens i)))
    (unless (and (not calls)
                 (equal (devtools-sql-parse--key (and (< (nth 3 name) (length tokens))
                                                       (aref tokens (nth 3 name))))
                        "("))
      name)))

(defun devtools-sql-parse--table-names (tokens)
  "Return the table names of TOKENS, as (TEXT KEY QUALIFIED NEXT) lists, in order.
See `devtools-sql-parse-tables'."
  (let* ((levels (devtools-sql-parse--levels tokens))
         (firsts (devtools-sql-parse--statement-starts tokens))
         (count (length tokens))
         ;; The depths at which a list of tables goes on after a comma.
         (lists nil)
         names)
    (dotimes (i count)
      (let* ((token (aref tokens i))
             (key (devtools-sql-parse--key token))
             (depth (car (aref levels i)))
             (opener (cdr (aref levels i)))
             (before (and (> i 0) (devtools-sql-parse--key (aref tokens (1- i)))))
             (in-function (and opener (> opener 0)
                               (member (devtools-sql-parse--key (aref tokens (1- opener)))
                                       devtools-sql-parse--from-functions)))
             (first (aref firsts i))
             (found nil))
        ;; Leaving a level, or a clause after the list, ends the list.
        (setq lists (seq-filter (lambda (level) (<= level depth)) lists))
        (when (or (and (eq (car token) 'word) (member key devtools-sql-parse--clause-ends))
                  (equal key ";"))
          (setq lists (delete depth lists)))
        (pcase key
          ("from"
           (unless (or in-function (equal before "distinct") (equal first "revoke"))
             (push depth lists)
             (setq found (devtools-sql-parse--table-at tokens (1+ i) nil))))
          ("join"
           (setq found (devtools-sql-parse--table-at tokens (1+ i) nil)))
          ("update"
           (when (member before '(nil ";" "(" ")" "explain" "analyze" "analyse" "verbose"))
             (setq found (devtools-sql-parse--table-at tokens (1+ i) nil))))
          ("into"
           (when (member before '("insert" "merge"))
             (setq found (devtools-sql-parse--table-at tokens (1+ i) t))))
          ("using"
           (when (member first '("delete" "merge"))
             (push depth lists)
             (setq found (devtools-sql-parse--table-at tokens (1+ i) nil))))
          ("table"
           (when (member before '(nil ";" "(" "alter" "drop" "create" "temp" "temporary"
                                      "unlogged" "truncate" "lock" "global" "local"))
             (let ((j (1+ i)))
               (while (member (devtools-sql-parse--key (and (< j count) (aref tokens j)))
                              '("if" "not" "exists"))
                 (cl-incf j))
               (when (member first '("drop" "truncate"))
                 (push depth lists))
               (setq found (devtools-sql-parse--table-at tokens j t)))))
          ("truncate"
           (when (member before '(nil ";"))
             (push depth lists)
             (setq found (devtools-sql-parse--table-at tokens (1+ i) nil))))
          ("delete"
           ;; DELETE FROM: FROM does it.
           nil)
          ("lock"
           (when (member before '(nil ";"))
             (setq found (devtools-sql-parse--table-at tokens (1+ i) nil))))
          ("merge"
           nil)
          (",")
          (_ nil))
        (when (and (equal key ",") (member depth lists))
          (setq found (devtools-sql-parse--table-at tokens (1+ i) nil)))
        (when found
          (push found names))))
    (nreverse names)))

(defun devtools-sql-parse-tables (sql)
  "Return the tables the query SQL uses, as written, in order.
They are the names after FROM (and the commas of its list), JOIN,
UPDATE, INSERT INTO, DELETE FROM, MERGE INTO, USING (of DELETE and
MERGE), TABLE (TABLE t, ALTER TABLE t...), TRUNCATE and LOCK: a schema
stays (sales.leads), an alias goes, the names of WITH queries are left
out, the tables of subqueries are in.  Each comes once, the first
spelling kept, unquoted names compared ignoring case.  A name followed
by `(' after FROM is a function, not a table.  Never signals an error;
nil when there is none, or SQL cannot be read."
  (condition-case nil
      (let* ((tokens (devtools-sql-parse--tokens (or sql "")))
             (ctes (devtools-sql-parse--cte-names tokens))
             seen tables)
        (pcase-dolist (`(,text ,key ,qualified) (devtools-sql-parse--table-names tokens))
          (unless (or (and (not qualified) (member key ctes))
                      (member key seen))
            (push key seen)
            (push text tables)))
        (nreverse tables))
    (error nil)))

;;; Conditions

(defun devtools-sql-parse--clause-end (tokens levels start keyword)
  "Return the index of the last token of the clause starting at START.
START is the token after KEYWORD (\"where\", \"having\" or \"on\"); the
clause ends before the next word ending clauses at its level, a `;', or
the `)' closing its level; an ON condition also before a join or a
comma.  CASE ... END inside does not end it."
  (let ((depth (car (aref levels (1- start))))
        (cases 0)
        (i start)
        (end nil))
    (while (and (not end) (< i (length tokens)))
      (let* ((token (aref tokens i))
             (key (devtools-sql-parse--key token))
             (level (car (aref levels i))))
        (cond
         ((< level depth) (setq end (1- i)))
         ((> level depth))
         ((equal key ";") (setq end (1- i)))
         ((not (memq (car token) '(word punct))))
         ((equal key "case") (cl-incf cases))
         ((and (equal key "end") (> cases 0)) (cl-decf cases))
         ((> cases 0))
         ((or (member key devtools-sql-parse--clause-ends)
              (and (equal keyword "where") (equal key "having"))
              (and (equal keyword "on")
                   (or (member key devtools-sql-parse--join-words)
                       (equal key ","))))
          (setq end (1- i)))))
      (cl-incf i))
    (or end (1- (length tokens)))))

(defun devtools-sql-parse--text (tokens from to)
  "Return the text from token FROM to token TO of TOKENS, on one line.
Between tokens, whatever separated them (blanks, comments) is one space;
newlines inside strings are spaces too."
  (let (parts)
    (cl-loop for i from from to to
             for token = (aref tokens i)
             do (when (and (> i from) (> (nth 2 token) (nth 3 (aref tokens (1- i)))))
                  (push " " parts))
             (push (replace-regexp-in-string "[\n\r]+" " " (nth 1 token)) parts))
    (apply #'concat (nreverse parts))))

(defun devtools-sql-parse-conditions (sql)
  "Return the conditions of the query SQL, in order.
Each is (KEYWORD . TEXT): KEYWORD is \"where\", \"having\" or \"on\"
\(the condition of a join, or of MERGE), TEXT the condition as written,
on one line, without comments.  A condition inside another one, as in
a subquery of a WHERE clause, is part of it and not listed again; that
of a subquery in FROM is.  Never signals an error; nil when there is
none, or SQL cannot be read."
  (condition-case nil
      (let* ((sql (or sql ""))
             (tokens (devtools-sql-parse--tokens sql))
             (levels (devtools-sql-parse--levels tokens))
             (firsts (devtools-sql-parse--statement-starts tokens))
             (count (length tokens))
             (covered -1)
             ;; The depths at which a JOIN came, so ON is its condition.
             (joins nil)
             conditions)
        (dotimes (i count)
          (let* ((token (aref tokens i))
                 (key (devtools-sql-parse--key token))
                 (depth (car (aref levels i)))
                 (before (and (> i 0) (devtools-sql-parse--key (aref tokens (1- i))))))
            (setq joins (seq-filter (lambda (level) (<= level depth)) joins))
            (when (eq (car token) 'word)
              (when (or (equal key "join")
                        (and (equal key "using") (equal (aref firsts i) "merge")))
                (cl-pushnew depth joins))
              (when (and (member key '("where" "having" "on"))
                         (> i covered)
                         (< (1+ i) count)
                         (or (not (equal key "on"))
                             (and (member depth joins)
                                  (not (equal before "distinct"))
                                  (not (equal (devtools-sql-parse--key (aref tokens (1+ i)))
                                              "conflict")))))
                (let ((end (devtools-sql-parse--clause-end tokens levels (1+ i) key)))
                  (when (>= end (1+ i))
                    (push (cons key (devtools-sql-parse--text tokens (1+ i) end))
                          conditions)
                    (setq covered end)))))))
        (nreverse conditions))
    (error nil)))

(provide 'devtools-sql-parse)
;;; devtools-sql-parse.el ends here
