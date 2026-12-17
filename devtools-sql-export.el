;;; devtools-sql-export.el --- Export query results to files  -*- lexical-binding: t; -*-

;;; Commentary:

;; Writes the result of a query to a file, as CSV or as SQL INSERT
;; statements:
;;
;;   C-c C-e  in a query file: run the query at point (or the region)
;;            and export all of its rows; no result buffer is involved.
;;            Its parameters are replaced, and its timeout and
;;            datasource apply, as for C-c C-c
;;   e        in a result buffer: export the result at point (on the
;;            query, the last one with rows), as if it were alone.  When
;;            it shows only the first `devtools-sql-result-max-rows'
;;            rows, the query runs again for all of them, with the
;;            timeout it ran with, if `devtools-sql-result-allow-rerun'
;;            allows it; C-u e exports the rows already fetched instead
;;
;; C-c C-k in the query file the export came from cancels it, leaving
;; the file as it was.
;;
;; Running the query for an export, devtools-server writes the file
;; itself (query/export), so the rows never come to Emacs; it writes the
;; rows of the last statement that returns rows, or of the one asked for
;; (a result buffer's result at point).  A query that may write asks
;; first on a writable production connection, before the file is asked
;; for, see `devtools-sql-confirm-write'.  Rows a result buffer
;; already holds are written from here, in the same formats.  A LIMIT in
;; the query still applies.  Values are exported as Postgres sends them:
;; | and newlines stay as they are, unlike in the result table.
;;
;; CSV has a header line, quotes fields as RFC 4180 does, writes NULL as
;; nothing and an empty string as "".  SQL writes one INSERT per row, into
;; the table the query reads from unless another is given; numbers and
;; booleans are left unquoted.

;;; Code:

(require 'cl-lib)
(require 'devtools-sql)

(defcustom devtools-sql-export-directory "~/"
  "Directory offered for the first export.
Later exports offer the directory of the previous one."
  :type 'directory
  :group 'devtools)

(defvar devtools-sql-export--last-directory nil
  "Directory of the previous export.")

(defvar devtools-sql-export--last-format nil
  "Format of the previous export.")

(defconst devtools-sql-export--formats
  '(("csv" . devtools-sql-export--csv)
    ("sql" . devtools-sql-export--inserts))
  "Export formats: the name, also the file extension, and a function
called with a result set and a table name that returns the text.")

;;; CSV

(defun devtools-sql-export--csv-field (value)
  "Return VALUE as a CSV field; nil (NULL) is an empty field."
  (cond ((null value) "")
        ;; Quoted, so it differs from NULL.
        ((string-empty-p value) "\"\"")
        ((string-match-p "[,\"\n\r]" value)
         (concat "\"" (string-replace "\"" "\"\"" value) "\""))
        (t value)))

(defun devtools-sql-export--csv (set _table)
  "Return the result SET as CSV text, with a header line."
  (mapconcat (lambda (row)
               (concat (mapconcat #'devtools-sql-export--csv-field row ",") "\n"))
             (cons (mapcar (lambda (column) (plist-get column :name))
                           (plist-get set :columns))
                   (append (plist-get set :rows) nil))
             ""))

;;; SQL

(defconst devtools-sql-export--reserved-words
  '("all" "analyse" "analyze" "and" "any" "array" "as" "asc" "asymmetric"
    "authorization" "binary" "both" "case" "cast" "check" "collate" "collation"
    "column" "concurrently" "constraint" "create" "cross" "current_catalog"
    "current_date" "current_role" "current_schema" "current_time"
    "current_timestamp" "current_user" "default" "deferrable" "desc" "distinct"
    "do" "else" "end" "except" "false" "fetch" "for" "foreign" "freeze" "from"
    "full" "grant" "group" "having" "ilike" "in" "initially" "inner" "intersect"
    "into" "is" "isnull" "join" "lateral" "leading" "left" "like" "limit"
    "localtime" "localtimestamp" "natural" "not" "notnull" "null" "offset" "on"
    "only" "or" "order" "outer" "overlaps" "placing" "primary" "references"
    "returning" "right" "select" "session_user" "similar" "some" "symmetric"
    "system_user" "table" "tablesample" "then" "to" "trailing" "true" "union"
    "unique" "user" "using" "variadic" "verbose" "when" "where" "window" "with")
  "Postgres' reserved words, which column names must quote.")

(defconst devtools-sql-export--unquoted-types
  '("int2" "int4" "int8" "float4" "float8" "numeric" "oid")
  "Column types whose values are written as numbers.")

(defun devtools-sql-export--identifier (name)
  "Return the column NAME, double-quoted when Postgres needs it."
  (if (and (let ((case-fold-search nil))
             (string-match-p "\\`[a-z_][a-z0-9_$]*\\'" name))
           (not (member name devtools-sql-export--reserved-words)))
      name
    (concat "\"" (string-replace "\"" "\"\"" name) "\"")))

