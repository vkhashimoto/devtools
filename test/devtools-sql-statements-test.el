;;; devtools-sql-statements-test.el --- Tests for statements split at their ;  -*- lexical-binding: t; -*-

;; Run with the other tests: ./run-tests.sh (test/devtools-test.el is
;; loaded first, for its helpers).

;;; Code:

(require 'ert)
(require 'devtools)

(defmacro devtools-sql-statements-test--in (text &rest body)
  "Run BODY in a temporary query buffer holding TEXT.
Point is where TEXT has a `|', which is left out, else at its start.
The buffer is linked to local/app, without its file."
  (declare (indent 1))
  `(let ((devtools-profiles '((local :postgres ((:name "app"))))))
     (with-temp-buffer
       (sql-mode)
       (setq-local devtools-sql-connection '(:name "app")
                   devtools-sql-profile 'local)
       (insert ,text)
       (goto-char (point-min))
       (when (search-forward "|" nil t)
         (delete-char -1))
       ,@body)))

(defun devtools-sql-statements-test--query ()
  "Return the text of the query at point, trimmed."
  (string-trim (apply #'buffer-substring-no-properties
                      (devtools-sql--query-bounds-at (point)))))

(defun devtools-sql-statements-test--at (text)
  "Return the query of TEXT at its `|', trimmed."
  (devtools-sql-statements-test--in text
    (devtools-sql-statements-test--query)))

;;; Splitting

(ert-deftest devtools-sql-statements-test-paragraph ()
  ;; Point anywhere in a statement, its first line, its last, or its ;.
  (dolist (text '("|select * from a;\nselect * from b\n where x = 1;\nselect 3\n"
                  "select * from a|;\nselect * from b\n where x = 1;\nselect 3\n"))
    (should (equal (devtools-sql-statements-test--at text) "select * from a;")))
  (dolist (text '("select * from a;\n|select * from b\n where x = 1;\nselect 3\n"
                  "select * from a;\nselect * from b\n where| x = 1;\nselect 3\n"
                  "select * from a;\nselect * from b\n where x = 1|;\nselect 3\n"))
    (should (equal (devtools-sql-statements-test--at text) "select * from b\n where x = 1;")))
  ;; The last one may have no ;.
  (should (equal (devtools-sql-statements-test--at
                  "select * from a;\nselect * from b\n where x = 1;\nselect| 3\n")
                 "select 3"))
  ;; Only its own paragraph: the blank lines still separate queries.
  (should (equal (devtools-sql-statements-test--at "select 1;\n\nselect 2;\n|select 3;\n\nselect 4;")
                 "select 3;")))

(ert-deftest devtools-sql-statements-test-one-line ()
  ;; On one line, by column; right after a ; is still its statement.
  (should (equal (devtools-sql-statements-test--at "sel|ect 1; select 2;") "select 1;"))
  (should (equal (devtools-sql-statements-test--at "select 1;| select 2;") "select 1;"))
  (should (equal (devtools-sql-statements-test--at "select 1; |select 2;") "select 2;"))
  (should (equal (devtools-sql-statements-test--at "select 1; select 2;|") "select 2;"))
  (should (equal (devtools-sql-statements-test--at "select 1;select| 2;select 3") "select 2;")))

(ert-deftest devtools-sql-statements-test-end-of-line-and-comments ()
  (let ((text "select 1;  -- the first\n-- about the second\nselect 2;\n"))
    ;; After the ; that ends a line, blanks and comment included: that statement.
    (dolist (at '("select 1;|  --" "select 1;  |--" "-- the| first" "first|\n"))
      (should (equal (devtools-sql-statements-test--at (string-replace (string-replace "|" "" at) at text))
                     "select 1;")))
    ;; The comment lines right above a statement are part of it.
    (dolist (at '("-- about| the" "select| 2"))
      (should (equal (devtools-sql-statements-test--at (string-replace (string-replace "|" "" at) at text))
                     "-- about the second\nselect 2;"))))
  ;; A comment after the last ; is what point is on.
  (should (equal (devtools-sql-statements-test--at "select 1;\n-- a| note\n") "-- a note"))
  ;; Nothing but blanks after it: still the last statement.
  (should (equal (devtools-sql-statements-test--at "select 1;\nselect 2;  \n  |\n") "select 2;")))

(ert-deftest devtools-sql-statements-test-literals ()
  ;; A ; in a string, a quoted name or a comment doesn't end a statement.
  (dolist (sql '("select 'a;b', 'it''s;' from t;"
                 "select E'a\\';b' from t;"
                 "select \"odd;name\" from t;"
                 "select 1 -- a ; in a comment\n  + 1;"
                 "select 1 /* a ; /* nested ; */ still ; */ + 1;"))
    (should (equal (devtools-sql-statements-test--at (concat "select 0;\n" sql "|\nselect 9;"))
                   sql)))
  ;; Nor in a dollar-quoted string: a function body stays whole.
  (let ((function (concat "create function f() returns int as $body$\n"
                          "begin\n  perform $$;$$;\n  return 1;\nend;\n"
                          "$body$ language plpgsql;")))
    (dolist (at '("beg|in" "return| 1" "language| plpgsql"))
      (should (equal (devtools-sql-statements-test--at
                      (concat "select 0;\n"
                              (string-replace (string-replace "|" "" at) at function)
                              "\nselect 9;"))
                     function))))
  ;; $1 is no dollar quote, nor $ inside a name.
  (should (equal (devtools-sql-statements-test--at "select $1;\nselect a$b$ from t;\nselect| 2;")
                 "select 2;")))

(ert-deftest devtools-sql-statements-test-single-unchanged ()
  ;; A paragraph with one statement: the same bounds as before.
  (dolist (text '("\n\n-- orders\nselect *\n|from orders;\n\nselect 2;"
                  "select 1|\nfrom t\n"
                  "select 1;  -- note|\n"
                  "-- only a comment|\n"))
    (devtools-sql-statements-test--in text
      (should (equal (devtools-sql--query-bounds-at (point))
                     (devtools-sql--block-bounds-at (point)))))))

(ert-deftest devtools-sql-statements-test-marked-and-region ()
  ;; A query started by a --# line is one query, with or without --!.
  (should (equal (devtools-sql-statements-test--at "--# Two\nselect 1;\nselect| 2;\n--!\n")
                 "--# Two\nselect 1;\nselect 2;\n--!"))
  (should (equal (devtools-sql-statements-test--at "select 0;\n--# Two\nselect 1; select| 2;\n")
                 "--# Two\nselect 1; select 2;"))
  ;; Statements right after a --! are split.
  (should (equal (devtools-sql-statements-test--at "--# a\nselect 1;\n--!\nselect 2;\nselect| 3;")
                 "select 3;"))
  ;; An active region runs as it is.
  (devtools-sql-statements-test--in "select 1;\nselect 2;\nselect 3;"
    (transient-mark-mode 1)
    (set-mark (point))
    (forward-line 2)
    (activate-mark)
    (should (equal (devtools-sql--query-bounds) (list (point-min) (line-beginning-position))))))

;;; Parameter lines and settings

(ert-deftest devtools-sql-statements-test-parameter-lines ()
  (let ((text "@set x = 'a;b'\n@unset y;\n--@ z = 1;\nselect :x;\nselect 2;"))
    ;; A ; on a parameter line ends nothing: they belong to the statement below.
    (should (equal (devtools-sql-statements-test--at (string-replace "select :x" "select| :x" text))
                   "@set x = 'a;b'\n@unset y;\n--@ z = 1;\nselect :x;"))
    (should (equal (devtools-sql-statements-test--at (string-replace "select 2" "select| 2" text))
                   "select 2;"))
    (devtools-sql-statements-test--in text
      (let (sent)
        (cl-letf (((symbol-function 'devtools-sql-execute)
                   (lambda (_conn _profile query &rest _) (push query sent))))
          ;; C-c C-c on an @set line binds it, nothing is sent.
          (call-interactively #'devtools-sql-run)
          (should (equal devtools-sql-parameters-bound '(("x" . "'a;b'"))))
          (should-not sent)
          ;; On the statement below, it runs with the value, the lines left out.
          (forward-line 3)
          (call-interactively #'devtools-sql-run)
          (should (equal sent '("select 'a;b';")))
          (forward-line 1)
          (call-interactively #'devtools-sql-run)
          (should (equal (car sent) "select 2;")))))))

(ert-deftest devtools-sql-statements-test-settings ()
  ;; A --@@ line applies to the statements below it, in its paragraph too.
  (devtools-sql-statements-test--in
      "--@@ timeout = 5s\nselect 1;\nselect 2;\n--@@ timeout = 1min\nselect 3; select 4;"
    (dolist (case '(("select 1" . 5000) ("select 2" . 5000) ("select 3" . 60000) ("select 4" . 60000)))
      (goto-char (point-min))
      (search-forward (car case))
      (should (eql (apply #'devtools-sql-query-timeout (devtools-sql--query-bounds-at (point)))
                   (cdr case))))))

;;; What uses the query at point

(ert-deftest devtools-sql-statements-test-bar ()
  ;; The bar marks what C-c C-c runs: the statement, comments above it included.
  (devtools-test--with-block-buffer 'local
    (erase-buffer)
    (insert "select 1;\n-- b\nselect *\nfrom b;\nselect 3; select 4;\n")
    (goto-char (point-min))
    (search-forward "from b")
    (devtools-block-update)
    (should (equal (car (devtools-test--block-lines)) '(2 3 4)))
    (should (equal (apply #'buffer-substring-no-properties (devtools-sql--query-bounds))
                   "-- b\nselect *\nfrom b;"))
    (search-forward "select 4")
    (devtools-block-update)
    (should (equal (car (devtools-test--block-lines)) '(5)))))

(defconst devtools-sql-statements-test--er-sql
  "select 1;\n-- b\nselect *\nfrom b;\nselect 3; select 4;\n\nselect 5;\n"
  "Query file text for the expand-region tests.")

(ert-deftest devtools-sql-statements-test-er-steps ()
  ;; The statement, then the whole paragraph it is in, unsplit.
  (with-temp-buffer
    (insert devtools-sql-statements-test--er-sql)
    (sql-mode)
    (transient-mark-mode 1)
    (dolist (case '(("from b" "select *\nfrom b;")
                    ("select 4" "select 4;")))
      (goto-char (point-min))
      (search-forward (car case))
      (deactivate-mark)
      (devtools-sql-er-mark-statement)
      (should (equal (buffer-substring (region-beginning) (region-end)) (cadr case)))
      (devtools-sql-er-mark-block)
      (should (equal (buffer-substring (region-beginning) (region-end))
                     "select 1;\n-- b\nselect *\nfrom b;\nselect 3; select 4;")))))

(defun devtools-sql-statements-test--er-steps (needle)
  "Return the regions `er/expand-region' selects from NEEDLE, in order."
  (with-temp-buffer
    (insert devtools-sql-statements-test--er-sql)
    (sql-mode)
    (transient-mark-mode 1)
    (goto-char (point-min))
    (search-forward needle)
    (goto-char (match-beginning 0))
    (let ((last-command nil)
          steps)
      (dotimes (_ 10)
        (setq this-command 'er/expand-region)
        (let ((inhibit-message t)) (er/expand-region 1))
        (setq last-command 'er/expand-region)
        (let ((text (buffer-substring-no-properties (region-beginning) (region-end))))
          (unless (equal text (car steps)) (push text steps))))
      (nreverse steps))))

(ert-deftest devtools-sql-statements-test-er-expand-region ()
  (skip-unless (require 'expand-region nil t))
  ;; The statement, the paragraph, the buffer.
  (should (equal (last (devtools-sql-statements-test--er-steps "from b") 3)
                 (list "select *\nfrom b;"
                       "select 1;\n-- b\nselect *\nfrom b;\nselect 3; select 4;"
                       devtools-sql-statements-test--er-sql)))
  ;; A paragraph that is the statement is no step of its own.
  (should (equal (last (devtools-sql-statements-test--er-steps "5;") 2)
                 (list "select 5;" devtools-sql-statements-test--er-sql))))

(ert-deftest devtools-sql-statements-test-location ()
  ;; The run's location is the statement's line, and RET finds it by its text.
  (let ((file (make-temp-file "devtools-statements" nil ".sql"
                              "select 1;\nselect 2; select :n;\n"))
        calls)
    (unwind-protect
        (save-window-excursion
          (devtools-test--with-profiles
            (with-current-buffer (find-file-noselect file)
              (setq-local devtools-sql-connection (devtools-test--conn 'local "app")
                          devtools-sql-profile 'local)
              (setq devtools-sql-parameters-bound '(("n" . "3")))
              (cl-letf (((symbol-function 'devtools-sql-execute)
                         (lambda (&rest args) (push args calls))))
                (search-forward ":n")
                (call-interactively #'devtools-sql-run))
              (pcase-let ((`(,_ ,_ ,query ,_ ,_ ,location) (car calls)))
                (should (equal query "select 3;"))
                (should (equal (plist-get location :text) "select :n;"))
                (should (eql (plist-get location :line) 2))
                (let ((entry (devtools-sql-run-entry '(:name "app") 'local nil location
                                                     query 'pool (float-time))))
                  (goto-char (point-min))
                  (devtools-sql-history-visit entry)
                  (should (equal (buffer-substring (point) (line-end-position)) "select :n;"))))
              (set-buffer-modified-p nil)
              (kill-buffer))))
      (delete-file file))))

(ert-deftest devtools-sql-statements-test-copy-goes-after-paragraph ()
  ;; A copy never lands between two statements of a paragraph.
  (should (equal (devtools-test--insert-query "select 1;\nselect 2;\n\nselect 3;\n" 1)
                 "select 1;\nselect 2;\n\nselect 9;\n\nselect 3;\n"))
  (should (equal (devtools-test--insert-query "select 1; select 2;\n" 1)
                 "select 1; select 2;\n\nselect 9;\n")))

(ert-deftest devtools-sql-statements-test-postgres-runs-one ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (insert "select 1 as one;\nselect 2 as two; select 3 as three;\n")
    (goto-char (point-min))
    (search-forward "two")
    (save-window-excursion (call-interactively #'devtools-sql-run))
    (let ((result (get-buffer "*SQL Result: local/app*")))
      (should (eq (devtools-test--wait-for-result result) 'done))
      (with-current-buffer result
        (should (equal (devtools-test--body) "| two |\n|-----|\n|   2 |\n"))
        (should (equal (length (plist-get devtools-sql-result--info :results)) 1))))))

;;; devtools-sql-statements-test.el ends here
