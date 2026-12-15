;;; devtools-sql-result.el --- Buffer for SQL query results  -*- lexical-binding: t; -*-

;;; Commentary:

;; Shows a query result as an aligned Org table in a read-only buffer,
;; one per environment/connection, with keys to move by cell and to
;; mark and copy cells.  A query of several statements shows every
;; statement's result in turn, each under a heading line with its
;; position and its row count (`2/3  12 rows'), or its command tag when
;; it returns no rows (`3/3  UPDATE 3'): its table, or nothing more.
;; The table keys work on the table at point; point starts in the first
;; table.  A run may ask for a temporary result buffer of its own
;; (C-u C-u C-c C-c), which later runs from its file leave alone.
;;
;;   n/p  down/up one row        f/b  right/left one column
;;   M-n/M-p  next/previous result
;;   m    toggle mark on cell (with a region, mark the block)
;;   C    mark the column        U    clear all marks
;;   w    copy the table's marked cells (or the cell at point; after an
;;        error, the error)
;;   W    copy the row           N    copy NULL as nothing / NULL
;;   H    copy column names too  D    choose the delimiter
;;   TAB  show or hide the whole query  RET  on the query: go to its file
;;   g    run the query again (see `devtools-sql-result-allow-rerun')
;;   q    close the window; kill a temporary result buffer, one a
;;        C-u C-u C-c C-c in the query file opened for its run
;;   t    pin the result, kept until deleted (devtools-saved.el)
;;   M    fetch more rows: run the query again with a larger row limit
;;   k    cancel the query while it runs (k and ? work before the result)
;;   e    export the result at point (on the query, the last one with
;;        rows) to a CSV or SQL file (devtools-sql-export.el)
;;   ?    menu with all of the above, those that cannot work now faded
;;
;; NULL cells show as [NULL]; an empty string shows as an empty cell.
;; Org tables cannot hold `|' or newlines, so those are shown (and
;; copied) as ¦ and ↵.

;;; Code:

