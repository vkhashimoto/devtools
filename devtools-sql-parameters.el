;;; devtools-sql-parameters.el --- Parameters set in query files  -*- lexical-binding: t; -*-

;;; Commentary:

;; Queries refer to parameters as :name; lines of their own give them
;; values:
;;
;;   @set since = date '2024-01-01' DBeaver's syntax
;;   --@ customer = 'acme'          devtools' syntax, an SQL comment
;;   @unset since                   unbinds since, see below
;;
;;   select * from orders where customer = :customer and issued >= :since
;;
;; Before a query runs (C-c C-c, C-c C-e), `devtools-sql-resolve-query'
;; replaces each :name by its value, as written: the text after `=' to
;; the end of the line, quotes included, as DBeaver does.  Names are
;; case-insensitive.  :name is a reference only in the SQL itself, not
;; in string literals, quoted names or comments, and never in a `::'
;; cast.  The parameter lines themselves are not sent.  A query
;; referring to a parameter without a value does not run.
;;
;; Where a value comes from:
;;
;; - Inside a --# ... --! block, the block's lines apply to it when it
;;   runs, and to nothing else; nothing is kept.
;; - Outside blocks, a line applies to nothing by itself.  Run on its
;;   own (C-c C-c on it, or on a region of such lines), it binds its
;;   parameter for the query file (`devtools-sql-parameters-bound'),
;;   shown in the header line, until @unset, C-c C-u (unbind them all)
;;   or the buffer goes.  Every query referring to it uses that value.
;; - A block's own lines win over what is bound.
;;
;; `--@@ NAME = VALUE' lines are settings rather than parameters, kept
;; apart so that a setting and a parameter can share a name; they apply
;; from outside blocks too.  `devtools-sql-query-settings' returns
;; either kind for a query.  The one setting so far is `timeout', see
;; `devtools-sql-query-timeout'.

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

(defconst devtools-sql--unset-line-regexp
  "[ \t]*@unset[ \t]+\\([[:alpha:]_][[:alnum:]_]*\\)[ \t;]*$"
  "An @unset NAME line, unbinding a parameter.  Matched ignoring case.")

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
            VALUE), KIND being `parameter' (--@), `set' (@set) or
            `setting' (--@@)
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
                 original)))
          (while (not (eobp))
            (cond
             ((and (bolp) (looking-at devtools-sql--setting-line-regexp))
              (let ((kind (cond ((equal (match-string 1) "--@@") 'setting)
                                ((equal (match-string 1) "--@") 'parameter)
                                (t 'set))))
                (push (list (point) kind (match-string-no-properties 2)
                            (match-string-no-properties 3))
                      lines)
                (let ((from (point)))
                  (forward-line 1)
                  ;; Settings are comments Postgres can be sent.
                  (when (eq kind 'setting)
                    (copy from (point))))))
             ((and (bolp) (looking-at devtools-sql--unset-line-regexp))
              ;; Not SQL either; it unbinds only when run on its own.
              (forward-line 1))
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
                  (copy from (point)))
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
                  (copy from (point)))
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

(defvar-local devtools-sql-parameters-bound nil
  "Parameters bound in this query file, an alist of (NAME . VALUE).
Running an @set line on its own (\\[devtools-sql-run] on it, or on a
region of such lines) binds its parameter until @unset, the end of the
buffer or \\[devtools-sql-parameters-clear].  The header line shows them.")

(defun devtools-sql--latest-values (lines kinds)
  "Return the values of LINES of KINDS, latest first, one per name."
  (let (values)
    (pcase-dolist (`(,_ ,kind ,name ,value) (sort (copy-sequence lines) #'car-less-than-car))
      (when (memq kind kinds)
        (push (cons name value) values)))
    values))

