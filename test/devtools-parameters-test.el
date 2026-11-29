;;; devtools-parameters-test.el --- Tests for parameters set in query files  -*- lexical-binding: t; -*-

;; Run with the other tests: ./run-tests.sh (test/devtools-test.el is
;; loaded first, for its helpers).

;;; Code:

(require 'ert)
(require 'devtools)

(defmacro devtools-parameters-test--in (text &rest body)
  "Run BODY in a temporary SQL buffer holding TEXT, point at its start."
  (declare (indent 1))
  `(with-temp-buffer
     (sql-mode)
     (insert ,text)
     (goto-char (point-min))
     ,@body))

(defun devtools-parameters-test--bounds (anchor)
  "Return the bounds of the query at the first occurrence of ANCHOR."
  (goto-char (point-min))
  (search-forward anchor)
  (devtools-sql--query-bounds-at (match-beginning 0)))

(defun devtools-parameters-test--resolve (text anchor)
  "Return the query of TEXT at ANCHOR as it would run."
  (devtools-parameters-test--in text
    (apply #'devtools-sql-resolve-query (devtools-parameters-test--bounds anchor))))

(defun devtools-parameters-test--settings (text anchor &optional kind)
  "Return the values of KIND that apply to the query of TEXT at ANCHOR."
  (devtools-parameters-test--in text
    (apply #'devtools-sql-query-settings
           (append (devtools-parameters-test--bounds anchor) (list kind)))))

;;; Parsing

(ert-deftest devtools-parameters-test-lines ()
  (devtools-parameters-test--in
      (concat "--@ customer = 'acme'  \n"
              "  @SET Since=date '2024-01-01'\n"
              "--@@ timeout = 10min\n"
              "--@ empty =\n"
              "--@ a comment, not a parameter\n"
              "-- @ nor this\n"
              "select 1 --@ nor = this\n")
    (should (equal (mapcar #'cdr (plist-get (devtools-sql--scan (point-min) (point-max)) :lines))
                   '((parameter "customer" "'acme'")
                     (parameter "Since" "date '2024-01-01'")
                     (setting "timeout" "10min")
                     (parameter "empty" ""))))))

(ert-deftest devtools-parameters-test-lines-in-strings-and-comments ()
  ;; Lines that look like parameter lines inside a literal or a block
  ;; comment are part of it.
  (devtools-parameters-test--in
      "select 'a\n--@ x = 1\n', $$\n@set y = 2\n$$ /*\n--@ z = 3\n*/\n--@ w = 4\n"
    (should (equal (mapcar #'caddr (plist-get (devtools-sql--scan (point-min) (point-max)) :lines))
                   '("w")))))

;;; Scope

(defconst devtools-parameters-test--file
  (concat "select :customer as above;\n"
          "\n"
          "--@ customer = 'acme'\n"
          "--@ status = 'paid'\n"
          "\n"
          "select :customer, :status as first;\n"
          "\n"
          "--# Pending of globex\n"
          "--@ customer = 'globex'\n"
          "select :customer, :status as in_block;\n"
          "\n"
          "select 2;\n"
          "--!\n"
          "\n"
          "select :customer as after_block;\n"
          "\n"
          "--@ customer = 'initech'\n"
          "select :customer as own_line;\n"
          "\n"
          "select :customer as last;\n")
  "A file with parameters at file level and in a block.")

(ert-deftest devtools-parameters-test-file-level-from-the-line-down ()
  (let ((file devtools-parameters-test--file))
    ;; A query above every --@ line has no value.
    (should-error (devtools-parameters-test--resolve file "above") :type 'user-error)
    (should (equal (devtools-parameters-test--resolve file "first")
                   "select 'acme', 'paid' as first;"))
    ;; A block's line stays in the block.
    (should (equal (devtools-parameters-test--resolve file "after_block")
                   "select 'acme' as after_block;"))
    ;; A line in a query applies to it, and further down.
    (should (equal (devtools-parameters-test--resolve file "own_line")
                   "select 'initech' as own_line;"))
    (should (equal (devtools-parameters-test--resolve file "as last")
                   "select 'initech' as last;"))))

(ert-deftest devtools-parameters-test-block-overrides-file ()
  (let ((file devtools-parameters-test--file))
    (should (equal (devtools-parameters-test--resolve file "in_block")
                   (concat "--# Pending of globex\n"
                           "select 'globex', 'paid' as in_block;\n"
                           "\n"
                           "select 2;\n"
                           "--!")))
    (should (equal (devtools-parameters-test--settings file "in_block")
                   '(("customer" . "'globex'") ("status" . "'paid'"))))
    ;; A region inside the block gets the block's parameters too.
    (devtools-parameters-test--in file
      (search-forward "select :customer, :status as in_block")
      (should (equal (devtools-sql-resolve-query (match-beginning 0) (point))
                     "select 'globex', 'paid' as in_block")))))

(ert-deftest devtools-parameters-test-last-line-wins-in-a-query ()
  (should (equal (devtools-parameters-test--resolve
                  "--# q\n--@ n = 1\nselect :n;\n--@ N = 2\n--!\n" "select")
                 "--# q\nselect 2;\n--!")))

(ert-deftest devtools-parameters-test-settings-apart-from-parameters ()
  ;; A setting and a parameter can share a name.
  (let ((file "--@@ timeout = 10min\n--@ timeout = 3\n\n--# q\n--@@ timeout = 1s\nselect :timeout;\n--!\n"))
    (should (equal (devtools-parameters-test--settings file "select" 'setting)
                   '(("timeout" . "1s"))))
    (should (equal (devtools-parameters-test--settings file "select")
                   '(("timeout" . "3"))))
    ;; Settings lines are comments, sent as they are.
    (should (equal (devtools-parameters-test--resolve file "select")
                   "--# q\n--@@ timeout = 1s\nselect 3;\n--!"))))

;;; Replacing references

(ert-deftest devtools-parameters-test-references ()
  (let ((resolve (lambda (sql)
                   (devtools-parameters-test--resolve
                    (concat "--@ id = 42\n--@ Name = 'acme'\n--@ tbl = orders\n\n" sql "\n")
                    (car (split-string sql "\n"))))))
    (should (equal (funcall resolve "select * from ${tbl} where id = :id or id = :ID")
                   "select * from orders where id = 42 or id = 42"))
    ;; Casts, slices and named arguments are not references.
    (should (equal (funcall resolve "select :id::int, x :: text, a[1:2], a[lo:hi], f(a := :name)")
                   "select 42::int, x :: text, a[1:2], a[lo:hi], f(a := 'acme')"))
    ;; :name is left alone in literals, quoted names and comments...
    (should (equal (funcall resolve
                            "select ':id', \":id\", E'\\':id', $$ :id $$, $f$:id$f$ -- :id\n/* :id */ 1")
                   "select ':id', \":id\", E'\\':id', $$ :id $$, $f$:id$f$ -- :id\n/* :id */ 1"))
    ;; ...but ${name} is replaced in literals and quoted names, as DBeaver does.
    (should (equal (funcall resolve "select '${tbl}', \"${tbl}\", $$${id}$$ -- ${tbl}")
                   "select 'orders', \"orders\", $$42$$ -- ${tbl}"))
    ;; Unknown names in comments and literals do not count as missing.
    (should (equal (funcall resolve "select 1 -- :nope ${nope}\n, ':nope'")
                   "select 1 -- :nope ${nope}\n, ':nope'"))))

(ert-deftest devtools-parameters-test-value-as-written ()
  ;; The value is pasted as is: quotes, expressions and all.
  (should (equal (devtools-parameters-test--resolve
                  "@set since = now() - interval '1 day'\nselect * from orders where issued > :since\n"
                  "select")
                 "select * from orders where issued > now() - interval '1 day'")))

(ert-deftest devtools-parameters-test-set-lines-removed ()
  (should (equal (devtools-parameters-test--resolve
                  "@set a = 1\nselect :a;\n@set b = 2\nselect ${b};\n" "select")
                 "select 1;\nselect 2;"))
  ;; Without any reference, the @set line still does not go to Postgres.
  (should (equal (devtools-parameters-test--resolve "@set a = 1\nselect 1\n" "select")
                 "select 1"))
  ;; An @set line that is not NAME = VALUE is refused.
  (should-error (devtools-parameters-test--resolve "@set a\nselect 1\n" "select")
                :type 'user-error))

(ert-deftest devtools-parameters-test-no-parameters-unchanged ()
  (let ((sql "select 'a:b', x::int, \"c:d\" -- e:f\nfrom t"))
    (should (equal (devtools-parameters-test--resolve (concat "\n" sql "\n\n") "select") sql))))

(ert-deftest devtools-parameters-test-missing-message ()
  (let ((err (should-error (devtools-parameters-test--resolve
                            "--@ a = 1\nselect :a, :b, ${c}, :B\n" "select")
                           :type 'user-error)))
    (should (equal (cadr err)
                   "No value for the parameters b, c; set them in the file, with a line such as --@ b = value"))))

;;; Running

(defmacro devtools-parameters-test--in-query-buffer (text &rest body)
  "Run BODY in a temporary buffer linked to local/app, holding TEXT."
  (declare (indent 1))
  `(devtools-test--with-profiles
     (devtools-parameters-test--in ,text
       (setq-local devtools-sql-connection (devtools-test--conn 'local "app")
                   devtools-sql-profile 'local)
       ,@body)))

(ert-deftest devtools-parameters-test-missing-runs-nothing ()
  (devtools-parameters-test--in-query-buffer "select * from orders where id = :id\n"
    (cl-letf (((symbol-function 'devtools-server)
               (lambda (&rest _) (error "The server was started")))
              ((symbol-function 'devtools-server-request)
               (lambda (&rest _) (error "Something was sent to the server")))
              ((symbol-function 'devtools-sql-export--read-target)
               (lambda (&rest _) (error "The export asked for a file"))))
      (should-error (call-interactively #'devtools-sql-run) :type 'user-error)
      (should-error (call-interactively #'devtools-sql-export-query) :type 'user-error)
      (should-error (devtools-sql-export-query (point-min) (point-max) '("csv" "/tmp/x.csv" nil))
                    :type 'user-error))))

(ert-deftest devtools-parameters-test-run-sends-resolved-query ()
  (let ((file (make-temp-file "devtools-params" nil ".sql"
                              "--@ id = 2\n\nselect * from orders where id = :id\n"))
        calls)
    (unwind-protect
        (devtools-test--with-profiles
          (with-current-buffer (find-file-noselect file)
            (setq-local devtools-sql-connection (devtools-test--conn 'local "app")
                        devtools-sql-profile 'local)
            (cl-letf (((symbol-function 'devtools-sql-execute)
                       (lambda (&rest args) (push args calls)))
                      ((symbol-function 'devtools-sql-export--run)
                       (lambda (&rest args) (push args calls))))
              (goto-char (point-max))
              (forward-line -1)
              (call-interactively #'devtools-sql-run)
              (pcase-let ((`(,_ ,_ ,query ,_ ,_ ,location) (car calls)))
                (should (equal query "select * from orders where id = 2"))
                (should (equal (plist-get location :text) "select * from orders where id = :id"))
                (should (eql (plist-get location :line) 3)))
              (should-error (devtools-sql-export-query (point-min) (point-min) '("csv" "/tmp/x.csv" nil))
                            :type 'user-error)
              (let ((bounds (devtools-sql--query-bounds-at (point))))
                (devtools-sql-export-query (car bounds) (cadr bounds) '("csv" "/tmp/x.csv" nil)))
              (pcase-let ((`(,_ ,_ ,query ,_ ,_ ,_ ,_ ,location) (car calls)))
                (should (equal query "select * from orders where id = 2"))
                (should (equal (plist-get location :text) "select * from orders where id = :id"))))
            (set-buffer-modified-p nil)
            (kill-buffer)))
      (delete-file file))))

(ert-deftest devtools-parameters-test-history-keeps-both ()
  (let ((entry (devtools-sql-run-entry
                '(:name "app") 'local nil
                '(:file "/tmp/q.sql" :line 3 :text "select :id")
                "select 2" 'pool (float-time))))
    (should (equal (plist-get entry :sql) "select 2"))
    (should (equal (plist-get entry :file-sql) "select :id"))
    ;; A run again from the history keeps the text as written.
    (should (equal (devtools-sql-history--location entry)
                   '(:file "/tmp/q.sql" :line 3 :text "select :id"))))
  (should-not (plist-member (devtools-sql-run-entry '(:name "app") 'local nil
                                                    '(:file "/tmp/q.sql" :line 3)
                                                    "select 2" 'pool (float-time))
                            :file-sql))
  ;; RET finds the query by its text as written.
  (let ((file (make-temp-file "devtools-query" nil ".sql"
                              "\n\nselect 2\n\n--@ id = 2\nselect :id\n")))
    (unwind-protect
        (save-window-excursion
          (devtools-sql-history-visit (devtools-test--entry "select 2" :file file :line 1
                                                            :file-sql "select :id"))
          (should (equal (buffer-substring (point) (line-end-position)) "select :id"))
          (kill-buffer))
      (delete-file file))))

(ert-deftest devtools-parameters-test-file-description ()
  (let ((file (make-temp-file "devtools-query" nil ".sql" "--@ id = 1\nselect :id\n")))
    (unwind-protect
        (should-not (devtools-sql--file-description file))
      (delete-file file))))

(ert-deftest devtools-parameters-test-postgres ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-history
    (devtools-test--with-query-file
      (insert "--@ customer = 'acme'\n"
              "\n"
              "--# Orders of a customer\n"
              "@set customer = 'globex'\n"
              "select id, customer from orders\n"
              "where customer = :customer and '${customer}' = quote_literal(customer);\n"
              "--!\n")
      (goto-char (point-max))
      (forward-line -2)
      (save-window-excursion (call-interactively #'devtools-sql-run))
      (let ((result (get-buffer "*SQL Result: local/app*"))
            (sent (concat "--# Orders of a customer\n"
                          "select id, customer from orders\n"
                          "where customer = 'globex' and ''globex'' = quote_literal(customer);\n"
                          "--!")))
        (should (eq (devtools-test--wait-for-result result) 'failed))
        ;; '${customer}' with a quoted value is the user's own doing, as
        ;; in DBeaver; the error points into the query that was sent.
        (should (equal (plist-get (buffer-local-value 'devtools-sql-result--info result) :sql)
                       sent))
        (let ((entry (car devtools-sql-history--entries)))
          (should (equal (plist-get entry :sql) sent))
          (should (string-prefix-p "--# Orders of a customer\n@set customer"
                                   (plist-get entry :file-sql)))))
      ;; Fixed in the file, the block runs with its own value.
      (goto-char (point-min))
      (search-forward "'${customer}' = quote_literal(customer)")
      (replace-match "${customer} = customer")
      (save-window-excursion (call-interactively #'devtools-sql-run))
      (let ((result (get-buffer "*SQL Result: local/app*")))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (equal (devtools-test--result-text result)
                       (concat "| id | customer |\n"
                               "|----+----------|\n"
                               "|  2 | globex   |\n")))
        ;; `g' runs what ran, even once the file changed.
        (goto-char (point-min))
        (search-forward "'globex'")
        (replace-match "'initech'")
        (with-current-buffer result
          (save-window-excursion (devtools-sql-result-rerun)))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (string-match-p "globex" (devtools-test--result-text result)))))))

;;; devtools-parameters-test.el ends here
