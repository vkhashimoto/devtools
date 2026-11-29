;;; devtools-sql-parameters.el --- Parameters set in query files  -*- lexical-binding: t; -*-

;;; Commentary:

;; A query file can give values to parameters that its queries refer
;; to, in lines of their own:
;;
;;   --@ customer = 'acme'          devtools' syntax, an SQL comment
;;   @set since = date '2024-01-01' DBeaver's syntax
;;
;;   select * from orders where customer = :customer and issued >= ${since}
;;
;; Before a query runs (C-c C-c, C-c C-e), `devtools-sql-resolve-query'
;; replaces :name and ${name} by the value, as written: the text after
;; `=' to the end of the line, quotes included, as DBeaver does.  Names
;; are case-insensitive.  :name is a reference only in the SQL itself,
;; not in string literals, quoted names or comments, and never in a
;; `::' cast; ${name} is replaced in literals and quoted names too, as
;; in DBeaver ('${name}'), but not in comments.  The parameter lines
;; themselves are not sent.  A query referring to a parameter without a
;; value does not run.
;;
;; A line inside a --# ... --! block applies to that block only, and
;; wins over the file's.  Elsewhere it applies to the query it is in
;; and to every query below it in the file, as a DBeaver script run
;; from the top would set it; one further down with the same name
;; changes the value from there on.  Within one query or block, the last
;; line for a name wins.
;;
;; `--@@ NAME = VALUE' lines are settings rather than parameters (such
;; as a statement timeout), kept apart so that a setting and a
;; parameter can share a name.  `devtools-sql-query-settings' returns
;; either kind for a query; nothing uses settings yet.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(declare-function devtools-sql--marked-query-at "devtools-sql" (pos))
(declare-function devtools-sql--query-bounds-at "devtools-sql" (pos))

(defconst devtools-sql--setting-line-regexp
  (concat "[ \t]*\\(--@@\\|--@\\|@set[ \t]\\)[ \t]*"
          "\\([[:alpha:]_][[:alnum:]_]*\\)[ \t]*=[ \t]*\\(.*?\\)[ \t]*$")
  "A parameter line (--@ or @set NAME = VALUE) or a setting line (--@@).
Matched case-insensitively, at the start of a line.")

(defconst devtools-sql--set-command-regexp "[ \t]*@set\\_>"
  "The start of a DBeaver @set line, well-formed or not.")

(defconst devtools-sql--brace-reference-regexp
  "\\${\\([[:alpha:]_][[:alnum:]_]*\\)}"
  "A ${NAME} reference to a parameter.")

(defconst devtools-sql--colon-reference-regexp
  ":\\([[:alpha:]_][[:alnum:]_]*\\)"
  "A :NAME reference to a parameter, when not part of a cast or a name.")

(defun devtools-sql--name-char-p (char)
  "Return non-nil if CHAR can be part of an unquoted SQL name."
  (and char (or (memq char '(?_ ?$)) (memq (get-char-code-property char 'general-category)
                                           '(Lu Ll Lt Lm Lo Nd)))))

(defun devtools-sql--lookup (name values)
  "Return the (NAME . VALUE) of NAME in VALUES, ignoring case, or nil."
  (assoc-string name values t))

(defun devtools-sql--scan (start end &optional values)
  "Read the query text between START and END, replacing references.
VALUES is an alist of (NAME . VALUE), the first of a name winning.
Return a plist:
  :lines    the parameter and setting lines, each (POSITION KIND NAME
            VALUE), KIND being `parameter' or `setting'
  :sql      the text with parameter lines removed and references
            replaced by their values
  :missing  the names referred to that VALUES has no value for
  :bad      the @set lines that are not NAME = VALUE.
