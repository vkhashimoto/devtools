;;; devtools-sql-comment.el --- Comment out the query at point  -*- lexical-binding: t; -*-

;;; Commentary:

;; In a query file, C-c C-S-c (`devtools-sql-comment-statement')
;; comments out the query at point, or the lines of the region, by
;; putting -- before each of their lines; on a query commented out so,
;; it uncomments it.  The query is the one C-c C-c would run there (see
;; `devtools-sql--query-bounds-at'): the statement at point, or a whole
;; --# ... --! query; but on an SQL or comment line of a --# query,
;; only the statement at point in it, split at its ;s as elsewhere.
;;
;; The lines that mean something to devtools are never touched: --#
;; descriptions, --! ends, --@ parameters and --@@ settings, @set and
;; @unset.  So a --# query commented out is still a query, with its
;; description and its parameters, only with nothing left to run; and
;; C-c C-S-c on it again brings its SQL back.
;;
;; Each line commented out gets one -- more, comment lines included:
;; the "-- note" above a statement becomes "-- -- note", so that
;; uncommenting, which takes one -- off each line, gives back exactly
;; what was there.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'devtools-sql)

(defconst devtools-sql--special-line-regexp
  "[ \t]*\\(?:--[#!@]\\|@\\(?:un\\)?set\\_>\\)"
  "The start of a line that means something to devtools.
That is a --# description, a --! end, a --@ parameter or --@@ setting,
an @set or @unset line.  Commenting never touches them.  Matched
ignoring case, at the start of a line.")

(defun devtools-sql--comment-line-kind (pos)
  "Return what the line at POS is to commenting.
That is `blank', `special' (see `devtools-sql--special-line-regexp'),
`comment' (a line starting with --) or `sql', anything else."
  (save-excursion
    (goto-char pos)
    (forward-line 0)
    (let ((case-fold-search t))
      (cond ((looking-at "[ \t]*$") 'blank)
            ((looking-at devtools-sql--special-line-regexp) 'special)
            ((looking-at "[ \t]*--") 'comment)
            (t 'sql)))))

(defun devtools-sql--comment-line-starts (start end)
  "Return the starts of the lines from START to END, in order.
A line END is at the start of is left out, unless it is START's too."
  (save-excursion
    (goto-char end)
    (when (and (bolp) (> end start))
      (forward-line -1))
    (let ((last (line-beginning-position))
          lines)
      (goto-char start)
      (forward-line 0)
      (push (point) lines)
      (while (< (point) last)
        (forward-line 1)
        (push (point) lines))
      (nreverse lines))))

(defun devtools-sql--comment-lines-of (kinds lines)
  "Return those of LINES whose kind is in KINDS.
See `devtools-sql--comment-line-kind'."
  (seq-filter (lambda (line) (memq (devtools-sql--comment-line-kind line) kinds)) lines))

(defun devtools-sql--uncommented-line (pos)
  "Return the text of the comment line at POS without its first --.
One space after it goes too, as uncommenting takes it off."
  (save-excursion
    (goto-char pos)
    (forward-line 0)
    (let ((text (buffer-substring-no-properties (point) (line-end-position))))
      (if (string-match "\\`\\([ \t]*\\)-- ?" text)
          (concat (match-string 1 text) (substring text (match-end 0)))
        text))))

(defun devtools-sql--commented-statement-ends (lines)
  "Return those of LINES that end a statement commented out.
LINES are the starts of comment lines, in order.  With one -- taken off
each, they are read as SQL, see `devtools-sql--statement-ends': a line
whose ; ends a statement, only blanks or a -- comment after it, ends a
statement commented out.  Lines that end none are a description, or
the start of a statement."
  (let ((texts (mapcar #'devtools-sql--uncommented-line lines))
        ends)
    (with-temp-buffer
      (insert (string-join texts "\n"))
      (dolist (stop (devtools-sql--statement-ends (point-min) (point-max)))
        (goto-char stop)
        (skip-chars-forward " \t")
        (when (looking-at "--\\|$")
          (push (nth (1- (line-number-at-pos)) lines) ends))))
    (nreverse (delete-dups ends))))

(defun devtools-sql--comment-toggle (lines)
  "Return what toggling LINES as a whole does, see `devtools-sql--comment-target'.
With any SQL line among them, comment out their SQL and comment lines;
else uncomment their comment lines."
  (cond ((devtools-sql--comment-lines-of '(sql) lines)
         (cons 'comment (devtools-sql--comment-lines-of '(sql comment) lines)))
        ((devtools-sql--comment-lines-of '(comment) lines)
         (cons 'uncomment (devtools-sql--comment-lines-of '(comment) lines)))
        (t (user-error "Nothing to comment out here"))))

(defun devtools-sql--comment-statement-target (start end pos)
  "Return what commenting the statement from START to END does at POS.
See `devtools-sql--comment-target'.  The comment lines at its top, above
its first SQL line, may hold statements commented out (see
`devtools-sql--commented-statement-ends'): on one of those, uncomment
it.  Elsewhere, comment out the statement, from the end of the last
of them: its description comment lines and its SQL.  With no SQL, the
comment lines past the last of them are a statement commented out too,
without a ;, and uncommented."
  (let* ((lines (devtools-sql--comment-line-starts start end))
         (sql (seq-find (lambda (line) (eq (devtools-sql--comment-line-kind line) 'sql)) lines))
         (top (if sql (seq-take-while (lambda (line) (< line sql)) lines) lines))
         (ends (devtools-sql--commented-statement-ends
                (devtools-sql--comment-lines-of '(comment) top)))
         (line (save-excursion (goto-char pos) (line-beginning-position)))
         (end-at (seq-find (lambda (end) (>= end line)) ends)))
    (if end-at
        ;; A statement commented out: from the line after the one before.
        (let ((from (or (car (last (seq-filter (lambda (end) (< end end-at)) ends))) -1)))
          (cons 'uncomment
                (devtools-sql--comment-lines-of
                 '(comment) (seq-filter (lambda (l) (and (> l from) (<= l end-at))) lines))))
      (let ((rest (if ends
                      (seq-filter (lambda (l) (> l (car (last ends)))) lines)
                    lines)))
        (if sql
            (cons 'comment (devtools-sql--comment-lines-of '(sql comment) rest))
          (devtools-sql--comment-toggle rest))))))

(defun devtools-sql--comment-query-bounds (pos)
  "Return (START END) of what commenting at POS acts on, the region aside.
That is the query at POS, see `devtools-sql--query-bounds-at', but in
a --# query, on one of its SQL or comment lines, only the statement at
POS: its lines between the --# line and the --! line (or its end) are
split at their ;s as outside --# queries, see
`devtools-sql--statement-bounds'.  On its other lines (the --# and --!
ones, parameter and setting lines, blank lines), the whole --# query."
  (pcase-let ((`(,start ,end) (devtools-sql--query-bounds-at pos)))
    (save-excursion
      (goto-char start)
      (skip-chars-forward " \t\n" end)
      (forward-line 0)
      (if (and (looking-at devtools-sql--query-marker-regexp)
               (memq (devtools-sql--comment-line-kind pos) '(sql comment)))
          (let ((body-start (line-beginning-position 2))
                (body-end (progn (goto-char end)
                                 (forward-line 0)
                                 (if (looking-at devtools-sql--query-end-regexp)
                                     (point)
                                   end))))
            (devtools-sql--statement-bounds body-start (max body-start body-end) pos))
        (list start end)))))

(defun devtools-sql--comment-target ()
  "Return what `devtools-sql-comment-statement' does at point.
That is (ACTION . LINES), ACTION being `comment' or `uncomment', LINES
the starts of the lines it changes, in order.

With an active region, its lines as a whole: commented out if any of
them is SQL, else uncommented.  So too a query starting with a --#
line, on its --# and --! lines, parameter and setting lines and blank
lines.  Otherwise the statement at point, in a --# query too, see
`devtools-sql--comment-query-bounds' and
`devtools-sql--comment-statement-target'.  Signal a `user-error' on a
blank line, unless in a --# ... --! query, and for a statement that
shares a line with another: commenting a line would comment out both."
  (cond
   ((use-region-p)
    (devtools-sql--comment-toggle
     (devtools-sql--comment-line-starts (region-beginning) (region-end))))
   ((and (eq (devtools-sql--comment-line-kind (point)) 'blank)
         (not (devtools-sql--marked-query-at (point))))
    (user-error "No query at point"))
   (t
    (pcase-let ((pos (point))
                (`(,start ,end) (devtools-sql--comment-query-bounds (point))))
      (save-excursion
        (goto-char start)
        (skip-chars-forward " \t\n" end)
        (forward-line 0)
        (cond
         ((looking-at devtools-sql--query-marker-regexp)
          (devtools-sql--comment-toggle (devtools-sql--comment-line-starts start end)))
         ((or (progn (goto-char start) (skip-chars-backward " \t") (not (bolp)))
              (progn (goto-char end) (not (or (bolp) (looking-at "[ \t]*\\(?:--.*\\)?$")))))
          (user-error "This statement shares a line with another; mark the lines to comment them out"))
         (t (devtools-sql--comment-statement-target start end pos))))))))

(defun devtools-sql-comment-statement ()
  "Comment out the query at point, or uncomment it.
The query is the statement at point, split at its ;s, in a --# ...
--! query too; on the --# or --! line of such a query, or on one of
its parameter, setting or blank lines, the whole query; or the lines
of the region if active.  Each of its lines gets a -- in front, at the
column of the least indented one, comment lines too: \"-- note\"
becomes \"-- -- note\".  On a statement commented out so, each line
loses one -- instead, which gives back exactly what was there.

Lines that mean something to devtools are left as they are: --# and
--!, --@ and --@@, @set and @unset.  So a --# query commented out keeps
its description and its parameters, and on it, its SQL lines all
commented out, this uncomments them.

On comment lines right above a statement, uncommented with a ; ending
one of them, they are a statement commented out, and uncommented: the
one at point, up to its ;.  Otherwise they describe the statement
below, and it is commented out with them.  A description ending with a
; is taken for a statement.  With a region, or a whole --# query, its
lines are commented out if any is SQL, else uncommented.

Point then goes to the line after the last one changed, at its
indentation, as with \\[comment-line], so that pressing it again acts
on the next statement; with no line after that one, point stays where
it was in the text.  The mark is deactivated.  It is undone in one
step.  Terminals cannot send C-S-c: bind this command to
another key there."
  (interactive "*")
  (pcase-let* ((`(,action . ,lines) (devtools-sql--comment-target))
               (column (and (eq action 'comment)
                            (apply #'min (mapcar (lambda (line)
                                                   (save-excursion (goto-char line)
                                                                   (current-indentation)))
                                                 lines))))
               ;; Inserting -- at point moves point after it, on the same text.
               (here (copy-marker (point) t))
               ;; At its line's start: what is inserted there goes after it.
               (last-line (copy-marker (car (last lines)))))
    (with-undo-amalgamate
      ;; From the last line up, so that the starts of the others hold.
      (save-excursion
        (dolist (line (reverse lines))
          (goto-char line)
          (if column
              (progn (move-to-column column)
                     (insert "-- "))
            (skip-chars-forward " \t")
            (when (looking-at "-- ?")
              (delete-region (match-beginning 0) (match-end 0)))))))
    (goto-char last-line)
    (if (and (zerop (forward-line 1)) (not (eobp)))
        (back-to-indentation)
      ;; The last line: stay where it was.
      (goto-char here))
    (set-marker here nil)
    (set-marker last-line nil)
    (deactivate-mark)))

(provide 'devtools-sql-comment)
;;; devtools-sql-comment.el ends here
