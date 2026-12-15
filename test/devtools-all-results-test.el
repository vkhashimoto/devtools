;;; devtools-all-results-test.el --- Tests for showing every result of a run  -*- lexical-binding: t; -*-

;; Uses the helpers of test/devtools-test.el, which run-tests.sh loads first.

;;; Code:

(require 'ert)
(require 'devtools)

(defun devtools-all-results-test--three ()
  "A reply of three statements: two tables around a command."
  (devtools-test--response
   (devtools-test--table '("id" "customer") '(("1" "acme") ("2" "globex")))
   (list :totalRows 0 :command "UPDATE 3")
   (devtools-test--table '("n" "note") '(("7" nil)))))

(defun devtools-all-results-test--line ()
  "The text of the line at point."
  (buffer-substring-no-properties (line-beginning-position) (line-end-position)))

(ert-deftest devtools-all-results-test-layout ()
  (devtools-test--with-result (devtools-all-results-test--three)
    (should (equal (devtools-test--body)
                   (concat "1/3  2 rows\n"
                           "| id | customer |\n"
                           "|----+----------|\n"
                           "|  1 | acme     |\n"
                           "|  2 | globex   |\n"
                           "\n"
                           "2/3  UPDATE 3\n"
                           "\n"
                           "3/3  1 row\n"
                           "| n | note   |\n"
                           "|---+--------|\n"
                           "| 7 | [NULL] |\n")))
    (should (eq (plist-get devtools-sql-result--info :statements) 3))
    (should (length= (plist-get devtools-sql-result--info :results) 3))
    ;; Each table has its NULL overlays.
    (goto-char (point-min))
    (search-forward "[NULL]")
    (should (seq-some (lambda (o) (overlay-get o 'devtools-sql-result-null))
                      (overlays-at (1- (point)))))
    ;; Every position below the query belongs to a result.
    (goto-char (point-min))
    (search-forward "UPDATE 3")
    (should (eq (devtools-sql-result--at) 2))
    (should (eq (devtools-sql-result--at (point-max)) 3))
    (should-not (devtools-sql-result--at (point-min)))))

(ert-deftest devtools-all-results-test-single-result-unchanged ()
  ;; One result: no heading, the table or the command tag alone.
  (devtools-test--with-result
      (devtools-test--response (devtools-test--table '("n") '(("1"))))
    (should (equal (devtools-test--body) "| n |\n|---|\n| 1 |\n"))
    (should (string-match-p "app  1 row  0.10s" (devtools-sql-result--header-line))))
  (devtools-test--with-result
      (devtools-test--response (list :totalRows 0 :command "UPDATE 3"))
    (should (equal (devtools-test--body) "UPDATE 3"))
    (should-not devtools-sql-result--table-size)
    ;; From the query on top, ] goes to the only result, then no further.
    (should (= (point) (point-min)))
    (devtools-sql-result-next-result)
    (should (equal (devtools-all-results-test--line) "UPDATE 3"))
    (should-error (devtools-sql-result-next-result) :type 'user-error)))

(ert-deftest devtools-all-results-test-truncated-heading ()
  ;; `max rows' applies to each result; the heading says when it cut.
  (devtools-test--with-result
      (devtools-test--response (devtools-test--table '("n") '(("1") ("2")) 5)
                               (devtools-test--table '("m") '(("3"))))
    (should (string-prefix-p "1/2  first 2 of 5 rows\n" (devtools-test--body)))
    (should (string-match-p "\n2/2  1 row\n" (devtools-test--body)))
    (should (string-match-p "result 1/2: first 2 of 5 rows"
                            (devtools-sql-result--header-line)))
    ;; The last result's rows, as before.
    (should (eq (plist-get devtools-sql-result--info :total-rows) 1))))

(ert-deftest devtools-all-results-test-first-row-and-moving ()
  (devtools-test--with-result (devtools-all-results-test--three)
    ;; Point starts on the first table's first row.
    (should (eq (devtools-sql-result--at) 1))
    (should (equal (devtools-sql-result--cell) '(2 . 1)))
    (should (equal devtools-sql-result--table-size '(2 . 2)))
    (should (string-match-p "result 1/3: 2 rows" (devtools-sql-result--header-line)))
    ;; n stops at the end of the table.
    (devtools-sql-result-next-row)
    (should-error (devtools-sql-result-next-row) :type 'user-error)
    (should (equal (devtools-sql-result--cell) '(3 . 1)))
    ;; ] goes to the heading of a result without rows...
    (devtools-sql-result-next-result)
    (should (eq (devtools-sql-result--at) 2))
    (should (equal (devtools-all-results-test--line) "2/3  UPDATE 3"))
    (devtools-sql-result--track-point)
    (should-not devtools-sql-result--table-size)
    (should (string-match-p "result 2/3: UPDATE 3" (devtools-sql-result--header-line)))
    (should-not (string-match-p "Marked" (devtools-sql-result--header-line)))
    ;; ...and to the first row of one with a table.
    (devtools-sql-result-next-result)
    (should (eq (devtools-sql-result--at) 3))
    (should (equal (devtools-sql-result--cell) '(2 . 1)))
    (devtools-sql-result--track-point)
    (should (equal devtools-sql-result--table-size '(1 . 2)))
    (should (string-match-p "result 3/3: 1 row" (devtools-sql-result--header-line)))
    (should-error (devtools-sql-result-next-result) :type 'user-error)
    (should (eq (devtools-sql-result--at) 3))
    ;; p stops at the table's header, short of the heading.
    (devtools-sql-result-previous-row)
    (should-error (devtools-sql-result-previous-row) :type 'user-error)
    (should (equal (devtools-sql-result--cell) '(1 . 1)))
    (devtools-sql-result-previous-result 2)
    (should (eq (devtools-sql-result--at) 1))
    (should (equal (devtools-sql-result--cell) '(2 . 1)))
    (should-error (devtools-sql-result-previous-result) :type 'user-error)
    ;; From the query, ] goes to the first result.
    (goto-char (point-min))
    (devtools-sql-result-next-result)
    (should (equal (devtools-sql-result--cell) '(2 . 1)))
    (should (eq (devtools-sql-result--at) 1))))

(ert-deftest devtools-all-results-test-first-row-skips-results-without-table ()
  ;; begin; select; commit: point starts in the SELECT's table.
  (devtools-test--with-result
      (devtools-test--response (list :totalRows 0 :command "BEGIN")
                               (devtools-test--table '("n") '(("1") ("2")))
                               (list :totalRows 0 :command "COMMIT"))
    (should (eq (devtools-sql-result--at) 2))
    (should (equal (devtools-sql-result--cell) '(2 . 1)))
    (should (equal (devtools-all-results-test--line) "| 1 |")))
  ;; No table at all: point at the top.
  (devtools-test--with-result
      (devtools-test--response (list :totalRows 0 :command "BEGIN")
                               (list :totalRows 0 :command "COMMIT"))
    (should (equal (devtools-test--body) "1/2  BEGIN\n\n2/2  COMMIT\n"))
    (should (= (point) (point-min)))
    (should-not devtools-sql-result--table-sizes)
    (should (string-match-p "2 results" (devtools-sql-result--header-line)))))

(ert-deftest devtools-all-results-test-marks-per-table ()
  (devtools-test--with-result (devtools-all-results-test--three)
    (let ((kill-ring nil)
          (devtools-sql-result-copy-null-as "")
          (devtools-sql-result-copy-header t)
          (devtools-sql-result-copy-delimiter "\t"))
      ;; Mark the customer column of the first table.
      (org-table-goto-column 2)
      (devtools-sql-result-mark-whole-column)
      (should (equal (sort (devtools-sql-result--table-marks 1) #'car-less-than-car)
                     '((2 . 2) (3 . 2))))
      (should (string-match-p "Marked: 2/2 rows, 1/2 columns, 2 cells"
                              (devtools-sql-result--header-line)))
      ;; In the last table, its own marks: none yet, so w copies the cell.
      (devtools-sql-result-next-result 2)
      (devtools-sql-result--track-point)
      (should (string-match-p "Marked: 0/1 rows, 0/2 columns, 0 cells"
                              (devtools-sql-result--header-line)))
      (org-table-goto-column 2)
      (devtools-sql-result-copy)
      (should (equal (car kill-ring) "note\n"))
      (devtools-sql-result-mark)
      (should (equal (devtools-sql-result--table-marks 3) '((2 . 2))))
      (devtools-sql-result-copy)
      (should (equal (car kill-ring) "note\n"))
      (devtools-sql-result-copy-row)
      (should (equal (car kill-ring) "n\tnote\n7\t"))
      ;; Each table's header and rows are flagged from its own marks.
      (should (= (length (seq-filter (lambda (o) (overlay-get o 'before-string))
                                     (devtools-all-results-test--indicators)))
                 3))
      ;; Back in the first table, w copies its marks with its header.
      (devtools-sql-result-previous-result 2)
      (devtools-sql-result-copy)
      (should (equal (car kill-ring) "customer\nacme\nglobex"))
      ;; Toggling the mark off touches only that table.
      (devtools-sql-result-next-result 2)
      (org-table-goto-column 2)
      (devtools-sql-result-mark)
      (should-not (devtools-sql-result--table-marks 3))
      (should (length= (devtools-sql-result--table-marks 1) 2))
      (devtools-sql-result-unmark-all)
      (should-not devtools-sql-result--marks)
      (should-not (devtools-all-results-test--indicators)))))

(defun devtools-all-results-test--indicators ()
  "The marked-cell indicator overlays of the current buffer."
  (seq-filter (lambda (o) (overlay-get o 'devtools-sql-result-indicator))
              (overlays-in (point-min) (point-max))))

(ert-deftest devtools-all-results-test-region-across-tables ()
  (devtools-test--with-result (devtools-all-results-test--three)
    (let ((transient-mark-mode t))
      (push-mark (point) t t)
      (goto-char (point-max))
      (forward-line -1)
      (should-error (devtools-sql-result-mark) :type 'user-error)
      (deactivate-mark)
      ;; Within one table, the block is marked.
      (devtools-sql-result--goto-first-row 3)
      (push-mark (point) t t)
      (org-table-goto-column 2)
      (devtools-sql-result-mark)
      (should (equal (sort (devtools-sql-result--table-marks 3) (lambda (a b) (< (cdr a) (cdr b))))
                     '((2 . 1) (2 . 2))))
      (should-not (devtools-sql-result--table-marks 1)))))

(ert-deftest devtools-all-results-test-goto-table ()
  (devtools-test--with-result (devtools-all-results-test--three)
    ;; By number, at point, from a result's heading, from the query.
    (should (devtools-sql-result--goto-table 3))
    (should (equal (devtools-all-results-test--line) "| n | note   |"))
    (should-not (devtools-sql-result--goto-table 2))
    (should (equal (devtools-all-results-test--line) "| n | note   |"))
    (forward-line 2)
    (should (devtools-sql-result--goto-table))
    (should (equal (devtools-all-results-test--line) "| n | note   |"))
    (forward-line -1)
    (should (equal (devtools-all-results-test--line) "3/3  1 row"))
    (should (devtools-sql-result--goto-table))
    (should (equal (devtools-all-results-test--line) "| n | note   |"))
    (goto-char (point-min))
    (should (devtools-sql-result--goto-table))
    (should (equal (devtools-all-results-test--line) "| id | customer |"))
    ;; Rows of a given table.
    (let (rows)
      (devtools-sql-result--each-row
       (lambda (row) (push (cons row (devtools-sql-result--row-fields)) rows))
       3)
      (should (equal (nreverse rows) '((1 "n" "note") (2 "7" "[NULL]")))))
    (should (equal devtools-sql-result--table-sizes '((1 2 . 2) (3 1 . 2))))))

(ert-deftest devtools-all-results-test-query-toggle-keeps-results ()
  (devtools-test--with-result (devtools-all-results-test--three)
    (devtools-sql-result-next-result 2)
    (org-table-goto-column 2)
    (devtools-sql-result-mark)
    (devtools-sql-result-toggle-query)
    (should (eq (devtools-sql-result--at) 3))
    (should (equal (devtools-sql-result--table-marks 3) '((2 . 2))))
    (should (string-prefix-p "1/3  2 rows\n" (devtools-test--body)))
    (devtools-sql-result-previous-result)
    (should (equal (devtools-all-results-test--line) "2/3  UPDATE 3"))))

(ert-deftest devtools-all-results-test-export-result-at-point ()
  ;; e exports the result at point, as if it were alone in the buffer.
  (devtools-test--with-export-file file
    (devtools-test--with-result
        (devtools-test--response (devtools-test--table '("a") '(("1")))
                                 (devtools-test--table '("b") '(("2") ("3")) 7)
                                 (list :totalRows 0 :command "COMMIT"))
      (progn
        ;; Point starts in the first table.
        (should (equal (devtools-sql-export--result-description nil) "all 1 row of result 1/3"))
        (devtools-sql-export-result (list "csv" file nil))
        (should (equal (devtools-test--file-text file) "a\n1\n"))
        ;; The second holds 2 of its 7 rows: all would run the query again.
        (devtools-sql-result-next-result)
        (should (equal (devtools-sql-export--result-description nil)
                       "all 7 rows of result 2/3 (runs the query again)"))
        (should (equal (devtools-sql-export--result-description t)
                       "only the 2 fetched of 7 rows of result 2/3"))
        (devtools-sql-export-result (list "csv" file nil) t)
        (should (equal (devtools-test--file-text file) "b\n2\n3\n"))
        ;; A result without rows has nothing to export.
        (devtools-sql-result-next-result)
        (should-error (devtools-sql-export-result (list "csv" file nil)) :type 'user-error)
        ;; On the query: the last result with rows, as before.
        (goto-char (point-min))
        (should (eq (devtools-sql-export--result-number) 2))))))

(ert-deftest devtools-all-results-test-export-runs-for-one-result ()
  ;; A result cut short: the query runs again for that result's rows only.
  (devtools-test--with-export-file file
    (devtools-test--with-result
        (devtools-test--response (devtools-test--table '("a") '(("1")) 4)
                                 (devtools-test--table '("b") '(("2"))))
      (let ((devtools-sql-result-allow-rerun 'reads)
            sent)
        (setq devtools-sql-result--info
              (plist-put devtools-sql-result--info :sql "select 1; select 2"))
        (cl-letf (((symbol-function 'devtools-server) #'ignore)
                  ((symbol-function 'devtools-sql--refresh-connection) #'ignore)
                  ((symbol-function 'devtools-sql-server-run)
                   (lambda (_conn _profile method params &rest _) (push (cons method params) sent))))
          (devtools-sql-export-result (list "csv" file nil)))
        (should (equal (car (car sent)) "query/export"))
        (should (eq (plist-get (cdr (car sent)) :result) 1))))))

(ert-deftest devtools-all-results-test-keys-and-menu ()
  (devtools-test--with-result (devtools-all-results-test--three)
    (should (eq (key-binding (kbd "M-n")) #'devtools-sql-result-next-result))
    (should (eq (key-binding (kbd "M-p")) #'devtools-sql-result-previous-result))
    (should (transient-get-suffix 'devtools-sql-result-dispatch "M-n"))
    (should (transient-get-suffix 'devtools-sql-result-dispatch "M-p"))))

(ert-deftest devtools-all-results-test-postgres ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    ;; Result sets kept from #0 (see devtools-saved.el).
    (let* ((devtools-saved--results (make-hash-table :test #'eq))
           (result (devtools-test--run
                    "select count(*) from orders; select 'x' as a where false; select 3 as n;")))
      (with-current-buffer result
        (should (eq (plist-get devtools-sql-result--info :state) 'done))
        (should (equal (devtools-test--body)
                       ;; Each statement above its result, with its
                       ;; tables and conditions.
                       (concat "1/3  1 row  #0\n"
                               "▸ select count(*) from orders;\n"
                               "  tables: orders\n"
                               "| count |\n"
                               "|-------|\n"
                               "|     3 |\n"
                               "\n"
                               "2/3  0 rows  #1\n"
                               "▸ select 'x' as a where false;\n"
                               "  conditions: where false\n"
                               "| a |\n"
                               "|---|\n"
                               "\n"
                               "3/3  1 row  #2\n"
                               "▸ select 3 as n;\n"
                               "| n |\n"
                               "|---|\n"
                               "| 3 |\n")))
        (should (equal (devtools-sql-result--cell) '(2 . 1)))
        ;; A table without rows: ] stops on its header.
        (devtools-sql-result-next-result)
        (should (equal (devtools-sql-result--cell) '(1 . 1)))
        (should (eq (devtools-sql-result--at) 2))))
    ;; A later statement failing fails the whole run, as before.
    (let ((result (devtools-test--run "select 1; select nope from orders; select 2")))
      (with-current-buffer result
        (should (eq (plist-get devtools-sql-result--info :state) 'failed))
        (should (string-prefix-p "ERROR:  column \"nope\" does not exist"
                                 (devtools-test--body)))))))

;;; devtools-all-results-test.el ends here
