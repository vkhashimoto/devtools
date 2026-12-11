;;; devtools-sql-expand-region.el --- SQL steps for expand-region  -*- lexical-binding: t; -*-

;;; Commentary:

;; Teaches expand-region (https://github.com/magnars/expand-region.el)
;; the structure of SQL, in every `sql-mode' buffer.  Past words,
;; names, strings and parentheses, which it knows already, it selects:
;;
;;   item       one element of a list or condition: between commas,
;;              AND/OR, ON/USING and clause keywords
;;                (sum(o.total) as total, o.status = 'paid')
;;   clause     from a clause keyword to the next one
;;                (where ..., left join customers c on ..., group by ...)
;;   statement  up to its ;, without the comments above it
;;   block      the text between blank lines, or from a --# line to a
;;              --! line: what holds the statement C-c C-c runs (a
;;              step only when it holds more than that)
;;
;; Each works inside parentheses too, so a subquery has its own items
;; and clauses.  A CASE ... END is a level of its own, like
;; parentheses: from inside it, the steps are
;;
;;   item       between CASE, WHEN, THEN, ELSE, END, commas and AND/OR
;;                (o.status = 'paid')
;;   part       a condition or result, between CASE, WHEN, THEN, ELSE
;;              and END  (o.status = 'paid' and o.total > 10)
;;   branch     WHEN ... THEN ... or ELSE ...
;;   case       the whole CASE ... END
;;
;; then the item around it outside (case ... end as label), and on.
;; Outside, what is inside a CASE ... END doesn't split items or end
;; clauses.  An END closes the last CASE still open.  Keywords in
;; strings, comments and "quoted" names, or after a dot, are not seen.
;; The steps are added once expand-region is loaded; nothing here
;; loads it.

;;; Code:

(require 'seq)
(require 'sql)
(require 'devtools-sql)

(defvar er/try-expand-list)
(declare-function er/enable-mode-expansions "expand-region-core" (mode add-fn))

(defconst devtools-sql-er--clause-regexp
  (concat "\\_<\\(?:"
          (regexp-opt '("select" "from" "where" "having" "limit" "offset" "fetch"
                        "window" "returning" "values" "set" "with" "union"
                        "intersect" "except" "insert" "update" "delete"))
          "\\|\\(?:group\\|order\\|partition\\)[ \t\n]+by"
          "\\|on[ \t\n]+conflict"
          "\\|\\(?:\\(?:natural\\|left\\|right\\|full\\|inner\\|cross\\|outer\\)[ \t\n]+\\)*join"
          "\\)\\_>")
  "Keywords that start a clause.")

(defconst devtools-sql-er--separator-regexp "\\(?:,\\|\\_<\\(?:and\\|or\\|on\\|using\\)\\_>\\)"
  "What separates the items of a clause, besides clause keywords.")

;;; Scanning

(defun devtools-sql-er--code-p (pos depth)
  "Return non-nil if POS is code at paren DEPTH, not a string or comment."
  (let ((ppss (save-excursion (syntax-ppss pos))))
    (and (not (nth 8 ppss)) (= (nth 0 ppss) depth))))

(defun devtools-sql-er--scan (regexp depth lo hi fn)
  "Call FN at each match of REGEXP between LO and HI that is code at DEPTH.
DEPTH is a paren depth.  Matches in strings, comments and \"quoted\"
names don't count, nor words after a dot (t.end is a column).  FN is
called with the match data set; case is ignored."
  (save-excursion
    (goto-char lo)
    (let ((case-fold-search t)
          ;; `sql-mode' leaves \" as punctuation: quoted names are found here.
          (quotes (/= (char-syntax ?\") ?\"))
          quoted)
      (while (re-search-forward (if quotes (concat regexp "\\|\"") regexp) hi t)
        (let ((start (match-beginning 0)))
          (cond
           ((and quotes (eq (char-after start) ?\"))
            (unless (nth 8 (save-excursion (syntax-ppss start)))
              (setq quoted (not quoted))))
           ((or quoted (eq (char-before start) ?.)
                (not (devtools-sql-er--code-p start depth))))
           (t (funcall fn))))))))

(defun devtools-sql-er--cases (depth lo hi)
  "Return the CASE ... END expressions at paren DEPTH between LO and HI.
Each is (START . END), from its CASE to after its END, nested ones
included.  An END closes the last CASE still open; a CASE never
closed is not one."
  (let (open cases)
    (devtools-sql-er--scan "\\_<\\(?:\\(case\\)\\|end\\)\\_>" depth lo hi
                           (lambda ()
                             (cond ((match-beginning 1) (push (match-beginning 0) open))
                                   (open (push (cons (pop open) (match-end 0)) cases)))))
    cases))

(defun devtools-sql-er--case-inside (case)
  "Return (START . END) of the inside of CASE, between its CASE and END."
  (cons (+ (car case) (length "case")) (- (cdr case) (length "end"))))

(defun devtools-sql-er--block (pos)
  "Return (START . END) of the block of lines around POS.
That is the lines from a --# line to a --! line, or the text between
blank lines, unsplit: what holds the query \\[devtools-sql-run] runs; see
`devtools-sql--block-bounds-at'."
  (pcase-let ((`(,start ,end) (devtools-sql--block-bounds-at pos)))
    (save-excursion
      (goto-char end)
      (skip-chars-backward " \t\n" start)
      (let ((end (point)))
        (goto-char start)
        (skip-chars-forward " \t\n" end)
        (cons (min (point) pos) (max end pos))))))

