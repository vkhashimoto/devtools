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
;;   shown in the header line, until @unset, C-c C-u (on its line, or a
;;   region of them, unbind theirs; elsewhere unbind them all; C-u C-c
;;   C-u asks which one) or the buffer goes.  Every query referring to it uses that value.
;; - A block's own lines win over what is bound.
;;
;; The header line shows what applies at point: the bound values, and,
;; while point is in a block with parameter lines, after `block:', the
;; values that block would use, bound ones it overrides left out.  See
;; `devtools-sql-parameters-header'.
;;
;; A value may hold {{(FN ARG ...)}} calls, as request files do (see
;; devtools-calls.el), made each time a query using it runs, in the
;; environment of the file; what a call returns is plain text, unless
;; a mapper makes it an SQL literal:
;;
;;   --@ id = {{(result last 0 "id")}}
;;   --@ customer = {{(response last "customer.name" sql)}}
;;
;; A value is bound as written, its calls made at each run, so that
;; `last' is the newest one then.  See `devtools-sql-parameter-values'.
;;
;; When a query runs from the file (C-c C-c, C-c C-t, C-c C-e), the
;; lines that gave the values of the parameters it uses are highlighted
;; for a moment, wherever they are: the block's own, or the one that
;; bound a parameter, see `devtools-sql-highlight-used-parameters'.
;; Request files do the same, see devtools-http.el.
;;
;; `--@@ NAME = VALUE' lines are settings rather than parameters, kept
;; apart so that a setting and a parameter can share a name; they apply
;; from outside blocks too.  `devtools-sql-query-settings' returns
;; either kind for a query.  The settings are `timeout', see
;; `devtools-sql-query-timeout', and `datasource' (or `ds'), see
;; `devtools-sql-query-connection'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'pulse)
(require 'color)
(require 'devtools-calls)
(require 'sql)

(declare-function devtools-sql--marked-query-at "devtools-sql" (pos))
(declare-function devtools-sql--block-bounds-at "devtools-sql" (pos))

(defvar devtools-sql-profile)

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

(defun devtools-sql--skip-literal ()
  "Move past the comment, string literal or quoted name at point, if any.
That is a -- comment, to the end of the line; a /* */ comment, which
nests; a dollar-quoted string, $$...$$ or $tag$...$tag$; a \\='...\\='
string, E\\='...\\=' escaping with backslashes; or a \"...\" name.
Return non-nil if there was one.  One left open runs to the end of the
accessible text."
  (cond
   ((looking-at "--")
    (end-of-line)
    t)
   ((looking-at "/\\*")
    ;; Postgres' block comments nest.
    (forward-char 2)
    (let ((depth 1))
      (while (and (> depth 0) (re-search-forward "/\\*\\|\\*/" nil 'move))
        (setq depth (if (equal (match-string 0) "/*") (1+ depth) (1- depth)))))
    t)
   ((and (looking-at "\\$\\(?:[[:alpha:]_][[:alnum:]_]*\\)?\\$")
         (not (devtools-sql--name-char-p (char-before))))
    (let ((tag (match-string 0)))
      (goto-char (match-end 0))
      (unless (search-forward tag nil t)
        (goto-char (point-max))))
    t)
   ((memq (char-after) '(?' ?\"))
    (let* ((quote (char-after))
           ;; E'...' strings escape with backslashes.
           (escapes (and (eq quote ?')
                         (memq (char-before) '(?e ?E))
                         (not (devtools-sql--name-char-p (char-before (1- (point)))))))
           done)
      (forward-char 1)
      (while (and (not done) (not (eobp)))
        (cond ((and escapes (eq (char-after) ?\\))
               (forward-char (min 2 (- (point-max) (point)))))
              ((not (eq (char-after) quote)) (forward-char 1))
              ;; A doubled quote is part of the literal or name.
              ((eq (char-after (1+ (point))) quote) (forward-char 2))
              (t (forward-char 1) (setq done t)))))
    t)))

(defun devtools-sql--scan(start end &optional values)
  "Read the query text between START and END, replacing references.
VALUES is an alist of (NAME . VALUE), the first of a name winning.
Return a plist:
  :lines    the parameter and setting lines, each (POSITION KIND NAME
            VALUE), KIND being `parameter' (--@), `set' (@set) or
            `setting' (--@@)
  :sql      the text with parameter lines removed and references
            replaced by their values
  :used     the names referred to, each once, in order
  :missing  the names referred to that VALUES has no value for
  :bad      the @set lines that are not NAME = VALUE.
Lines and references inside string literals and comments do not
count, see `devtools-sql-resolve-query'."
  (save-excursion
    (save-restriction
      (narrow-to-region start end)
      (goto-char (point-min))
      (let ((case-fold-search t)
            parts lines used missing bad)
        (cl-labels
            ((copy (from to)
               (push (buffer-substring-no-properties from to) parts))
             (reference (name original)
               (push name used)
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
                 ((devtools-sql--skip-literal)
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
              :used (seq-uniq (nreverse used) #'string-equal-ignore-case)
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
               (bounds (or block (devtools-sql--block-bounds-at (point)))))
          (unless block
            (let ((from (car bounds))
                  (to (min (cadr bounds) limit)))
              (when (< from to)
                (setq lines (append lines (plist-get (devtools-sql--scan from to) :lines))))))
          (goto-char (max (cadr bounds) (line-beginning-position 2)))))
      (cl-delete-duplicates (seq-filter (lambda (line) (< (car line) limit)) lines)
                            :key #'car :from-end t))))

;;; The lines a run used

;; Shared with request files, see devtools-http.el.

(defface devtools-parameter-used
  '((t :inherit pulse-highlight-start-face :extend t))
  "Face of the parameter lines whose values a query or request used.
They are highlighted when it runs from its file, beside the pulse of
the query or request itself, see `devtools-parameter-used-duration'.
Fading, they start from its background."
  :group 'devtools)

(defface devtools-parameter-used-fading
  '((t :extend t))
  "Face of the parameter lines a query or request used, while they fade.
Its background goes from that of `devtools-parameter-used' to the
default one, as the pulse's does; set that face rather than this one."
  :group 'devtools)

(defcustom devtools-parameter-used-duration 'pulse
  "How long the parameter lines a query or request used stay highlighted.
When a query runs, or a request is sent, from its file, the lines that
gave the values of the parameters it used, wherever they are in the
file, are highlighted in `devtools-parameter-used':

- `pulse' (the default): as long as the pulse of the query or request
  itself, fading with it (`pulse-iterations' times `pulse-delay', 0.3
  seconds by default).  Where Emacs does not pulse (`pulse-flag' nil, or
  a display without colors), until the next command, as the query's
  highlight does then; with `pulse-flag' `never', not at all.
- a number: that many seconds, without fading.
- nil: never."
  :type '(choice (const :tag "As long as the query's pulse" pulse)
                 (number :tag "Seconds")
                 (const :tag "Never" nil))
  :group 'devtools)

(defvar devtools-parameters--used-overlays nil
  "The overlays of `devtools-parameters-highlight-lines' still shown.")

(defvar devtools-parameters--used-timer nil
  "The timer fading or removing `devtools-parameters--used-overlays', or nil.")

(defun devtools-parameters--clear-used ()
  "Remove the parameter lines highlighted, and stop what would remove them."
  (when devtools-parameters--used-timer
    (cancel-timer devtools-parameters--used-timer)
    (setq devtools-parameters--used-timer nil))
  (remove-hook 'pre-command-hook #'devtools-parameters--clear-used)
  (mapc #'delete-overlay devtools-parameters--used-overlays)
  (setq devtools-parameters--used-overlays nil))

(defun devtools-parameters--fade-used ()
  "Fade the parameter lines highlighted as the pulse fades, then remove them.
Over the same time and in as many steps as `pulse-momentary-highlight-overlay',
which starts at the same moment, so that both end together."
  (let* ((start (color-name-to-rgb (face-background 'devtools-parameter-used nil 'default)))
         (stop (color-name-to-rgb (face-background 'default)))
         (colors (and start stop
                      (mapcar (apply-partially #'apply #'color-rgb-to-hex)
                              (color-gradient start stop pulse-iterations))))
         (end (time-add nil (* pulse-delay pulse-iterations))))
    (set-face-background 'devtools-parameter-used-fading
                         (face-background 'devtools-parameter-used nil 'default))
    (setq devtools-parameters--used-timer
          (run-with-timer 0 pulse-delay
                          (lambda ()
                            (if (and colors (time-less-p nil end))
                                (set-face-background 'devtools-parameter-used-fading (pop colors))
                              (devtools-parameters--clear-used)))))))

(defun devtools-parameters-highlight-lines (positions)
  "Highlight the lines starting at POSITIONS for a moment.
In `devtools-parameter-used', for as long as
`devtools-parameter-used-duration' says: by default, fading with the
pulse of the query or request that runs.  Those highlighted before go
first.  Unlike `pulse-momentary-highlight-region', which shows one
region at a time, any number of lines at once, and the pulse of a
query or request is left alone: these lie over it."
  (devtools-parameters--clear-used)
  (let* ((duration devtools-parameter-used-duration)
         (pulse (eq duration 'pulse))
         (fade (and pulse pulse-flag (not (eq pulse-flag 'never)) (pulse-available-p))))
    (when (and positions duration (not (and pulse (eq pulse-flag 'never))))
      (save-excursion
        (dolist (position (seq-uniq positions))
          (goto-char position)
          (let ((overlay (make-overlay (line-beginning-position) (line-beginning-position 2))))
            (overlay-put overlay 'face (if fade 'devtools-parameter-used-fading 'devtools-parameter-used))
            (overlay-put overlay 'devtools-parameter-used t)
            ;; Over the pulse, whose priority is 1.
            (overlay-put overlay 'priority 2)
            (push overlay devtools-parameters--used-overlays))))
      (cond (fade (devtools-parameters--fade-used))
            ;; No pulse: until the next command, as the query's highlight.
            (pulse (add-hook 'pre-command-hook #'devtools-parameters--clear-used))
            (t (setq devtools-parameters--used-timer
                     (run-at-time duration nil #'devtools-parameters--clear-used)))))))

(defun devtools-parameters--line-marker (position)
  "Return a marker at the line starting at POSITION, kept at its start.
A line inserted before it pushes it down, and the marker with it."
  (copy-marker position t))

(defun devtools-parameters--unbind (name alist)
  "Return ALIST, (NAME . VALUE) pairs, without NAME's, ignoring case.
A value that is a marker is made to point nowhere."
  (seq-remove (lambda (cell)
                (when (string-equal-ignore-case (car cell) name)
                  (when (markerp (cdr cell))
                    (set-marker (cdr cell) nil))
                  t))
              alist))

(defun devtools-parameters--forget-lines (lines)
  "Make the markers of LINES, (NAME . MARKER) pairs, point nowhere."
  (dolist (cell lines)
    (set-marker (cdr cell) nil)))

(defun devtools-parameters--bound-line (name value lines line-function)
  "Return where the line that bound NAME to VALUE starts, or nil.
LINES is the alist (NAME . MARKER) of where the parameters were bound.
LINE-FUNCTION, called at the start of a line, returns its (NAME VALUE)
if it is a parameter line, else nil.  Nil unless that line still binds
NAME to VALUE: edited, or deleted, it gave no value to this run."
  (when-let* ((marker (cdr (assoc-string name lines t)))
              (position (marker-position marker)))
    (save-excursion
      (goto-char position)
      (forward-line 0)
      (pcase (funcall line-function)
        (`(,line-name ,line-value)
         (and (string-equal-ignore-case line-name name)
              (equal line-value value)
              (point)))))))

(defvar-local devtools-sql-parameters-bound nil
  "Parameters bound in this query file, an alist of (NAME . VALUE).
Running an @set line on its own (\\[devtools-sql-run] on it, or on a
region of such lines) binds its parameter until @unset, the end of the
buffer or \\[devtools-sql-parameters-unbind].  The header line shows them,
except those the block at point sets too, see
`devtools-sql-parameters-header'.")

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
is (NAME VALUE POSITION), VALUE nil for @unset, POSITION where the
line starts.  Nil if there is any other line there than those and
blank ones."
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
               (push (list (match-string-no-properties 2) (match-string-no-properties 3) (point))
                     lines))
              ((looking-at devtools-sql--unset-line-regexp)
               (push (list (match-string-no-properties 1) nil (point)) lines))
              (t (setq ok nil)))
        (forward-line 1))
      (and ok (nreverse lines)))))

(defvar-local devtools-sql--parameters-bound-lines nil
  "Where the parameters of `devtools-sql-parameters-bound' were bound.
An alist of (NAME . MARKER), MARKER at the start of the line that bound
NAME, for `devtools-sql-highlight-used-parameters'.  Kept apart from
the values, whose alist stays (NAME . VALUE).")

(defun devtools-sql-parameters-run-set (start end)
  "Bind the parameters of the @set and --@ lines between START and END.
@unset NAME lines unbind theirs.  Do it only if those are the only
lines there, blank ones aside, and return non-nil; else return nil.
Where each was bound is kept, see `devtools-sql--parameters-bound-lines'."
  (when-let* ((lines (devtools-sql--set-lines start end)))
    (pcase-dolist (`(,name ,value ,position) lines)
      (setq devtools-sql-parameters-bound
            (devtools-parameters--unbind name devtools-sql-parameters-bound)
            devtools-sql--parameters-bound-lines
            (devtools-parameters--unbind name devtools-sql--parameters-bound-lines))
      (when value
        (push (cons name value) devtools-sql-parameters-bound)
        (push (cons name (devtools-parameters--line-marker position))
              devtools-sql--parameters-bound-lines)))
    (force-mode-line-update)
    (message "%s" (mapconcat (pcase-lambda (`(,name ,value))
                               (if value (format "Bound %s = %s" name value) (format "Unbound %s" name)))
                             lines "; "))
    t))

(defun devtools-sql-parameters-clear ()
  "Unbind every parameter bound in this query file."
  (interactive)
  (devtools-parameters--forget-lines devtools-sql--parameters-bound-lines)
  (setq devtools-sql-parameters-bound nil
        devtools-sql--parameters-bound-lines nil)
  (force-mode-line-update)
  (message "No parameters bound"))

;;; Unbinding some of them

(defun devtools-parameters--read-bound (bound)
  "Ask which of the parameters BOUND, (NAME . VALUE) pairs, to unbind.
Each is offered with its value; return the name picked."
  (let ((names (mapcar #'car bound)))
    (completing-read
     "Unbind parameter: "
     (lambda (string predicate action)
       (if (eq action 'metadata)
           `(metadata (category . devtools-parameter)
                      (annotation-function
                       . ,(lambda (name)
                            (when-let* ((value (cdr (assoc-string name bound t))))
                              (propertize (concat " = " (truncate-string-to-width
                                                         (string-replace "\n" " " value) 60 nil nil "…"))
                                          'face 'completions-annotations)))))
         (complete-with-action action names string predicate)))
     nil t)))

(defun devtools-parameters--unbind-names (names bound-var lines-var)
  "Unbind the parameters NAMES of this buffer, and say which were bound.
BOUND-VAR holds what is bound, (NAME . VALUE) pairs, and LINES-VAR
where, as `devtools-sql-parameters-bound' and
`devtools-sql--parameters-bound-lines' do."
  (let (unbound missing)
    (dolist (name (seq-uniq names #'string-equal-ignore-case))
      (if (assoc-string name (symbol-value bound-var) t)
          (progn
            (set bound-var (devtools-parameters--unbind name (symbol-value bound-var)))
            (set lines-var (devtools-parameters--unbind name (symbol-value lines-var)))
            (push name unbound))
        (push name missing)))
    (force-mode-line-update)
    (message "%s" (string-join
                   (delq nil (list (and unbound (concat "Unbound " (string-join (nreverse unbound) ", ")))
                                   (and missing (format "%s %s not bound"
                                                        (string-join (nreverse missing) ", ")
                                                        (if (cdr missing) "were" "was")))))
                   "; "))))

(defun devtools-parameters--unbind-command (pick bound-var lines-var set-lines clear)
  "Unbind some of this buffer's parameters, or all of them.
PICK non-nil asks which bound one to unbind.  Else on parameter lines,
the region's or the line at point, unbind the parameters they name,
whatever their values; elsewhere call CLEAR, which unbinds them all.
BOUND-VAR and LINES-VAR are as for `devtools-parameters--unbind-names';
SET-LINES returns the parameter lines between two positions, as
`devtools-sql--set-lines' does."
  (cond
   (pick
    (unless (symbol-value bound-var)
      (user-error "No parameters bound"))
    (devtools-parameters--unbind-names
     (list (devtools-parameters--read-bound (symbol-value bound-var))) bound-var lines-var))
   ((when-let* ((lines (if (use-region-p)
                           (funcall set-lines (region-beginning) (region-end))
                         (funcall set-lines (line-beginning-position) (line-end-position)))))
      (devtools-parameters--unbind-names (mapcar #'car lines) bound-var lines-var)
      (when (use-region-p)
        (deactivate-mark))
      t))
   (t (funcall clear))))

(defun devtools-sql-parameters-unbind (&optional pick)
  "Unbind parameters bound in this query file.
On an @set, --@ or @unset line, or with a region holding only such
lines, unbind the parameters they name; elsewhere unbind them all, see
`devtools-sql-parameters-clear'.  With PICK, interactively
\\[universal-argument], ask which bound parameter to unbind, each
offered with its value."
  (interactive "P")
  (devtools-parameters--unbind-command pick 'devtools-sql-parameters-bound
                                       'devtools-sql--parameters-bound-lines
                                       #'devtools-sql--set-lines
                                       #'devtools-sql-parameters-clear))

;;; The header line

;; The header line shows the parameters that apply at point: those
;; bound, and, while point is in a block with parameter lines, that
;; block's values, which win over the bound ones when it runs.  Nothing
;; is bound by being shown.  Request files show theirs the same way,
;; see `devtools-http--header-line'.

(defface devtools-parameters-block
  '((t :inherit font-lock-variable-name-face))
  "Face of the parameters of the block at point, in the header line.
In query and request files, after `block:'; the bound ones are in
`font-lock-constant-face'."
  :group 'devtools)

(defvar-local devtools-sql--block-parameters-cache nil
  "The parameters of the block last looked at: (TICK START END VALUES).
TICK is the `buffer-chars-modified-tick' they were read at, START and
END the bounds of the block, or both the position looked at when it
was in no block.  See `devtools-sql-block-parameters-cached'.")

(defvar-local devtools-sql--block-parameters-function nil
  "Function of a position returning the parameters of the block there.
Set by `devtools-sql-block-parameters-setup', for the post-command hook.")

(defvar-local devtools-sql--block-parameters-shown nil
  "The parameters of the block at point after the last command.
To redraw the header line only when they change.")

(defun devtools-sql-block-parameters-cached (pos block-at values-of)
  "Return the parameter values of the block at POS, read once per change.
BLOCK-AT, given a position, returns (START END) of the block there, or
nil; VALUES-OF, given START and END, returns the values of the block's
parameter lines, (NAME . VALUE) as written, latest first, one per name.
Nil if POS is in no block.

The header line asks at every redisplay: the values are kept until the
buffer changes, for any position in the same block, so that moving
around in it reads nothing again.  Outside blocks, only finding there
is none is done again, for each new position."
  (let ((cache devtools-sql--block-parameters-cache)
        (tick (buffer-chars-modified-tick)))
    (if (and cache (eql (car cache) tick) (<= (nth 1 cache) pos (nth 2 cache)))
        (nth 3 cache)
      (let* ((block (funcall block-at pos))
             (values (and block (apply values-of block))))
        (setq devtools-sql--block-parameters-cache
              (if block
                  (list tick (car block) (cadr block) values)
                (list tick pos pos nil)))
        values))))

(defun devtools-sql-block-parameters (pos)
  "Return the parameters the --# ... --! block at POS gives, or nil.
That is the values of its --@ and @set lines, as written, calls not
made: (NAME . VALUE), the latest line of a name winning, latest first.
These win over the bound ones when the block runs, see
`devtools-sql-query-settings'.  Nil outside blocks."
  (devtools-sql-block-parameters-cached
   pos #'devtools-sql--marked-query-at
   (lambda (start end)
     (seq-uniq (devtools-sql--latest-values (plist-get (devtools-sql--scan start end) :lines)
                                            '(parameter set))
               (lambda (a b) (string-equal-ignore-case (car a) (car b)))))))

(defun devtools-sql--header-point ()
  "Return point in the window whose header line is being drawn.
While a header line is evaluated, that window is the selected one; a
buffer shown in two windows has a point in each.  Point itself when
the selected window shows another buffer."
  (if (eq (window-buffer) (current-buffer)) (window-point) (point)))

(defun devtools-sql-parameters-format (bound block)
  "Return the parameters BOUND and BLOCK as shown in the header line, or nil.
BOUND are those bound in the file, BLOCK those of the block at point
\(see `devtools-sql-block-parameters'), both alists of (NAME . VALUE),
latest first.  Bound ones come first, in `font-lock-constant-face',
then `block:' and the block's, in `devtools-parameters-block'.  A
bound parameter the block sets too is left out: it does not apply
there."
  (let ((bound (seq-remove (lambda (cell) (devtools-sql--lookup (car cell) block)) bound))
        (show (lambda (values)
                (mapconcat (pcase-lambda (`(,name . ,value)) (format "%s=%s" name value))
                           (reverse values) " "))))
    (when (or bound block)
      (concat (when bound
                (propertize (concat "  " (funcall show bound)) 'face 'font-lock-constant-face))
              (when block
                (concat (propertize "  block: " 'face 'shadow)
                        (propertize (funcall show block) 'face 'devtools-parameters-block)))))))

(defun devtools-sql-parameters-header ()
  "Return the parameters that apply at point as shown in the header line.
That is those bound, and those of the --# ... --! block at point, see
`devtools-sql-parameters-format'.  Nil if there are none."
  (devtools-sql-parameters-format devtools-sql-parameters-bound
                                  (devtools-sql-block-parameters (devtools-sql--header-point))))

(defun devtools-sql--block-parameters-update ()
  "Redraw the header line if the parameters of the block at point changed.
Moving point does not redraw it by itself.  For `post-command-hook'."
  (when devtools-sql--block-parameters-function
    (let ((values (funcall devtools-sql--block-parameters-function (point))))
      (unless (equal values devtools-sql--block-parameters-shown)
        (setq devtools-sql--block-parameters-shown values)
        (force-mode-line-update)))))

(defun devtools-sql-block-parameters-setup (function)
  "Have the header line follow the block at point, with FUNCTION.
FUNCTION, given a position, returns the parameters of the block there,
see `devtools-sql-block-parameters'.  Nil stops following, as when
the mode of a query or request file is turned off."
  (setq devtools-sql--block-parameters-function function
        devtools-sql--block-parameters-shown nil
        devtools-sql--block-parameters-cache nil)
  (if function
      (add-hook 'post-command-hook #'devtools-sql--block-parameters-update nil t)
    (remove-hook 'post-command-hook #'devtools-sql--block-parameters-update t)))

;;; Calls in values

(defun devtools-sql--call-references (text)
  "Return the names the {{name}} arguments of the calls of TEXT refer to.
Each once, in order.  Signal a `user-error' if a call does not read."
  (let ((devtools-calls-missing nil)
        (pos 0))
    (while (string-match "{{(" text pos)
      (let ((start (match-beginning 0)))
        (setq pos (devtools-calls-end text start
                                      (cdr (devtools-calls-read text (+ start 2) nil "its value"))
                                      "its value"))))
    (seq-uniq (reverse devtools-calls-missing) #'string-equal-ignore-case)))

(defun devtools-sql--missing-in-calls (missing)
  "Signal a `user-error' naming the parameters MISSING, newest first.
A call of a parameter's value refers to them, and they have no value."
  (let ((missing (reverse (seq-uniq missing #'string-equal-ignore-case))))
    (user-error "No value for the parameter%s %s its call refers to"
                (if (cdr missing) "s" "") (string-join missing ", "))))

(defun devtools-sql-parameter-values (names values)
  "Return VALUES with the {{(FN ARG ...)}} calls in those of NAMES made.
VALUES is an alist (NAME . VALUE), values as written, see
`devtools-sql-query-settings'; NAMES are those a query refers to.  A
call is replaced by what it returns, the rest of the value staying as
written, see `devtools-calls-evaluate': plain text, a mapper making it
an SQL literal, {{(result last 0 \"email\" sql)}}.  Its {{name}}
arguments are the values of those parameters, their own calls made
first.  The calls look in the environment of the query file (see
`devtools-http-context').  Each value is made once; those made come
first in the alist returned.  Signal a `user-error' naming the
parameter if a call fails, or a value needs itself."
  (let ((devtools-http-context (list :profile devtools-sql-profile))
        made busy)
    (cl-labels
        ((in-parameter (name function)
           (condition-case err
               (funcall function)
             (user-error (user-error "Parameter %s: %s" name (error-message-string err)))))
         (make (name)
           (let ((cell (devtools-sql--lookup name values)))
             (cond ((null cell) nil)
                   ((devtools-sql--lookup name made))
                   ((not (string-search "{{(" (cdr cell))) cell)
                   ((member-ignore-case name busy)
                    (user-error "Parameter %s needs its own value, through {{name}} in calls" (car cell)))
                   (t
                    (push name busy)
                    (let* ((references (in-parameter (car cell)
                                                     (lambda () (devtools-sql--call-references (cdr cell)))))
                           (arguments (delq nil (mapcar #'make references)))
                           (value (in-parameter (car cell)
                                                (lambda ()
                                                  (devtools-calls-evaluate (cdr cell) arguments "its value"
                                                                           #'devtools-sql--missing-in-calls)))))
                      (pop busy)
                      (car (push (cons (car cell) value) made))))))))
      (mapc #'make names)
      (append made values))))

(defun devtools-sql-parameter-value (name text values)
  "Return TEXT, a value of the parameter NAME, with its calls made.
VALUES are the values that apply, see `devtools-sql-query-settings':
those of its {{name}} arguments.  TEXT wins over NAME's own in VALUES.
See `devtools-sql-parameter-values'."
  (cdar (devtools-sql-parameter-values (list name) (cons (cons name text) values))))

(defun devtools-sql-resolve-query (start end)
  "Return the query between START and END as it is to be run, trimmed.
Its references to parameters, :name, are replaced by their values,
from the parameter lines of the file (see
`devtools-sql-query-settings'), and its parameter lines are removed:

  --@ name = value
  @set name = value

A value is the rest of the line, used as is: a string needs its quotes,
--@ name = \='acme\='.  :name counts only in the SQL itself, not in
string literals, quoted names or comments, and not in a `::' cast.
The {{(FN ARG ...)}} calls in the values of the parameters it refers to
are made, each time, see `devtools-sql-parameter-values'.  Signal a
`user-error', so that nothing runs, if a parameter has no value, a call
fails or an @set line is not NAME = VALUE."
  (devtools-sql-resolve-prepared (devtools-sql-prepare-query start end) (current-buffer)))

(defun devtools-sql-prepare-query (start end)
  "Read the query between START and END, to resolve it later.
Return a plist: :text, the query as written; :values, the values of
the parameters that apply to it now, as written (see
`devtools-sql-query-settings'); :used, the parameters it refers to;
:sql, the query with those values in place as written, their calls not
made yet; :profile, the environment the calls are made in.  Signal a
`user-error' as `devtools-sql-resolve-query' does, but for a call
failing: no call is made here.  `devtools-sql-resolve-prepared' makes
them and returns the query to run, even after the file changed."
  (let* ((values (devtools-sql-query-settings start end))
         (scan (devtools-sql--scan start end values))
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
    (list :text (buffer-substring-no-properties start end)
          :values values
          :used (plist-get scan :used)
          :sql (plist-get scan :sql)
          :profile devtools-sql-profile)))

(defun devtools-sql-resolve-prepared (prepared &optional buffer)
  "Return the query PREPARED stands for as it is to be run, trimmed.
PREPARED is what `devtools-sql-prepare-query' returns: the calls in
the values of the parameters the query refers to are made now, in its
environment, see `devtools-sql-parameter-values', from BUFFER, the
query file's, if still there.  Signal a `user-error' naming the
parameter if a call fails."
  (let* ((values (plist-get prepared :values))
         (made (if (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (let ((devtools-sql-profile (plist-get prepared :profile)))
                       (devtools-sql-parameter-values (plist-get prepared :used) values)))
                 (with-temp-buffer
                   ;; The calls look in the query file's environment.
                   (setq-local devtools-sql-profile (plist-get prepared :profile))
                   (devtools-sql-parameter-values (plist-get prepared :used) values)))))
    (string-trim
     (if (eq made values)
         (plist-get prepared :sql)
       (with-temp-buffer
         (set-syntax-table sql-mode-syntax-table)
         (insert (plist-get prepared :text))
         (plist-get (devtools-sql--scan (point-min) (point-max) made) :sql))))))

;;; The lines a run used

(defun devtools-sql--parameter-line ()
  "Return (NAME VALUE) of the --@ or @set line at point, or nil."
  (let ((case-fold-search t))
    (and (looking-at devtools-sql--setting-line-regexp)
         (not (equal (match-string 1) "--@@"))
         (list (match-string-no-properties 2) (match-string-no-properties 3)))))

(defun devtools-sql--names-used (names values)
  "Return NAMES and the parameters the calls of their values refer to.
VALUES is an alist (NAME . VALUE), see `devtools-sql-query-settings':
a {{name}} argument of a call in a value counts, see
`devtools-sql-parameter-values', and so on in its own value.  Only
names VALUES has, each once."
  (let (used)
    (cl-labels ((visit (name)
                  (when-let* ((cell (devtools-sql--lookup name values))
                              ((not (member-ignore-case (car cell) used))))
                    (push (car cell) used)
                    (when (string-search "{{(" (cdr cell))
                      (mapc #'visit (ignore-error user-error
                                      (devtools-sql--call-references (cdr cell))))))))
      (mapc #'visit names))
    (nreverse used)))

(defun devtools-sql--used-parameter-lines (start end)
  "Return where the lines giving the query between START and END its values start.
That is, for each parameter it uses (see `devtools-sql--names-used'),
the latest line for it in the --# ... --! block START is in, if any,
the one that wins; else the line that bound it (see
`devtools-sql-parameters-run-set'), if it still binds it to that
value.  Parameters without such a line have none."
  (let* ((values (devtools-sql-query-settings start end))
         (block (devtools-sql--marked-query-at start))
         (block-lines (and block (plist-get (apply #'devtools-sql--scan block) :lines))))
    (delq nil
          (mapcar (lambda (name)
                    (or (car (seq-find (pcase-lambda (`(,_ ,kind ,line-name))
                                         (and (memq kind '(parameter set))
                                              (string-equal-ignore-case line-name name)))
                                       (reverse block-lines)))
                        (devtools-parameters--bound-line
                         name (cdr (devtools-sql--lookup name devtools-sql-parameters-bound))
                         devtools-sql--parameters-bound-lines #'devtools-sql--parameter-line)))
                  (devtools-sql--names-used (plist-get (devtools-sql--scan start end) :used) values)))))

(defun devtools-sql-highlight-used-parameters (start end)
  "Highlight the parameter lines the query between START and END uses.
Those that gave it its values, wherever they are in the file, see
`devtools-sql--used-parameter-lines' and
`devtools-parameters-highlight-lines'.  For runs from the file: one
from a result buffer reuses the values it had."
  (devtools-parameters-highlight-lines (devtools-sql--used-parameter-lines start end)))

(provide 'devtools-sql-parameters)
;;; devtools-sql-parameters.el ends here