(require 'org)
(require 'org-table)
(require 'pulse)
(require 'sql)
(require 'cl-lib)
(require 'seq)
(require 'text-property-search)
(require 'transient)
(require 'devtools-profiles)
(require 'devtools-saved)

(defcustom devtools-sql-result-max-rows 1000
  "Maximum number of rows shown for each result in a result buffer.
\\<devtools-sql-result-mode-map>\\[devtools-sql-result-fetch-more] in a result buffer shows that many more."
  :type 'natnum
  :group 'devtools)

(defcustom devtools-sql-result-query-expanded nil
  "Non-nil means result buffers show their whole query at first.
Otherwise they show its first line; \\<devtools-sql-result-mode-map>\\[devtools-sql-result-toggle-query] shows or hides the rest."
  :type 'boolean
  :group 'devtools)

(defcustom devtools-sql-result-allow-rerun 'reads
  "Which queries \\<devtools-sql-result-mode-map>\\[devtools-sql-result-rerun] in a result buffer runs again.
`reads': only queries that read (SELECT, WITH, SHOW, EXPLAIN, VALUES,
TABLE, without a write inside); others are refused, to be run again
from their file.  `all': any query.  nil: none, the key is off.
A function called from a SELECT can still have side effects (nextval,
for instance); those are not detected."
  :type '(choice (const :tag "Only queries that read" reads)
                 (const :tag "Any query" all)
                 (const :tag "None" nil))
  :group 'devtools)

(defcustom devtools-sql-result-copy-null-as ""
  "What a NULL cell becomes when copied: an empty string or \"NULL\"."
  :type '(choice (const :tag "Nothing" "") (const "NULL"))
  :group 'devtools)

(defcustom devtools-sql-result-copy-header nil
  "Non-nil means copied text starts with a line of column names."
  :type 'boolean
  :group 'devtools)

(defcustom devtools-sql-result-copy-delimiter "\t"
  "The text put between the cells of one row when copying."
  :type 'string
  :group 'devtools)

(defcustom devtools-sql-result-delimiters
  '(("tab" . "\t") ("pipe" . "|") ("semicolon" . ";") ("comma" . ",")
    ("space" . " "))
  "Named delimiters offered by `devtools-sql-result-set-copy-delimiter'."
  :type '(alist :key-type string :value-type string)
  :group 'devtools)

(defface devtools-sql-result-null
  '((t :inherit font-lock-constant-face :slant italic))
  "Face for NULL cells."
  :group 'devtools)

(defface devtools-sql-result-null-marked
  '((t :inherit (font-lock-keyword-face highlight) :slant italic :weight bold))
  "Face for a NULL cell that is marked."
  :group 'devtools)

(defface devtools-sql-result-marked-header
  '((t :inherit highlight :weight bold))
  "Face for the header of a column that has marked cells."
  :group 'devtools)

(defface devtools-sql-result-marked-row
  '((t :inherit warning :weight bold))
  "Face for the margin flag of a row that has marked cells."
  :group 'devtools)

(defface devtools-sql-result-heading
  '((t :inherit bold))
  "Face for the row count or command tag in the heading of each result of several."
  :group 'devtools)

(defvar devtools-sql-result-mode)

(declare-function devtools-sql-format-timeout "devtools-sql" (ms))

(defvar-local devtools-sql-result--rerun-function nil
  "Function that runs the query again.
With no argument, it keeps the row limit of the run it repeats; with a
number, it shows up to that many rows of each result.")
(put 'devtools-sql-result--rerun-function 'permanent-local t)

(defvar-local devtools-sql-result--cancel-function nil
  "Function called with no arguments to cancel the running query.
It returns nil if the query has ended.")
(put 'devtools-sql-result--cancel-function 'permanent-local t)

(defvar-local devtools-sql-result--info nil
  "Plist describing the result: :connection :profile :name :sql :location
:file-connection (the query file's own datasource, when the query ran
on another one, :connection) :state :run
:target (`session' or `pool') :source (the query buffer) :tx :elapsed
:max-rows (the most rows of each result the run asked for)
:timeout (the run's timeout in milliseconds, nil for none)
:statements :shown-rows :total-rows (of the last result)
:results (every statement's result set, a list, as the server sent them,
  with :saved, its number among the result sets kept, see devtools-saved.el)
:result (the last result set with rows, one of :results)
:more (for a run of `devtools-sql-result-fetch-more': where point was).")
(put 'devtools-sql-result--info 'permanent-local t)

(defvar-local devtools-sql-result--temporary nil
  "Non-nil in a temporary result buffer, one a run asked for.
Later runs from the query file never reuse it, see
`devtools-temporary-buffer-name'; its own \\<devtools-sql-result-mode-map>\\[devtools-sql-result-rerun] and \\[devtools-sql-result-fetch-more] run in it, and
\\[devtools-sql-result-quit] kills it.")
(put 'devtools-sql-result--temporary 'permanent-local t)

(defvar-local devtools-sql-result--query-expanded nil
  "Non-nil when this result buffer shows its whole query.")
(put 'devtools-sql-result--query-expanded 'permanent-local t)

(defvar-local devtools-sql-result--marks nil
  "Marked cells of the result tables, as (RESULT ROW . COLUMN).
RESULT is the number of the result whose table holds the cell, from 1
\(see `devtools-sql-result--at').  ROW counts table lines from 1,
skipping rule lines; the header is row 1.")

(defvar-local devtools-sql-result--table-sizes nil
  "Size of each result table, as (RESULT ROWS . COLUMNS), in order.")

(defvar-local devtools-sql-result--current nil
  "Number of the result the table keys and the header line are about.
That is the result at point, or the first one with a table when point
is on the query; see `devtools-sql-result--track-point'.")

(defvar-local devtools-sql-result--table-size nil
  "Size of the table of `devtools-sql-result--current', as (ROWS . COLUMNS).
The header row is not counted; nil when that result has no table.")

;;; Rendering

(defun devtools-sql-result-buffer-name (connection profile &optional name)
  "Return the result buffer name for CONNECTION in PROFILE.
NAME is the query file's name, nil for the default file."
  (format "*SQL Result: %s/%s%s*" profile (plist-get connection :name)
          (if name (concat "/" name) "")))

(defun devtools-sql-result-target (connection profile &optional name into)
  "Return the result buffer a run on CONNECTION in PROFILE goes to, or nil.
NAME is the query file's name, nil for the default file.  INTO says
which buffer, as for `devtools-sql-result-start': nil for the file's,
which may not exist yet (nil then); a live buffer for that one.  A run
into a new temporary buffer (INTO t, or a buffer killed since) has none
yet: nil."
  (cond ((null into) (get-buffer (devtools-sql-result-buffer-name connection profile name)))
        ((buffer-live-p into) into)))

(defun devtools-sql-result-start (connection profile rerun &optional sql name location
                                             file-connection into)
  "Prepare and show the result buffer for a query on CONNECTION in PROFILE.
RERUN is a function that runs the query again, with an optional row
limit (see `devtools-sql-result--rerun-function'); SQL is the query, shown
above the result and used to point at errors; NAME is the query file's
name, nil for the default file; LOCATION, a plist (:file :line
:marker), is where the query is in its file, if it came from one.
FILE-CONNECTION is the query file's own datasource when it is not
CONNECTION: the result buffer is that file's, and its header line
says which datasource ran the query.

INTO nil means the file's result buffer, the one every run from the
file reuses, see `devtools-sql-result-buffer-name'.  INTO t means a new
temporary result buffer (see `devtools-temporary-buffer-name'), which
no later run from the file reuses; a temporary buffer as INTO, a run
again in it.  A temporary buffer killed since counts as t.  Return the
buffer."
  (with-current-buffer
      (let ((file-buffer (devtools-sql-result-buffer-name (or file-connection connection)
                                                          profile name)))
        (cond ((null into) (get-buffer-create file-buffer))
              ((buffer-live-p into) into)
              (t (with-current-buffer (get-buffer-create
                                       (devtools-temporary-buffer-name file-buffer))
                   (setq devtools-sql-result--temporary t)
                   (current-buffer)))))
    (unless (local-variable-p 'devtools-sql-result--query-expanded)
      (setq-local devtools-sql-result--query-expanded devtools-sql-result-query-expanded))
    (setq devtools-sql-result--rerun-function rerun
          devtools-sql-result--cancel-function nil
          devtools-sql-result--info (append (list :connection connection :profile profile
                                                  :name name :sql sql :location location
                                                  :state 'running)
                                            (and file-connection
                                                 (list :file-connection file-connection))))
    (let ((inhibit-read-only t))
      (devtools-sql-result-mode -1)
      (devtools-sql-result--clear-overlays)
      (erase-buffer)
      (org-mode)
      (devtools-sql-result-running-mode 1)
      (devtools-sql-result--insert-query)
      (insert (propertize "Running..." 'font-lock-face 'shadow)))
    (setq header-line-format '(:eval (devtools-sql-result--header-line))
          truncate-lines t)
    (set-buffer-modified-p nil)
    (read-only-mode 1)
    (display-buffer (current-buffer))
    (current-buffer)))

(defun devtools-sql-result--cell-text (value)
  "Return VALUE made safe for an Org table cell; nil (NULL) is [NULL]."
  (if value
      (string-replace "|" "¦" (string-replace "\n" "↵" value))
    "[NULL]"))

(defun devtools-sql-result--render (buffer state elapsed insert)
  "Erase BUFFER and call INSERT there to show a finished query.
STATE is `done' or `failed'; ELAPSED is in seconds.  INSERT returns
the result's (SHOWN-ROWS . TOTAL-ROWS), or nil when it is no table.
After `devtools-sql-result-fetch-more', point goes back where it was."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((inhibit-read-only t)
            (more (plist-get devtools-sql-result--info :more))
            rows)
        (devtools-sql-result--clear-overlays)
        (erase-buffer)
        (devtools-sql-result--insert-query)
        (setq rows (funcall insert))
        (if more
            (devtools-sql-result--goto-place (plist-get more :place))
          (devtools-sql-result--goto-first-row))
        (dolist (window (get-buffer-window-list nil nil t))
          (set-window-point window (point))
          (when more
            ;; Keeps point on the same screen line as before.
            (set-window-start window (save-excursion
                                       (forward-line (- (plist-get more :line)))
                                       (point)))))
        (setq devtools-sql-result--info
              (thread-first devtools-sql-result--info
                            (plist-put :state state)
                            (plist-put :elapsed elapsed)
                            (plist-put :shown-rows (car rows))
                            (plist-put :total-rows (cdr rows))
                            (plist-put :more nil)))
        (set-buffer-modified-p nil)
        (devtools-sql-result-running-mode -1)
        (devtools-sql-result-mode 1)
        (when (and more (eq state 'done))
          (devtools-sql-result--report-more (plist-get more :marks)))))))

(defun devtools-sql-result--insert-table (set)
  "Insert the result SET as an aligned Org table.
Return its (SHOWN-ROWS . TOTAL-ROWS)."
  (let ((header (mapcar (lambda (column)
                          (devtools-sql-result--cell-text (plist-get column :name)))
                        (plist-get set :columns)))
        (rows (mapcar (lambda (row) (mapcar #'devtools-sql-result--cell-text row))
                      (plist-get set :rows))))
    (let ((start (point))
          (end (progn (insert (orgtbl-to-orgtbl (append (list header 'hline) rows) nil) "\n")
                      (point-marker))))
      (goto-char start)
      (org-table-align)
      (while (re-search-forward "\\[NULL\\]" end t)
        (let ((overlay (make-overlay (match-beginning 0) (match-end 0))))
          (overlay-put overlay 'face 'devtools-sql-result-null)
          (overlay-put overlay 'devtools-sql-result-null t)))
      ;; More results may follow, so leave point after this one.
      (goto-char end)
      (set-marker end nil))
    (cons (length rows) (plist-get set :totalRows))))

(defun devtools-sql-result--insert-heading (index count set)
  "Insert the heading line of SET, result INDEX (from 1) of COUNT.
It holds the position, then how many rows a result with rows has (and
how many show, when not all do) and the number it is kept as (see
devtools-saved.el), or the command tag of one without: `2/3  12 rows  #4',
`1/3  first 1000 of 1500 rows  #3', `3/3  UPDATE 3'.  The tag of a
SELECT, `SELECT 12', would read as a query."
  (let ((shown (length (plist-get set :rows)))
        (total (or (plist-get set :totalRows) 0)))
    (insert (propertize (format "%d/%d  " index count) 'font-lock-face 'shadow)
            (propertize (if (plist-get set :columns)
                            (devtools-sql-result--rows-text shown total)
                          (let ((command (plist-get set :command)))
                            (if (string-empty-p (or command "")) "(empty)" command)))
                        'font-lock-face 'devtools-sql-result-heading)
            (if-let* ((number (plist-get set :saved))) (format "  #%d" number) "")
            "\n")))

(defun devtools-sql-result--insert-result (set)
  "Insert the result SET: its table, or its command tag.
Return its (SHOWN-ROWS . TOTAL-ROWS), or nil when it is no table."
  (if (plist-get set :columns)
      (devtools-sql-result--insert-table set)
    (insert (plist-get set :command))
    nil))

(defun devtools-sql-result-show (buffer response elapsed)
  "Show RESPONSE, the server's reply to query/execute, in BUFFER.
Every statement's result is shown, in order; with several, each under
a heading line.  ELAPSED is in seconds."
  (let ((results (append (plist-get response :results) nil)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (setq devtools-sql-result--info
              (thread-first devtools-sql-result--info
                            (plist-put :statements (length results))
                            (plist-put :results results)
                            (plist-put :result (seq-find (lambda (set) (plist-get set :columns))
                                                         (reverse results)))))))
    (devtools-sql-result--render
     buffer 'done elapsed
     (lambda ()
       (let ((count (length results))
             (index 0)
             rows)
         (if (null results)
             (insert (propertize "No statements" 'font-lock-face 'shadow))
           (dolist (set results)
             (let ((start (point)))
               (setq index (1+ index))
               (if (= count 1)
                   (setq rows (devtools-sql-result--insert-result set))
                 (devtools-sql-result--insert-heading index count set)
                 ;; Without rows, the heading's command tag says it all.
                 (setq rows (and (plist-get set :columns)
                                 (devtools-sql-result--insert-table set)))
                 (when (< index count)
                   (insert "\n")))
               ;; Marks which result each position belongs to, blank
               ;; lines after it included, for the keys that work on
               ;; the result at point.
               (put-text-property start (point) 'devtools-sql-result index))))
         ;; The last result's rows, as when only that one was shown.
         rows)))))

(defun devtools-sql-result--error-context (sql position)
  "Return the line of SQL holding the character at POSITION (from 1).
A caret under it points at the character, like psql does."
  (with-temp-buffer
    (insert sql)
    (goto-char (max (point-min) (min position (point-max))))
    (let ((prefix (format "LINE %d: " (line-number-at-pos)))
          (column (current-column)))
      (concat prefix (buffer-substring (line-beginning-position) (line-end-position)) "\n"
              (make-string (+ (length prefix) column) ?\s) "^"))))

(defun devtools-sql-result-show-error (buffer error elapsed)
  "Show ERROR, a server error plist (:code :message :data), in BUFFER.
ELAPSED is in seconds."
  (devtools-sql-result--render
   buffer 'failed elapsed
   (lambda ()
     (let* ((data (plist-get error :data))
            (sql (plist-get devtools-sql-result--info :sql))
            (lines (delq nil
                         (list (concat "ERROR:  " (plist-get error :message))
                               (when-let* ((position (plist-get data :position))
                                           ((stringp sql)))
                                 (devtools-sql-result--error-context sql position))
                               (when-let* ((detail (plist-get data :detail)))
                                 (concat "DETAIL:  " detail))
                               (when-let* ((hint (plist-get data :hint)))
                                 (concat "HINT:  " hint))))))
       (insert (propertize (car lines) 'font-lock-face 'error))
       (dolist (line (cdr lines))
         (insert "\n" line))
       ;; What \\[devtools-sql-result-copy] copies after an error.
       (setq devtools-sql-result--info
             (plist-put devtools-sql-result--info :error-text (string-join lines "\n")))
       nil))))

(defun devtools-sql-result--clear-overlays ()
  "Remove the overlays added by the result buffer."
  (dolist (property '(devtools-sql-result-marked devtools-sql-result-null
                                                 devtools-sql-result-indicator
                                                 devtools-sql-result-query-overlay))
    (remove-overlays (point-min) (point-max) property t)))

(defun devtools-sql-result--rows-text (shown total)
  "Return \"first SHOWN of TOTAL rows\", or \"TOTAL rows\" when all show.
\"1 row\" for one.  Nil when TOTAL is nil, for a result that is no table."
  (when total
    (if (> total shown)
        (format "first %d of %d rows" shown total)
      (format "%d row%s" total (if (= total 1) "" "s")))))

(defun devtools-sql-result--header-line ()
  "Return the text of the result buffer's header line."
  (let* ((info devtools-sql-result--info)
         (connection (plist-get info :connection))
         (on (lambda (text) (propertize text 'face 'devtools-sql-result-null)))
         (off (lambda (text) (propertize text 'face 'shadow)))
         (summary
          (pcase (plist-get info :state)
            ('running (funcall off "running..."))
            ('failed (propertize "failed" 'face 'error))
            (_ (let ((statements (or (plist-get info :statements) 0))
                     (current devtools-sql-result--current))
                 (concat
                  (cond
                   ((<= statements 1)
                    (devtools-sql-result--rows-text (plist-get info :shown-rows)
                                                    (plist-get info :total-rows)))
                   ((and current (<= 1 current statements))
                    (let ((set (nth (1- current) (plist-get info :results))))
                      (format "result %d/%d: %s" current statements
                              (if (plist-get set :columns)
                                  (devtools-sql-result--rows-text
                                   (length (plist-get set :rows)) (plist-get set :totalRows))
                                (plist-get set :command)))))
                   (t (format "%d results" statements)))
                  ;; The number the result shown is kept as, see devtools-saved.el.
                  (when-let* ((set (if (<= statements 1)
                                       (car (plist-get info :results))
                                     (and current (<= 1 current statements)
                                          (nth (1- current) (plist-get info :results)))))
                              (number (plist-get set :saved)))
                    (concat "  " (devtools-saved-number-text 'result (plist-get info :profile) number)))
                  (format "  %.2fs" (or (plist-get info :elapsed) 0)))))))
         (target
          (pcase (plist-get info :target)
            ('pool (funcall off "  pool"))
            ('session
             (concat (funcall off "  session")
                     (pcase (plist-get info :tx)
                       ("transaction" (propertize " · in transaction" 'face 'warning))
                       ("failed" (propertize " · transaction failed" 'face 'error)))))))
         (timeout (when-let* ((ms (plist-get info :timeout)))
                    (funcall off (format "  timeout %s" (devtools-sql-format-timeout ms))))))
    (concat
     (devtools-profile-label (plist-get info :profile))
     " " (plist-get (or (plist-get info :file-connection) connection) :name)
     (when-let* ((name (plist-get info :name))) (concat "/" name))
     ;; Another datasource than the file's ran it.
     (when (plist-get info :file-connection)
       (concat " → " (plist-get connection :name)))
     ;; Not the file's result buffer: later runs from the file go there.
     (when devtools-sql-result--temporary
       (concat " " (devtools-temporary-label)))
     "  " summary target timeout
     (when (and devtools-sql-result-mode
                (> (or (cdr devtools-sql-result--table-size) 0) 0))
       (let* ((marks (devtools-sql-result--table-marks devtools-sql-result--current))
              (rows (length (delete-dups (delq 1 (mapcar #'car marks)))))
              (columns (length (delete-dups (mapcar #'cdr marks)))))
         (format "   Marked: %d/%d rows, %d/%d columns, %d cells   Copy NULL as: %s (N)   Header: %s (H)   Delimiter: %s (D)"
                 rows (or (car devtools-sql-result--table-size) 0)
                 columns (or (cdr devtools-sql-result--table-size) 0)
                 (length marks)
                 (if (equal devtools-sql-result-copy-null-as "")
                     (funcall off "nothing")
                   (funcall on "NULL"))
                 (if devtools-sql-result-copy-header (funcall on "yes") (funcall off "no"))
                 (funcall on (devtools-sql-result--delimiter-name))))))))

;;; The query

(defvar-keymap devtools-sql-result-query-map
  :doc "Keys on the query at the top of a result buffer."
  "RET" #'devtools-sql-result-visit-query)

(defconst devtools-sql-result--query-width 72
  "Characters of a collapsed query's first line shown.")

(defun devtools-sql-result--fontify-sql (sql)
  "Return SQL highlighted as in `sql-mode'.
The faces are `font-lock-face' properties, which Org's font-lock in
the result buffer leaves alone."
  (with-temp-buffer
    (insert sql)
    (delay-mode-hooks (sql-mode))
    (sql-set-product 'postgres)
    (font-lock-ensure)
    (let ((position (point-min)))
      (while (< position (point-max))
        (let ((next (next-single-property-change position 'face nil (point-max))))
          (when-let* ((face (get-text-property position 'face)))
            (put-text-property position next 'font-lock-face face))
          (setq position next))))
    (remove-list-of-text-properties (point-min) (point-max) '(face))
    (buffer-string)))

(defun devtools-sql-result--location-label (location)
  "Return \"FILE:LINE\" for LOCATION, or nil."
  (when location
    (format "%s:%d" (file-name-nondirectory (plist-get location :file))
            (plist-get location :line))))

(defun devtools-sql-result--insert-query ()
  "Insert the query of this result at point, whole or as its first line.
RET on it goes to the query in its file."
  (when-let* ((sql (plist-get devtools-sql-result--info :sql)))
    (let ((sql (string-trim sql))
          (label (devtools-sql-result--location-label
                  (plist-get devtools-sql-result--info :location)))
          (start (point)))
      (if devtools-sql-result--query-expanded
          ;; Indented, so Org does not read its lines as headings or tables.
          (insert (propertize (concat "▾ " (or label "query")) 'font-lock-face 'shadow) "\n"
                  (replace-regexp-in-string "^" "  " (devtools-sql-result--fontify-sql sql))
                  "\n")
        (let* ((lines (split-string sql "\n"))
               (first (string-trim (car lines)))
               (long (> (length first) devtools-sql-result--query-width)))
          (insert (propertize "▸ " 'font-lock-face 'shadow)
                  (devtools-sql-result--fontify-sql
                   (if long (substring first 0 devtools-sql-result--query-width) first))
                  (if (or long (cdr lines)) (propertize "…" 'font-lock-face 'shadow) "")
                  (if label (concat "   " (propertize label 'font-lock-face 'shadow)) "")
                  "\n")))
      (put-text-property start (point) 'devtools-sql-result-query t)
      ;; An overlay: Org's font-lock removes `keymap' text properties.
      (let ((overlay (make-overlay start (point))))
        (overlay-put overlay 'devtools-sql-result-query-overlay t)
        (overlay-put overlay 'keymap devtools-sql-result-query-map)
        (overlay-put overlay 'help-echo "RET: go to the query in its file"))
      (insert "\n"))))

(defun devtools-sql-result--goto-first-row (&optional result)
  "Move to the first row of RESULT's table, RESULT a result's number.
Without RESULT, of the first table: point then stays near the top,
where the results start, rather than past them all.  A table without
rows leaves point on its header.  Without a table, move to RESULT's
start, or to the top of the buffer."
  (cond
   ((if result
        (devtools-sql-result--goto-table result)
      (devtools-sql-result--goto-first-table))
    (let ((table (point)))
      (forward-line 2)
      (if (and (org-at-table-p) (not (org-at-table-hline-p)))
          (org-table-goto-column 1)
        (goto-char table))))
   ((and result (devtools-sql-result--bounds result))
    (goto-char (car (devtools-sql-result--bounds result))))
   (t (goto-char (point-min)))))

(defun devtools-sql-result-toggle-query ()
  "Show the whole query of this result, or only its first line."
  (interactive)
  (unless (plist-get devtools-sql-result--info :sql)
    (user-error "No query to show"))
  (setq devtools-sql-result--query-expanded (not devtools-sql-result--query-expanded))
  (let ((inhibit-read-only t))
    (save-excursion
      (remove-overlays (point-min) (point-max) 'devtools-sql-result-query-overlay t)
      (when (get-text-property (point-min) 'devtools-sql-result-query)
        ;; The query, then the blank line after it.
        (delete-region (point-min)
                       (min (point-max)
                            (1+ (next-single-property-change
                                 (point-min) 'devtools-sql-result-query nil (point-max))))))
      (goto-char (point-min))
      (devtools-sql-result--insert-query)))
  (set-buffer-modified-p nil))

(defun devtools-sql-result-visit-query ()
  "Go to the query of this result in its file."
  (interactive)
  (let* ((location (plist-get devtools-sql-result--info :location))
         (marker (plist-get location :marker)))
    (cond
     ;; The file is open: the marker follows the edits made since.
     ((and (markerp marker) (marker-buffer marker))
      (pop-to-buffer (marker-buffer marker))
      (goto-char marker))
     (location
      (pop-to-buffer (find-file-noselect (plist-get location :file)))
      (goto-char (point-min))
      (forward-line (1- (plist-get location :line))))
     (t (user-error "This query was not run from a file")))
    (pulse-momentary-highlight-one-line (point))))

;;; Cells

(defun devtools-sql-result--cell ()
  "Return the (ROW . COLUMN) of the cell at point."
  (unless (and (org-at-table-p) (not (org-at-table-hline-p)))
    (user-error "Point is not on a table row"))
  ;; Past the last `|' Org reports one column too many, so clamp it.
  (cons (org-table-current-dline)
        (min (length (devtools-sql-result--row-fields))
             (max 1 (org-table-current-column)))))

(defun devtools-sql-result--row-fields ()
  "Return the cell values of the table line at point."
  (mapcar #'string-trim
          (butlast (cdr (split-string
                         (buffer-substring-no-properties
                          (line-beginning-position) (line-end-position))
                         "|")))))

(defun devtools-sql-result--copy-fields ()
  "Return the cell values of the line at point, as they should be copied."
  (mapcar (lambda (value)
            (if (equal value "[NULL]") devtools-sql-result-copy-null-as value))
          (devtools-sql-result--row-fields)))

;;; Results and tables

(defun devtools-sql-result--at (&optional position)
  "Return the number of the result at POSITION (default point), from 1.
Nil on the query above the results, or in a buffer showing no result."
  (let ((position (or position (point))))
    (or (get-text-property position 'devtools-sql-result)
        ;; The end of the buffer belongs to the last result.
        (and (= position (point-max)) (> position (point-min))
             (get-text-property (1- position) 'devtools-sql-result)))))

(defun devtools-sql-result--bounds (result)
  "Return (START . END) of RESULT, a result's number, or nil."
  (save-excursion
    (goto-char (point-min))
    (when-let* ((match (text-property-search-forward 'devtools-sql-result result #'eq)))
      (cons (prop-match-beginning match) (prop-match-end match)))))

(defun devtools-sql-result--goto-first-table ()
  "Move to the first line of the buffer's first table; return nil if none."
  (let ((start (point)))
    (goto-char (point-min))
    (if (re-search-forward "^|" nil t)
        (progn (forward-line 0) t)
      (goto-char start)
      nil)))

(defun devtools-sql-result--goto-table (&optional result)
  "Move to the first line of a result table; return nil if there is none.
That is the table of RESULT, a result's number; without RESULT, the
table at point, else the table of the result at point, else, on the
query, the first table.  Point does not move when there is none."
  (let ((at (and (not result) (not (org-at-table-p)) (devtools-sql-result--at))))
    (cond
     ((and (not result) (org-at-table-p))
      (goto-char (org-table-begin))
      t)
     ((or result at)
      (when-let* ((bounds (devtools-sql-result--bounds (or result at)))
                  (table (save-excursion
                           (goto-char (car bounds))
                           (and (re-search-forward "^|" (cdr bounds) t)
                                (match-beginning 0)))))
        (goto-char table)
        t))
     (t (devtools-sql-result--goto-first-table)))))

(defun devtools-sql-result--current-result ()
  "Return the number of the result the table keys work on.
That is the result at point; on the query, the first one with a table."
  (or (devtools-sql-result--at)
      (car (car devtools-sql-result--table-sizes))))

(defun devtools-sql-result--each-row (function &optional result)
  "Call FUNCTION with the row number, with point on each table row in turn.
The rows are those of RESULT's table, RESULT a result's number, or of
the table `devtools-sql-result--goto-table' finds without it."
  (save-excursion
    (when (devtools-sql-result--goto-table result)
      (let ((row 0))
        (while (org-at-table-p)
          (unless (org-at-table-hline-p)
            (setq row (1+ row))
            (save-excursion (funcall function row)))
          (forward-line 1))))))

(defun devtools-sql-result--measure-tables ()
  "Return the size of each table in the buffer, as (RESULT ROWS . COLUMNS).
The header row is not counted."
  (save-excursion
    (goto-char (point-min))
    (let (sizes)
      (while (re-search-forward "^|" nil t)
        (forward-line 0)
        (let ((result (devtools-sql-result--at))
              (columns (length (devtools-sql-result--row-fields)))
              (lines 0))
          (while (org-at-table-p)
            (unless (org-at-table-hline-p)
              (setq lines (1+ lines)))
            (forward-line 1))
          (push (cons result (cons (max 0 (1- lines)) columns)) sizes)))
      (nreverse sizes))))

(defun devtools-sql-result--track-point ()
  "Point the header line at the result at point and its table."
  (setq devtools-sql-result--current (devtools-sql-result--current-result)
        devtools-sql-result--table-size
        (cdr (assq devtools-sql-result--current devtools-sql-result--table-sizes)))
  ;; Keeps the marked-cell count current after every command.
  (force-mode-line-update))

(defun devtools-sql-result--table-marks (&optional result)
  "Return the marked cells of RESULT's table as (ROW . COLUMN) pairs.
RESULT is a result's number, by default the one the table keys work on."
  (let ((result (or result (devtools-sql-result--current-result))))
    (mapcar #'cdr (seq-filter (lambda (mark) (eql (car mark) result))
                              devtools-sql-result--marks))))

(defun devtools-sql-result--result-count ()
  "Return the number of results this buffer shows."
  (if (eq (plist-get devtools-sql-result--info :state) 'done)
      (or (plist-get devtools-sql-result--info :statements) 0)
    0))

(defun devtools-sql-result-next-result (&optional count)
  "Move to the next result, or COUNT results on.
Point goes to the first row of its table, or to its heading when it has
none.  From the query, the first result is the next one."
  (interactive "p")
  (let* ((count (or count 1))
         (target (+ (or (devtools-sql-result--at) 0) count))
         (bounds (and (<= 1 target (devtools-sql-result--result-count))
                      (devtools-sql-result--bounds target))))
    (unless bounds
      (user-error "No more results"))
    (devtools-sql-result--goto-first-row target)
    ;; Show the heading too, when it is out of sight.
    (when (and (eq (window-buffer) (current-buffer))
               (not (pos-visible-in-window-p (car bounds))))
      (set-window-start nil (car bounds)))))

(defun devtools-sql-result-previous-result (&optional count)
  "Move to the previous result, or COUNT results back.
See `devtools-sql-result-next-result'."
  (interactive "p")
  (devtools-sql-result-next-result (- (or count 1))))

;;; Marking

(defun devtools-sql-result--mark-column (row column)
  "Mark the cell at ROW and COLUMN.  Point must be on that row's line."
  (let ((mark (cons (devtools-sql-result--at) (cons row column))))
    (unless (member mark devtools-sql-result--marks)
      (push mark devtools-sql-result--marks)
      (org-table-goto-column column)
      (let ((overlay (make-overlay (1- (point))
                                   (progn (skip-chars-forward "^|\n") (point)))))
        (overlay-put overlay 'face
                     (if (equal (string-trim (buffer-substring-no-properties
                                              (overlay-start overlay)
                                              (overlay-end overlay)))
                                "[NULL]")
                         'devtools-sql-result-null-marked
                       'highlight))
        ;; Above the overlay that colours unmarked NULL cells.
        (overlay-put overlay 'priority 1)
        (overlay-put overlay 'devtools-sql-result-marked t)
        (overlay-put overlay 'devtools-sql-result-mark mark)))))

(defun devtools-sql-result--unmark (mark)
  "Remove MARK, a (RESULT ROW . COLUMN) of `devtools-sql-result--marks'."
  (let ((stored (car (member mark devtools-sql-result--marks))))
    (remove-overlays (point-min) (point-max) 'devtools-sql-result-mark stored)
    (setq devtools-sql-result--marks (delq stored devtools-sql-result--marks))))

(defun devtools-sql-result--refresh-indicators ()
  "Highlight the headers and flag the rows that have marked cells.
Each table gets its own, from its own marks."
  (remove-overlays (point-min) (point-max) 'devtools-sql-result-indicator t)
  (dolist (result (delete-dups (mapcar #'car devtools-sql-result--marks)))
    (let* ((marks (devtools-sql-result--table-marks result))
           (rows (delete-dups (mapcar #'car marks)))
           (columns (delete-dups (mapcar #'cdr marks))))
      (devtools-sql-result--each-row
       (lambda (row)
         (when (= row 1)
           (save-excursion
             (dolist (column columns)
               (org-table-goto-column column)
               (let ((overlay (make-overlay
                               (1- (point))
                               (progn (skip-chars-forward "^|\n") (point)))))
                 (overlay-put overlay 'face 'devtools-sql-result-marked-header)
                 (overlay-put overlay 'devtools-sql-result-indicator t)))))
         (when (memq row rows)
           (let ((overlay (make-overlay (point) (1+ (point)))))
             (overlay-put overlay 'before-string
                          (propertize
                           " " 'display
                           `((margin left-margin)
                             ,(propertize "▌" 'face 'devtools-sql-result-marked-row))))
             (overlay-put overlay 'devtools-sql-result-indicator t))))
       result))))

(defun devtools-sql-result-mark ()
  "Toggle the mark on the cell at point, or mark the cells in the region.
With an active region, mark the block of cells between its two ends,
which must be in the same table."
  (interactive)
  (if (use-region-p)
      (let* ((start (save-excursion (goto-char (region-beginning)) (devtools-sql-result--cell)))
             (end (save-excursion (goto-char (region-end)) (devtools-sql-result--cell)))
             (first-column (min (cdr start) (cdr end)))
             (last-column (max (cdr start) (cdr end))))
        (unless (= (save-excursion (goto-char (region-beginning)) (org-table-begin))
                   (save-excursion (goto-char (region-end)) (org-table-begin)))
          (user-error "The region spans more than one table"))
        ;; Point is at one end of the region, so in its table.
        (devtools-sql-result--each-row
         (lambda (row)
           (when (<= (car start) row (car end))
             (dolist (column (number-sequence first-column last-column))
               (devtools-sql-result--mark-column row column)))))
        (deactivate-mark))
    (let* ((cell (devtools-sql-result--cell))
           (mark (cons (devtools-sql-result--at) cell)))
      (if (member mark devtools-sql-result--marks)
          (devtools-sql-result--unmark mark)
        (save-excursion (devtools-sql-result--mark-column (car cell) (cdr cell))))))
  (devtools-sql-result--refresh-indicators))

(defun devtools-sql-result-mark-whole-column ()
  "Mark every cell below the header in the column at point."
  (interactive)
  (let ((column (cdr (devtools-sql-result--cell))))
    (devtools-sql-result--each-row
     (lambda (row)
       (when (> row 1)
         (devtools-sql-result--mark-column row column)))))
  (devtools-sql-result--refresh-indicators))

(defun devtools-sql-result-unmark-all ()
  "Clear all marks."
  (interactive)
  (remove-overlays (point-min) (point-max) 'devtools-sql-result-marked t)
  (setq devtools-sql-result--marks nil)
  (devtools-sql-result--refresh-indicators))

;;; Copying

(defun devtools-sql-result-toggle-copy-null ()
  "Switch between copying NULL cells as nothing and as the text NULL."
  (interactive)
  (setq devtools-sql-result-copy-null-as
        (if (equal devtools-sql-result-copy-null-as "") "NULL" ""))
  (force-mode-line-update t)
  (message "NULL cells are copied as %s"
           (if (equal devtools-sql-result-copy-null-as "") "nothing" "NULL")))

(defun devtools-sql-result-toggle-copy-header ()
  "Switch between copying with and without the column names."
  (interactive)
  (setq devtools-sql-result-copy-header (not devtools-sql-result-copy-header))
  (force-mode-line-update t)
  (message "Column names are %s"
           (if devtools-sql-result-copy-header "copied too" "not copied")))

(defun devtools-sql-result--delimiter-name ()
  "Return the name of the current delimiter, or the delimiter itself."
  (or (car (rassoc devtools-sql-result-copy-delimiter devtools-sql-result-delimiters))
      devtools-sql-result-copy-delimiter))

(defun devtools-sql-result-set-copy-delimiter (delimiter)
  "Choose the DELIMITER put between copied cells.
Pick one of the named delimiters or type any other text to use as is."
  (interactive
   (list (completing-read
          (format "Delimiter (now %s): " (devtools-sql-result--delimiter-name))
          devtools-sql-result-delimiters)))
  (when (equal delimiter "")
    (user-error "The delimiter cannot be empty"))
  (setq devtools-sql-result-copy-delimiter
        (or (cdr (assoc delimiter devtools-sql-result-delimiters)) delimiter))
  (force-mode-line-update t)
  (message "Cells are separated by %s" (devtools-sql-result--delimiter-name)))

(defun devtools-sql-result--quote (value)
  "Return VALUE, quoted like a CSV field when it would break the row.
That is when it contains the delimiter or a newline, or starts with a
double quote.  Double quotes inside a quoted value are doubled."
  (if (or (string-search devtools-sql-result-copy-delimiter value)
          (string-search "\n" value)
          (string-prefix-p "\"" value))
      (concat "\"" (string-replace "\"" "\"\"" value) "\"")
    value))

(defun devtools-sql-result--kill-rows (columns rows &optional result)
  "Copy ROWS, a list of lists of cell values, as delimited lines.
With `devtools-sql-result-copy-header' set, start with the names of COLUMNS,
from the table of RESULT (a result's number) or the table at point."
  (when devtools-sql-result-copy-header
    (let ((names (save-excursion (devtools-sql-result--goto-table result)
                                 (devtools-sql-result--row-fields))))
      (push (mapcar (lambda (column) (nth (1- column) names)) columns) rows)))
  ;; A row of one cell has no delimiter to clash with, so it stays as is.
  (kill-new (mapconcat (lambda (row)
                         (if (cdr row)
                             (mapconcat #'devtools-sql-result--quote row
                                        devtools-sql-result-copy-delimiter)
                           (car row)))
                       rows "\n")))

(defun devtools-sql-result-copy ()
  "Copy the marked cells of the table at point, or the cell at point.
The cell at point when nothing is marked in that table.  On the query,
the table is the first one.  After an error, copy the error message."
  (interactive)
  (if (eq (plist-get devtools-sql-result--info :state) 'failed)
      (progn
        (kill-new (plist-get devtools-sql-result--info :error-text))
        (message "Copied the error message"))
    (let* ((result (devtools-sql-result--current-result))
           (marks (devtools-sql-result--table-marks result)))
      (if (null marks)
          (let* ((cell (devtools-sql-result--cell))
                 (value (nth (1- (cdr cell)) (devtools-sql-result--copy-fields))))
            (devtools-sql-result--kill-rows (list (cdr cell)) (list (list value)))
            (message "Copied: %s" value))
        (let ((all-columns (sort (delete-dups (mapcar #'cdr marks)) #'<))
              (lines nil))
          (devtools-sql-result--each-row
           (lambda (row)
             (let ((columns (sort (mapcar #'cdr (seq-filter
                                                 (lambda (cell) (= (car cell) row))
                                                 marks))
                                  #'<))
                   (fields (devtools-sql-result--copy-fields)))
               ;; With the header copied anyway, a marked header row is skipped.
               (when (and columns (not (and devtools-sql-result-copy-header (= row 1))))
                 (push (mapcar (lambda (column) (nth (1- column) fields)) columns)
                       lines))))
           result)
          (devtools-sql-result--kill-rows all-columns (nreverse lines) result)
          (message "Copied %d cells" (length marks)))))))

(defun devtools-sql-result-copy-row ()
  "Copy the row at point."
  (interactive)
  (devtools-sql-result--cell)
  (let ((fields (devtools-sql-result--copy-fields)))
    (devtools-sql-result--kill-rows (number-sequence 1 (length fields)) (list fields)))
  (message "Copied row"))

;;; Moving

(defun devtools-sql-result-next-row (&optional count)
  "Move down COUNT rows, staying in the same column."
  (interactive "p")
  (let ((column (max 1 (org-table-current-column)))
        (step (if (< (or count 1) 0) -1 1))
        (start (point)))
    (dotimes (_ (abs (or count 1)))
      (forward-line step)
      (while (and (org-at-table-p) (org-at-table-hline-p) (not (bobp)))
        (forward-line step)))
    (unless (and (org-at-table-p) (not (org-at-table-hline-p)))
      (goto-char start)
      (user-error "No more rows"))
    (org-table-goto-column column)))

(defun devtools-sql-result-previous-row (&optional count)
  "Move up COUNT rows, staying in the same column."
  (interactive "p")
  (devtools-sql-result-next-row (- (or count 1))))

(defun devtools-sql-result-next-column (&optional count)
  "Move right COUNT columns."
  (interactive "p")
  (let ((column (+ (cdr (devtools-sql-result--cell)) (or count 1))))
    (unless (<= 1 column (length (devtools-sql-result--row-fields)))
      (user-error "No more columns"))
    (org-table-goto-column column)))

(defun devtools-sql-result-previous-column (&optional count)
  "Move left COUNT columns."
  (interactive "p")
  (devtools-sql-result-next-column (- (or count 1))))

(defun devtools-sql-result--strip-sql (sql)
  "Return SQL without its comments, string literals and quoted names.
What remains is keywords and plain names, safe to look for words in."
  (with-temp-buffer
    (insert sql)
    (goto-char (point-min))
    (let (parts)
      (while (not (eobp))
        (let ((start (point)))
          (skip-chars-forward "^-/$'\"")
          (push (buffer-substring start (point)) parts))
        (cond
         ((eobp))
         ((looking-at "--")
          (forward-line 1)
          (push "\n" parts))
         ((looking-at "/\\*")
          (goto-char (or (search-forward "*/" nil t) (point-max)))
          (push " " parts))
         ((looking-at "\\$[A-Za-z_0-9]*\\$")
          (let ((tag (match-string 0)))
            (goto-char (match-end 0))
            (goto-char (or (search-forward tag nil t) (point-max))))
          (push " x " parts))
         ((looking-at "['\"]")
          ;; A doubled quote inside is part of the literal or name.
          (let ((quote (char-after)) done)
            (forward-char 1)
            (while (and (not done) (not (eobp)))
              (cond ((not (eq (char-after) quote)) (forward-char 1))
                    ((eq (char-after (1+ (point))) quote) (forward-char 2))
                    (t (forward-char 1) (setq done t)))))
          (push " x " parts))
         (t
          (push (char-to-string (char-after)) parts)
          (forward-char 1))))
      (apply #'concat (nreverse parts)))))

(defun devtools-sql-read-only-query-p (sql)
  "Return non-nil if every statement of SQL only reads.
Each must start with SELECT, WITH, SHOW, EXPLAIN, VALUES or TABLE and
hold no write: a data-changing WITH, SELECT INTO, EXPLAIN ANALYZE or
SELECT FOR UPDATE make it a write.  When unsure, it is not a read."
  (let ((statements (seq-remove #'string-blank-p
                                (split-string (devtools-sql-result--strip-sql (or sql "")) ";"))))
    (and statements
         (seq-every-p
          (lambda (statement)
            (let ((words (split-string (downcase statement) "[^a-z_0-9]+" t)))
              (and (member (car words) '("select" "with" "show" "explain" "values" "table"))
                   (not (seq-intersection (cdr words)
                                          '("insert" "update" "delete" "merge" "into"
                                            "truncate" "analyze" "analyse"))))))
          statements))))

(defun devtools-sql-result-rerun ()
  "Run the query of this result buffer again.
`devtools-sql-result-allow-rerun' says which queries it runs.  On a
writable production connection, a write asks first, see
`devtools-sql-confirm-production-writes'."
  (interactive)
  (devtools-sql-result--check-rerun)
  (funcall devtools-sql-result--rerun-function))

(defun devtools-sql-result--check-rerun (&optional more)
  "Signal an error unless the query of this buffer may run again.
`devtools-sql-result-allow-rerun' says which queries may.  MORE
non-nil means it would run to fetch more rows, which the messages say."
  (cond
   ((null devtools-sql-result-allow-rerun)
    (user-error "%s from the result buffer is off; see `devtools-sql-result-allow-rerun'"
                (if more "Fetching more rows runs the query again, and running again" "Running again")))
   ((null devtools-sql-result--rerun-function)
    (user-error "No query to run again"))
   ((and (eq devtools-sql-result-allow-rerun 'reads)
         (not (devtools-sql-read-only-query-p (plist-get devtools-sql-result--info :sql))))
    (if more
        (user-error "Not fetching more rows: that runs the query again, and it may change data; run it from its file with a larger `devtools-sql-result-max-rows' instead")
      (user-error "Not running again: the query may change data; run it from its file instead")))))

(defun devtools-sql-result--saved-at-point ()
  "Return the number the result at point is kept as, or nil.
With several, the result the header line is about."
  (let* ((results (plist-get devtools-sql-result--info :results))
         (index (if (length< results 2) 1 devtools-sql-result--current)))
    (and index (plist-get (nth (1- index) results) :saved))))

(defun devtools-sql-result-toggle-pin ()
  "Pin the result at point, kept until deleted, or unpin it.
See `devtools-saved-toggle-pin'."
  (interactive)
  (devtools-saved-toggle-pin 'result (plist-get devtools-sql-result--info :profile)
                             (or (devtools-sql-result--saved-at-point)
                                 (user-error "This result is not kept"))))

;;; Fetching more rows

(defun devtools-sql-result--all-rows-p ()
  "Return non-nil if every result of this buffer shows all its rows."
  (seq-every-p (lambda (set)
                 (>= (length (plist-get set :rows)) (or (plist-get set :totalRows) 0)))
               (plist-get devtools-sql-result--info :results)))

(defun devtools-sql-result--place ()
  "Return where point is, for `devtools-sql-result--goto-place'.
That is (RESULT ROW . COLUMN) on a table row, as for the marks, (RESULT)
elsewhere in a result, and nil on the query."
  (when-let* ((result (devtools-sql-result--at)))
    (cons result (and (org-at-table-p) (not (org-at-table-hline-p))
                      (devtools-sql-result--cell)))))

(defun devtools-sql-result--goto-place (place)
  "Move to PLACE, from `devtools-sql-result--place', or as near as it gets.
Past the last row or column of the table, that is the last one; in a
result that is gone, the first row of the first table."
  (pcase-let ((`(,result ,row . ,column) place))
    (cond
     ((null place) (goto-char (point-min)))
     ((not (devtools-sql-result--bounds result))
      (devtools-sql-result--goto-first-row))
     ((and row (devtools-sql-result--goto-table result))
      (let ((line 0)
            (last (point)))
        (while (and (org-at-table-p) (< line row))
          (unless (org-at-table-hline-p)
            (setq line (1+ line)
                  last (point)))
          (forward-line 1))
        (goto-char last)
        (org-table-goto-column (min column (length (devtools-sql-result--row-fields))))))
     (t (goto-char (car (devtools-sql-result--bounds result)))))))

(defun devtools-sql-result--report-more (marks)
  "Say what fetching more rows brought; MARKS marked cells were cleared."
  (message "%s%s"
           (if (devtools-sql-result--all-rows-p)
               "All rows fetched"
             (format "Up to %d rows of each result fetched"
                     (or (plist-get devtools-sql-result--info :max-rows)
                         devtools-sql-result-max-rows)))
           (if (> marks 0)
               (format "; %d marked cell%s cleared" marks (if (= marks 1) "" "s"))
             "")))

(defun devtools-sql-result-fetch-more (&optional count)
  "Show more rows of the results that show only their first rows.
Each result may show `devtools-sql-result-max-rows' rows more, or COUNT
times as many with a prefix argument.  The server holds no cursor, so
the query runs again, on the same session or pool, when
\\<devtools-sql-result-mode-map>\\[devtools-sql-result-rerun] could run it (see `devtools-sql-result-allow-rerun'), as DBeaver
does: only the rows after those shown are sent, and added to them.
\\[devtools-sql-result-rerun] keeps the larger limit; a run from the file starts again from
`devtools-sql-result-max-rows'.  Point stays on the same cell, or as
near as it gets; the marks are cleared, as the rows may come back in
another order."
  (interactive "p")
  (let ((count (or count 1))
        (info devtools-sql-result--info)
        (buffer (current-buffer)))
    (unless (> count 0)
      (user-error "The number of batches to fetch must be positive"))
    (pcase (plist-get info :state)
      ('done)
      ('running (user-error "The query is still running"))
      (_ (user-error "No rows to fetch")))
    (if (devtools-sql-result--all-rows-p)
        (message "All rows are shown already")
      (devtools-sql-result--check-rerun t)
      (let* ((window (get-buffer-window buffer))
             (more (list :place (devtools-sql-result--place)
                         :line (if window
                                   (count-lines (window-start window) (line-beginning-position))
                                 0)
                         :marks (length devtools-sql-result--marks))))
        ;; Each result showing fewer rows than the limit shows them all,
        ;; so the next ones of every result start past the limit.
        (let ((limit (or (plist-get info :max-rows) devtools-sql-result-max-rows)))
          (funcall devtools-sql-result--rerun-function
                   (+ limit (* count devtools-sql-result-max-rows))
                   limit))
        ;; The run started a new plist; its result goes back to this place.
        (with-current-buffer buffer
          (setq devtools-sql-result--info
                (plist-put devtools-sql-result--info :more more)))))))

(defun devtools-sql-result-join-rows (shown next)
  "Return the results SHOWN with the rows of NEXT added to theirs.
NEXT are the same statements' results with only the rows after those
shown (see `devtools-sql-result-fetch-more'); their row counts and
command tags are kept.  Nil if they do not line up, statement for
statement and column for column, as when the query or the data changed."
  (let ((names (lambda (set) (mapcar (lambda (column) (plist-get column :name))
                                     (plist-get set :columns)))))
    (when (and (length= shown (length next))
               (seq-every-p #'identity
                            (cl-mapcar (lambda (old new) (equal (funcall names old) (funcall names new)))
                                       shown next)))
      (cl-mapcar (lambda (old new)
                   (if (plist-get new :columns)
                       (plist-put (copy-sequence new) :rows
                                  (vconcat (plist-get old :rows) (plist-get new :rows)))
                     new))
                 shown next))))

(defun devtools-sql-result-quit ()
  "Close the window of this result buffer; kill a temporary one.
A temporary result buffer (see `devtools-sql-result--temporary') is
killed with its window: no later run from the file would show in it."
  (interactive)
  (quit-window devtools-sql-result--temporary))

(defun devtools-sql-result--quit-description ()
  "Menu label of \\<devtools-sql-result-mode-map>\\[devtools-sql-result-quit]: it kills a temporary buffer."
  (if devtools-sql-result--temporary "Kill this temporary buffer" "Close window"))

(defun devtools-sql-result-cancel ()
  "Cancel the query this result buffer is waiting for.
It fails with Postgres' error, which the buffer then shows; a session
in a transaction is left with a failed one, to roll back."
  (interactive)
  (unless (and (eq (plist-get devtools-sql-result--info :state) 'running)
               devtools-sql-result--cancel-function
               (funcall devtools-sql-result--cancel-function))
    (user-error "No query is running for this result"))
  (message "Cancelling the query..."))

;;; Menu

(defun devtools-sql-result--copy-null-description ()
  "Menu label showing how NULL cells are copied."
  (concat "Copy NULL as "
          (propertize (if (equal devtools-sql-result-copy-null-as "") "nothing" "NULL")
                      'face 'transient-value)))

(defun devtools-sql-result--copy-header-description ()
  "Menu label showing whether column names are copied."
  (concat "Copy column names "
          (propertize (if devtools-sql-result-copy-header "yes" "no")
                      'face 'transient-value)))

(defun devtools-sql-result--delimiter-description ()
  "Menu label showing the copy delimiter."
  (concat "Delimiter "
          (propertize (devtools-sql-result--delimiter-name) 'face 'transient-value)))

;;;###autoload (autoload 'devtools-sql-result-dispatch "devtools-sql-result" nil t)
(defun devtools-sql-result--no-table-p ()
  "Return non-nil if this result buffer has no table to move in, mark or copy.
That is while the query runs, after an error, or when its result is a
command tag such as UPDATE 3.  The menu shows the table commands faded
then."
  (not (and devtools-sql-result-mode
            (> (or (cdr devtools-sql-result--table-size) 0) 0))))

(defun devtools-sql-result--nothing-to-copy-p ()
  "Return non-nil if \\[devtools-sql-result-copy] has nothing to copy.
After an error it copies the error message."
  (and (devtools-sql-result--no-table-p)
       (not (eq (plist-get devtools-sql-result--info :state) 'failed))))

(defun devtools-sql-result--not-running-p ()
  "Return non-nil if this result's query is not running, so nothing to cancel."
  (not (eq (plist-get devtools-sql-result--info :state) 'running)))

(defun devtools-sql-result--single-result-p ()
  "Return non-nil if there are not several results to move between."
  (not (and devtools-sql-result-mode
            (length> (plist-get devtools-sql-result--info :results) 1))))

(defun devtools-sql-result--all-rows-shown-p ()
  "Return non-nil if there are no more rows to fetch.
That is while the query runs, after an error, or when every result
shows all its rows."
  (or (not devtools-sql-result-mode)
      (not (eq (plist-get devtools-sql-result--info :state) 'done))
      (devtools-sql-result--all-rows-p)))

(transient-define-prefix devtools-sql-result-dispatch ()
  "Show the commands of a SQL result buffer.
Those that would not work now are faded and do nothing."
  [["Move"
    ("n" "Next row" devtools-sql-result-next-row
     :inapt-if devtools-sql-result--no-table-p)
    ("p" "Previous row" devtools-sql-result-previous-row
     :inapt-if devtools-sql-result--no-table-p)
    ("f" "Next column" devtools-sql-result-next-column
     :inapt-if devtools-sql-result--no-table-p)
    ("b" "Previous column" devtools-sql-result-previous-column
     :inapt-if devtools-sql-result--no-table-p)
    ("M-n" "Next result" devtools-sql-result-next-result
     :inapt-if devtools-sql-result--single-result-p)
    ("M-p" "Previous result" devtools-sql-result-previous-result
     :inapt-if devtools-sql-result--single-result-p)]
   ["Mark"
    ("m" "Cell (or region block)" devtools-sql-result-mark
     :inapt-if devtools-sql-result--no-table-p)
    ("C" "Column" devtools-sql-result-mark-whole-column
     :inapt-if devtools-sql-result--no-table-p)
    ("U" "Clear all" devtools-sql-result-unmark-all
     :inapt-if devtools-sql-result--no-table-p)]
   ["Copy"
    ("w" "Marked cells, the cell, or the error" devtools-sql-result-copy
     :inapt-if devtools-sql-result--nothing-to-copy-p)
    ("W" "Row" devtools-sql-result-copy-row
     :inapt-if devtools-sql-result--no-table-p)
    ("e" "Export to a file" devtools-sql-export-result
     :inapt-if devtools-sql-result--no-table-p)]]
  [["Copy options"
    ("N" devtools-sql-result-toggle-copy-null
     :description devtools-sql-result--copy-null-description :transient t)
    ("H" devtools-sql-result-toggle-copy-header
     :description devtools-sql-result--copy-header-description :transient t)
    ("D" devtools-sql-result-set-copy-delimiter
     :description devtools-sql-result--delimiter-description)]
   ["Query"
    ("TAB" "Show or hide the query" devtools-sql-result-toggle-query)
    ("RET" "Go to the query in its file" devtools-sql-result-visit-query)
    ("g" "Run again" devtools-sql-result-rerun
     :if (lambda () devtools-sql-result-allow-rerun))
    ("M" "Fetch more rows (runs again)" devtools-sql-result-fetch-more
     :if (lambda () devtools-sql-result-allow-rerun)
     :inapt-if devtools-sql-result--all-rows-shown-p)
    ("k" "Cancel the running query" devtools-sql-result-cancel
     :inapt-if devtools-sql-result--not-running-p)
    ("t" "Pin or unpin the result, kept until deleted" devtools-sql-result-toggle-pin
     :if devtools-sql-result--saved-at-point)
    ("q" devtools-sql-result-quit :description devtools-sql-result--quit-description)]])

;;; Mode

(autoload 'devtools-sql-export-result "devtools-sql-export" nil t)

(defvar-keymap devtools-sql-result-mode-map
  "?" #'devtools-sql-result-dispatch
  "TAB" #'devtools-sql-result-toggle-query
  ;; Org binds <tab> too, which would win over TAB.
  "<tab>" #'devtools-sql-result-toggle-query
  "n" #'devtools-sql-result-next-row
  "p" #'devtools-sql-result-previous-row
  "f" #'devtools-sql-result-next-column
  "b" #'devtools-sql-result-previous-column
  "M-n" #'devtools-sql-result-next-result
  "M-p" #'devtools-sql-result-previous-result
  "m" #'devtools-sql-result-mark
  "C" #'devtools-sql-result-mark-whole-column
  "U" #'devtools-sql-result-unmark-all
  "w" #'devtools-sql-result-copy
  "W" #'devtools-sql-result-copy-row
  "e" #'devtools-sql-export-result
  "N" #'devtools-sql-result-toggle-copy-null
  "H" #'devtools-sql-result-toggle-copy-header
  "D" #'devtools-sql-result-set-copy-delimiter
  "g" #'devtools-sql-result-rerun
  "M" #'devtools-sql-result-fetch-more
  "k" #'devtools-sql-result-cancel
  "t" #'devtools-sql-result-toggle-pin
  "q" #'devtools-sql-result-quit)

(define-minor-mode devtools-sql-result-mode
  "Move through, mark and copy cells of a SQL result table."
  :lighter " SQLResult"
  :keymap devtools-sql-result-mode-map
  (if devtools-sql-result-mode
      (progn
        (setq devtools-sql-result--marks nil
              devtools-sql-result--table-sizes (devtools-sql-result--measure-tables))
        (devtools-sql-result--track-point)
        ;; One margin column, for the flag on rows that have marked cells.
        (setq-local left-margin-width 1)
        (dolist (window (get-buffer-window-list nil nil t))
          (set-window-buffer window (current-buffer)))
        ;; Keeps the header line on the result at point.
        (add-hook 'post-command-hook #'devtools-sql-result--track-point nil t))
    (remove-hook 'post-command-hook #'devtools-sql-result--track-point t)))

(defvar-keymap devtools-sql-result-running-mode-map
  "?" #'devtools-sql-result-dispatch
  "k" #'devtools-sql-result-cancel)

;; `devtools-sql-result-mode' is off until the result arrives, as its
;; keys need the table.
(define-minor-mode devtools-sql-result-running-mode
  "Keys of a result buffer while its query runs, to cancel it."
  :keymap devtools-sql-result-running-mode-map)

(provide 'devtools-sql-result)
;;; devtools-sql-result.el ends here
