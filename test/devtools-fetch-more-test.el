;;; devtools-fetch-more-test.el --- Tests for fetching more rows in a result buffer  -*- lexical-binding: t; -*-

;; Uses the helpers of test/devtools-test.el, which run-tests.sh loads first.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-sql-export)

(defvar devtools-fetch-more-test--limits nil
  "Row limits the stand-in re-run was called with, latest first.")

(defvar devtools-fetch-more-test--skips nil
  "Rows to skip the stand-in re-run was called with, latest first.")

(defun devtools-fetch-more-test--rerun (&optional limit skip)
  "Stand in for running the query again with LIMIT rows of each result.
It records LIMIT and SKIP, the rows shown already, and starts the run,
as `devtools-sql-execute' does; the test shows the reply, all its rows."
  (push limit devtools-fetch-more-test--limits)
  (push skip devtools-fetch-more-test--skips)
  (let ((sql (plist-get devtools-sql-result--info :sql)))
    (with-current-buffer (save-window-excursion
                           (devtools-sql-result-start '(:name "app") 'local
                                                      #'devtools-fetch-more-test--rerun sql))
      (setq devtools-sql-result--info
            (plist-put devtools-sql-result--info :max-rows limit)))))

(defmacro devtools-fetch-more-test--with-result (response &rest body)
  "Show RESPONSE, run with a limit of 2 rows, and run BODY there.
Running again goes through `devtools-fetch-more-test--rerun'."
  (declare (indent 1))
  `(let ((devtools-sql-result-max-rows 2)
         (devtools-sql-result-allow-rerun 'reads)
         (devtools-fetch-more-test--limits nil)
         (devtools-fetch-more-test--skips nil))
     (devtools-test--with-result ,response
       (setq devtools-sql-result--rerun-function #'devtools-fetch-more-test--rerun
             devtools-sql-result--info (plist-put devtools-sql-result--info :max-rows 2))
       ,@body)))

(defun devtools-fetch-more-test--show (response)
  "Show RESPONSE in this buffer; return the messages shown meanwhile."
  (devtools-test--messages-after
   (lambda () (devtools-sql-result-show (current-buffer) response 0.1))))

(defun devtools-fetch-more-test--numbers (count)
  "A table of one column n holding 1 to COUNT."
  (mapcar (lambda (n) (list (number-to-string n))) (number-sequence 1 count)))

(ert-deftest devtools-fetch-more-test-next-batch ()
  (devtools-fetch-more-test--with-result
      (devtools-test--response (devtools-test--table '("n" "m") '(("1" "a") ("2" "b")) 5))
    ;; On the second row's second column, marked.
    (devtools-sql-result-next-row)
    (org-table-goto-column 2)
    (devtools-sql-result-mark)
    (devtools-sql-result-fetch-more)
    (should (equal devtools-fetch-more-test--limits '(4)))
    ;; Only the rows after the 2 shown are asked for.
    (should (equal devtools-fetch-more-test--skips '(2)))
    (should (eq (plist-get devtools-sql-result--info :state) 'running))
    (should (member "Up to 4 rows of each result fetched; 1 marked cell cleared"
                    (devtools-fetch-more-test--show
                     (devtools-test--response
                      (devtools-test--table '("n" "m") '(("1" "a") ("2" "b") ("3" "c") ("4" "d"))
                                            5)))))
    ;; Same cell; the marks are gone.
    (should (equal (devtools-sql-result--cell) '(3 . 2)))
    (should (equal (nth 1 (devtools-sql-result--row-fields)) "b"))
    (should-not devtools-sql-result--marks)
    (should (string-match-p "first 4 of 5 rows" (devtools-sql-result--header-line)))
    (should (equal devtools-sql-result--table-size '(4 . 2)))
    ;; What export reads agrees.
    (should (length= (plist-get (plist-get devtools-sql-result--info :result) :rows) 4))
    (should-not (devtools-sql-export--result-complete-p))
    ;; Three batches more: 4 + 3 * 2.
    (devtools-sql-result-fetch-more 3)
    (should (equal devtools-fetch-more-test--limits '(10 4)))
    (should (member "All rows fetched"
                    (devtools-fetch-more-test--show
                     (devtools-test--response
                      (devtools-test--table '("n" "m") '(("1" "a") ("2" "b") ("3" "c") ("4" "d")
                                                         ("5" "e")))))))
    (should (equal (devtools-sql-result--cell) '(3 . 2)))
    (should (string-match-p "app  5 rows" (devtools-sql-result--header-line)))
    (should (devtools-sql-export--result-complete-p))
    ;; Nothing more to fetch: no run.
    (should (equal (devtools-test--messages-after #'devtools-sql-result-fetch-more)
                   '("All rows are shown already")))
    (should (equal devtools-fetch-more-test--limits '(10 4)))
    (should (eq (plist-get devtools-sql-result--info :state) 'done))))

(ert-deftest devtools-fetch-more-test-every-result ()
  (devtools-fetch-more-test--with-result
      (devtools-test--response
       (devtools-test--table '("id") '(("1") ("2")))
       (list :totalRows 0 :command "UPDATE 3")
       (devtools-test--table '("n") '(("1") ("2")) 6))
    (should (string-match-p "\n3/3  first 2 of 6 rows\n" (devtools-test--body)))
    ;; On the last table's second row.
    (devtools-sql-result-next-result 2)
    (devtools-sql-result-next-row)
    (devtools-sql-result-fetch-more)
    (devtools-fetch-more-test--show
     (devtools-test--response
      (devtools-test--table '("id") '(("1") ("2")))
      (list :totalRows 0 :command "UPDATE 3")
      (devtools-test--table '("n") (devtools-fetch-more-test--numbers 4) 6)))
    (should (string-match-p "\n3/3  first 4 of 6 rows\n" (devtools-test--body)))
    (should (eq (devtools-sql-result--at) 3))
    (should (equal (devtools-sql-result--cell) '(3 . 1)))
    (should (equal (devtools-sql-result--row-fields) '("2")))
    (should (string-match-p "result 3/3: first 4 of 6 rows" (devtools-sql-result--header-line)))
    (should (length= (plist-get (plist-get devtools-sql-result--info :result) :rows) 4))))

(ert-deftest devtools-fetch-more-test-place ()
  (devtools-fetch-more-test--with-result
      (devtools-test--response
       (devtools-test--table '("id") '(("1") ("2")) 3)
       (list :totalRows 0 :command "UPDATE 3")
       (devtools-test--table '("n" "m") '(("1" "a") ("2" "b")) 6))
    (let ((first (devtools-test--response
                  (devtools-test--table '("id") '(("1") ("2") ("3")))
                  (list :totalRows 0 :command "UPDATE 3")
                  (devtools-test--table '("n" "m") '(("1" "a")) 6))))
      ;; A row that is gone now: the last row there is, same column.
      (devtools-sql-result-next-result 2)
      (devtools-sql-result-next-row)
      (devtools-sql-result-next-column)
      (devtools-sql-result-fetch-more)
      (devtools-fetch-more-test--show first)
      (should (eq (devtools-sql-result--at) 3))
      (should (equal (devtools-sql-result--cell) '(2 . 2)))
      ;; On a result without a table: its heading.
      (goto-char (point-min))
      (search-forward "UPDATE")
      (devtools-sql-result-fetch-more)
      (devtools-fetch-more-test--show first)
      (should (looking-at "2/3  UPDATE 3$"))
      ;; On the query: the top.
      (goto-char (point-min))
      (devtools-sql-result-fetch-more)
      (devtools-fetch-more-test--show first)
      (should (= (point) (point-min)))
      ;; A result that is gone: the first row of the first table.
      (devtools-sql-result-next-result 3)
      (devtools-sql-result-fetch-more)
      (devtools-fetch-more-test--show
       (devtools-test--response (devtools-test--table '("id") '(("1") ("2")) 3)))
      (should (equal (devtools-sql-result--cell) '(2 . 1))))))

(ert-deftest devtools-fetch-more-test-refused ()
  (let ((truncated (devtools-test--response (devtools-test--table '("n") '(("1") ("2")) 3))))
    ;; A query that may change data, as for `g'.
    (devtools-fetch-more-test--with-result truncated
      (setq devtools-sql-result--info
            (plist-put devtools-sql-result--info :sql "delete from t returning n"))
      (should (string-match-p "Not fetching more rows"
                              (cadr (should-error (devtools-sql-result-fetch-more)
                                                  :type 'user-error))))
      (should-not devtools-fetch-more-test--limits)
      ;; Unless any query may run again.
      (let ((devtools-sql-result-allow-rerun 'all))
        (devtools-sql-result-fetch-more)
        (should (equal devtools-fetch-more-test--limits '(4)))))
    (devtools-fetch-more-test--with-result truncated
      (let ((devtools-sql-result-allow-rerun nil))
        (should-error (devtools-sql-result-fetch-more) :type 'user-error))
      (should-error (devtools-sql-result-fetch-more 0) :type 'user-error)
      (should-not devtools-fetch-more-test--limits)
      ;; Not while it runs, nor after a failure.
      (devtools-sql-result-fetch-more)
      (should-error (devtools-sql-result-fetch-more) :type 'user-error)
      (devtools-sql-result-show-error (current-buffer) '(:message "boom") 0.1)
      (should-error (devtools-sql-result-fetch-more) :type 'user-error)
      (should (equal devtools-fetch-more-test--limits '(4))))))

(ert-deftest devtools-fetch-more-test-keys-and-menu ()
  (devtools-test--with-result
      (devtools-test--response (devtools-test--table '("n") '(("1"))))
    (should (eq (key-binding "M") #'devtools-sql-result-fetch-more))
    (should (transient-get-suffix 'devtools-sql-result-dispatch "M"))))

(ert-deftest devtools-fetch-more-test-postgres ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (let* ((devtools-sql-result-max-rows 10)
           (devtools-sql-result-allow-rerun 'reads)
           (query (current-buffer))
           (result (devtools-test--run "select generate_series(1, 25) as n")))
      (with-current-buffer result
        ;; The query stopped at the rows shown: how many there are is not known.
        (should (string-match-p "first 10 rows, more to fetch" (devtools-sql-result--header-line)))
        ;; On n = 7.
        (devtools-sql-result-next-row 6)
        (should (equal (devtools-sql-result--row-fields) '("7")))
        (save-window-excursion (devtools-sql-result-fetch-more))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (string-match-p "first 20 rows, more to fetch" (devtools-sql-result--header-line)))
        (should (equal (devtools-sql-result--row-fields) '("7")))
        (should (eq (plist-get devtools-sql-result--info :max-rows) 20))
        (save-window-excursion (devtools-sql-result-fetch-more))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (string-match-p "app  25 rows" (devtools-sql-result--header-line)))
        (should (length= (plist-get (plist-get devtools-sql-result--info :result) :rows) 25))
        ;; `g' keeps the larger limit.
        (save-window-excursion (devtools-sql-result-rerun))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (eq (plist-get devtools-sql-result--info :max-rows) 30))
        (should (string-match-p "app  25 rows" (devtools-sql-result--header-line))))
      ;; A run from the file starts again from the default.
      (with-current-buffer query
        (devtools-test--run "select generate_series(1, 25) as n"))
      (with-current-buffer result
        (should (eq (plist-get devtools-sql-result--info :max-rows) 10))
        (should (string-match-p "first 10 rows, more to fetch" (devtools-sql-result--header-line)))))))

(ert-deftest devtools-fetch-more-test-join-rows ()
  ;; The next rows go after those shown; counts and tags are the reply's.
  (let ((shown (list (devtools-test--table '("n") '(("1") ("2")) 5)
                     (list :totalRows 0 :command "UPDATE 3")
                     (devtools-test--table '("m") '(("x")))))
        (next (list (devtools-test--table '("n") '(("3") ("4")) 5)
                    (list :totalRows 0 :command "UPDATE 3")
                    (devtools-test--table '("m") '() 1))))
    (let ((joined (devtools-sql-result-join-rows shown next)))
      (should (equal (plist-get (nth 0 joined) :rows) [["1"] ["2"] ["3"] ["4"]]))
      (should (eq (plist-get (nth 0 joined) :totalRows) 5))
      (should (equal (plist-get (nth 1 joined) :command) "UPDATE 3"))
      ;; A result shown whole gets no rows more.
      (should (equal (plist-get (nth 2 joined) :rows) [["x"]])))
    ;; Other statements or columns: they do not line up.
    (should-not (devtools-sql-result-join-rows shown (butlast next)))
    (should-not (devtools-sql-result-join-rows
                 shown (cons (devtools-test--table '("other") '(("3")) 5) (cdr next))))))

(ert-deftest devtools-fetch-more-test-asks-for-next-rows ()
  ;; Through devtools-sql-execute: the server is asked for the next 2
  ;; rows past the 2 shown, and they are added to them.
  (devtools-test--with-profiles
    (let* ((devtools-sql-result-max-rows 2)
           (conn (devtools-test--conn 'local "app"))
           (buffer (get-buffer-create (devtools-sql-result-buffer-name conn 'local)))
           sent)
      (unwind-protect
          (cl-letf (((symbol-function 'devtools-server) #'ignore)
                    ((symbol-function 'devtools-sql--refresh-connection) #'ignore)
                    ((symbol-function 'devtools-sql-server-run)
                     (lambda (_conn _profile _method params callback &rest _)
                       (push params sent)
                       (funcall callback
                                (devtools-test--response
                                 (if (plist-get params :skipRows)
                                     (devtools-test--table '("n") '(("3") ("4")) 5)
                                   (devtools-test--table '("n") '(("1") ("2")) 5)))
                                nil))))
            (save-window-excursion
              (devtools-sql-execute conn 'local "select n"))
            (with-current-buffer buffer
              (devtools-sql-result-fetch-more)
              (should (eq (plist-get (car sent) :skipRows) 2))
              (should (eq (plist-get (car sent) :maxRows) 2))
              (should (equal (plist-get (plist-get devtools-sql-result--info :result) :rows)
                             [["1"] ["2"] ["3"] ["4"]]))
              (should (eq (plist-get devtools-sql-result--info :max-rows) 4))
              (should (string-match-p "first 4 of 5 rows" (devtools-sql-result--header-line)))))
        (kill-buffer buffer)))))

(ert-deftest devtools-fetch-more-test-limit-sent ()
  ;; Runs into a result buffer, and M, ask the server to stop at the rows
  ;; shown, unless `devtools-sql-result-limit-query' is off.
  (devtools-test--with-profiles
    (let* ((devtools-sql-result-max-rows 2)
           (conn (devtools-test--conn 'local "app"))
           (buffer (get-buffer-create (devtools-sql-result-buffer-name conn 'local)))
           sent)
      (unwind-protect
          (cl-letf (((symbol-function 'devtools-server) #'ignore)
                    ((symbol-function 'devtools-sql--refresh-connection) #'ignore)
                    ((symbol-function 'devtools-sql-server-run)
                     (lambda (_conn _profile _method params callback &rest _)
                       (push params sent)
                       (funcall callback
                                (devtools-test--response
                                 (append (if (plist-get params :skipRows)
                                             (devtools-test--table '("n") '(("3") ("4")) 4)
                                           (devtools-test--table '("n") '(("1") ("2")) 2))
                                         '(:more t)))
                                nil))))
            (save-window-excursion
              (devtools-sql-execute conn 'local "select n"))
            (should (eq (plist-get (car sent) :limit) t))
            (with-current-buffer buffer
              (should (string-match-p "first 2 rows, more to fetch" (devtools-sql-result--header-line)))
              (devtools-sql-result-fetch-more)
              (should (eq (plist-get (car sent) :limit) t))
              (should (eq (plist-get (car sent) :skipRows) 2))
              (should (string-match-p "first 4 rows, more to fetch" (devtools-sql-result--header-line)))
              (let ((devtools-sql-result-limit-query nil))
                (devtools-sql-result-rerun)
                (should-not (plist-member (car sent) :limit)))))
        (kill-buffer buffer)))))

(ert-deftest devtools-fetch-more-test-rows-not-counted ()
  ;; A result whose query stopped at the rows shown: rows may follow.
  (devtools-fetch-more-test--with-result
      (devtools-test--response (append (devtools-test--table '("n") '(("1") ("2")) 2) '(:more t)))
    (should (string-match-p "first 2 rows, more to fetch" (devtools-sql-result--header-line)))
    (should-not (devtools-sql-result--all-rows-p))
    (should-not (devtools-sql-result--all-rows-shown-p))
    (should-not (devtools-sql-export--result-complete-p))
    (should (equal (devtools-sql-export--result-description nil) "all rows (runs the query again)"))
    (should (equal (devtools-sql-export--result-description t) "only the 2 fetched rows"))
    ;; The next rows; counted, a result keeps its count.
    (let ((shown (list (append (devtools-test--table '("n") '(("1") ("2")) 5) '(:more nil :counted t))))
          (next (list (append (devtools-test--table '("n") '(("3") ("4")) 4) '(:more t)))))
      (let ((joined (car (devtools-sql-result-join-rows shown next))))
        (should (equal (plist-get joined :rows) [["1"] ["2"] ["3"] ["4"]]))
        (should (eq (plist-get joined :totalRows) 5))
        (should-not (plist-get joined :more))
        (should (equal (devtools-sql-result--set-text joined) "first 4 of 5 rows"))))
    ;; Not counted, it takes the next rows' word for it.
    (let ((joined (car (devtools-sql-result-join-rows
                        (list (append (devtools-test--table '("n") '(("1")) 1) '(:more t)))
                        (list (devtools-test--table '("n") '(("2")) 2))))))
      (should (eq (plist-get joined :totalRows) 2))
      (should (devtools-sql-result-complete-p joined)))))

(ert-deftest devtools-fetch-more-test-postgres-count ()
  ;; The query stops at the rows shown; c counts them all, which M keeps.
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (let* ((devtools-sql-result-max-rows 10)
           (devtools-sql-result-allow-rerun 'reads)
           (result (devtools-test--run "select generate_series(1, 25) as n")))
      (with-current-buffer result
        (should (string-match-p "first 10 rows, more to fetch" (devtools-sql-result--header-line)))
        (devtools-sql-result-count-rows)
        (devtools-test--wait-for (lambda () (string-match-p "first 10 of 25 rows" (devtools-sql-result--header-line))))
        (should (string-match-p "first 10 of 25 rows" (devtools-sql-result--header-line)))
        (should-error (devtools-sql-result-count-rows) :type 'user-error)
        (save-window-excursion (devtools-sql-result-fetch-more))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (string-match-p "first 20 of 25 rows" (devtools-sql-result--header-line))))
      ;; Off: every row read, and counted, as before.
      (let ((devtools-sql-result-limit-query nil))
        (devtools-test--run "select generate_series(1, 25) as n"))
      (with-current-buffer result
        (should (string-match-p "first 10 of 25 rows" (devtools-sql-result--header-line)))))))

;;; devtools-fetch-more-test.el ends here