(defun devtools-sql-export--literal (value type)
  "Return VALUE, of the Postgres TYPE, as an SQL literal."
  (cond ((null value) "NULL")
        ((equal type "bool") (if (equal value "t") "TRUE" "FALSE"))
        ;; NaN and Infinity are numbers only as strings.
        ((and (member type devtools-sql-export--unquoted-types)
              (string-match-p "\\`[-+0-9.eE]+\\'" value))
         value)
        (t (concat "'" (string-replace "'" "''" value) "'"))))

(defun devtools-sql-export--inserts (set table)
  "Return the result SET as INSERT statements into TABLE, one per row."
  (let* ((columns (append (plist-get set :columns) nil))
         (types (mapcar (lambda (column) (plist-get column :type)) columns))
         (prefix (format "INSERT INTO %s (%s) VALUES (" table
                         (mapconcat (lambda (column)
                                      (devtools-sql-export--identifier (plist-get column :name)))
                                    columns ", "))))
    (mapconcat (lambda (row)
                 (concat prefix
                         (string-join (cl-mapcar #'devtools-sql-export--literal row types) ", ")
                         ");\n"))
               (plist-get set :rows) "")))

(defconst devtools-sql-export--name-regexp
  "\\(?:\"\\(?:[^\"]\\|\"\"\\)+\"\\|[[:alpha:]_][[:alnum:]_$]*\\)"
  "A table, schema or database name, plain or double-quoted.")

(defun devtools-sql-export--query-table (sql)
  "Return the table SQL reads from: the name after its first FROM.
A FROM outside parentheses comes before one inside, as in a subquery or
extract(year from ...).  Return nil if no FROM is followed by a name."
  (let ((sql (replace-regexp-in-string "--[^\n]*\\|/\\*\\(?:.\\|\n\\)*?\\*/" " " sql))
        (regexp (concat "\\bfrom[ \t\n]+\\(" devtools-sql-export--name-regexp
                        "\\(?:\\." devtools-sql-export--name-regexp "\\)\\{0,2\\}\\)"))
        (case-fold-search t)
        (start 0)
        (depth 0)
        (scanned 0)
        nested top)
    (while (and (not top) (string-match regexp sql start))
      (let ((name (match-string 1 sql))
            (from (match-beginning 0)))
        (setq start (match-end 0))
        (while (< scanned from)
          (pcase (aref sql scanned)
            (?\( (setq depth (1+ depth)))
            (?\) (setq depth (1- depth))))
          (setq scanned (1+ scanned)))
        (if (<= depth 0)
            (setq top name)
          (setq nested (or nested name)))))
    (or top nested)))

;;; Exporting

(defun devtools-sql-export--rows-text (count)
  "Return \"COUNT rows\", or \"1 row\"."
  (format "%d row%s" count (if (= count 1) "" "s")))

(defun devtools-sql-export--read-target (conn profile name sql what)
  "Ask for the format, the file and, for SQL, the table of an export.
CONN, PROFILE and NAME (the query file's name, nil for the default
file) make the file's default name; SQL, the query, the table's default.
WHAT, such as \"all rows (on the pool)\", says in the prompts what is
exported.  Return (FORMAT FILE TABLE)."
  (let* ((kind (completing-read
                  (format-prompt (format "Export %s as" what)
                                 (or devtools-sql-export--last-format "csv"))
                  (mapcar #'car devtools-sql-export--formats) nil t nil nil
                  (or devtools-sql-export--last-format "csv")))
         (default-name (format "%s-%s%s.%s" profile (plist-get conn :name)
                               (if name (concat "-" (string-replace "/" "-" name)) "")
                               kind))
         (directory (or devtools-sql-export--last-directory devtools-sql-export-directory))
         (file (expand-file-name (read-file-name (format "Export %s to: " what)
                                                 directory nil nil default-name)
                                 directory))
         (file (if (file-directory-p file) (expand-file-name default-name file) file))
         (table (when (equal kind "sql")
                  (let ((default (devtools-sql-export--query-table sql)))
                    (read-string (format-prompt "INSERT INTO table" default) nil nil default)))))
    (when (and (equal kind "sql") (string-blank-p (or table "")))
      (user-error "A table name is needed for INSERT statements"))
    (when (and (file-exists-p file)
               (not (y-or-n-p (format "%s exists; overwrite it? " (abbreviate-file-name file)))))
      (user-error "Export cancelled"))
    (setq devtools-sql-export--last-format kind
          devtools-sql-export--last-directory (file-name-directory file))
    (list kind file (and table (string-trim table)))))

(defun devtools-sql-export--exported-message (rows file)
  "Return the message saying ROWS rows were exported to FILE."
  (format "Exported %s to %s" (devtools-sql-export--rows-text rows) (abbreviate-file-name file)))

(defun devtools-sql-export--write (set target)
  "Write the result SET to a file as TARGET, (FORMAT FILE TABLE), says.
For rows Emacs already holds; else devtools-server writes the file."
  (pcase-let ((`(,kind ,file ,table) target))
    (make-directory (file-name-directory file) t)
    (let ((coding-system-for-write 'utf-8-unix))
      (write-region (funcall (cdr (assoc kind devtools-sql-export--formats)) set table)
                    nil file nil 'silent))
    (message "%s" (devtools-sql-export--exported-message (length (plist-get set :rows)) file))))

(defun devtools-sql-export--entry-export (target &optional result)
  "Return TARGET, (FORMAT FILE TABLE), as a run entry's :export plist.
RESULT is the number of the statement whose rows are exported, if one."
  (pcase-let ((`(,kind ,file ,table) target))
    (append (list :format kind :file file :table table)
            (and result (list :result result)))))

(defun devtools-sql-export--run (conn profile sql target &optional source use-session name location
                                       result timeout)
  "Run SQL on CONN in PROFILE and have devtools-server export its rows.
The server writes all rows of the last statement that returns rows to
the file of TARGET, (FORMAT FILE TABLE), or of statement RESULT (from
1) when given.  With USE-SESSION, run on the session of SOURCE, a query
buffer, unless CONN is another datasource than SOURCE's; else on the
pool.  NAME, the query file's name, and LOCATION,
where SQL is in it (see `devtools-sql-execute'), are recorded in
`devtools-sql-run-functions'.  TIMEOUT, in milliseconds, stops the
query once it has run that long; nil means no limit.  A write on a
writable production connection is confirmed first, see
`devtools-sql-confirm-write'."
  (let* ((file-conn (devtools-sql--file-connection conn source))
         (session-buffer (and use-session (not file-conn) (buffer-live-p source) source))
         (started (float-time)))
    (when (and session-buffer
               (buffer-local-value 'devtools-sql--session-busy session-buffer))
      (user-error "The session is still running a query; export when it is done, or cancel it with %s"
                  (substitute-command-keys "\\<devtools-sql-query-mode-map>\\[devtools-sql-cancel]")))
    (setq conn (devtools-sql--current-connection conn profile))
    (devtools-sql-confirm-write conn profile sql)
    (devtools-server)
    (devtools-sql--refresh-connection conn profile)
    (when session-buffer
      (with-current-buffer session-buffer
        (setq devtools-sql--session-busy t)))
    (message "Exporting from %s..." (devtools-sql--server-id conn profile))
    (pcase-let ((`(,kind ,file ,table) target))
      (devtools-sql-server-run
       conn profile "query/export"
       (append (list :sql sql :format kind :file file
                     :runId (devtools-sql-new-run-id (and (buffer-live-p source) source)))
               (and table (list :table table))
               (and result (list :result result))
               (and timeout (list :timeoutMs timeout)))
       (lambda (response error)
         (when (buffer-live-p session-buffer)
           (with-current-buffer session-buffer
             (setq devtools-sql--session-busy nil)))
         (let ((commands (append (plist-get response :commands) nil)))
           (cond
            (error (message "Export failed: %s" (plist-get error :message)))
            ((eq (plist-get response :exported) t)
             (message "%s" (devtools-sql-export--exported-message (plist-get response :rows) file)))
            (result (message "Nothing exported: statement %d returned no rows this time (%s)"
                             result (if commands (string-join commands ", ") "no statements")))
            (t (message "Nothing exported: no statement returned rows (%s)"
                        (if commands (string-join commands ", ") "no statements"))))
           (run-hook-with-args 'devtools-sql-after-execute-functions conn profile
                               (and response commands))
           (run-hook-with-args 'devtools-sql-run-functions
                               (devtools-sql-run-entry
                                conn profile name location sql
                                (if session-buffer 'session 'pool) started
                                :rows (and (eq (plist-get response :exported) t)
                                           (plist-get response :rows))
                                :commands commands :error (plist-get error :message)
                                :timeout timeout
                                :file-connection (plist-get file-conn :name)
                                :export (devtools-sql-export--entry-export target result)))))
       session-buffer))))

