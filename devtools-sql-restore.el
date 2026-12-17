;;; devtools-sql-restore.el --- UPDATEs that put the rows of a result back  -*- lexical-binding: t; -*-

;;; Commentary:

;; R in a result buffer copies UPDATE statements that set the rows of
;; the result at point back to the values it shows, one statement per
;; row, found by the table's primary key:
;;
;;   UPDATE orders SET customer = 'acme', total = 120.50 WHERE id = 1;
;;
;; Run a SELECT, change the rows, and the statements undo the change.
;;
;; Which rows and columns:
;;
;;   - every row of the table, every column;
;;   - with an active region, only the rows it spans;
;;   - with marked cells in the table (m, C), only the marked columns:
;;     each row gets those of its own marked cells, and a marked cell of
;;     the header row marks that column for every row.  A row with no
;;     marked column is left out.
;;
;; The table is the one the result's statement uses: it must use only
;; one (no join or subquery), have a primary key, and the result must
;; hold the key's columns.  The key goes in WHERE, never in SET; columns
;; that are not the table's (expressions, renamed ones) and generated
;; columns are left out too, the message says which.  The table and its
;; key come from devtools-server (schema/table), on the datasource the
;; query ran on.
;;
;; The values are those Postgres sent, as export writes them (see
;; devtools-sql-export.el): `|' and newlines as they are, NULL as NULL,
;; numbers and booleans unquoted, the rest as string literals.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'devtools-sql-export)
(require 'devtools-sql-table)

(defconst devtools-sql-restore--wait 20
  "Seconds to wait for devtools-server to describe the table.")

(defun devtools-sql-restore--statement-sql (result)
  "Return the SQL of the statement that gave RESULT, a result's number.
That is its statement, when the run's statements line up with its
results; else the whole query of its run."
  (let* ((run (devtools-sql-result-run-of result))
         (parts (plist-get run :parts)))
    (if (and parts (length= parts (length (plist-get run :results))))
        (plist-get (nth (1- (devtools-sql-result-statement-of result)) parts) :sql)
      (plist-get run :sql))))

(defun devtools-sql-restore--table (sql)
  "Return the one table SQL uses, as written there.
Signal a `user-error' when it uses none or several."
  (let ((tables (devtools-sql-parse-tables sql)))
    (cond ((null tables)
           (user-error "Cannot tell which table this result comes from"))
          ((cdr tables)
           (user-error "The query uses several tables (%s): cannot tell which one to update"
                       (string-join tables ", ")))
          (t (car tables)))))