Lines and references inside string literals and comments do not
count, see `devtools-sql-resolve-query'."
  (save-excursion
    (save-restriction
      (narrow-to-region start end)
      (goto-char (point-min))
      (let ((case-fold-search t)
            parts lines missing bad)
        (cl-labels
            ((copy (from to)
               (push (buffer-substring-no-properties from to) parts))
             (reference (name original)
               (if-let* ((cell (devtools-sql--lookup name values)))
                   (cdr cell)
                 (push name missing)
                 original))
             (quoted (from to)
               ;; DBeaver replaces ${name} in literals too, '${name}'.
               (push (replace-regexp-in-string
                      devtools-sql--brace-reference-regexp
                      (lambda (match) (reference (match-string 1 match) match))
                      (buffer-substring-no-properties from to) t t)
                     parts)))
          (while (not (eobp))
            (cond
             ((and (bolp) (looking-at devtools-sql--setting-line-regexp))
              (let ((kind (if (equal (match-string 1) "--@@") 'setting 'parameter)))
                (push (list (point) kind (match-string-no-properties 2)
                            (match-string-no-properties 3))
                      lines)
                (let ((from (point)))
                  (forward-line 1)
                  ;; Settings are comments Postgres can be sent.
                  (when (eq kind 'setting)
                    (copy from (point))))))
             ((and (bolp) (looking-at devtools-sql--set-command-regexp))
              (push (buffer-substring-no-properties (point) (line-end-position)) bad)
              (forward-line 1))
             (t
              (let ((from (point)))
                (skip-chars-forward "^-/$'\":\n")
                (copy from (point)))
              (let ((from (point)))
                (cond
                 ((eobp))
                 ((looking-at "--")
                  (end-of-line)
                  (copy from (point)))
                 ((looking-at "/\\*")
                  ;; Postgres' block comments nest.
                  (forward-char 2)
                  (let ((depth 1))
                    (while (and (> depth 0) (re-search-forward "/\\*\\|\\*/" nil 'move))
                      (setq depth (if (equal (match-string 0) "/*") (1+ depth) (1- depth)))))
                  (copy from (point)))
                 ((and (looking-at "\\$\\(?:[[:alpha:]_][[:alnum:]_]*\\)?\\$")
                       (not (devtools-sql--name-char-p (char-before))))
                  (let ((tag (match-string 0)))
                    (goto-char (match-end 0))
                    (unless (search-forward tag nil t)
                      (goto-char (point-max))))
                  (quoted from (point)))
                 ((looking-at devtools-sql--brace-reference-regexp)
                  (goto-char (match-end 0))
                  (push (reference (match-string-no-properties 1) (match-string-no-properties 0))
                        parts))
                 ((memq (char-after) '(?' ?\"))
                  (let* ((quote (char-after))
                         ;; E'...' strings escape with backslashes.
                         (escapes (and (eq quote ?')
                                       (memq (char-before) '(?e ?E))
                                       (not (devtools-sql--name-char-p
                                             (char-before (1- (point)))))))
                         done)
                    (forward-char 1)
                    (while (and (not done) (not (eobp)))
                      (cond ((and escapes (eq (char-after) ?\\))
                             (forward-char (min 2 (- (point-max) (point)))))
                            ((not (eq (char-after) quote)) (forward-char 1))
                            ;; A doubled quote is part of the literal or name.
                            ((eq (char-after (1+ (point))) quote) (forward-char 2))
                            (t (forward-char 1) (setq done t)))))
                  (quoted from (point)))
                 ((looking-at "::")
                  (forward-char 2)
                  (copy from (point)))
                 ((and (looking-at devtools-sql--colon-reference-regexp)
                       ;; arr[lo:hi] is a slice, not a reference.
                       (not (devtools-sql--name-char-p (char-before))))
                  (goto-char (match-end 0))
                  (push (reference (match-string-no-properties 1) (match-string-no-properties 0))
                        parts))
                 (t
                  (forward-char 1)
                  (copy from (point)))))))))
        (list :lines (nreverse lines)
              :sql (apply #'concat (nreverse parts))
              :missing (seq-uniq (nreverse missing) #'string-equal-ignore-case)
              :bad (nreverse bad))))))

(defun devtools-sql--file-level-lines (limit)
  "Return the parameter and setting lines of the file before LIMIT.
Those of --# ... --! blocks are left out: they belong to their block."
  (save-excursion
    (goto-char (point-min))
    (let (lines)
      (while (progn (skip-chars-forward " \t\n") (< (point) limit))
        (let* ((block (devtools-sql--marked-query-at (point)))
               (bounds (or block (devtools-sql--query-bounds-at (point)))))
          (unless block
            (let ((from (car bounds))
                  (to (min (cadr bounds) limit)))
              (when (< from to)
                (setq lines (append lines (plist-get (devtools-sql--scan from to) :lines))))))
          (goto-char (max (cadr bounds) (line-beginning-position 2)))))
      (cl-delete-duplicates (seq-filter (lambda (line) (< (car line) limit)) lines)
                            :key #'car :from-end t))))

(defun devtools-sql-query-settings (start end &optional kind)
  "Return the values that apply to the query between START and END.
KIND is `parameter' (the default), set by --@ and @set lines, or
`setting', set by --@@ lines.  They come from the lines outside --#
... --! blocks above START, then from the block START is in, if any,
then from the lines between START and END, a later line winning over
an earlier one.  Return an alist of (NAME . VALUE), one per name
\(compared ignoring case), the latest definition of each."
  (let* ((kind (or kind 'parameter))
         (block (devtools-sql--marked-query-at start))
         (own (sort (cl-delete-duplicates
                     (append (and block (plist-get (apply #'devtools-sql--scan block) :lines))
                             (plist-get (devtools-sql--scan start end) :lines))
                     :key #'car)
                    (lambda (a b) (< (car a) (car b)))))
         (lines (append (devtools-sql--file-level-lines start) own))
         values)
    (pcase-dolist (`(,_ ,line-kind ,name ,value) lines)
      (when (eq line-kind kind)
        (push (cons name value) values)))
    (seq-uniq values (lambda (a b) (string-equal-ignore-case (car a) (car b))))))

(defun devtools-sql-resolve-query (start end)
  "Return the query between START and END as it is to be run, trimmed.
Its references to parameters, :name and ${name}, are replaced by their
values, from the parameter lines of the file (see
`devtools-sql-query-settings'), and its parameter lines are removed:

  --@ name = value
  @set name = value

A value is the rest of the line, used as is: a string needs its quotes,
--@ name = \\='acme\\='.  :name counts only in the SQL itself, not in
string literals, quoted names or comments, and not in a `::' cast;
${name} counts in literals and quoted names too, as in DBeaver, but not
in comments.  Signal a `user-error', so that nothing runs, if a
parameter has no value or an @set line is not NAME = VALUE."
  (let* ((scan (devtools-sql--scan start end (devtools-sql-query-settings start end)))
         (missing (plist-get scan :missing)))
    (when-let* ((bad (plist-get scan :bad)))
      (user-error "Not a parameter line (@set NAME = VALUE): %s" (string-trim (car bad))))
    (when missing
      (user-error "No value for the parameter%s %s; set %s in the file, with a line such as --@ %s = value"
                  (if (cdr missing) "s" "")
                  (string-join missing ", ")
                  (if (cdr missing) "them" "it")
                  (car missing)))
    (string-trim (plist-get scan :sql))))

(provide 'devtools-sql-parameters)
;;; devtools-sql-parameters.el ends here