;;;###autoload
(defun devtools-sql-export-query (start end target &optional other confirmed)
  "Run the query between START and END and export all of its rows.
devtools-server writes the rows of its last statement that returns rows
to the file.  Interactively, the region if active, else the query at
point, as for `devtools-sql-run'.  It runs on the buffer's session,
or on the pool with a prefix argument OTHER, the same way.  TARGET is
\(FORMAT FILE TABLE): `csv' or `sql', the file to write and, for `sql',
the table of the INSERT statements, asked for interactively.
Parameters set in the file are replaced first, as for `devtools-sql-run';
if one has no value, nothing is asked and nothing runs.  The timeout
that applies stops it, see `devtools-sql-query-timeout'.  A
--@@ datasource line runs it on another datasource, on its pool, see
`devtools-sql-query-connection'.

A write on a writable production connection is confirmed first, see
`devtools-sql-confirm-write'; interactively, before TARGET is asked
for.  CONFIRMED non-nil means it was."
  (interactive
   (progn
     (unless devtools-sql-connection
       (user-error "Buffer is not linked to a connection; open it with `devtools-sql-query'"))
     (pcase-let* ((`(,start ,end) (devtools-sql--query-bounds))
                  (query (devtools-sql-resolve-query start end))
                  (conn (devtools-sql-query-connection start end)))
       (when (string-empty-p query)
         (user-error "No query at point"))
       ;; An invalid timeout stops it before any question.
       (devtools-sql-query-timeout start end)
       ;; Asked first: refusing once the file is picked would waste it.
       (let ((confirmed (devtools-sql-confirm-write conn devtools-sql-profile query)))
         (list start end
               (devtools-sql-export--read-target
                conn devtools-sql-profile devtools-sql-query-name query
                (format "all rows (on the %s)"
                        (cond ((not (eq conn devtools-sql-connection))
                               (format "pool of %s" (plist-get conn :name)))
                              ((devtools-sql--use-session-p current-prefix-arg) "session")
                              (t "pool"))))
               current-prefix-arg confirmed)))))
  (unless devtools-sql-connection
    (user-error "Buffer is not linked to a connection; open it with `devtools-sql-query'"))
  (let ((query (devtools-sql-resolve-query start end))
        (conn (devtools-sql-query-connection start end))
        (timeout (devtools-sql-query-timeout start end)))
    (when (string-empty-p query)
      (user-error "No query at point"))
    (pulse-momentary-highlight-region start end)
    (devtools-sql-highlight-used-parameters start end)
    (let ((devtools-sql--write-confirmed confirmed))
      (devtools-sql-export--run conn devtools-sql-profile query target
                                (current-buffer) (devtools-sql--use-session-p other)
                                devtools-sql-query-name
                                (devtools-sql--query-location start end query)
                                nil timeout)
      (deactivate-mark))))

(defun devtools-sql-export--result-number ()
  "Return the number (from 1) of the result `devtools-sql-export-result' exports.
That is the result at point; elsewhere, as on the query, the last one
with rows: of the query point is under, in a run of several queries.
Nil if there is none."
  (or (devtools-sql-result--at)
      (let* ((info devtools-sql-result--info)
             (results (plist-get info :results))
             (last (if (plist-get info :units)
                       (when-let* ((unit (devtools-sql-result--unit-at)))
                         (seq-find (lambda (set) (and (eql (plist-get set :unit) unit)
                                                      (plist-get set :columns)))
                                   (reverse results)))
                     (plist-get info :result))))
        (when last
          (1+ (seq-position results last #'eq))))))

(defun devtools-sql-export--result-set ()
  "Return the result set `devtools-sql-export-result' exports, or nil."
  (when-let* ((number (devtools-sql-export--result-number)))
    (nth (1- number) (plist-get devtools-sql-result--info :results))))

(defun devtools-sql-export--result-complete-p ()
  "Return non-nil if this result buffer holds all rows of the result exported."
  (devtools-sql-result-complete-p (devtools-sql-export--result-set)))

(defun devtools-sql-export--result-run ()
  "Return the run of the result `devtools-sql-export-result' exports.
See `devtools-sql-result-run-of'; the buffer's when there is none."
  (if-let* ((number (devtools-sql-export--result-number)))
      (devtools-sql-result-run-of number)
    devtools-sql-result--info))

(defun devtools-sql-export--result-description (fetched)
  "Say which rows `devtools-sql-export-result' exports, for its prompts.
FETCHED is its prefix argument.  With several results, it names the
one: \"all 12 rows of result 2/3\", in a run of several queries \"of
query 2/3\" or \"of result 1/2 of query 2/3\"."
  (let* ((set (devtools-sql-export--result-set))
         (shown (length (plist-get set :rows)))
         (total (or (plist-get set :totalRows) shown))
         (number (devtools-sql-export--result-number))
         (units (plist-get devtools-sql-result--info :units))
         (count (length (plist-get (devtools-sql-export--result-run) :results)))
         (of (concat (if (> count 1)
                         (format " of result %d/%d" (devtools-sql-result-statement-of number) count)
                       "")
                     (if units
                         (format " of query %d/%d" (plist-get set :unit) (length units))
                       ""))))
    (cond ((devtools-sql-export--result-complete-p)
           (concat "all " (devtools-sql-export--rows-text shown) of))
          ;; Its rows not all counted, see `devtools-sql-result-limit-query'.
          ((and fetched (plist-get set :more)) (format "only the %d fetched rows%s" shown of))
          (fetched (format "only the %d fetched of %d rows%s" shown total of))
          ((plist-get set :more) (format "all rows%s (runs the query again)" of))
          (t (format "all %d rows%s (runs the query again)" total of)))))

(defun devtools-sql-export--check-result (fetched)
  "Signal an error if this result buffer's result cannot be exported.
FETCHED non-nil means only the rows already fetched are wanted."
  (let ((info devtools-sql-result--info))
    (unless info
      (user-error "Not in a result buffer"))
    (pcase (plist-get info :state)
      ('running (user-error "No result to export yet"))
      ;; A run of several queries that failed has those that ran before.
      ((guard (plist-get info :units)))
      ('done)
      (_ (user-error "No result to export")))
    (unless (plist-get (devtools-sql-export--result-set) :columns)
      (user-error (if (devtools-sql-result--at)
                      "This result has no rows to export; move to one with a table"
                    "No statement of the query returned rows to export")))
    (unless (or fetched (devtools-sql-export--result-complete-p))
      (let ((other (substitute-command-keys
                    "\\[universal-argument] \\[devtools-sql-export-result] exports the rows already fetched")))
        (cond
         ((null devtools-sql-result-allow-rerun)
          (user-error "Getting all rows means running the query again, which is off (see `devtools-sql-result-allow-rerun'); %s"
                      other))
         ((and (eq devtools-sql-result-allow-rerun 'reads)
               (not (devtools-sql-read-only-query-p
                     (plist-get (devtools-sql-export--result-run) :sql))))
          (user-error "Not running again for all rows: the query may change data; %s, or export it from its file"
                      other)))))))

;;;###autoload
(defun devtools-sql-export-result (target &optional fetched confirmed)
  "Export the result at point to a file.
With several results, that is the one point is in; on the query, the
last one with rows.  Each behaves as if it were alone in the buffer:
when the buffer holds only its first rows, the query runs again, on
the same session or pool and with the same timeout, and that result's
rows are all written; in a run of several queries, the query that gave
it, on its datasource.
`devtools-sql-result-allow-rerun' says which queries may run again.
With a prefix argument FETCHED, only the rows already fetched are
exported.  TARGET and CONFIRMED are as for `devtools-sql-export-query'."
  (interactive
   (progn
     (devtools-sql-export--check-result current-prefix-arg)
     (let* ((run (devtools-sql-export--result-run))
            (confirmed
             (unless (or current-prefix-arg (devtools-sql-export--result-complete-p))
               (devtools-sql-confirm-write (plist-get run :connection)
                                           (plist-get run :profile) (plist-get run :sql)))))
       (list (devtools-sql-export--read-target (plist-get run :connection)
                                               (plist-get run :profile)
                                               (plist-get run :name)
                                               (plist-get run :sql)
                                               (devtools-sql-export--result-description
                                                current-prefix-arg))
             current-prefix-arg confirmed))))
  (devtools-sql-export--check-result fetched)
  (let* ((run (devtools-sql-export--result-run))
         ;; Named only among several, where it differs from the default.
         (number (and (length> (plist-get run :results) 1)
                      (devtools-sql-result-statement-of (devtools-sql-export--result-number)))))
    (if (or fetched (devtools-sql-export--result-complete-p))
        (let ((set (devtools-sql-export--result-set)))
          (devtools-sql-export--write set target)
          ;; Nothing ran: the rows come from the run already recorded.
          (run-hook-with-args 'devtools-sql-run-functions
                              (devtools-sql-run-entry
                               (plist-get run :connection) (plist-get run :profile)
                               (plist-get run :name) (plist-get run :location)
                               (plist-get run :sql) nil (float-time)
                               :rows (length (plist-get set :rows))
                               :file-connection (plist-get (plist-get run :file-connection)
                                                           :name)
                               :export (devtools-sql-export--entry-export target number))))
      (let ((devtools-sql--write-confirmed confirmed))
        (devtools-sql-export--run (plist-get run :connection) (plist-get run :profile)
                                  (plist-get run :sql) target
                                  (plist-get run :source)
                                  (eq (plist-get run :target) 'session)
                                  (plist-get run :name) (plist-get run :location)
                                  number
                                  (plist-get run :timeout))))))

(provide 'devtools-sql-export)
;;; devtools-sql-export.el ends here