(defun devtools-sql-er--statement (pos)
  "Return (START . END) of the statement around POS, its ; included.
It starts after the previous ;, or at its block's start, comments
skipped, and ends at its ;, or at the block's end."
  (pcase-let ((`(,lo . ,hi) (devtools-sql-er--block pos)))
    (save-excursion
      (let ((start lo)
            (end hi))
        (goto-char pos)
        (while (and (re-search-backward ";" lo t)
                    (not (and (devtools-sql-er--code-p (point) 0)
                              (setq start (1+ (point)))))))
        (goto-char pos)
        (while (and (search-forward ";" hi t)
                    (not (and (devtools-sql-er--code-p (1- (point)) 0)
                              (setq end (point))))))
        ;; With no ;, it ends before the comments closing the block (--!).
        (when (= end hi)
          (goto-char hi)
          ;; Ending inside a comment: back to its start first.
          (let ((ppss (syntax-ppss)))
            (when (nth 4 ppss) (goto-char (nth 8 ppss))))
          (forward-comment (- (buffer-size)))
          (setq end (max (point) pos)))
        (goto-char start)
        (forward-comment (buffer-size))
        (cons (min (point) end) end)))))

(defun devtools-sql-er--level (pos)
  "Return (DEPTH LO HI OUTER CASE) for POS: the level of SQL it is in.
That is the inside of the innermost parentheses or CASE ... END
around POS, or its statement without the ; at depth 0.  DEPTH is
the paren depth, LO and HI what the level spans, OUTER a position
in the level around it (nil for a statement), and CASE the
\(START . END) of the CASE ... END whose inside this is, if it is."
  (pcase-let* ((ppss (save-excursion (syntax-ppss pos)))
               (depth (nth 0 ppss))
               (open (nth 1 ppss))
               (`(,lo . ,hi)
                (if (> depth 0)
                    (cons (1+ open) (or (ignore-errors (1- (scan-lists open 1 0)))
                                        (point-max)))
                  (pcase-let ((`(,start . ,end) (devtools-sql-er--statement pos)))
                    (cons start (if (eq (char-before end) ?\;) (1- end) end)))))
               (case nil))
    ;; The innermost CASE whose inside holds POS: CASEs nest.
    (dolist (each (devtools-sql-er--cases depth lo hi))
      (pcase-let ((`(,start . ,end) (devtools-sql-er--case-inside each)))
        (when (and (<= start pos end)
                   (or (null case) (> (car each) (car case))))
          (setq case each))))
    (if case
        (let ((inside (devtools-sql-er--case-inside case)))
          (list depth (car inside) (cdr inside) (car case) case))
      (list depth lo hi (and (> depth 0) open) nil))))

(defun devtools-sql-er--tokens (depth lo hi &optional case)
  "Return the clause keywords and separators at DEPTH between LO and HI.
Each is (KIND START . END), KIND being `clause' or `separator', in
order.  With CASE non-nil, LO to HI is the inside of a CASE ... END
and its WHEN, THEN and ELSE count too, KIND being `when', `then' or
`else'.  What is inside a CASE ... END between LO and HI is not seen,
nor the AND of a BETWEEN, nor WITH in types such as timestamp with
time zone."
  (let ((cases (devtools-sql-er--cases depth lo hi))
        (regexp (concat "\\(" devtools-sql-er--clause-regexp "\\)\\|"
                        "\\(" devtools-sql-er--separator-regexp "\\)\\|"
                        "\\(\\_<between\\_>\\)"
                        (if case "\\|\\_<\\(when\\|then\\|else\\)\\_>" "")))
        between tokens)
    (devtools-sql-er--scan
     regexp depth lo hi
     (lambda ()
       (let ((start (match-beginning 0))
             (end (match-end 0))
             (kind (cond ((match-beginning 1) 'clause)
                         ((match-beginning 2) 'separator)
                         ((match-beginning 3) 'between)
                         (t (intern (downcase (match-string 4)))))))
         (unless (seq-find (lambda (each) (and (<= (car each) start) (< start (cdr each))))
                           cases)
           (cond
            ((eq kind 'between) (setq between t))
            ((and (eq kind 'separator) between
                  (string-equal-ignore-case (match-string 0) "and"))
             (setq between nil))
            ((and (eq kind 'clause)
                  (save-excursion
                    (goto-char start)
                    (looking-at "with[ \t\n]+\\(?:time\\|local\\|ordinality\\)\\_>"))))
            (t (push (cons kind (cons start end)) tokens)))))))
    (nreverse tokens)))

(defun devtools-sql-er--trim (start end)
  "Return (START . END) without the blanks and comments at either end."
  (save-excursion
    (goto-char start)
    (forward-comment (buffer-size))
    (let ((start (min (point) end)))
      (goto-char end)
      (forward-comment (- (buffer-size)))
      (cons start (max start (point))))))

;;; Units

(defun devtools-sql-er--bigger-p (bounds start end)
  "Return non-nil if BOUNDS, (START . END), holds START to END and more."
  (and bounds (<= (car bounds) start) (>= (cdr bounds) end)
       (> (- (cdr bounds) (car bounds)) (- end start))))

(defun devtools-sql-er--item (tokens lo hi start end)
  "Return the item between LO and HI holding START to END, given TOKENS.
Nil if that would hold a clause keyword, or a WHEN, THEN or ELSE:
the region spans clauses, or parts of a CASE."
  (let* ((before (seq-filter (lambda (token) (<= (cddr token) start)) tokens))
         (after (seq-find (lambda (token) (>= (cadr token) end)) tokens))
         (bounds (devtools-sql-er--trim (if before (cddr (car (last before))) lo)
                                        (if after (cadr after) hi))))
    (unless (seq-find (lambda (token)
                        (and (not (eq (car token) 'separator))
                             (< (car bounds) (cddr token))
                             (< (cadr token) (cdr bounds))))
                      tokens)
      bounds)))

(defun devtools-sql-er--case-part (tokens lo hi start end)
  "Return the part of a CASE between LO and HI beyond START to END.
LO to HI is the inside of the CASE ... END and TOKENS its tokens.
That is its condition or result holding START to END, between CASE,
WHEN, THEN, ELSE and END, if bigger, or else its branch: WHEN ...
THEN ... or ELSE ..."
  (let* ((keywords (seq-filter (lambda (token) (memq (car token) '(when then else))) tokens))
         (before (car (last (seq-filter (lambda (token) (<= (cddr token) start)) keywords))))
         (after (seq-find (lambda (token) (>= (cadr token) end)) keywords))
         (part (unless (seq-find (lambda (token)
                                   (and (< start (cddr token)) (< (cadr token) end)))
                                 keywords)
                 (devtools-sql-er--trim (if before (cddr before) lo)
                                        (if after (cadr after) hi))))
         (heads (seq-filter (lambda (token) (memq (car token) '(when else))) keywords))
         (head (car (last (seq-filter (lambda (token) (<= (cadr token) start)) heads))))
         (next (and head (seq-find (lambda (token) (> (cadr token) (cadr head))) heads)))
         (branch (and head (devtools-sql-er--trim (cadr head) (if next (cadr next) hi)))))
    (seq-find (lambda (bounds) (devtools-sql-er--bigger-p bounds start end))
              (list part branch))))

(defun devtools-sql-er--clause (tokens hi start end)
  "Return the clause up to HI holding START to END, given TOKENS."
  (let* ((clauses (seq-filter (lambda (token) (eq (car token) 'clause)) tokens))
         (first (car (last (seq-filter (lambda (token) (<= (cadr token) start)) clauses))))
         (next (seq-find (lambda (token) (> (cadr token) (cadr first))) clauses)))
    (when (and first (or (null next) (>= (cadr next) end)))
      (devtools-sql-er--trim (cadr first) (if next (cadr next) hi)))))

(defun devtools-sql-er--bounds (unit start end)
  "Return the smallest UNIT (`item', `clause' or `case') beyond START to END.
It is looked for at the region's level, then at the levels around
it.  Inside a CASE ... END, a clause is its condition, result or
branch (see `devtools-sql-er--case-part'); a `case' is a whole
CASE ... END."
  (let ((pos start)
        found)
    (while (and pos (not found))
      (pcase-let* ((`(,depth ,lo ,hi ,outer ,case) (devtools-sql-er--level pos))
                   (bounds
                    (if (eq unit 'case)
                        ;; The smallest one here: it may start at START, at this level.
                        (car (sort (seq-filter
                                    (lambda (each) (devtools-sql-er--bigger-p each start end))
                                    (devtools-sql-er--cases depth lo hi))
                                   (lambda (a b) (< (- (cdr a) (car a)) (- (cdr b) (car b))))))
                      (and (<= lo start) (<= end hi)
                           (let ((tokens (devtools-sql-er--tokens depth lo hi case)))
                             (cond ((eq unit 'item)
                                    (devtools-sql-er--item tokens lo hi start end))
                                   (case
                                    (devtools-sql-er--case-part tokens lo hi start end))
                                   (t (devtools-sql-er--clause tokens hi start end))))))))
        (if (devtools-sql-er--bigger-p bounds start end)
            (setq found bounds)
          (setq pos outer))))
    found))

(defun devtools-sql-er--region ()
  "Return the region as (START . END), or point twice."
  (if (use-region-p)
      (cons (region-beginning) (region-end))
    (cons (point) (point))))

(defun devtools-sql-er--select (bounds)
  "Select BOUNDS, (START . END), if it is bigger than the region."
  (pcase-let ((`(,start . ,end) (devtools-sql-er--region)))
    (when (devtools-sql-er--bigger-p bounds start end)
      (goto-char (car bounds))
      (set-mark (cdr bounds)))))

(defun devtools-sql-er-mark-item ()
  "Select the SQL item around the region: a list element or condition."
  (interactive)
  (pcase-let ((`(,start . ,end) (devtools-sql-er--region)))
    (devtools-sql-er--select (devtools-sql-er--bounds 'item start end))))

(defun devtools-sql-er-mark-clause ()
  "Select the SQL clause around the region, such as WHERE ... or JOIN ...
Inside a CASE ... END, select the condition or result around the
region, then its branch: WHEN ... THEN ... or ELSE ..."
  (interactive)
  (pcase-let ((`(,start . ,end) (devtools-sql-er--region)))
    (devtools-sql-er--select (devtools-sql-er--bounds 'clause start end))))

(defun devtools-sql-er-mark-case ()
  "Select the SQL CASE ... END around the region."
  (interactive)
  (pcase-let ((`(,start . ,end) (devtools-sql-er--region)))
    (devtools-sql-er--select (devtools-sql-er--bounds 'case start end))))

(defun devtools-sql-er-mark-statement ()
  "Select the SQL statement around the region, its ; included."
  (interactive)
  (devtools-sql-er--select (devtools-sql-er--statement (car (devtools-sql-er--region)))))

(defun devtools-sql-er-mark-block ()
  "Select the text around the region between blank lines, or its --# ... --! block."
  (interactive)
  (devtools-sql-er--select (devtools-sql-er--block (car (devtools-sql-er--region)))))

;;; expand-region

(defun devtools-sql-er-add-expansions ()
  "Add the SQL steps to expand-region in this buffer.
`er/mark-defun' goes: SQL has no defuns, so it selected the buffer."
  (setq-local er/try-expand-list
              (append (remove 'er/mark-defun (default-value 'er/try-expand-list))
                      '(devtools-sql-er-mark-item devtools-sql-er-mark-clause
                        devtools-sql-er-mark-case devtools-sql-er-mark-statement
                        devtools-sql-er-mark-block))))

(with-eval-after-load 'expand-region
  (er/enable-mode-expansions 'sql-mode #'devtools-sql-er-add-expansions))

(provide 'devtools-sql-expand-region)
;;; devtools-sql-expand-region.el ends here