(defun devtools-sql-restore--describe (conn profile table)
  "Return the details of TABLE on CONN in PROFILE, as schema/table replies.
TABLE is a name as written in a query: orders, sales.leads, \"Odd\".
Wait for devtools-server; signal a `user-error' if it fails."
  (let* ((parts (mapcar #'car (devtools-sql-table--split table)))
         (name (car (last parts)))
         (schema (and (cdr parts) (car (last parts 2))))
         (conn (devtools-sql--current-connection conn profile))
         reply)
    (unless name
      (user-error "Not a table name: %s" table))
    (devtools-server)
    (devtools-sql--refresh-connection conn profile)
    (devtools-sql-server-request conn profile "schema/table"
                                 (list :schema (or schema "") :name name)
                                 (lambda (result error) (setq reply (list result error))))
    (let ((deadline (+ (float-time) devtools-sql-restore--wait)))
      (while (and (not reply) (< (float-time) deadline))
        (accept-process-output nil 0.05)))
    (cond ((null reply) (user-error "devtools-server did not describe %s in time" table))
          ((cadr reply) (user-error "Could not describe %s: %s"
                                    table (plist-get (cadr reply) :message)))
          (t (car reply)))))

(defun devtools-sql-restore--region-rows (result)
  "Return the (FIRST . LAST) table rows the region spans, in RESULT's table.
Rows count from 1, the header; nil without an active region.  A region
ending at the start of a line leaves that line out."
  (when (use-region-p)
    (let* ((beg (region-beginning))
           (end (region-end))
           (table (save-excursion
                    (devtools-sql-result--goto-table result)
                    (point)))
           (row-at (lambda (position)
                     (save-excursion
                       (goto-char position)
                       (unless (and (org-at-table-p)
                                    (= (org-table-begin) table))
                         (user-error "The region goes beyond the table"))
                       (car (devtools-sql-result--cell))))))
      (cons (funcall row-at beg)
            (funcall row-at (if (and (> end beg)
                                     (save-excursion (goto-char end) (bolp)))
                                (1- end)
                              end))))))

(defun devtools-sql-restore--selection (result count)
  "Return the rows and columns of RESULT to restore.
RESULT is a result's number, COUNT how many rows its table has.  Each
is (INDEX . COLUMNS): INDEX the row's among the result set's rows, from
0, COLUMNS the numbers of its columns (from 1), or t for all.  See the
Commentary for which."
  (let* ((range (devtools-sql-restore--region-rows result))
         (marks (devtools-sql-result--table-marks result))
         (header (mapcar #'cdr (seq-filter (lambda (mark) (= (car mark) 1)) marks)))
         selection)
    (dolist (row (number-sequence 2 (1+ count)))
      (when (or (null range) (<= (car range) row (cdr range)))
        (let ((columns (if (null marks)
                           t
                         (sort (delete-dups
                                (append header
                                        (mapcar #'cdr (seq-filter (lambda (mark) (= (car mark) row))
                                                                  marks))))
                               #'<))))
          (when columns
            (push (cons (- row 2) columns) selection)))))
    (nreverse selection)))

(defun devtools-sql-restore--generated-p (column)
  "Return non-nil if COLUMN, of schema/table's reply, cannot be set."
  (string-prefix-p "generated always" (or (plist-get column :default) "")))

(defun devtools-sql-restore--updates (table set details selection)
  "Return the UPDATE statements restoring SELECTION of SET in TABLE.
TABLE is the table's name as written in the query, SET the result set,
DETAILS the table's, as schema/table replies, and SELECTION as
`devtools-sql-restore--selection' returns it.  Return (STATEMENTS
COLUMNS LEFT): the statements, a list of strings; the names of the
columns they set, in the result's order; and (NAME . WHY) pairs for the
columns asked for but left out."
  (let* ((columns (append (plist-get set :columns) nil))
         (names (mapcar (lambda (column) (plist-get column :name)) columns))
         (types (mapcar (lambda (column) (plist-get column :type)) columns))
         (rows (plist-get set :rows))
         (key (append (plist-get (plist-get details :primaryKey) :columns) nil))
         (label (devtools-sql-schema--label details))
         (table-columns (append (plist-get details :columns) nil))
         (all (number-sequence 1 (length names)))
         (used nil)
         (left nil)
         statements)
    (unless key
      (user-error "%s has no primary key: cannot tell its rows apart" label))
    (when-let* ((missing (seq-remove (lambda (name) (member name names)) key)))
      (user-error "The result does not have the primary key of %s: %s"
                  label (string-join missing ", ")))
    (let ((key-positions (mapcar (lambda (name) (seq-position names name)) key)))
      (pcase-dolist (`(,index . ,wanted) selection)
        (let* ((row (elt rows index))
               (set-columns nil))
          (dolist (number (if (eq wanted t) all wanted))
            (let* ((name (nth (1- number) names))
                   (column (seq-find (lambda (column) (equal (plist-get column :name) name))
                                     table-columns))
                   (why (cond ((member name key) (and (not (eq wanted t)) "the key"))
                              ((null column) (format "not in %s" label))
                              ((devtools-sql-restore--generated-p column) "generated"))))
              (cond ((or why (member name key))
                     (when (and why (not (assoc name left)))
                       (push (cons name why) left)))
                    ;; The same column twice, as in select *, status.
                    ((assoc name set-columns))
                    (t (push (cons name (1- number)) set-columns)))))
          (when set-columns
            (setq set-columns (nreverse set-columns))
            (dolist (column set-columns)
              (cl-pushnew (cdr column) used))
            (push (format "UPDATE %s SET %s WHERE %s;"
                          table
                          (mapconcat (lambda (column)
                                       (format "%s = %s"
                                               (devtools-sql-export--identifier (car column))
                                               (devtools-sql-export--literal
                                                (elt row (cdr column)) (nth (cdr column) types))))
                                     set-columns ", ")
                          (mapconcat (lambda (position)
                                       (format "%s = %s"
                                               (devtools-sql-export--identifier (nth position names))
                                               (devtools-sql-export--literal
                                                (elt row position) (nth position types))))
                                     key-positions " AND "))
                  statements)))))
    (list (nreverse statements)
          (mapcar (lambda (position) (nth position names)) (sort used #'<))
          (nreverse left))))

(defun devtools-sql-restore--left-text (left)
  "Return LEFT, (NAME . WHY) pairs, as \"n (not in orders), id (the key)\"."
  (mapconcat (lambda (entry) (format "%s (%s)" (car entry) (cdr entry))) left ", "))

;;;###autoload
(defun devtools-sql-restore-copy-updates ()
  "Copy UPDATE statements that set the rows shown back to these values.
One statement per row of the table at point (on the query, the first
table), found by its table's primary key, setting its other columns to
the values the result holds, so running them undoes changes made since.
With an active region, only the rows it spans.  With marked cells in
the table, only the marked columns: those of each row's own marked
cells, and for every row those marked in the header row.

The table is the one the result's statement uses; it must be the only
one, have a primary key, and the result must hold the key's columns.
Columns that are not the table's, generated ones and the key are not
set."
  (interactive)
  (let* ((result (devtools-sql-result--current-result))
         (set (and devtools-sql-result-mode result
                   (nth (1- result) (plist-get devtools-sql-result--info :results)))))
    (unless (plist-get set :columns)
      (user-error "No result table here"))
    (when (seq-empty-p (plist-get set :rows))
      (user-error "This result has no rows"))
    (let* ((selection (or (devtools-sql-restore--selection result (length (plist-get set :rows)))
                          ;; Only a region can leave every row out.
                          (user-error "No row to restore in the region")))
           (table (devtools-sql-restore--table (devtools-sql-restore--statement-sql result)))
           (run (devtools-sql-result-run-of result))
           (details (devtools-sql-restore--describe (plist-get run :connection)
                                                    (plist-get run :profile) table)))
      (pcase-let ((`(,statements ,columns ,left)
                   (devtools-sql-restore--updates table set details selection)))
        (unless statements
          (user-error "No column to restore%s"
                      (if left (concat ": left out " (devtools-sql-restore--left-text left)) "")))
        (kill-new (string-join statements "\n"))
        (when (use-region-p)
          (deactivate-mark))
        (message "Copied %d UPDATE%s of %s (%s)%s"
                 (length statements) (if (length= statements 1) "" "s")
                 table (string-join columns ", ")
                 (if left (concat "; left out " (devtools-sql-restore--left-text left)) ""))))))

(provide 'devtools-sql-restore)
;;; devtools-sql-restore.el ends here
