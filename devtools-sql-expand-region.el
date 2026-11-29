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
;;   block      what C-c C-c runs: from a --# line to a --! line, or
;;              the text between blank lines
;;
;; Each works inside parentheses too, so a subquery has its own items
;; and clauses.  Keywords in strings and comments are not seen.  The
;; steps are added once expand-region is loaded; nothing here loads it.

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

(defun devtools-sql-er--block (pos)
  "Return (START . END) of the query around POS, as \\[devtools-sql-run] takes it.
That is the lines from a --# line to a --! line, or the text between
blank lines; see `devtools-sql--query-bounds-at'."
  (pcase-let ((`(,start ,end) (devtools-sql--query-bounds-at pos)))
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
  "Return (DEPTH LO . HI) for POS: its paren depth and what that level spans.
That is the inside of the parentheses around POS, or its statement
without the ; at depth 0."
  (let ((ppss (save-excursion (syntax-ppss pos))))
    (if (> (nth 0 ppss) 0)
        (let ((open (nth 1 ppss)))
          (cons (nth 0 ppss)
                (cons (1+ open) (or (ignore-errors (1- (scan-lists open 1 0)))
                                    (point-max)))))
      (pcase-let ((`(,start . ,end) (devtools-sql-er--statement pos)))
        (cons 0 (cons start (if (eq (char-before end) ?\;) (1- end) end)))))))

(defun devtools-sql-er--tokens (depth lo hi)
  "Return the clause keywords and separators at DEPTH between LO and HI.
Each is (KIND START . END), KIND being `clause' or `separator', in
order.  The AND of a BETWEEN is not a separator, nor WITH in types
such as timestamp with time zone."
  (save-excursion
    (goto-char lo)
    (let ((regexp (concat "\\(" devtools-sql-er--clause-regexp "\\)\\|"
                          "\\(" devtools-sql-er--separator-regexp "\\)\\|"
                          "\\(\\_<between\\_>\\)"))
          (case-fold-search t)
          between tokens)
      (while (re-search-forward regexp hi t)
        (let ((start (match-beginning 0))
              (end (match-end 0)))
          (when (devtools-sql-er--code-p start depth)
            (cond
             ((match-beginning 3) (setq between t))
             ((and (match-beginning 2) between
                   (string-equal-ignore-case (match-string 0) "and"))
              (setq between nil))
             ((and (match-beginning 1)
                   (save-excursion
                     (goto-char start)
                     (looking-at "with[ \t\n]+\\(?:time\\|local\\|ordinality\\)\\_>"))))
             (t (push (cons (if (match-beginning 1) 'clause 'separator) (cons start end))
                      tokens))))))
      (nreverse tokens))))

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

(defun devtools-sql-er--item (tokens lo hi start end)
  "Return the item between LO and HI holding START to END, given TOKENS.
Nil if that would hold a clause keyword: the region spans clauses."
  (let* ((before (seq-filter (lambda (token) (<= (cddr token) start)) tokens))
         (after (seq-find (lambda (token) (>= (cadr token) end)) tokens))
         (bounds (devtools-sql-er--trim (if before (cddr (car (last before))) lo)
                                        (if after (cadr after) hi))))
    (unless (seq-find (lambda (token)
                        (and (eq (car token) 'clause)
                             (< (car bounds) (cddr token))
                             (< (cadr token) (cdr bounds))))
                      tokens)
      bounds)))

(defun devtools-sql-er--clause (tokens hi start end)
  "Return the clause up to HI holding START to END, given TOKENS."
  (let* ((clauses (seq-filter (lambda (token) (eq (car token) 'clause)) tokens))
         (first (car (last (seq-filter (lambda (token) (<= (cadr token) start)) clauses))))
         (next (seq-find (lambda (token) (> (cadr token) (cadr first))) clauses)))
    (when (and first (or (null next) (>= (cadr next) end)))
      (devtools-sql-er--trim (cadr first) (if next (cadr next) hi)))))

(defun devtools-sql-er--bounds (unit start end)
  "Return the smallest UNIT (`item' or `clause') beyond START to END.
It is looked for at the region's paren level, then at the levels
around it."
  (let ((pos start)
        found)
    (while (and pos (not found))
      (pcase-let* ((`(,depth ,lo . ,hi) (devtools-sql-er--level pos))
                   (bounds (and (<= lo start) (<= end hi)
                                (let ((tokens (devtools-sql-er--tokens depth lo hi)))
                                  (if (eq unit 'item)
                                      (devtools-sql-er--item tokens lo hi start end)
                                    (devtools-sql-er--clause tokens hi start end))))))
        (if (and bounds (<= (car bounds) start) (>= (cdr bounds) end)
                 (> (- (cdr bounds) (car bounds)) (- end start)))
            (setq found bounds)
          (setq pos (and (> depth 0) (nth 1 (save-excursion (syntax-ppss pos))))))))
    found))

(defun devtools-sql-er--region ()
  "Return the region as (START . END), or point twice."
  (if (use-region-p)
      (cons (region-beginning) (region-end))
    (cons (point) (point))))

(defun devtools-sql-er--select (bounds)
  "Select BOUNDS, (START . END), if it is bigger than the region."
  (pcase-let ((`(,start . ,end) (devtools-sql-er--region)))
    (when (and bounds (<= (car bounds) start) (>= (cdr bounds) end)
               (> (- (cdr bounds) (car bounds)) (- end start)))
      (goto-char (car bounds))
      (set-mark (cdr bounds)))))

(defun devtools-sql-er-mark-item ()
  "Select the SQL item around the region: a list element or condition."
  (interactive)
  (pcase-let ((`(,start . ,end) (devtools-sql-er--region)))
    (devtools-sql-er--select (devtools-sql-er--bounds 'item start end))))

(defun devtools-sql-er-mark-clause ()
  "Select the SQL clause around the region, such as WHERE ... or JOIN ..."
  (interactive)
  (pcase-let ((`(,start . ,end) (devtools-sql-er--region)))
    (devtools-sql-er--select (devtools-sql-er--bounds 'clause start end))))

(defun devtools-sql-er-mark-statement ()
  "Select the SQL statement around the region, its ; included."
  (interactive)
  (devtools-sql-er--select (devtools-sql-er--statement (car (devtools-sql-er--region)))))

(defun devtools-sql-er-mark-block ()
  "Select the text around the region between blank lines."
  (interactive)
  (devtools-sql-er--select (devtools-sql-er--block (car (devtools-sql-er--region)))))

;;; expand-region

(defun devtools-sql-er-add-expansions ()
  "Add the SQL steps to expand-region in this buffer.
`er/mark-defun' goes: SQL has no defuns, so it selected the buffer."
  (setq-local er/try-expand-list
              (append (remove 'er/mark-defun (default-value 'er/try-expand-list))
                      '(devtools-sql-er-mark-item devtools-sql-er-mark-clause
                        devtools-sql-er-mark-statement devtools-sql-er-mark-block))))

(with-eval-after-load 'expand-region
  (er/enable-mode-expansions 'sql-mode #'devtools-sql-er-add-expansions))

(provide 'devtools-sql-expand-region)
;;; devtools-sql-expand-region.el ends here