(defun devtools-sql-query-settings (start end &optional kind)
  "Return the values that apply to the query between START and END.
KIND is `parameter' (the default) or `setting' (--@@ lines).

Parameters come from the lines of the --# ... --! block START is in,
if any, --@ and @set alike, then from those bound by running such a
line on its own (`devtools-sql-parameters-bound').  A parameter line
outside a block applies to nothing until run on its own.

Settings come from the block's --@@ lines, then from those outside
blocks above START and in the query.

Within each, a later line wins over an earlier one.  Return an alist
of (NAME . VALUE), one per name (compared ignoring case)."
  (let* ((kind (or kind 'parameter))
         (block (devtools-sql--marked-query-at start))
         (block-lines (and block (plist-get (apply #'devtools-sql--scan block) :lines))))
    (seq-uniq
     (if (eq kind 'setting)
         (append (devtools-sql--latest-values block-lines '(setting))
                 (devtools-sql--latest-values
                  (append (devtools-sql--file-level-lines start)
                          (unless block (plist-get (devtools-sql--scan start end) :lines)))
                  '(setting)))
       (append (devtools-sql--latest-values block-lines '(parameter set))
               devtools-sql-parameters-bound))
     (lambda (a b) (string-equal-ignore-case (car a) (car b))))))

(defun devtools-sql--set-lines (start end)
  "Return the parameter lines between START and END, in order.
That is @set and --@ NAME = VALUE lines, and @unset NAME ones.  Each
is (NAME . VALUE), VALUE nil for @unset.  Nil if there is any other
line there than those and blank ones."
  (save-excursion
    (goto-char start)
    (forward-line 0)
    (let ((case-fold-search t)
          (ok t)
          lines)
      (while (and ok (< (point) end))
        (cond ((looking-at "[ \t]*$"))
              ((and (looking-at devtools-sql--setting-line-regexp)
                    (not (equal (match-string 1) "--@@")))
               (push (cons (match-string-no-properties 2) (match-string-no-properties 3)) lines))
              ((looking-at devtools-sql--unset-line-regexp)
               (push (cons (match-string-no-properties 1) nil) lines))
              (t (setq ok nil)))
        (forward-line 1))
      (and ok (nreverse lines)))))

(defun devtools-sql-parameters-run-set (start end)
  "Bind the parameters of the @set and --@ lines between START and END.
@unset NAME lines unbind theirs.  Do it only if those are the only
lines there, blank ones aside, and return non-nil; else return nil."
  (when-let* ((lines (devtools-sql--set-lines start end)))
    (pcase-dolist (`(,name . ,value) lines)
      (setq devtools-sql-parameters-bound
            (seq-remove (lambda (bound) (string-equal-ignore-case (car bound) name))
                        devtools-sql-parameters-bound))
      (when value
        (push (cons name value) devtools-sql-parameters-bound)))
    (force-mode-line-update)
    (message "%s" (mapconcat (pcase-lambda (`(,name . ,value))
                               (if value (format "Bound %s = %s" name value) (format "Unbound %s" name)))
                             lines "; "))
    t))

(defun devtools-sql-parameters-clear ()
  "Unbind every parameter bound in this query file."
  (interactive)
  (setq devtools-sql-parameters-bound nil)
  (force-mode-line-update)
  (message "No parameters bound"))

(defun devtools-sql-parameters-header ()
  "Return the bound parameters as shown in the header line, or nil."
  (when devtools-sql-parameters-bound
    (propertize (concat "  " (mapconcat (pcase-lambda (`(,name . ,value)) (format "%s=%s" name value))
                                        (reverse devtools-sql-parameters-bound) " "))
                'face 'font-lock-constant-face)))

(defun devtools-sql-resolve-query (start end)
  "Return the query between START and END as it is to be run, trimmed.
Its references to parameters, :name, are replaced by their values,
from the parameter lines of the file (see
`devtools-sql-query-settings'), and its parameter lines are removed:

  --@ name = value
  @set name = value

A value is the rest of the line, used as is: a string needs its quotes,
--@ name = \\='acme\\='.  :name counts only in the SQL itself, not in
string literals, quoted names or comments, and not in a `::' cast.
Signal a `user-error', so that nothing runs, if a
parameter has no value or an @set line is not NAME = VALUE."
  (let* ((scan (devtools-sql--scan start end (devtools-sql-query-settings start end)))
         (missing (plist-get scan :missing)))
    (when-let* ((bad (plist-get scan :bad)))
      (user-error "Not a parameter line (@set NAME = VALUE): %s" (string-trim (car bad))))
    (when missing
      (let* ((run (substitute-command-keys "\\<devtools-sql-query-mode-map>\\[devtools-sql-run]"))
             (unbound (seq-filter
                       (lambda (name)
                         (seq-some (pcase-lambda (`(,_ ,kind ,line-name))
                                     (and (memq kind '(parameter set))
                                          (string-equal-ignore-case line-name name)))
                                   (devtools-sql--file-level-lines (point-max))))
                       missing)))
        (user-error "No value for the parameter%s %s; %s"
                    (if (cdr missing) "s" "")
                    (string-join missing ", ")
                    (if unbound
                        (format "its line outside a --# ... --! block (@set %s = ...) binds it only once run on its own, with %s on it"
                                (car unbound) run)
                      (format "bind %s with %s on a line @set %s = value, or set %s in the query's --# ... --! block"
                              (if (cdr missing) "them" "it") run (car missing)
                              (if (cdr missing) "them" "it"))))))
    (string-trim (plist-get scan :sql))))

(provide 'devtools-sql-parameters)
;;; devtools-sql-parameters.el ends here
