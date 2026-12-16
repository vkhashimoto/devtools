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

(defun devtools-parameters-test--resolve-bound (text anchor bound)
  "Return the query of TEXT at ANCHOR as it would run, BOUND bound."
  (devtools-parameters-test--in text
    (setq devtools-sql-parameters-bound bound)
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
                     (set "Since" "date '2024-01-01'")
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

(ert-deftest devtools-parameters-test-lines-outside-blocks-apply-to-nothing ()
  (let ((file devtools-parameters-test--file))
    ;; --@ and @set lines outside blocks do not reach other queries,
    ;; above or below, nor the query they are in.
    (dolist (anchor '("above" "first" "after_block" "own_line" "as last"))
      (should-error (devtools-parameters-test--resolve file anchor) :type 'user-error))
    (should (equal (devtools-parameters-test--resolve "@set a = 1\nselect 1\n" "select") "select 1"))
    (should-error (devtools-parameters-test--resolve "@set a = 1\n\nselect :a\n" "select")
                  :type 'user-error)))

(ert-deftest devtools-parameters-test-block-applies-its-lines ()
  (let ((file devtools-parameters-test--file))
    ;; The block's own line; status is set outside it, so has no value.
    (should-error (devtools-parameters-test--resolve file "in_block") :type 'user-error)
    (should (equal (devtools-parameters-test--resolve-bound file "in_block" '(("status" . "'paid'")))
                   (concat "--# Pending of globex\n"
                           "select 'globex', 'paid' as in_block;\n"
                           "\n"
                           "select 2;\n"
                           "--!")))
    ;; A region inside the block gets the block's parameters too.
    (devtools-parameters-test--in file
      (setq devtools-sql-parameters-bound '(("status" . "'paid'")))
      (search-forward "select :customer, :status as in_block")
      (should (equal (devtools-sql-resolve-query (match-beginning 0) (point))
                     "select 'globex', 'paid' as in_block")))))

(ert-deftest devtools-parameters-test-block-wins-over-bound ()
  (let ((file "--# q\n@set n = 7\nselect :n, :m;\n--!\n\nselect :n, :m;\n"))
    (devtools-parameters-test--in file
      (setq devtools-sql-parameters-bound '(("N" . "1") ("m" . "2")))
      ;; The block sets n itself; m comes from what is bound.
      (should (equal (apply #'devtools-sql-query-settings (devtools-parameters-test--bounds "select :n"))
                     '(("n" . "7") ("m" . "2"))))
      (should (equal (apply #'devtools-sql-resolve-query (devtools-parameters-test--bounds "select :n"))
                     "--# q\nselect 7, 2;\n--!"))
      ;; Outside the block, only what is bound.
      (goto-char (point-max))
      (should (equal (apply #'devtools-sql-resolve-query
                            (devtools-sql--query-bounds-at (1- (point))))
                     "select 1, 2;")))))

(ert-deftest devtools-parameters-test-last-line-wins-in-a-query ()
  (should (equal (devtools-parameters-test--resolve
                  "--# q\n--@ n = 1\nselect :n;\n--@ N = 2\n--!\n" "select")
                 "--# q\nselect 2;\n--!")))

(ert-deftest devtools-parameters-test-settings-apart-from-parameters ()
  ;; A setting and a parameter can share a name.
  (let ((file "--@@ timeout = 10min\n\n--# q\n--@ timeout = 3\n--@@ timeout = 1s\nselect :timeout;\n--!\n"))
    (should (equal (devtools-parameters-test--settings file "select" 'setting)
                   '(("timeout" . "1s"))))
    (should (equal (devtools-parameters-test--settings file "select")
                   '(("timeout" . "3"))))
    ;; Settings lines are comments, sent as they are.
    (should (equal (devtools-parameters-test--resolve file "select")
                   "--# q\n--@@ timeout = 1s\nselect 3;\n--!")))
  ;; Settings outside blocks still apply, unlike parameters.
  (should (equal (devtools-parameters-test--settings "--@@ timeout = 10min\n\nselect 1\n" "select" 'setting)
                 '(("timeout" . "10min")))))

;;; Replacing references

(ert-deftest devtools-parameters-test-references ()
  (let ((resolve (lambda (sql)
                   (devtools-parameters-test--resolve-bound
                    (concat sql "\n") (car (split-string sql "\n"))
                    '(("id" . "42") ("Name" . "'acme'") ("tbl" . "orders"))))))
    (should (equal (funcall resolve "select * from :tbl where id = :id or id = :ID")
                   "select * from orders where id = 42 or id = 42"))
    ;; Casts, slices and named arguments are not references.
    (should (equal (funcall resolve "select :id::int, x :: text, a[1:2], a[lo:hi], f(a := :name)")
                   "select 42::int, x :: text, a[1:2], a[lo:hi], f(a := 'acme')"))
    ;; :name is left alone in literals, quoted names and comments...
    (should (equal (funcall resolve
                            "select ':id', \":id\", E'\\':id', $$ :id $$, $f$:id$f$ -- :id\n/* :id */ 1")
                   "select ':id', \":id\", E'\\':id', $$ :id $$, $f$:id$f$ -- :id\n/* :id */ 1"))
    ;; ${name} is not a reference: it is sent as it is.
    (should (equal (funcall resolve "select ${tbl}, '${tbl}'")
                   "select ${tbl}, '${tbl}'"))
    ;; Unknown names in comments and literals do not count as missing.
    (should (equal (funcall resolve "select 1 -- :nope\n, ':nope'")
                   "select 1 -- :nope\n, ':nope'"))))

(ert-deftest devtools-parameters-test-value-as-written ()
  ;; The value is pasted as is: quotes, expressions and all.
  (should (equal (devtools-parameters-test--resolve
                  "--# q\n@set since = now() - interval '1 day'\nselect * from orders where issued > :since\n--!\n"
                  "select")
                 "--# q\nselect * from orders where issued > now() - interval '1 day'\n--!")))

(ert-deftest devtools-parameters-test-set-lines-removed ()
  ;; @set, --@ and @unset lines never go to Postgres, wherever they are.
  (should (equal (devtools-parameters-test--resolve-bound
                  "--# q\n@set a = 1\nselect :a;\n@unset a\n@set b = 2\nselect :b;\n--!\n" "select"
                  nil)
                 "--# q\nselect 1;\nselect 2;\n--!"))
  (should (equal (devtools-parameters-test--resolve "@set a = 1\n--@ b = 2\n@unset c\nselect 1\n" "select")
                 "select 1"))
  ;; An @set line that is not NAME = VALUE is refused.
  (should-error (devtools-parameters-test--resolve "--# q\n@set a\nselect 1\n--!\n" "select")
                :type 'user-error))

(ert-deftest devtools-parameters-test-no-parameters-unchanged ()
  (let ((sql "select 'a:b', x::int, \"c:d\" -- e:f\nfrom t"))
    (should (equal (devtools-parameters-test--resolve (concat "\n" sql "\n\n") "select") sql))))

(defmacro devtools-parameters-test--in-query-buffer (text &rest body)
  "Run BODY in a temporary buffer linked to local/app, holding TEXT."
  (declare (indent 1))
  `(devtools-test--with-profiles
     (devtools-parameters-test--in ,text
       (setq-local devtools-sql-connection (devtools-test--conn 'local "app")
                   devtools-sql-profile 'local)
       ,@body)))

(ert-deftest devtools-parameters-test-missing-message ()
  (let ((err (should-error (devtools-parameters-test--resolve-bound
                            "select :a, :b, :c, :B\n" "select" '(("a" . "1")))
                           :type 'user-error)))
    (should (equal (cadr err)
                   (format "No value for the parameters b, c; bind them with %s on a line @set b = value, or set them in the query's --# ... --! block"
                           (substitute-command-keys
                            "\\<devtools-sql-query-mode-map>\\[devtools-sql-run]")))))
  ;; Set outside a block but never run: say so.
  (let ((err (should-error (devtools-parameters-test--resolve "@set ida = 1\n\nselect :ida\n" "select")
                           :type 'user-error)))
    (should (string-match-p "its line outside a --# ... --! block (@set ida = ...) binds it only once run on its own"
                            (cadr err)))))

(ert-deftest devtools-parameters-test-binding ()
  (devtools-parameters-test--in-query-buffer
      (concat "@set ida = 1\n"
              "--@ name = 'acme'\n"
              "\n"
              "select * from orders where id = :ida\n"
              "\n"
              "@unset ida\n")
    (let (calls)
      (cl-letf (((symbol-function 'devtools-sql-execute)
                 (lambda (&rest args) (push args calls))))
        ;; The query alone: ida is not bound yet.
        (search-forward "select")
        (should-error (call-interactively #'devtools-sql-run) :type 'user-error)
        ;; C-c C-c on the @set line binds it, and runs nothing.
        (goto-char (point-min))
        (call-interactively #'devtools-sql-run)
        (should-not calls)
        (should (equal devtools-sql-parameters-bound '(("ida" . "1"))))
        (should (string-match-p "ida=1" (devtools-sql--header-line)))
        ;; Now the query uses it.
        (search-forward "select")
        (call-interactively #'devtools-sql-run)
        (should (equal (nth 2 (car calls)) "select * from orders where id = 1"))
        ;; A region of parameter lines binds them all; a --@ line too.
        (transient-mark-mode 1)
        (goto-char (point-min))
        (set-mark (point))
        (forward-line 3)
        (activate-mark)
        (call-interactively #'devtools-sql-run)
        (deactivate-mark)
        (should (equal devtools-sql-parameters-bound '(("name" . "'acme'") ("ida" . "1"))))
        (should (equal (length calls) 1))
        ;; @unset, run on its own, unbinds.
        (goto-char (point-max))
        (forward-line -1)
        (call-interactively #'devtools-sql-run)
        (should (equal devtools-sql-parameters-bound '(("name" . "'acme'"))))
        ;; C-c C-u unbinds them all.
        (should (eq (keymap-lookup devtools-sql-query-mode-map "C-c C-u")
                    #'devtools-sql-parameters-unbind))
        (devtools-sql-parameters-clear)
        (should-not devtools-sql-parameters-bound)
        (should-not (string-match-p "name=" (devtools-sql--header-line)))))))

;;; Running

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
                              "@set id = 2\n\nselect * from orders where id = :id\n"))
        calls)
    (unwind-protect
        (devtools-test--with-profiles
          (with-current-buffer (find-file-noselect file)
            (setq-local devtools-sql-connection (devtools-test--conn 'local "app")
                        devtools-sql-profile 'local)
            (setq devtools-sql-parameters-bound '(("id" . "2")))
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
              "where customer = :customer;\n"
              "--!\n")
      (goto-char (point-max))
      (forward-line -2)
      (save-window-excursion (call-interactively #'devtools-sql-run))
      (let ((result (get-buffer "*SQL Result: local/app*"))
            (sent (concat "--# Orders of a customer\n"
                          "select id, customer from orders\n"
                          "where customer = 'globex';\n"
                          "--!")))
        (should (eq (devtools-test--wait-for-result result) 'done))
        ;; The query that was sent, block value in place, is what is kept.
        (should (equal (plist-get (buffer-local-value 'devtools-sql-result--info result) :sql)
                       sent))
        (let ((entry (car devtools-sql-history--entries)))
          (should (equal (plist-get entry :sql) sent))
          (should (string-prefix-p "--# Orders of a customer\n@set customer"
                                   (plist-get entry :file-sql)))))
      (let ((result (get-buffer "*SQL Result: local/app*")))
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
