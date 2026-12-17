;;; devtools-sql-result.el --- Buffer for SQL query results  -*- lexical-binding: t; -*-

;;; Commentary:

;; Shows a query result as an aligned Org table in a read-only buffer,
;; one per environment/connection, with keys to move by cell and to
;; mark and copy cells.  A query of several statements shows every
;; statement's result in turn, each under a heading line with its
;; position and its row count (`2/3  12 rows'), or its command tag when
;; it returns no rows (`3/3  UPDATE 3'), then the statement that gave
;; it: its table, or nothing more.  A region of several queries (see
;; `devtools-sql-run') shows each query's results under that query, one
;; after the other, as it runs them.  The table keys work on the table
;; at point; point starts in the first table.
;;
;; Under each query, a line lists the tables it uses and another its
;; conditions (WHERE, HAVING, the ON of joins), see devtools-sql-parse.el;
;; `devtools-sql-result-show-queries', `-show-tables' and
;; `-show-conditions' turn them off, and v q, v t and v c in the buffer.
;;
;; The header line has the rows, the time taken and when the query
;; ran (`ran 14:32:05'); while it runs, the seconds since, counting
;; (`running... 3s').  For a run of several queries, those of the one
;; at point.
;;
;; A run may ask for a temporary result buffer of its own (C-u C-u
;; C-c C-c), which later runs from its file leave alone.  Its window is
;; selected as the run starts; q (or killing it) closes the window and
;; selects the one that was selected before.
;;
;;   n/p  down/up one row        f/b  right/left one column
;;   M-n/M-p  next/previous result
;;   m    toggle mark on cell (with a region, mark the block)
;;   C    mark the column        U    clear all marks
;;   w    copy the table's marked cells (or the cell at point; after an
;;        error, the error)
;;   W    copy the row           N    copy NULL as nothing / NULL
;;   H    copy column names too  D    choose the delimiter
;;   TAB  show or hide the whole query (the one at point, or above)
;;   RET  on a query: go to it in its file
;;   v q, v t, v c  show or hide the queries above results, their
;;        tables, their conditions
;;   g    run the query again (see `devtools-sql-result-allow-rerun')
;;   q    close the window; kill a temporary result buffer, one a
;;        C-u C-u C-c C-c in the query file opened for its run
;;   t    pin the result, kept until deleted (devtools-saved.el)
;;   M    fetch more rows: run the query again with a larger row limit
;;   k    cancel the query while it runs (k and ? work before the result)
;;   e    export the result at point (on the query, the last one with
;;        rows) to a CSV or SQL file (devtools-sql-export.el)
;;   R    copy UPDATEs setting the table's rows (those of the region; the
;;        marked columns only) back to the values shown
;;        (devtools-sql-restore.el)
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
(require 'devtools-header-time)
(require 'devtools-sql-parse)

(defcustom devtools-sql-result-max-rows 1000
  "Maximum number of rows shown for each result in a result buffer.
\\<devtools-sql-result-mode-map>\\[devtools-sql-result-fetch-more] in a result buffer shows that many more."
  :type 'natnum
  :group 'devtools)

(defcustom devtools-sql-result-limit-query t
  "Non-nil means a query stops once it has the rows a result buffer shows.
A query of one SELECT then runs on the server as
`select * from (QUERY) limit N', N one more than the rows shown,
which Postgres stops early, rather than reading every row of it to
count them: its result says \"first 1000 rows, more to fetch\".
\\<devtools-sql-result-mode-map>\\[devtools-sql-result-fetch-more] fetches the next ones the same way, with an OFFSET, and
\\[devtools-sql-result-count-rows] counts them all.  Several statements, writes, SHOW and
queries locking rows (FOR UPDATE...) run whole whichever this is.  Nil
means every query reads all its rows, to say how many there are."
  :type 'boolean
  :group 'devtools)

(defcustom devtools-sql-result-query-expanded nil
  "Non-nil means result buffers show their whole query at first.
Otherwise they show its first line; \\<devtools-sql-result-mode-map>\\[devtools-sql-result-toggle-query] shows or hides the rest."
  :type 'boolean
  :group 'devtools)

(defcustom devtools-sql-result-show-queries t
  "Non-nil means each result of several shows the statement that gave it.
In a run of several statements, under each result's heading; the query
at the top of the buffer is the whole run.  The queries of a region of
several queries (see `devtools-sql-run') always show, as the headings
of their results.
\\<devtools-sql-result-mode-map>\\[devtools-sql-result-toggle-show-queries] switches it in a result buffer."
  :type 'boolean
  :group 'devtools)
(put 'devtools-sql-result-show-queries 'permanent-local t)

(defcustom devtools-sql-result-show-tables t
  "Non-nil means a line under each query lists the tables it uses.
That is the tables after FROM, JOIN, UPDATE, INSERT INTO, DELETE FROM,
MERGE, as `devtools-sql-parse-tables' finds them: a schema stays, an
alias goes.  It shows under the query of each result, the statement of
a result of several when `devtools-sql-result-show-queries' is on.
\\<devtools-sql-result-mode-map>\\[devtools-sql-result-toggle-show-tables] switches it in a result buffer."
  :type 'boolean
  :group 'devtools)
(put 'devtools-sql-result-show-tables 'permanent-local t)

(defcustom devtools-sql-result-show-conditions t
  "Non-nil means a line under each query shows its conditions.
That is its WHERE and HAVING clauses and the ON conditions of its joins,
as `devtools-sql-parse-conditions' finds them, on one line.  It shows
where the line of `devtools-sql-result-show-tables' does.
\\<devtools-sql-result-mode-map>\\[devtools-sql-result-toggle-show-conditions] switches it in a result buffer."
  :type 'boolean
  :group 'devtools)
(put 'devtools-sql-result-show-conditions 'permanent-local t)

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
:started (when the query was sent to devtools-server, a float time,
  after its parameters and calls were resolved: what the history
  records, and where :elapsed starts)
:max-rows (the most rows of each result the run asked for)
:timeout (the run's timeout in milliseconds, nil for none)
:statements :shown-rows :total-rows (of the last result)
:results (every statement's result set, a list, as the server sent them,
  with :saved, its number among the result sets kept, see devtools-saved.el)
:result (the last result set with rows, one of :results)
:error (the server's error plist, once the run failed)
:parts (the statements of a query of several, each a plist (:sql
  :location), shown above their results when as many as the results)
:more (for a run of `devtools-sql-result-fetch-more': where point was).

A run of several queries (see `devtools-sql-run') has :units instead,
a list of plists, one per query, in order, with the keys above that
describe one run (:sql :location :connection :file-connection :target
:tx :started :elapsed :max-rows :timeout :error :parts), :results (its result
sets, each with :unit, the query's number from 1, and :statement, its
own) and :state (`waiting', `running', `done', `failed' or `skipped',
not run because an earlier one failed); then :results is every query's
result sets, in order, and :connection the query file's own datasource.")
(put 'devtools-sql-result--info 'permanent-local t)

(defvar-local devtools-sql-result--temporary nil
  "Non-nil in a temporary result buffer, one a run asked for.
Later runs from the query file never reuse it, see
`devtools-temporary-buffer-name'; its own \\<devtools-sql-result-mode-map>\\[devtools-sql-result-rerun] and \\[devtools-sql-result-fetch-more] run in it, and
\\[devtools-sql-result-quit] kills it.")
(put 'devtools-sql-result--temporary 'permanent-local t)

(defvar-local devtools-sql-result--query-expanded nil
  "Non-nil when this result buffer shows its whole query, the one on top.")
(put 'devtools-sql-result--query-expanded 'permanent-local t)

(defvar-local devtools-sql-result--timer nil
  "Timer refreshing the header line each second while the query runs, or nil.")
;; Each run starts `org-mode' anew, which would lose the timer of the
;; run before, still ticking.
(put 'devtools-sql-result--timer 'permanent-local t)

(defvar-local devtools-sql-result--toggled nil
  "Keys of the queries above results shown the other way than at first.
Those of the statements of a run of several, and of the queries of a
run of several queries, see `devtools-sql-result--insert-heading'.
Each run starts afresh.")
(put 'devtools-sql-result--toggled 'permanent-local t)

(defvar-local devtools-sql-result--tables nil
  "The text of each result's table already aligned, by result set.
Aligning a large table takes a while: showing the buffer again, to
show or hide a query, reuses it.")
(put 'devtools-sql-result--tables 'permanent-local t)

(defvar-local devtools-sql-result--parsed nil
  "The tables and conditions of each query shown, by its text.
Each is (TABLES . CONDITIONS), see `devtools-sql-result--parse'.")
(put 'devtools-sql-result--parsed 'permanent-local t)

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

(defvar-local devtools-sql-result--current-unit nil
  "Number of the query, of a run of several, the header line is about.
That is the query at point, see `devtools-sql-result--track-point'.")

(defvar-local devtools-sql-result--table-size nil
  "Size of the table of `devtools-sql-result--current', as (ROWS . COLUMNS).
The header row is not counted; nil when that result has no table.")

;;; Rendering

(defun devtools-sql-result-buffer-name (connection profile &optional name)
  "Return the result buffer name for CONNECTION in PROFILE.
NAME is the query file's name, nil for the default file."
  (format "*SQL Result: %s/%s%s*" profile (plist-get connection :name)
          (if name (concat "/" name) "")))

(defun devtools-sql-result--running-p ()
  "Return non-nil while the query of this result buffer runs."
  (eq (plist-get devtools-sql-result--info :state) 'running))

(defun devtools-sql-result--stop-timer ()
  "Stop refreshing the header line of this buffer each second."
  (devtools-header-time-stop-timer 'devtools-sql-result--timer))

(defun devtools-sql-result--prepare (buffer rerun info &optional select)
  "Make BUFFER show the run INFO describes, as it starts; return BUFFER.
RERUN runs it again, see `devtools-sql-result--rerun-function'; INFO
becomes `devtools-sql-result--info'.  The buffer is shown; with SELECT,
a temporary buffer made for this run, its window is selected too, see
`devtools-temporary-show'."
  (with-current-buffer buffer
    (unless (local-variable-p 'devtools-sql-result--query-expanded)
      (setq-local devtools-sql-result--query-expanded devtools-sql-result-query-expanded))
    (setq devtools-sql-result--rerun-function rerun
          devtools-sql-result--cancel-function nil
          devtools-sql-result--info info
          devtools-sql-result--toggled nil
          devtools-sql-result--tables (make-hash-table :test #'eq :weakness 'key)
          devtools-sql-result--parsed (make-hash-table :test #'equal))
    (let ((inhibit-read-only t))
      (devtools-sql-result-mode -1)
      (devtools-sql-result--clear-overlays)
      (erase-buffer)
      (org-mode)
      ;; After `org-mode', which drops the buffer's local hooks.
      (add-hook 'kill-buffer-hook #'devtools-sql-result--stop-timer nil t)
      (when devtools-sql-result--temporary
        (add-hook 'kill-buffer-hook #'devtools-temporary-quit-windows nil t))
      (devtools-header-time-start-timer 'devtools-sql-result--timer
                                        #'devtools-sql-result--running-p)
      (devtools-sql-result-running-mode 1)
      (devtools-sql-result--insert-contents))
    (setq header-line-format '(:eval (devtools-sql-result--header-line))
          truncate-lines t)
    (set-buffer-modified-p nil)
    (read-only-mode 1)
    (if devtools-sql-result--temporary
        (devtools-temporary-show (current-buffer) select)
      (display-buffer (current-buffer)))
    (current-buffer)))

(defun devtools-sql-result-target (connection profile &optional name into)
  "Return the result buffer a run on CONNECTION in PROFILE goes to, or nil.
NAME is the query file's name, nil for the default file.  INTO says
which buffer, as for `devtools-sql-result-start': nil for the file's,
which may not exist yet (nil then); a live buffer for that one.  A run
into a new temporary buffer (INTO t, or a buffer killed since) has none
yet: nil."
  (cond ((null into) (get-buffer (devtools-sql-result-buffer-name connection profile name)))
        ((buffer-live-p into) into)))

(defun devtools-sql-result--new-temporary-p (into)
  "Return non-nil if a run INTO makes a new temporary result buffer.
That is INTO t, or a temporary buffer killed since, see
`devtools-sql-result-start'."
  (and into (not (buffer-live-p into))))

(defun devtools-sql-result--buffer (name into)
  "Return the result buffer a run goes to, NAME being the file's.
INTO nil means the file's, NAME, made if need be; a live buffer, that
one; t or a buffer killed since, a new temporary result buffer, see
`devtools-sql-result-start'."
  (cond ((null into) (get-buffer-create name))
        ((buffer-live-p into) into)
        (t (with-current-buffer (get-buffer-create (devtools-temporary-buffer-name name))
             (setq devtools-sql-result--temporary t)
             (current-buffer)))))

(defun devtools-sql-result-start (connection profile rerun &optional sql name location
                                             file-connection started into)
  "Prepare and show the result buffer for a query on CONNECTION in PROFILE.
RERUN is a function that runs the query again, with an optional row
limit (see `devtools-sql-result--rerun-function'); SQL is the query, shown
above the result and used to point at errors; NAME is the query file's
name, nil for the default file; LOCATION, a plist (:file :line
:marker), is where the query is in its file, if it came from one.
FILE-CONNECTION is the query file's own datasource when it is not
CONNECTION: the result buffer is that file's, and its header line
says which datasource ran the query.  STARTED, a float time (default
now), is when the query was sent: the header line shows it, and the
seconds since while it runs.

INTO nil means the file's result buffer, the one every run from the
file reuses, see `devtools-sql-result-buffer-name'.  INTO t means a new
temporary result buffer (see `devtools-temporary-buffer-name'), which
no later run from the file reuses; a temporary buffer as INTO, a run
again in it.  A temporary buffer killed since counts as t.  A new
temporary buffer's window is selected, a run again in one only shows
it, see `devtools-temporary-show'.  Return the buffer."
  (devtools-sql-result--prepare
   (devtools-sql-result--buffer
    (devtools-sql-result-buffer-name (or file-connection connection) profile name) into)
   rerun
   (append (list :connection connection :profile profile
                 :name name :sql sql :location location
                 :started (or started (float-time))
                 :state 'running)
           (and file-connection
                (list :file-connection file-connection)))
   (devtools-sql-result--new-temporary-p into)))

(defun devtools-sql-result-start-queries (connection profile rerun units &optional name source
                                                     into)
  "Prepare and show the result buffer of a run of several queries.
CONNECTION is the query file's datasource, PROFILE its environment and
NAME its name, nil for the default file; SOURCE is the file's buffer.
UNITS are the queries, as `devtools-sql-result--info' describes them
under :units, shown one after the other, waiting their turn.  RERUN
runs them again, see `devtools-sql-result--rerun-function'.  INTO is
as for `devtools-sql-result-start': a temporary result buffer instead
of the file's, a new one selected.  Return the buffer."
  (devtools-sql-result--prepare
   (devtools-sql-result--buffer (devtools-sql-result-buffer-name connection profile name) into)
   rerun
   (list :connection connection :profile profile :name name :source source
         :units units :results nil :statements 0 :state 'running)
   (devtools-sql-result--new-temporary-p into)))

(defun devtools-sql-result--gather-units ()
  "Bring the buffer's results up to date with those of its queries of several."
  (let* ((info devtools-sql-result--info)
         (units (plist-get info :units))
         (results (apply #'append (mapcar (lambda (unit) (plist-get unit :results)) units))))
    (setq devtools-sql-result--info
          (thread-first info
                        (plist-put :results results)
                        (plist-put :statements (length results))
                        (plist-put :result (seq-find (lambda (set) (plist-get set :columns))
                                                     (reverse results)))
                        (plist-put :elapsed (apply #'+ (mapcar (lambda (unit)
                                                                 (or (plist-get unit :elapsed) 0))
                                                               units)))))))

(defun devtools-sql-result-update-queries (buffer)
  "Show BUFFER's run of several queries again, as it goes on.
Point stays where it is; once the first table shows, it goes to its
first row, as after a run of one query."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (devtools-sql-result--gather-units)
      (devtools-sql-result--redraw)
      (unless (or (plist-get devtools-sql-result--info :placed)
                  (plist-get devtools-sql-result--info :more))
        (when (save-excursion (devtools-sql-result--goto-first-table))
          (devtools-sql-result--place-point)
          (setq devtools-sql-result--info (plist-put devtools-sql-result--info :placed t)))))))

(defun devtools-sql-result-restart-queries (buffer run)
  "Make BUFFER's run of several queries run again, as RUN, a token.
Its queries stay as they are; the one that runs again shows as running."
  (with-current-buffer buffer
    (setq devtools-sql-result--info
          (thread-first devtools-sql-result--info
                        (plist-put :run run)
                        (plist-put :stopped nil)
                        (plist-put :state 'running)))
    (devtools-header-time-start-timer 'devtools-sql-result--timer
                                      #'devtools-sql-result--running-p)
    (devtools-sql-result-mode -1)
    (devtools-sql-result-running-mode 1)))

(defun devtools-sql-result-end-queries (buffer state)
  "Show BUFFER's run of several queries as ended, in STATE.
STATE is `done', or `failed' when one of them failed.  The keys on the
results work from now on.  Point goes to the first row of the first
table, unless it went there already; after
`devtools-sql-result-fetch-more', back where it was."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let* ((info devtools-sql-result--info)
             (more (plist-get info :more))
             (unit (and more (nth (1- (or (plist-get more :unit) 1)) (plist-get info :units)))))
        (devtools-sql-result--gather-units)
        (setq devtools-sql-result--info
              (thread-first devtools-sql-result--info
                            (plist-put :state state)
                            (plist-put :more nil)))
        (devtools-sql-result--stop-timer)
        (devtools-sql-result-running-mode -1)
        (if (and (plist-get info :placed) (not more))
            (progn
              (devtools-sql-result-mode 1)
              (devtools-sql-result--redraw))
          (let ((inhibit-read-only t))
            (devtools-sql-result--clear-overlays)
            (erase-buffer)
            (devtools-sql-result--insert-contents)
            (devtools-sql-result--place-point more)
            (set-buffer-modified-p nil))
          (devtools-sql-result-mode 1))
        (when (and more (eq (plist-get unit :state) 'done))
          (devtools-sql-result--report-more (plist-get more :marks) (plist-get more :limit) unit))))))

(defun devtools-sql-result--cell-text (value)
  "Return VALUE made safe for an Org table cell; nil (NULL) is [NULL]."
  (if value
      (string-replace "|" "¦" (string-replace "\n" "↵" value))
    "[NULL]"))

(defun devtools-sql-result--last-rows (results)
  "Return the (SHOWN-ROWS . TOTAL-ROWS) of the last of RESULTS, nil if no table."
  (when-let* ((set (car (last results)))
              ((plist-get set :columns)))
    (cons (length (plist-get set :rows)) (plist-get set :totalRows))))

(defun devtools-sql-result--render (buffer state elapsed)
  "Show in BUFFER the run of `devtools-sql-result--info' finished, in STATE.
STATE is `done' or `failed'; ELAPSED is in seconds.  Point goes to the
first row of the first table, or after `devtools-sql-result-fetch-more',
back where it was."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((inhibit-read-only t)
            (more (plist-get devtools-sql-result--info :more))
            (rows (devtools-sql-result--last-rows (plist-get devtools-sql-result--info :results))))
        (setq devtools-sql-result--info
              (thread-first devtools-sql-result--info
                            (plist-put :state state)
                            (plist-put :elapsed elapsed)
                            (plist-put :shown-rows (car rows))
                            (plist-put :total-rows (cdr rows))
                            (plist-put :more nil)))
        (devtools-sql-result--clear-overlays)
        (erase-buffer)
        (devtools-sql-result--insert-contents)
        (devtools-sql-result--place-point more)
        (set-buffer-modified-p nil)
        (devtools-sql-result--stop-timer)
        (devtools-sql-result-running-mode -1)
        (devtools-sql-result-mode 1)
        (when (and more (eq state 'done))
          (devtools-sql-result--report-more (plist-get more :marks)
                                            (plist-get more :limit)))))))

(defun devtools-sql-result--place-point (&optional more)
  "Put point where the results start: the first row of the first table.
With MORE, from `devtools-sql-result-fetch-more', back where it was
instead, on the same screen line.  So in every window showing the
buffer."
  (if more
      (devtools-sql-result--goto-place (plist-get more :place))
    (devtools-sql-result--goto-first-row))
  (dolist (window (get-buffer-window-list nil nil t))
    (set-window-point window (point))
    (when more
      (set-window-start window (save-excursion
                                 (forward-line (- (plist-get more :line)))
                                 (point))))))

(defun devtools-sql-result--insert-aligned (lines)
  "Insert LINES, lists of cell strings, as an aligned Org table.
The first line is the header, with a rule under it.  The text is what
`org-table-align' makes of it: each column as wide as its widest cell
\(at least 1), cells trimmed of spaces and tabs, a column mostly of
numbers (see `org-table-number-regexp' and `org-table-number-fraction')
aligned right.  It is built here rather than with `orgtbl-to-orgtbl'
and `org-table-align', which take about a second per 1000 rows.  Cell
widths are `string-width's, not Org's pixel widths, as the buffer uses
a fixed-width font."
  (let* ((lines (mapcar (lambda (line)
                          (vconcat (mapcar (lambda (cell)
                                             (string-trim cell "[ \t]+" "[ \t]+"))
                                           line)))
                        lines))
         (count (apply #'max 0 (mapcar #'length lines)))
         (sizes (mapcar (lambda (line) (vconcat (mapcar #'string-width line))) lines))
         (widths (make-vector count 1))
         (right (make-vector count nil)))
    (dotimes (column count)
      (let ((numbers 0)
            (filled 0))
        (cl-loop for line in lines
                 for size in sizes
                 when (< column (length line))
                 do (let ((cell (aref line column)))
                      (aset widths column (max (aref widths column) (aref size column)))
                      (unless (string-empty-p cell)
                        (cl-incf filled)
                        (when (string-match-p org-table-number-regexp cell)
                          (cl-incf numbers)))))
        (aset right column (>= numbers (* org-table-number-fraction filled)))))
    ;; Built apart and inserted at once: each insertion into an Org
    ;; buffer runs Org's change hooks, which cost more than the table.
    (insert
     (with-temp-buffer
       (cl-loop for line in lines
                for size in sizes
                for first = t then nil
                do (dotimes (column count)
                     (let* ((cell (if (< column (length line)) (aref line column) ""))
                            (padding (make-string (- (aref widths column)
                                                     (if (< column (length line))
                                                         (aref size column)
                                                       0))
                                                  ?\s)))
                       (if (aref right column)
                           (insert "| " padding cell " ")
                         (insert "| " cell padding " "))))
                (insert "|\n")
                (when first
                  (insert "|" (mapconcat (lambda (width) (make-string (+ 2 width) ?-))
                                         widths "+")
                          "|\n")))
       (buffer-string)))))

(defun devtools-sql-result--insert-table (set)
  "Insert the result SET as an aligned Org table.
Return its (SHOWN-ROWS . TOTAL-ROWS).  The table aligned once is kept
in `devtools-sql-result--tables', for showing it again."
  (let ((start (point))
        (aligned (and devtools-sql-result--tables (gethash set devtools-sql-result--tables))))
    (if aligned
        (insert aligned)
      (devtools-sql-result--insert-aligned
       (cons (mapcar (lambda (column)
                       (devtools-sql-result--cell-text (plist-get column :name)))
                     (plist-get set :columns))
             (mapcar (lambda (row) (mapcar #'devtools-sql-result--cell-text row))
                     (plist-get set :rows))))
      (when devtools-sql-result--tables
        (puthash set (buffer-substring-no-properties start (point)) devtools-sql-result--tables)))
    (let ((end (point)))
      (save-excursion
        (goto-char start)
        (while (re-search-forward "\\[NULL\\]" end t)
          (let ((overlay (make-overlay (match-beginning 0) (match-end 0))))
            (overlay-put overlay 'face 'devtools-sql-result-null)
            (overlay-put overlay 'devtools-sql-result-null t)))))
    (cons (length (plist-get set :rows)) (plist-get set :totalRows))))

(defun devtools-sql-result--insert-result-heading (index count set)
  "Insert the heading line of SET, result INDEX (from 1) of COUNT.
It holds the position, then how many rows a result with rows has (and
how many show, when not all do) and the number it is kept as (see
devtools-saved.el), or the command tag of one without: `2/3  12 rows  #4',
`1/3  first 1000 of 1500 rows  #3', `3/3  UPDATE 3'.  The tag of a
SELECT, `SELECT 12', would read as a query.  Without INDEX, the
position is left out: `12 rows  #4', for the only result of a query of
several queries."
  (let ((shown (length (plist-get set :rows)))
        (total (or (plist-get set :totalRows) 0)))
    (insert (if index (propertize (format "%d/%d  " index count) 'font-lock-face 'shadow) "")
            (propertize (devtools-sql-result--set-text set shown total)
                        'font-lock-face 'devtools-sql-result-heading)
            (if-let* ((number (plist-get set :saved))) (format "  #%d" number) "")
            "\n")))

(defun devtools-sql-result--set-text (set &optional shown total)
  "Return what the result SET is: its rows, or its command tag.
SHOWN and TOTAL default to its rows shown and in all."
  (if (plist-get set :columns)
      (devtools-sql-result--rows-text (or shown (length (plist-get set :rows)))
                                      (or total (plist-get set :totalRows) 0)
                                      (plist-get set :more))
    (let ((command (plist-get set :command)))
      (if (string-empty-p (or command "")) "(empty)" command))))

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
    (devtools-sql-result--render buffer 'done elapsed)))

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

(defun devtools-sql-result--error-lines (error sql)
  "Return the lines showing ERROR, a server error plist, of the query SQL.
The message, the failing line of SQL with a caret, then Postgres'
detail and hint."
  (let ((data (plist-get error :data)))
    (delq nil
          (list (concat "ERROR:  " (plist-get error :message))
                (when-let* ((position (plist-get data :position))
                            ((stringp sql)))
                  (devtools-sql-result--error-context sql position))
                (when-let* ((detail (plist-get data :detail)))
                  (concat "DETAIL:  " detail))
                (when-let* ((hint (plist-get data :hint)))
                  (concat "HINT:  " hint))))))

(defun devtools-sql-result--insert-error (error sql)
  "Insert the lines showing ERROR, of the query SQL, without a last newline."
  (let ((lines (devtools-sql-result--error-lines error sql)))
    (insert (propertize (car lines) 'font-lock-face 'error))
    (dolist (line (cdr lines))
      (insert "\n" line))))

(defun devtools-sql-result-show-error (buffer error elapsed)
  "Show ERROR, a server error plist (:code :message :data), in BUFFER.
ELAPSED is in seconds."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq devtools-sql-result--info
            (thread-first devtools-sql-result--info
                          (plist-put :error error)
                          ;; What \\[devtools-sql-result-copy] copies after an error.
                          (plist-put :error-text
                                     (string-join (devtools-sql-result--error-lines
                                                   error (plist-get devtools-sql-result--info :sql))
                                                  "\n"))))))
  (devtools-sql-result--render buffer 'failed elapsed))

(defun devtools-sql-result--clear-overlays ()
  "Remove the overlays added by the result buffer."
  (dolist (property '(devtools-sql-result-marked devtools-sql-result-null
                                                 devtools-sql-result-indicator
                                                 devtools-sql-result-query-overlay))
    (remove-overlays (point-min) (point-max) property t)))

(defun devtools-sql-result--rows-text (shown total &optional more)
  "Return \"first SHOWN of TOTAL rows\", or \"TOTAL rows\" when all show.
\"1 row\" for one.  With MORE, rows not counted follow, see
`devtools-sql-result-limit-query': \"first SHOWN rows, more to fetch\".
Nil when TOTAL is nil, for a result that is no table."
  (when total
    (cond (more (format "first %d rows, more to fetch" shown))
          ((> total shown) (format "first %d of %d rows" shown total))
          (t (format "%d row%s" total (if (= total 1) "" "s"))))))

;;; What a result buffer shows

(defun devtools-sql-result--insert-contents ()
  "Insert what this result buffer shows, as `devtools-sql-result--info' says."
  (if (plist-get devtools-sql-result--info :units)
      (devtools-sql-result--insert-units)
    (devtools-sql-result--insert-run)))

(defun devtools-sql-result--parts-shown (run)
  "Return the statements of RUN to show above its results, or nil.
RUN is `devtools-sql-result--info', or a query of a run of several: its
:parts, when `devtools-sql-result-show-queries' is on and they are as
many as its results.  Should Postgres have read the statements another
way (a function's BEGIN ATOMIC body, say), they are not shown."
  (let ((parts (plist-get run :parts)))
    (and devtools-sql-result-show-queries
         parts
         (length= parts (length (plist-get run :results)))
         parts)))

(defun devtools-sql-result--insert-run ()
  "Insert the query of the run, then its results, error, or that it runs."
  (let* ((info devtools-sql-result--info)
         (state (plist-get info :state))
         (parts (and (eq state 'done) (devtools-sql-result--parts-shown info))))
    (when-let* ((sql (plist-get info :sql)))
      (devtools-sql-result--insert-heading
       'top sql (plist-get info :location)
       ;; Its tables and conditions show under its statements, when they
       ;; do; while it runs, they will.
       (not (or parts
                (and (eq state 'running) devtools-sql-result-show-queries
                     (plist-get info :parts)))))
      (insert "\n"))
    (pcase state
      ('running (insert (propertize "Running..." 'font-lock-face 'shadow)))
      ('failed (devtools-sql-result--insert-error (plist-get info :error) (plist-get info :sql)))
      (_ (devtools-sql-result--insert-results (plist-get info :results) parts 0 1 nil)))))

(defun devtools-sql-result--insert-results (sets parts unit first headed)
  "Insert the result SETS of one query, in order; return where the last starts.
PARTS are the statements that gave them, shown above them, or nil.
UNIT is the number of that query in a run of several queries, else 0;
FIRST is the number of the first of SETS among the buffer's results.
With several SETS, or with HEADED, each gets a heading line, see
`devtools-sql-result--insert-result-heading'.  The text of each, the
blank line after it included, has its number as its
`devtools-sql-result' property, for the keys that work on the result at
point."
  (let ((count (length sets))
        (index 0)
        last)
    (if (null sets)
        (insert (propertize "No statements" 'font-lock-face 'shadow))
      (dolist (set sets)
        (let ((start (point))
              (part (nth index parts)))
          (setq index (1+ index)
                last start)
          (if (and (= count 1) (not headed))
              (devtools-sql-result--insert-result set)
            (devtools-sql-result--insert-result-heading (and (> count 1) index) count set)
            (when part
              (devtools-sql-result--insert-heading (cons unit index) (plist-get part :sql)
                                                   (plist-get part :location) t))
            ;; Without rows, the heading's command tag says it all.
            (when (plist-get set :columns)
              (devtools-sql-result--insert-table set))
            (when (< index count)
              (insert "\n")))
          (put-text-property start (point) 'devtools-sql-result (+ first index -1)))))
    last))

(defun devtools-sql-result--unit-sql (unit)
  "Return the SQL of UNIT, a query of a run of several, as it shows.
That is the SQL it ran, or before that, as written in its file, the
values of its parameters as written: their calls are made when its
turn comes."
  (or (plist-get unit :sql) (plist-get unit :preview)))

(defun devtools-sql-result--insert-units ()
  "Insert the queries of a run of several, each followed by its results.
Or by its error, or by where it stands: waiting its turn, running, not
run as an earlier one failed.  The text of each query, the blank line
after it included, has its number as its `devtools-sql-result-unit'
property; so does each of its results, among the buffer's results, as
its `devtools-sql-result'."
  (let* ((units (plist-get devtools-sql-result--info :units))
         (count (length units))
         (failed (cl-position 'failed units :key (lambda (unit) (plist-get unit :state))))
         (first 1))
    (cl-loop
     for unit in units
     for number from 1
     do (let* ((start (point))
               (state (plist-get unit :state))
               (sets (and (eq state 'done) (plist-get unit :results)))
               (parts (and (eq state 'done) (devtools-sql-result--parts-shown unit)))
               last)
          (devtools-sql-result--insert-heading
           (list number) (devtools-sql-result--unit-sql unit) (plist-get unit :location)
           (not parts)
           ;; Another datasource than the file's runs it.
           (when (plist-get unit :file-connection)
             (concat " → " (plist-get (plist-get unit :connection) :name))))
          (pcase state
            ('waiting (insert (propertize "Waiting" 'font-lock-face 'shadow) "\n"))
            ('running (insert (propertize "Running..." 'font-lock-face 'shadow) "\n"))
            ('failed
             (devtools-sql-result--insert-error (plist-get unit :error) (plist-get unit :sql))
             (insert "\n"))
            ('skipped
             (insert (propertize (cond (failed (format "Not run: query %d failed" (1+ failed)))
                                       ((plist-get devtools-sql-result--info :stopped)
                                        "Not run: cancelled")
                                       (t "Not run"))
                                 'font-lock-face 'shadow)
                     "\n"))
            (_ (setq last (devtools-sql-result--insert-results sets parts number first t))
               (unless (bolp)
                 (insert "\n"))))
          (when (< number count)
            (insert "\n"))
          ;; The blank line before the next query is the last result's.
          (when last
            (put-text-property last (point) 'devtools-sql-result (+ first (length sets) -1)))
          (put-text-property start (point) 'devtools-sql-result-unit number)
          (setq first (+ first (length sets)))))))

;;; The queries

(defvar-keymap devtools-sql-result-query-map
  :doc "Keys on a query of a result buffer, on top or above a result."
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

(defun devtools-sql-result--expanded-p (key)
  "Return non-nil if the query KEY shows whole.
See `devtools-sql-result--insert-heading'."
  (if (eq key 'top)
      devtools-sql-result--query-expanded
    (let ((toggled (and (member key devtools-sql-result--toggled) t)))
      (if devtools-sql-result-query-expanded (not toggled) toggled))))

(defun devtools-sql-result--parse (sql)
  "Return the (TABLES . CONDITIONS) of SQL, see devtools-sql-parse.el.
Kept in `devtools-sql-result--parsed', for showing the buffer again."
  (unless (hash-table-p devtools-sql-result--parsed)
    (setq devtools-sql-result--parsed (make-hash-table :test #'equal)))
  (or (gethash sql devtools-sql-result--parsed)
      (puthash sql (cons (devtools-sql-parse-tables sql) (devtools-sql-parse-conditions sql))
               devtools-sql-result--parsed)))

(defun devtools-sql-result--insert-details (sql)
  "Insert the lines of the tables and the conditions of SQL, if any.
`devtools-sql-result-show-tables' and `-show-conditions' say whether."
  (pcase-let ((`(,tables . ,conditions) (devtools-sql-result--parse sql)))
    (when (and devtools-sql-result-show-tables tables)
      (insert "  " (propertize "tables: " 'font-lock-face 'shadow)
              (string-join tables ", ") "\n"))
    (when (and devtools-sql-result-show-conditions conditions)
      (insert "  " (propertize "conditions: " 'font-lock-face 'shadow)
              (mapconcat (pcase-lambda (`(,keyword . ,text))
                           (devtools-sql-result--fontify-sql (concat keyword " " text)))
                         conditions (propertize "  ·  " 'font-lock-face 'shadow))
              "\n"))))

(defun devtools-sql-result--insert-heading (key sql location &optional details other)
  "Insert the query SQL at point, whole or as its first line.
KEY names it: `top' for the query on top of the buffer, (UNIT) for a
query of a run of several, (UNIT . STATEMENT) for a statement of a run
of several statements, UNIT 0 outside a run of several queries.  Each
shows whole or not as `devtools-sql-result--expanded-p' says, \\<devtools-sql-result-mode-map>\\[devtools-sql-result-toggle-query]
switching it.  LOCATION, a plist (:file :line :marker :offset), is
where it is in its file, if it came from one: RET on it goes there.
With DETAILS, lines with its tables and conditions follow, see
`devtools-sql-result--insert-details'.  OTHER is text put after its
location, in the shadow face.  The text has KEY as its
`devtools-sql-result-query' property, and LOCATION as its
`devtools-sql-result-location'."
  (let ((sql (string-trim sql))
        (label (concat (or (devtools-sql-result--location-label location) "")
                       (or other "")))
        (start (point)))
    (if (devtools-sql-result--expanded-p key)
        ;; Indented, so Org does not read its lines as headings or tables.
        (insert (propertize (concat "▾ " (if (string-empty-p label) "query" label))
                            'font-lock-face 'shadow)
                "\n"
                (replace-regexp-in-string "^" "  " (devtools-sql-result--fontify-sql sql))
                "\n")
      (let* ((lines (split-string sql "\n"))
             ;; Its --@@ settings say less than the line after them.
             (first (string-trim (or (seq-find (lambda (line) (not (string-match-p "\\`[ \t]*--@" line)))
                                               lines)
                                     (car lines))))
             (long (> (length first) devtools-sql-result--query-width)))
        (insert (propertize "▸ " 'font-lock-face 'shadow)
                (devtools-sql-result--fontify-sql
                 (if long (substring first 0 devtools-sql-result--query-width) first))
                (if (or long (cdr lines)) (propertize "…" 'font-lock-face 'shadow) "")
                (if (string-empty-p label) "" (concat "   " (propertize label 'font-lock-face 'shadow)))
                "\n")))
    (when details
      (devtools-sql-result--insert-details sql))
    (add-text-properties start (point) (list 'devtools-sql-result-query key
                                             'devtools-sql-result-location location))
    ;; An overlay: Org's font-lock removes `keymap' text properties.
    (let ((overlay (make-overlay start (point))))
      (overlay-put overlay 'devtools-sql-result-query-overlay t)
      (overlay-put overlay 'keymap devtools-sql-result-query-map)
      (overlay-put overlay 'help-echo "RET: go to the query in its file; TAB: show or hide it"))))

(defun devtools-sql-result--heading-at (&optional position)
  "Return the key of the query at POSITION (default point), or nil.
See `devtools-sql-result--insert-heading'."
  (get-text-property (or position (point)) 'devtools-sql-result-query))

(defun devtools-sql-result--heading-bounds (key)
  "Return (START . END) of the query KEY, or nil."
  (save-excursion
    (goto-char (point-min))
    (when-let* ((match (text-property-search-forward 'devtools-sql-result-query key #'equal)))
      (cons (prop-match-beginning match) (prop-match-end match)))))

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
  "Show the whole query at point, or only its first line.
On a query, that one: the query on top of the buffer, or one above a
result.  Elsewhere, the query on top; in a run of several queries, the
query point is under."
  (interactive)
  (let ((key (or (devtools-sql-result--heading-at)
                 (and (plist-get devtools-sql-result--info :sql) 'top)
                 (when-let* ((unit (devtools-sql-result--unit-at)))
                   (list unit))
                 (user-error "No query to show"))))
    (if (eq key 'top)
        (setq devtools-sql-result--query-expanded (not devtools-sql-result--query-expanded))
      (setq devtools-sql-result--toggled
            (if (member key devtools-sql-result--toggled)
                (remove key devtools-sql-result--toggled)
              (cons key devtools-sql-result--toggled))))
    (devtools-sql-result--redraw)))

(defun devtools-sql-result--location-at ()
  "Return where the query at point is in its file, or nil.
That is the query point is on; elsewhere, in a run of several queries,
the query point is under, else the query on top."
  (let ((info devtools-sql-result--info))
    (cond
     ((devtools-sql-result--heading-at)
      (get-text-property (point) 'devtools-sql-result-location))
     ((plist-get info :units)
      (when-let* ((unit (devtools-sql-result--unit-at)))
        (plist-get (nth (1- unit) (plist-get info :units)) :location)))
     (t (plist-get info :location)))))

(defun devtools-sql-result-visit-query ()
  "Go to the query at point in its file.
On a query, that one; elsewhere, the query on top, or in a run of
several queries, the query point is under.  A statement of a query of
several statements is found at its line in the query."
  (interactive)
  (let* ((location (devtools-sql-result--location-at))
         (marker (plist-get location :marker))
         (offset (or (plist-get location :offset) 0)))
    (cond
     ;; The file is open: the marker follows the edits made since.
     ((and (markerp marker) (marker-buffer marker))
      (pop-to-buffer (marker-buffer marker))
      (goto-char marker)
      (when (> offset 0)
        (forward-line offset)
        (skip-chars-forward " \t")))
     (location
      (pop-to-buffer (find-file-noselect (plist-get location :file)))
      (goto-char (point-min))
      (forward-line (1- (plist-get location :line))))
     (t (user-error "This query was not run from a file")))
    (pulse-momentary-highlight-one-line (point))))

;;; Showing the buffer again

(defun devtools-sql-result--redraw ()
  "Show this result buffer again, as `devtools-sql-result--info' says now.
For a query shown whole or not, the lines under the queries, a query of
several that ran: point, in every window showing the buffer, stays on
the same cell, or as near as it gets, on the same screen line; the
marks stay."
  (let ((inhibit-read-only t)
        (place (devtools-sql-result--place))
        (windows (mapcar (lambda (window)
                           (let ((position (window-point window)))
                             (list window (devtools-sql-result--place position)
                                   (count-lines (min (window-start window) position)
                                                (save-excursion (goto-char position)
                                                                (line-beginning-position))))))
                         (get-buffer-window-list nil nil t))))
    (devtools-sql-result--clear-overlays)
    (erase-buffer)
    (devtools-sql-result--insert-contents)
    (pcase-dolist (`(,window ,window-place ,line) windows)
      (let ((position (save-excursion (devtools-sql-result--goto-place window-place) (point))))
        (set-window-point window position)
        (set-window-start window (save-excursion (goto-char position)
                                                 (forward-line (- line))
                                                 (point))
                          t)))
    (devtools-sql-result--goto-place place)
    (when devtools-sql-result-mode
      (setq devtools-sql-result--table-sizes (devtools-sql-result--measure-tables))
      (devtools-sql-result--draw-marks)
      (devtools-sql-result--track-point))
    (set-buffer-modified-p nil)))

(defun devtools-sql-result--set-option (variable)
  "Switch VARIABLE in this result buffer only, show the buffer again, say so."
  (set (make-local-variable variable) (not (symbol-value variable)))
  (devtools-sql-result--redraw))

(defun devtools-sql-result-toggle-show-queries ()
  "Show or hide, in this buffer, the statement above each result of several.
See `devtools-sql-result-show-queries'."
  (interactive)
  (devtools-sql-result--set-option 'devtools-sql-result-show-queries)
  (message "The statement of each result is %s"
           (if devtools-sql-result-show-queries "shown" "hidden")))

(defun devtools-sql-result-toggle-show-tables ()
  "Show or hide, in this buffer, the tables under each query.
See `devtools-sql-result-show-tables'."
  (interactive)
  (devtools-sql-result--set-option 'devtools-sql-result-show-tables)
  (message "The tables of each query are %s"
           (if devtools-sql-result-show-tables "shown" "hidden")))

(defun devtools-sql-result-toggle-show-conditions ()
  "Show or hide, in this buffer, the conditions under each query.
See `devtools-sql-result-show-conditions'."
  (interactive)
  (devtools-sql-result--set-option 'devtools-sql-result-show-conditions)
  (message "The conditions of each query are %s"
           (if devtools-sql-result-show-conditions "shown" "hidden")))

;;; The header line

(defun devtools-sql-result--target-text (target tx)
  "Return what the header line says of TARGET, `session' or `pool', and TX.
TX is the session's transaction state after the run."
  (let ((off (lambda (text) (propertize text 'face 'shadow))))
    (pcase target
      ('pool (funcall off "  pool"))
      ('session
       (concat (funcall off "  session")
               (pcase tx
                 ("transaction" (propertize " · in transaction" 'face 'warning))
                 ("failed" (propertize " · transaction failed" 'face 'error))))))))

(defun devtools-sql-result--timeout-text (ms)
  "Return what the header line says of the timeout MS, or nil for none."
  (when ms
    (propertize (format "  timeout %s" (devtools-sql-format-timeout ms)) 'face 'shadow)))

(defun devtools-sql-result--datasource-text (info connection file-connection)
  "Return the environment and datasource of the header line.
INFO is `devtools-sql-result--info', CONNECTION the datasource that ran
the query, FILE-CONNECTION the query file's own when it is another."
  (concat
   (devtools-profile-label (plist-get info :profile))
   " " (plist-get (or file-connection connection) :name)
   (when-let* ((name (plist-get info :name))) (concat "/" name))
   ;; Another datasource than the file's ran it.
   (when file-connection
     (concat " → " (plist-get connection :name)))
   ;; Not the file's result buffer: later runs from the file go there.
   (when devtools-sql-result--temporary
     (concat " " (devtools-temporary-label)))))

(defun devtools-sql-result--marks-text ()
  "Return the header line's marked cells and copy options, or nil.
Nil without a table at point."
  (when (and devtools-sql-result-mode
             (> (or (cdr devtools-sql-result--table-size) 0) 0))
    (let* ((on (lambda (text) (propertize text 'face 'devtools-sql-result-null)))
           (off (lambda (text) (propertize text 'face 'shadow)))
           (marks (devtools-sql-result--table-marks devtools-sql-result--current))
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
              (funcall on (devtools-sql-result--delimiter-name))))))

(defun devtools-sql-result--running-text (started)
  "Return \"running...\" for a query sent at STARTED, with the seconds since.
STARTED is a float time, or nil before the query was sent.  The
seconds count, refreshed by `devtools-sql-result--timer'."
  (propertize (concat "running..."
                      (when-let* ((started)
                                  (running (devtools-header-time-running-text started (float-time))))
                        (concat " " running)))
              'face 'shadow))

(defun devtools-sql-result--ran-text (started)
  "Return \"  ran 14:32:05\" for a query sent at STARTED, or nil.
STARTED is a float time, nil before the query was sent.  As response
buffers say when their request was sent, see `devtools-header-time-text'."
  (when started
    (propertize (concat "  ran " (devtools-header-time-text started (float-time))) 'face 'shadow)))

(defun devtools-sql-result--saved-text (set)
  "Return \"  #N\" for the number SET is kept as, pinned or not, or nil."
  (when-let* ((number (plist-get set :saved)))
    (concat "  " (devtools-saved-number-text 'result (plist-get devtools-sql-result--info :profile)
                                             number))))

(defun devtools-sql-result--header-line ()
  "Return the text of the result buffer's header line."
  (if (plist-get devtools-sql-result--info :units)
      (devtools-sql-result--units-header-line)
    (let* ((info devtools-sql-result--info)
           (summary
            (pcase (plist-get info :state)
              ('running (devtools-sql-result--running-text (plist-get info :started)))
              ('failed (propertize "failed" 'face 'error))
              (_ (let ((statements (or (plist-get info :statements) 0))
                       (current devtools-sql-result--current))
                   (concat
                    (cond
                     ((<= statements 1)
                      (devtools-sql-result--rows-text (plist-get info :shown-rows)
                                                      (plist-get info :total-rows)
                                                      (plist-get (car (last (plist-get info :results)))
                                                                 :more)))
                     ((and current (<= 1 current statements))
                      (let ((set (nth (1- current) (plist-get info :results))))
                        (format "result %d/%d: %s" current statements
                                (if (plist-get set :columns)
                                    (devtools-sql-result--set-text set)
                                  (plist-get set :command)))))
                     (t (format "%d results" statements)))
                    ;; The number the result shown is kept as, see devtools-saved.el.
                    (devtools-sql-result--saved-text
                     (if (<= statements 1)
                         (car (plist-get info :results))
                       (and current (<= 1 current statements)
                            (nth (1- current) (plist-get info :results)))))
                    (format "  %.2fs" (or (plist-get info :elapsed) 0))))))))
      (concat
       (devtools-sql-result--datasource-text info (plist-get info :connection)
                                             (plist-get info :file-connection))
       "  " summary
       (devtools-sql-result--ran-text (plist-get info :started))
       (devtools-sql-result--target-text (plist-get info :target) (plist-get info :tx))
       (devtools-sql-result--timeout-text (plist-get info :timeout))
       (devtools-sql-result--marks-text)))))

(defun devtools-sql-result--header-unit ()
  "Return the number of the query of several the header line is about.
While they run, the one running; else the one at point."
  (let ((units (plist-get devtools-sql-result--info :units)))
    (or (and (eq (plist-get devtools-sql-result--info :state) 'running)
             (when-let* ((running (cl-position 'running units
                                               :key (lambda (unit) (plist-get unit :state)))))
               (1+ running)))
        (and devtools-sql-result--current-unit
             (<= 1 devtools-sql-result--current-unit (length units))
             devtools-sql-result--current-unit)
        1)))

(defun devtools-sql-result--units-header-line ()
  "Return the header line of a run of several queries.
It is about one of them, see `devtools-sql-result--header-unit': its
datasource, its position, its results (the one at point, of several),
the number that one is kept as, how long it ran, on what and its
timeout."
  (let* ((info devtools-sql-result--info)
         (units (plist-get info :units))
         (number (devtools-sql-result--header-unit))
         (unit (nth (1- number) units))
         (off (lambda (text) (propertize text 'face 'shadow)))
         (summary
          (pcase (plist-get unit :state)
            ('waiting (funcall off "waiting"))
            ('running (devtools-sql-result--running-text (plist-get unit :started)))
            ('failed (propertize "failed" 'face 'error))
            ('skipped (funcall off "not run"))
            (_ (let* ((sets (plist-get unit :results))
                      (current (and devtools-sql-result--current
                                    (nth (1- devtools-sql-result--current)
                                         (plist-get info :results))))
                      (set (cond ((length= sets 1) (car sets))
                                 ((eql (plist-get current :unit) number) current))))
                 (concat
                  (cond ((null sets) "no statements")
                        ((length= sets 1) (devtools-sql-result--set-text set))
                        (set (format "result %d/%d: %s" (plist-get set :statement) (length sets)
                                     (devtools-sql-result--set-text set)))
                        (t (format "%d results" (length sets))))
                  (devtools-sql-result--saved-text set)
                  (format "  %.2fs" (or (plist-get unit :elapsed) 0))))))))
    (concat
     (devtools-sql-result--datasource-text info (plist-get unit :connection)
                                           (plist-get unit :file-connection))
     "  " (funcall off (format "query %d/%d: " number (length units)))
     summary
     (devtools-sql-result--ran-text (plist-get unit :started))
     (devtools-sql-result--target-text (plist-get unit :target) (plist-get unit :tx))
     (devtools-sql-result--timeout-text (plist-get unit :timeout))
     (devtools-sql-result--marks-text))))

(defun devtools-sql-result-switch-to-file (&optional full)
  "Go back to the query file this result came from, point where it was.
That is the buffer the query ran from while it is live, else its file,
visited again if it was closed; its window is selected if it shows in
this frame, else the window is split for it, the file above, or on the
left, as `devtools-switch-split' says.  With FULL, interactively the
prefix argument, it fills the frame instead: the other windows close.
RET on the query goes to the query itself instead."
  (interactive "P")
  (devtools-switch-to-buffer
   (devtools-source-buffer (plist-get devtools-sql-result--info :source)
                           (plist-get devtools-sql-result--info :location)
                           "This query was not run from a file")
   'file
   full))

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
Nil on the query above the results, on a query of a run of several
above its results, or in a buffer showing no result."
  (let ((position (or position (point))))
    (or (get-text-property position 'devtools-sql-result)
        ;; The end of the buffer belongs to the last result.
        (and (= position (point-max)) (> position (point-min))
             (get-text-property (1- position) 'devtools-sql-result)))))

(defun devtools-sql-result--unit-at (&optional position)
  "Return the number of the query of several at POSITION (default point), from 1.
Nil outside a run of several queries, see `devtools-sql-run'."
  (let ((position (or position (point))))
    (or (get-text-property position 'devtools-sql-result-unit)
        (and (= position (point-max)) (> position (point-min))
             (get-text-property (1- position) 'devtools-sql-result-unit)))))

(defun devtools-sql-result--unit-of (result)
  "Return the number of the query of several that gave RESULT, or nil."
  (plist-get (nth (1- result) (plist-get devtools-sql-result--info :results)) :unit))

(defun devtools-sql-result--bounds (result)
  "Return (START . END) of RESULT, a result's number, or nil."
  (save-excursion
    (goto-char (point-min))
    (when-let* ((match (text-property-search-forward 'devtools-sql-result result #'eq)))
      (cons (prop-match-beginning match) (prop-match-end match)))))

(defun devtools-sql-result--unit-bounds (unit)
  "Return (START . END) of UNIT, the number of a query of several, or nil."
  (save-excursion
    (goto-char (point-min))
    (when-let* ((match (text-property-search-forward 'devtools-sql-result-unit unit #'eq)))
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
table at point, else the table of the result the table keys work on
\(see `devtools-sql-result--current-result'), else the first table.
Point does not move when there is none."
  (let ((at (and (not result) (not (org-at-table-p)) (devtools-sql-result--current-result))))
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
That is the result at point; on the query on top, the first one with a
table; on a query of a run of several, its first one with a table, nil
if it has none."
  (or (devtools-sql-result--at)
      (if-let* ((unit (devtools-sql-result--unit-at)))
          (car (seq-find (lambda (size) (eql (devtools-sql-result--unit-of (car size)) unit))
                         devtools-sql-result--table-sizes))
        (car (car devtools-sql-result--table-sizes)))))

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

(defun devtools-sql-result--goto-row (result row)
  "Move to the line of ROW (from 1, the header) of RESULT's table.
Return nil, point not moving, if there is no such row."
  (let ((start (point))
        (line 0))
    (if (devtools-sql-result--goto-table result)
        (progn
          (while (and (org-at-table-p) (< line row))
            (unless (org-at-table-hline-p)
              (setq line (1+ line)))
            (unless (= line row)
              (forward-line 1)))
          (or (and (= line row) (org-at-table-p))
              (progn (goto-char start) nil)))
      nil)))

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
        devtools-sql-result--current-unit (devtools-sql-result--unit-at)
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
  (if (eq (plist-get devtools-sql-result--info :state) 'running)
      0
    (length (plist-get devtools-sql-result--info :results))))

(defun devtools-sql-result--next-after (position)
  "Return the number of the first result starting after POSITION, or nil."
  (when-let* ((next (next-single-property-change position 'devtools-sql-result)))
    (or (get-text-property next 'devtools-sql-result)
        (devtools-sql-result--next-after next))))

(defun devtools-sql-result-next-result (&optional count)
  "Move to the next result, or COUNT results on.
Point goes to the first row of its table, or to its heading when it has
none.  From a query above results, the first of them is the next one;
in a run of several queries, the results of all of them follow one
another."
  (interactive "p")
  (let* ((count (or count 1))
         (total (devtools-sql-result--result-count))
         (at (devtools-sql-result--at))
         (target (cond ((and at (> count 0) (devtools-sql-result--heading-at))
                        ;; On the statement above a result: that one first.
                        (+ at count -1))
                       (at (+ at count))
                       ;; Between results: the next one counts as one.
                       ((> count 0) (+ (or (devtools-sql-result--next-after (point))
                                           (1+ total))
                                       count -1))
                       (t (+ (or (devtools-sql-result--next-after (point)) (1+ total))
                             count))))
         (bounds (and (<= 1 target total)
                      (devtools-sql-result--bounds target)))
         ;; The query of several the result is the first of shows too.
         (unit (and bounds (devtools-sql-result--unit-of target)))
         (top (if (and unit (or (= target 1)
                                (not (eql (devtools-sql-result--unit-of (1- target)) unit))))
                  (car (devtools-sql-result--unit-bounds unit))
                (car bounds))))
    (unless bounds
      (user-error "No more results"))
    (devtools-sql-result--goto-first-row target)
    ;; Show the heading too, when it is out of sight.
    (when (and (eq (window-buffer) (current-buffer))
               (not (pos-visible-in-window-p top)))
      (set-window-start nil top))))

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
      (devtools-sql-result--draw-mark mark))))

(defun devtools-sql-result--draw-mark (mark)
  "Show MARK, a (RESULT ROW . COLUMN), with point on its row's line."
  (org-table-goto-column (cddr mark))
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
    (overlay-put overlay 'devtools-sql-result-mark mark)))

(defun devtools-sql-result--draw-marks ()
  "Show the marks again, after the buffer was, see `devtools-sql-result--redraw'.
A mark whose cell is gone goes too."
  (save-excursion
    (dolist (mark (copy-sequence devtools-sql-result--marks))
      (pcase-let ((`(,result ,row . ,column) mark))
        (if (and (devtools-sql-result--goto-row result row)
                 (<= column (length (devtools-sql-result--row-fields))))
            (devtools-sql-result--draw-mark mark)
          (setq devtools-sql-result--marks (delq mark devtools-sql-result--marks))))))
  (devtools-sql-result--refresh-indicators))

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

(defun devtools-sql-result--error-text ()
  "Return the error message at point, as shown, or nil.
That of the run when it failed; in a run of several queries, that of
the query point is under, if it failed."
  (let ((info devtools-sql-result--info))
    (if (plist-get info :units)
        (when-let* ((number (devtools-sql-result--unit-at))
                    (unit (nth (1- number) (plist-get info :units)))
                    ((eq (plist-get unit :state) 'failed)))
          (string-join (devtools-sql-result--error-lines (plist-get unit :error)
                                                         (plist-get unit :sql))
                       "\n"))
      (and (eq (plist-get info :state) 'failed)
           (plist-get info :error-text)))))

(defun devtools-sql-result-copy ()
  "Copy the marked cells of the table at point, or the cell at point.
The cell at point when nothing is marked in that table.  On the query,
the table is the first one.  After an error, copy the error message;
in a run of several queries, on a query that failed."
  (interactive)
  (if-let* ((error (devtools-sql-result--error-text)))
      (progn
        (kill-new error)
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

(defun devtools-sql-result--units-sql ()
  "Return the SQL of every query of a run of several, nil for a run of one.
That is the SQL each ran, or would run, see `devtools-sql-result--unit-sql'."
  (mapcar #'devtools-sql-result--unit-sql (plist-get devtools-sql-result--info :units)))

(defun devtools-sql-result-rerun ()
  "Run the query of this result buffer again.
`devtools-sql-result-allow-rerun' says which queries it runs.  On a
writable production connection, a write asks first, see
`devtools-sql-confirm-production-writes'.  A run of several queries
runs them all again, see `devtools-sql-run'."
  (interactive)
  (devtools-sql-result--check-rerun nil (devtools-sql-result--units-sql))
  (funcall devtools-sql-result--rerun-function))

(defun devtools-sql-result--check-rerun (&optional more sqls)
  "Signal an error unless the query of this buffer may run again.
`devtools-sql-result-allow-rerun' says which queries may.  MORE
non-nil means it would run to fetch more rows, which the messages say.
SQLS are the queries to run, by default the buffer's."
  (cond
   ((null devtools-sql-result-allow-rerun)
    (user-error "%s from the result buffer is off; see `devtools-sql-result-allow-rerun'"
                (if more "Fetching more rows runs the query again, and running again" "Running again")))
   ((null devtools-sql-result--rerun-function)
    (user-error "No query to run again"))
   ((and (eq devtools-sql-result-allow-rerun 'reads)
         (not (seq-every-p #'devtools-sql-read-only-query-p
                           (or sqls (list (plist-get devtools-sql-result--info :sql))))))
    (if more
        (user-error "Not fetching more rows: that runs the query again, and it may change data; run it from its file with a larger `devtools-sql-result-max-rows' instead")
      (user-error "Not running again: %s may change data; run it from its file instead"
                  (if (cdr sqls) "a query" "the query"))))))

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

(defun devtools-sql-result--run-at ()
  "Return the run the results at point come from, as a plist, or nil.
That is `devtools-sql-result--info'; in a run of several queries, the
query point is under (see `devtools-sql-result--info' for its keys),
nil when point is under none."
  (let ((info devtools-sql-result--info))
    (if-let* ((units (plist-get info :units)))
        (when-let* ((unit (devtools-sql-result--unit-at)))
          (nth (1- unit) units))
      info)))

(defun devtools-sql-result-run-of (result)
  "Return the run that gave RESULT, a result's number, as a plist.
That is `devtools-sql-result--info'; in a run of several queries, the
query that gave it, with the :profile, :name and :source of the
buffer's.  Its keys are those `devtools-sql-result--info' says
describe a run: :connection :sql :location :target :timeout..."
  (let ((info devtools-sql-result--info))
    (if-let* ((units (plist-get info :units))
              (unit (nth (1- (devtools-sql-result--unit-of result)) units)))
        (append (list :profile (plist-get info :profile) :name (plist-get info :name)
                      :source (plist-get info :source))
                unit)
      info)))

(defun devtools-sql-result-statement-of (result)
  "Return the number of the statement that gave RESULT in its run, from 1.
That is RESULT; in a run of several queries, its number in its query."
  (if (plist-get devtools-sql-result--info :units)
      (plist-get (nth (1- result) (plist-get devtools-sql-result--info :results)) :statement)
    result))

(defun devtools-sql-result--all-rows-p (&optional run)
  "Return non-nil if every result of RUN shows all its rows.
RUN is `devtools-sql-result--info' by default, or a query of a run of
several."
  (seq-every-p #'devtools-sql-result-complete-p
               (plist-get (or run devtools-sql-result--info) :results)))

(defun devtools-sql-result-complete-p (set)
  "Return non-nil if the result SET holds all its rows.
Not when it says rows not counted follow, see
`devtools-sql-result-limit-query'."
  (and (not (plist-get set :more))
       (>= (length (plist-get set :rows)) (or (plist-get set :totalRows) 0))))

(defun devtools-sql-result--place (&optional position)
  "Return where POSITION (default point) is, for `devtools-sql-result--goto-place'.
That is (RESULT ROW . COLUMN) on a table row, as for the marks, (:query
KEY) on a query above results (see `devtools-sql-result--insert-heading'),
\(RESULT) elsewhere in a result, (:unit UNIT) elsewhere in a query of
several, and nil on the query on top."
  (save-excursion
    (when position
      (goto-char position))
    (let ((heading (devtools-sql-result--heading-at))
          (result (devtools-sql-result--at)))
      (cond
       ((and heading (not (eq heading 'top))) (list :query heading))
       (result (cons result (and (org-at-table-p) (not (org-at-table-hline-p))
                                 (devtools-sql-result--cell))))
       ((devtools-sql-result--unit-at) (list :unit (devtools-sql-result--unit-at)))))))

(defun devtools-sql-result--goto-place (place)
  "Move to PLACE, from `devtools-sql-result--place', or as near as it gets.
Past the last row or column of the table, that is the last one; in a
result that is gone, the first row of the first table."
  (pcase-let ((`(,result ,row . ,column) place))
    (cond
     ((null place) (goto-char (point-min)))
     ((eq result :query)
      (if-let* ((bounds (devtools-sql-result--heading-bounds row)))
          (goto-char (car bounds))
        (devtools-sql-result--goto-first-row)))
     ((eq result :unit)
      (if-let* ((bounds (devtools-sql-result--unit-bounds row)))
          (goto-char (car bounds))
        (devtools-sql-result--goto-first-row)))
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

(defun devtools-sql-result--report-more (marks &optional limit run)
  "Say what fetching more rows brought; MARKS marked cells were cleared.
LIMIT is how many rows of each result were asked for, by default the
buffer's; RUN the run they are of, see `devtools-sql-result--all-rows-p'."
  (message "%s%s"
           (if (devtools-sql-result--all-rows-p run)
               "All rows fetched"
             (format "Up to %d rows of each result fetched"
                     (or limit
                         (plist-get devtools-sql-result--info :max-rows)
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
another order.

In a run of several queries, only the query point is under runs again,
for its own results; the others stay as they are."
  (interactive "p")
  (let* ((count (or count 1))
         (info devtools-sql-result--info)
         (buffer (current-buffer))
         (units (plist-get info :units))
         (number (and units (devtools-sql-result--unit-at)))
         (run (devtools-sql-result--run-at)))
    (unless (> count 0)
      (user-error "The number of batches to fetch must be positive"))
    (pcase (plist-get info :state)
      ('running (user-error (if units "The queries are still running" "The query is still running")))
      ((guard units)
       (unless (eq (plist-get run :state) 'done)
         (user-error "No rows to fetch: this query has no results")))
      ('done)
      (_ (user-error "No rows to fetch")))
    (if (devtools-sql-result--all-rows-p run)
        (message "All rows are shown already")
      (devtools-sql-result--check-rerun t (and units (list (plist-get run :sql))))
      (let* ((window (get-buffer-window buffer))
             ;; Each result showing fewer rows than the limit shows them
             ;; all, so the next ones of every result start past it.
             (limit (or (plist-get run :max-rows) devtools-sql-result-max-rows))
             (more (list :place (devtools-sql-result--place)
                         :line (if window
                                   (count-lines (window-start window) (line-beginning-position))
                                 0)
                         :marks (length devtools-sql-result--marks)
                         :limit (and units (+ limit (* count devtools-sql-result-max-rows)))
                         :unit number)))
        (if units
            (progn
              ;; Set first: the run may end before the call returns.
              (setq devtools-sql-result--info (plist-put info :more more))
              (funcall devtools-sql-result--rerun-function
                       (+ limit (* count devtools-sql-result-max-rows)) limit number))
          (funcall devtools-sql-result--rerun-function
                   (+ limit (* count devtools-sql-result-max-rows))
                   limit)
          ;; The run started a new plist; its result goes back to this place.
          (with-current-buffer buffer
            (setq devtools-sql-result--info
                  (plist-put devtools-sql-result--info :more more))))))))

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
                       (let ((joined (plist-put (copy-sequence new) :rows
                                                (vconcat (plist-get old :rows) (plist-get new :rows)))))
                         ;; Counted (`devtools-sql-result-count-rows'): its
                         ;; count stays, the next rows being limited.
                         (if (plist-get old :counted)
                             (thread-first joined
                                           (plist-put :totalRows (plist-get old :totalRows))
                                           (plist-put :more nil)
                                           (plist-put :counted t))
                           joined))
                     new))
                 shown next))))

(defun devtools-sql-result-quit ()
  "Close the window of this result buffer; kill a temporary one.
A temporary result buffer (see `devtools-sql-result--temporary') is
killed with its window: no later run from the file would show in it.
The window goes back as it was before it showed the buffer, gone if it
was made for it, and the window selected then, the query file's say,
is selected again (see `quit-restore-window'); killing a temporary
buffer otherwise does the same, see `devtools-temporary-quit-windows'."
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

(defun devtools-sql-result--yes-no (label value)
  "Menu label LABEL followed by yes or no, as VALUE says."
  (concat label " " (propertize (if value "yes" "no") 'face 'transient-value)))

(defun devtools-sql-result--show-queries-description ()
  "Menu label showing whether each result of several shows its statement."
  (devtools-sql-result--yes-no "Statement above each result" devtools-sql-result-show-queries))

(defun devtools-sql-result--show-tables-description ()
  "Menu label showing whether the tables of the queries show."
  (devtools-sql-result--yes-no "Tables of the query" devtools-sql-result-show-tables))

(defun devtools-sql-result--show-conditions-description ()
  "Menu label showing whether the conditions of the queries show."
  (devtools-sql-result--yes-no "Conditions of the query" devtools-sql-result-show-conditions))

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
       (not (devtools-sql-result--error-text))))

(defun devtools-sql-result--no-file-p ()
  "Return non-nil if this result came from no query file to go back to.
See `devtools-sql-result-switch-to-file'."
  (not (or (buffer-live-p (plist-get devtools-sql-result--info :source))
           (plist-get devtools-sql-result--info :location))))

(defun devtools-sql-result--not-running-p ()
  "Return non-nil if this result's query is not running, so nothing to cancel."
  (not (eq (plist-get devtools-sql-result--info :state) 'running)))

(defun devtools-sql-result--single-result-p ()
  "Return non-nil if there are not several results to move between."
  (not (and devtools-sql-result-mode
            (length> (plist-get devtools-sql-result--info :results) 1))))

(defun devtools-sql-result--nothing-to-count-p ()
  "Return non-nil if the result the table keys work on has no rows to count.
See `devtools-sql-result-count-rows'."
  (let ((result (and devtools-sql-result-mode (devtools-sql-result--current-result))))
    (not (and result
              (plist-get (nth (1- result) (plist-get devtools-sql-result--info :results)) :more)))))

(defun devtools-sql-result--all-rows-shown-p ()
  "Return non-nil if there are no more rows to fetch.
That is while the query runs, after an error, or when every result
shows all its rows."
  (let ((run (devtools-sql-result--run-at)))
    (or (not devtools-sql-result-mode)
        (not (eq (plist-get run :state) 'done))
        (devtools-sql-result--all-rows-p run))))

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
     :inapt-if devtools-sql-result--no-table-p)
    ("R" "UPDATEs restoring the values shown" devtools-sql-restore-copy-updates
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
    ("C-c C-r" "Go back to the query file" devtools-sql-result-switch-to-file
     :inapt-if devtools-sql-result--no-file-p)
    ("g" "Run again" devtools-sql-result-rerun
     :if (lambda () devtools-sql-result-allow-rerun))
    ("M" "Fetch more rows (runs again)" devtools-sql-result-fetch-more
     :if (lambda () devtools-sql-result-allow-rerun)
     :inapt-if devtools-sql-result--all-rows-shown-p)
    ("c" "Count all rows (runs again)" devtools-sql-result-count-rows
     :if (lambda () devtools-sql-result-allow-rerun)
     :inapt-if devtools-sql-result--nothing-to-count-p)
    ("k" "Cancel the running query" devtools-sql-result-cancel
     :inapt-if devtools-sql-result--not-running-p)
    ("t" "Pin or unpin the result, kept until deleted" devtools-sql-result-toggle-pin
     :if devtools-sql-result--saved-at-point)
    ("q" devtools-sql-result-quit :description devtools-sql-result--quit-description)]
   ["Show"
    ("v q" devtools-sql-result-toggle-show-queries
     :description devtools-sql-result--show-queries-description :transient t)
    ("v t" devtools-sql-result-toggle-show-tables
     :description devtools-sql-result--show-tables-description :transient t)
    ("v c" devtools-sql-result-toggle-show-conditions
     :description devtools-sql-result--show-conditions-description :transient t)]])

;;; Mode

(autoload 'devtools-sql-export-result "devtools-sql-export" nil t)
(autoload 'devtools-sql-restore-copy-updates "devtools-sql-restore" nil t)
(autoload 'devtools-sql-result-count-rows "devtools-sql" nil t)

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
  "R" #'devtools-sql-restore-copy-updates
  "N" #'devtools-sql-result-toggle-copy-null
  "H" #'devtools-sql-result-toggle-copy-header
  "D" #'devtools-sql-result-set-copy-delimiter
  "g" #'devtools-sql-result-rerun
  "M" #'devtools-sql-result-fetch-more
  "c" #'devtools-sql-result-count-rows
  "k" #'devtools-sql-result-cancel
  "t" #'devtools-sql-result-toggle-pin
  "v q" #'devtools-sql-result-toggle-show-queries
  "v t" #'devtools-sql-result-toggle-show-tables
  "v c" #'devtools-sql-result-toggle-show-conditions
  "C-c C-r" #'devtools-sql-result-switch-to-file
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
  "k" #'devtools-sql-result-cancel
  "C-c C-r" #'devtools-sql-result-switch-to-file)

;; `devtools-sql-result-mode' is off until the result arrives, as its
;; keys need the table.
(define-minor-mode devtools-sql-result-running-mode
  "Keys of a result buffer while its query runs, to cancel it."
  :keymap devtools-sql-result-running-mode-map)

(provide 'devtools-sql-result)
;;; devtools-sql-result.el ends here
