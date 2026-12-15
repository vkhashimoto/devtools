;;; devtools-sql-multi-block-test.el --- Running a region of several queries  -*- lexical-binding: t; -*-

;; A region holding a whole --# ... --! block and another query runs
;; each query on its own, one after the other.  Run with run-tests.sh,
;; which loads test/devtools-test.el first for its helpers, and
;; test/devtools-sql-other-datasource-test.el, for its profiles.  With
;; DEVTOOLS_PG_PORT set (demo database running), the integration tests
;; run them on Postgres.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-sql-export)
(require 'devtools-sql-history)

(defmacro devtools-sql-multi-block-test--with-file (spec &rest body)
  "Run BODY in the query file of SPEC, (PROFILE DATASOURCE), of fresh profiles.
See `devtools-sql-other-datasource-test--profiles'."
  (declare (indent 1))
  `(devtools-test--with-profiles
     (let* ((devtools-profiles (devtools-sql-other-datasource-test--profiles))
            (devtools-sql-query-directory (make-temp-file "devtools-sql" t))
            (query-buf (save-window-excursion
                         (devtools-sql-query (devtools-test--conn ',(car spec) ,(cadr spec))
                                             nil nil ',(car spec)))))
       (unwind-protect
           (with-current-buffer query-buf ,@body)
         (dolist (name '("*SQL Result: local/app*" "*SQL Result: prod/writer*"))
           (when-let* ((buffer (get-buffer name)))
             (kill-buffer buffer)))
         (with-current-buffer query-buf (set-buffer-modified-p nil))
         (kill-buffer query-buf)
         (delete-directory devtools-sql-query-directory t)
         ;; Not left open for the tests that look at the open connections.
         (when (devtools-server-opened-params "local/reporting")
           (devtools-server-call "connection/close" (list :id "local/reporting"))
           (remhash "local/reporting" devtools-server--opened))))))

(defmacro devtools-sql-multi-block-test--stubbed (&rest body)
  "Run BODY with the server stubbed, answering each statement with a table.
The table of a statement has one row holding the statement's text,
under the column n; SQL with `nope' in it fails.  `sent' lists what
reached it, oldest first, each (DATASOURCE SQL SESSION-BUFFER TIMEOUT);
`entries' the runs recorded, oldest first; `prompts' the questions
asked, answered with `answer'.  `total' is the rows each result has in
all, for fetching more."
  (declare (indent 0))
  `(let ((sent nil) (entries nil) (prompts nil) (answer t) (total nil)
         (devtools-sql-confirm-production-writes t)
         (devtools-sql-after-execute-functions nil)
         (devtools-saved--results (make-hash-table :test #'eq)))
     (ignore total)
     (let ((devtools-sql-run-functions
            (list (lambda (entry) (setq entries (append entries (list entry)))))))
       (cl-letf (((symbol-function 'y-or-n-p)
                  (lambda (prompt) (setq prompts (append prompts (list prompt))) answer))
                 ((symbol-function 'devtools-server) #'ignore)
                 ((symbol-function 'devtools-sql--refresh-connection) #'ignore)
                 ((symbol-function 'devtools-sql-server-run)
                  (lambda (conn _profile _method params callback &optional session)
                    (let ((sql (plist-get params :sql)))
                      (setq sent (append sent (list (list (plist-get conn :name) sql session
                                                          (plist-get params :timeoutMs)))))
                      (if (string-match-p "nope" sql)
                          (funcall callback nil (list :code 1 :message "column \"nope\" does not exist"))
                        (funcall callback
                                 (apply #'devtools-test--response
                                        (mapcar (lambda (part)
                                                  (devtools-test--table '("n") (list (list (car part)))
                                                                        total))
                                                (devtools-sql--split-sql sql)))
                                 nil))))))
         ,@body))))

(defun devtools-sql-multi-block-test--run ()
  "Run the whole buffer, as its region, with C-c C-c; wait; return the result buffer."
  (save-window-excursion
    (set-mark (point-min))
    (goto-char (point-max))
    (activate-mark)
    (unwind-protect (call-interactively #'devtools-sql-run)
      (deactivate-mark)))
  (let ((buffer (get-buffer "*SQL Result: local/app*")))
    (devtools-test--wait-for-result buffer)
    buffer))

(defun devtools-sql-multi-block-test--text (buffer)
  "The text of BUFFER."
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(defun devtools-sql-multi-block-test--numbered (text)
  "TEXT with the numbers the results are kept as counted from #0, in order."
  (let ((count -1))
    (replace-regexp-in-string "  #[0-9]+$" (lambda (_) (format "  #%d" (cl-incf count))) text)))

(defun devtools-sql-multi-block-test--units (start end)
  "The text of each query `devtools-sql--region-units' finds from START to END."
  (mapcar (pcase-lambda (`(,from ,to)) (string-trim (buffer-substring-no-properties from to)))
          (devtools-sql--region-units start end)))

(defconst devtools-sql-multi-block-test--file
  (concat "--@@ timeout = 2s\n"
          "select 1;\n"
          "\n"
          "--# First\n"
          "--@ id = 10\n"
          "select :id;\n"
          "--!\n"
          "\n"
          "@set other = 20\n"
          "select 2; select 3;\n"
          "\n"
          "--# Second\n"
          "--@@ ds = reporting\n"
          "select 4 from orders where id = 1;\n"
          "--!\n")
  "A query file with queries in and out of blocks.")

;;; Which queries

(ert-deftest devtools-sql-multi-block-test-units ()
  (devtools-sql-multi-block-test--with-file (local "app")
    (insert devtools-sql-multi-block-test--file)
    ;; Each block, each statement outside them, with the lines above it,
    ;; as for the query at point; parameter and setting lines alone are
    ;; no queries.
    (should (equal (devtools-sql-multi-block-test--units (point-min) (point-max))
                   '("--@@ timeout = 2s\nselect 1;"
                     "--# First\n--@ id = 10\nselect :id;\n--!"
                     "@set other = 20\nselect 2;" "select 3;"
                     "--# Second\n--@@ ds = reporting\nselect 4 from orders where id = 1;\n--!")))
    (let ((first (progn (goto-char (point-min)) (search-forward "--# First") (match-beginning 0)))
          (second (progn (search-forward "--# Second") (match-beginning 0))))
      ;; A block and the statements after it.
      (should (equal (devtools-sql-multi-block-test--units first second)
                     '("--# First\n--@ id = 10\nselect :id;\n--!" "@set other = 20\nselect 2;"
                       "select 3;")))
      ;; A single block, or no whole block: a single text, as before.
      (should-not (devtools-sql--region-units first (progn (goto-char first)
                                                           (search-forward "--!")
                                                           (point))))
      (should-not (devtools-sql--region-units (point-min) (1+ first)))
      (goto-char (point-min))
      (should-not (devtools-sql--region-units (progn (search-forward "@set") (match-beginning 0))
                                              (progn (search-forward "select 3;") (point))))
      ;; A block cut by the region is the part of it inside.
      (should (equal (devtools-sql-multi-block-test--units
                      first (progn (goto-char second) (search-forward "orders") (point)))
                     '("--# First\n--@ id = 10\nselect :id;\n--!" "@set other = 20\nselect 2;"
                       "select 3;" "--# Second\n--@@ ds = reporting\nselect 4 from orders"))))))

;;; Running them

(ert-deftest devtools-sql-multi-block-test-run ()
  (devtools-sql-multi-block-test--with-file (local "app")
    (insert devtools-sql-multi-block-test--file)
    (devtools-sql-multi-block-test--stubbed
      (let* ((source (current-buffer))
             (result (devtools-sql-multi-block-test--run))
             (file (file-name-nondirectory buffer-file-name)))
        ;; One after the other, each with its parameters, datasource and
        ;; timeout: the file's own on the session, reporting on its pool.
        ;; The file's timeout is the reporting query's too.
        (should (equal sent `(("app" "--@@ timeout = 2s\nselect 1;" ,source 2000)
                              ("app" "--# First\nselect 10;\n--!" ,source 2000)
                              ("app" "select 2;" ,source 2000)
                              ("app" "select 3;" ,source 2000)
                              ("reporting"
                               "--# Second\n--@@ ds = reporting\nselect 4 from orders where id = 1;\n--!"
                               nil 2000))))
        (with-current-buffer result
          (should (eq (plist-get devtools-sql-result--info :state) 'done))
          (should (equal
                   (devtools-sql-multi-block-test--numbered (devtools-sql-multi-block-test--text result))
                   (concat
                    ;; Where each starts, with the lines above it.
                    "▸ select 1;…   " file ":1\n"
                    "1 row  #0\n| n         |\n|-----------|\n| select 1; |\n"
                    "\n"
                    "▸ --# First…   " file ":4\n"
                    "1 row  #1\n| n          |\n|------------|\n| select 10; |\n"
                    "\n"
                    "▸ select 2;   " file ":9\n"
                    "1 row  #2\n| n         |\n|-----------|\n| select 2; |\n"
                    "\n"
                    "▸ select 3;   " file ":10\n"
                    "1 row  #3\n| n         |\n|-----------|\n| select 3; |\n"
                    "\n"
                    "▸ --# Second…   " file ":12 → reporting\n"
                    "  tables: orders\n"
                    "  conditions: where id = 1\n"
                    "1 row  #4\n"
                    "| n                                  |\n"
                    "|------------------------------------|\n"
                    "| select 4 from orders where id = 1; |\n")))
          ;; Point on the first row, the header line about its query.
          (should (equal (devtools-sql-result--cell) '(2 . 1)))
          (devtools-sql-result--track-point)
          (should (string-match-p "\\` local  app  query 1/5: 1 row  #[0-9]+  .*  session  timeout 2s"
                                  (substring-no-properties (devtools-sql-result--header-line))))
          ;; M-n goes from query to query, the header line follows.
          (devtools-sql-result-next-result 4)
          (devtools-sql-result--track-point)
          (should (eq (devtools-sql-result--unit-at) 5))
          (should (string-match-p "\\` local  app → reporting  query 5/5: 1 row  #[0-9]+  .*  pool  timeout 2s"
                                  (substring-no-properties (devtools-sql-result--header-line))))
          (devtools-sql-result-previous-result)
          (should (eq (devtools-sql-result--unit-at) 4))
          ;; RET on a query goes to it in its file.
          (goto-char (point-min))
          (search-forward "▸ --# First")
          (save-window-excursion
            (devtools-sql-result-visit-query)
            (should (eq (current-buffer) source))
            (should (looking-at-p "--# First"))))
        ;; One history entry each, where it ran.
        (should (equal (mapcar (lambda (entry) (plist-get entry :connection)) entries)
                       '("app" "app" "app" "app" "reporting")))
        (should (equal (plist-get (nth 1 entries) :sql) "--# First\nselect 10;\n--!"))
        (should (equal (plist-get (nth 4 entries) :file-connection) "app"))
        ;; g runs them all again, as they ran.
        (setq sent nil entries nil)
        (with-current-buffer result
          (save-window-excursion (devtools-sql-result-rerun))
          (devtools-test--wait-for-result result)
          (should (eq (plist-get devtools-sql-result--info :state) 'done)))
        (should (equal (mapcar #'cadr sent)
                       '("--@@ timeout = 2s\nselect 1;" "--# First\nselect 10;\n--!" "select 2;"
                         "select 3;"
                         "--# Second\n--@@ ds = reporting\nselect 4 from orders where id = 1;\n--!")))
        (should (length= entries 5))))))

(ert-deftest devtools-sql-multi-block-test-ran ()
  ;; Each query says when it ran, in the header line about it: the time
  ;; its history entry has, taken once its parameters were made.
  (devtools-sql-multi-block-test--with-file (local "app")
    (insert devtools-sql-multi-block-test--file)
    (devtools-sql-multi-block-test--stubbed
      (let ((result (devtools-sql-multi-block-test--run)))
        (with-current-buffer result
          (let ((units (plist-get devtools-sql-result--info :units)))
            (should (equal (mapcar (lambda (unit) (plist-get unit :started)) units)
                           (mapcar (lambda (entry) (plist-get entry :time)) entries)))
            (should (seq-every-p #'floatp (mapcar (lambda (unit) (plist-get unit :started)) units)))
            (devtools-sql-result--track-point)
            (should (string-match-p
                     (concat "  query 1/5: 1 row  #[0-9]+  [0-9.]+s  ran "
                             (regexp-quote (format-time-string
                                            "%T" (plist-get (car units) :started)))
                             "  session")
                     (substring-no-properties (devtools-sql-result--header-line))))
            ;; Running, the seconds count from its own start.
            (setq devtools-sql-result--info
                  (plist-put devtools-sql-result--info :state 'running))
            (setcar units (plist-put (copy-sequence (car units)) :state 'running))
            (should (string-match-p "  query 1/5: running\\.\\.\\.\\( [0-9]+s\\)?  ran "
                                    (substring-no-properties
                                     (devtools-sql-result--header-line))))))))))

(ert-deftest devtools-sql-multi-block-test-switch-to-file ()
  ;; C-c C-r goes from the file to the result of a run of several
  ;; queries, and back, point where it was in the file.
  (devtools-sql-multi-block-test--with-file (local "app")
    (insert devtools-sql-multi-block-test--file)
    (devtools-sql-multi-block-test--stubbed
      (let ((source (current-buffer))
            (result (devtools-sql-multi-block-test--run)))
        (goto-char 5)
        (save-window-excursion
          (call-interactively (keymap-lookup devtools-sql-query-mode-map "C-c C-r"))
          (should (eq (current-buffer) result))
          (call-interactively (keymap-lookup devtools-sql-result-mode-map "C-c C-r"))
          (should (eq (current-buffer) source))
          (should (= (point) 5)))))))

(ert-deftest devtools-sql-multi-block-test-temporary ()
  ;; C-u C-u on a region of several queries: all of them in a new
  ;; temporary result buffer, g there runs them again in it, the file's
  ;; result buffer untouched; C-c C-r goes back to the file.
  (devtools-sql-multi-block-test--with-file (local "app")
    (insert devtools-sql-multi-block-test--file)
    (devtools-sql-multi-block-test--stubbed
      (let ((source (current-buffer))
            (temporary nil))
        (unwind-protect
            (progn
              (save-window-excursion
                (set-mark (point-min))
                (goto-char (point-max))
                (activate-mark)
                (let ((current-prefix-arg '(16)))
                  (unwind-protect (call-interactively #'devtools-sql-run)
                    (deactivate-mark))))
              (setq temporary (get-buffer "*SQL Result: local/app (temp 1)*"))
              (should temporary)
              (devtools-test--wait-for-result temporary)
              (should-not (get-buffer "*SQL Result: local/app*"))
              ;; On the session, as without prefix.
              (should (equal (mapcar #'caddr sent) (list source source source source nil)))
              (with-current-buffer temporary
                (should devtools-sql-result--temporary)
                (should (length= (plist-get devtools-sql-result--info :units) 5))
                (devtools-sql-result--track-point)
                (should (string-match-p "\\` local  app \\[temp\\]  query 1/5: "
                                        (substring-no-properties (devtools-sql-result--header-line))))
                (setq sent nil)
                (save-window-excursion (devtools-sql-result-rerun))
                (devtools-test--wait-for-result temporary)
                (should (length= sent 5))
                (should-not (get-buffer "*SQL Result: local/app*"))
                (should (eq (current-buffer) temporary))
                (save-window-excursion
                  (call-interactively (keymap-lookup devtools-sql-result-mode-map "C-c C-r"))
                  (should (eq (current-buffer) source)))))
          (when (buffer-live-p temporary) (kill-buffer temporary)))))))

(ert-deftest devtools-sql-multi-block-test-stops-at-first-error ()
  (devtools-sql-multi-block-test--with-file (local "app")
    (insert "--# Good\nselect 1;\n--!\n\n--# Bad\nselect nope;\n--!\n\n--# Never\nselect 3;\n--!\n")
    (devtools-sql-multi-block-test--stubbed
      (let ((result (devtools-sql-multi-block-test--run)))
        ;; The third is not sent.
        (should (equal (mapcar #'cadr sent) '("--# Good\nselect 1;\n--!" "--# Bad\nselect nope;\n--!")))
        (with-current-buffer result
          (should (eq (plist-get devtools-sql-result--info :state) 'failed))
          (let ((text (devtools-sql-multi-block-test--text result)))
            ;; The results so far stay, the error under its query.
            (should (string-match-p "\\`▸ --# Good…   [^\n]*\n1 row  #[0-9]+\n| n " text))
            (should (string-match-p "▸ --# Bad.*\nERROR:  column \"nope\" does not exist\n" text))
            (should (string-match-p "▸ --# Never.*\nNot run: query 2 failed\n\\'" text)))
          ;; The keys work on the results there are; C-c C-w copies the error.
          (goto-char (point-min))
          (search-forward "▸ --# Bad")
          (forward-line 1)
          (let ((kill-ring nil))
            (devtools-sql-result-copy)
            (should (equal (car kill-ring) "ERROR:  column \"nope\" does not exist"))))
        (should (length= entries 2))
        (should (equal (plist-get (nth 1 entries) :error) "column \"nope\" does not exist"))))))

(ert-deftest devtools-sql-multi-block-test-production-asks-once ()
  (devtools-sql-multi-block-test--with-file (prod "writer")
    (insert "--# One\ndelete from orders where id = 1;\n--!\n\n"
            "select 1;\n\n"
            "--# Two\ndelete from orders where id = 2;\n--!\n")
    (devtools-sql-multi-block-test--stubbed
      (setq answer nil)
      (save-window-excursion
        (should-error (devtools-sql-run (point-min) (point-max)) :type 'user-error))
      ;; One question for both writes, before anything runs.
      (should (length= prompts 1))
      (should (string-prefix-p "Run 2 writes on prod/writer: delete from orders where id = 1; …; delete from orders where id = 2; …?"
                               (substring-no-properties (car prompts))))
      (should-not sent)
      (setq answer t prompts nil)
      (save-window-excursion (devtools-sql-run (point-min) (point-max)))
      (devtools-test--wait-for-result (get-buffer "*SQL Result: prod/writer*"))
      (should (length= prompts 1))
      (should (length= sent 3))
      (kill-buffer "*SQL Result: prod/writer*"))))

(ert-deftest devtools-sql-multi-block-test-timeout-and-errors-up-front ()
  (devtools-sql-multi-block-test--with-file (local "app")
    (insert "--# A\nselect 1;\n--!\n\n--# B\n--@@ ds = reporting\nselect 2;\n--!\n")
    (devtools-sql-multi-block-test--stubbed
      ;; C-c C-t: a typed timeout for each query.
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "1s")))
        (set-mark (point-min))
        (goto-char (point-max))
        (activate-mark)
        (save-window-excursion (call-interactively #'devtools-sql-run-with-timeout))
        (deactivate-mark))
      (devtools-test--wait-for-result (get-buffer "*SQL Result: local/app*"))
      (should (equal (mapcar #'cadddr sent) '(1000 1000)))
      ;; Left empty: each its own.
      (setq sent nil)
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
        (set-mark (point-min))
        (goto-char (point-max))
        (activate-mark)
        (save-window-excursion (call-interactively #'devtools-sql-run-with-timeout))
        (deactivate-mark))
      (devtools-test--wait-for-result (get-buffer "*SQL Result: local/app*"))
      (should (equal (mapcar #'cadddr sent) '(nil 5000)))
      ;; A parameter without a value: nothing runs, the line is named.
      (goto-char (point-max))
      (insert "\n--# C\nselect :missing;\n--!\n")
      (setq sent nil)
      (should (string-match-p "\\`Query at line 10: No value for the parameter missing"
                              (cadr (should-error (devtools-sql-run (point-min) (point-max))
                                                  :type 'user-error))))
      (should-not sent))))

(ert-deftest devtools-sql-multi-block-test-fetch-more-and-export ()
  (devtools-sql-multi-block-test--with-file (local "app")
    (insert "--# A\nselect 1;\n--!\n\n--# B\n--@@ ds = reporting\nselect 2;\n--!\n")
    (devtools-sql-multi-block-test--stubbed
      (setq total 5)
      (let ((result (devtools-sql-multi-block-test--run)))
        (with-current-buffer result
          ;; M on the second query runs only it again, on reporting.
          (setq sent nil)
          (goto-char (point-min))
          (search-forward "▸ --# B")
          (forward-line 2)
          (let ((devtools-sql-result-max-rows 1))
            (save-window-excursion (devtools-sql-result-fetch-more)))
          (devtools-test--wait-for-result result)
          (should (equal (mapcar #'car sent) '("reporting")))
          (should (eq (plist-get devtools-sql-result--info :state) 'done))
          ;; Its rows added, the first query's untouched.
          (should (length= (plist-get (nth 1 (plist-get devtools-sql-result--info :results)) :rows) 2))
          (should (length= (plist-get (nth 0 (plist-get devtools-sql-result--info :results)) :rows) 1))
          (should (string-match-p "query 2/2: first 2 of 5 rows"
                                  (progn (devtools-sql-result--track-point)
                                         (substring-no-properties (devtools-sql-result--header-line)))))
          ;; e exports the result at point, from its query's datasource.
          (let (asked)
            (cl-letf (((symbol-function 'devtools-sql-export--read-target)
                       (lambda (conn _profile _name sql what)
                         (setq asked (list (plist-get conn :name) sql what))
                         (list "csv" "/tmp/devtools-multi-block-never.csv" nil)))
                      ((symbol-function 'devtools-sql-export--run)
                       (lambda (conn &rest _) (push (plist-get conn :name) asked))))
              (call-interactively #'devtools-sql-export-result))
            (should (equal asked '("reporting" "reporting" "--# B\n--@@ ds = reporting\nselect 2;\n--!"
                                   "all 5 rows of query 2/2 (runs the query again)")))))))))

(ert-deftest devtools-sql-multi-block-test-cancel ()
  (devtools-sql-multi-block-test--with-file (local "app")
    (insert "--# A\nselect 1;\n--!\n\n--# B\nselect 2;\n--!\n")
    (let ((devtools-sql-run-functions nil)
          callbacks)
      (cl-letf (((symbol-function 'devtools-server) #'ignore)
                ((symbol-function 'devtools-sql--refresh-connection) #'ignore)
                ((symbol-function 'devtools-sql-cancel-run) (lambda (_id) t))
                ((symbol-function 'devtools-sql-server-run)
                 (lambda (_conn _profile _method _params callback &optional _session)
                   (push callback callbacks))))
        (save-window-excursion (devtools-sql-run (point-min) (point-max)))
        (with-current-buffer "*SQL Result: local/app*"
          (should (length= callbacks 1))
          (should (string-match-p "query 1/2: running"
                                  (substring-no-properties (devtools-sql-result--header-line))))
          ;; k cancels it and what follows.
          (devtools-sql-result-cancel)
          (funcall (car callbacks) nil (list :code 1 :message "canceling statement due to user request"))
          (devtools-test--wait-for-result (current-buffer))
          (should (length= callbacks 1))
          (should (eq (plist-get devtools-sql-result--info :state) 'failed))
          (should (string-match-p "Not run: query 1 failed\n\\'"
                                  (devtools-sql-multi-block-test--text (current-buffer)))))))))

;;; Each statement above its result

(ert-deftest devtools-sql-multi-block-test-statements-and-toggles ()
  (devtools-sql-multi-block-test--with-file (local "app")
    (insert "select 1 from orders;\nselect 2 from customers c join orders o on o.c = c.id;\n")
    (devtools-sql-multi-block-test--stubbed
      (let ((result (devtools-sql-multi-block-test--run))
            (file (file-name-nondirectory buffer-file-name)))
        (with-current-buffer result
          (should (equal (devtools-sql-multi-block-test--numbered (devtools-test--body))
                         (concat "1/2  1 row  #0\n"
                                 "▸ select 1 from orders;   " file ":1\n"
                                 "  tables: orders\n"
                                 "| n                     |\n"
                                 "|-----------------------|\n"
                                 "| select 1 from orders; |\n"
                                 "\n"
                                 "2/2  1 row  #1\n"
                                 "▸ select 2 from customers c join orders o on o.c = c.id;   " file ":2\n"
                                 "  tables: customers, orders\n"
                                 "  conditions: on o.c = c.id\n"
                                 "| n                                                      |\n"
                                 "|--------------------------------------------------------|\n"
                                 "| select 2 from customers c join orders o on o.c = c.id; |\n")))
          ;; The tables and conditions are those of the statements, not the
          ;; query on top.
          (should-not (string-match-p "tables"
                                      (buffer-substring (point-min)
                                                        (next-single-property-change
                                                         (point-min) 'devtools-sql-result-query))))
          ;; RET on a statement goes to its line.
          (goto-char (point-min))
          (search-forward "▸ select 2")
          (save-window-excursion
            (devtools-sql-result-visit-query)
            (should (looking-at-p "select 2 from customers")))
          ;; TAB shows it whole.
          (devtools-sql-result-toggle-query)
          (should (string-match-p (concat "\n▾ " file ":2\n  select 2 from customers")
                                  (devtools-test--body)))
          (devtools-sql-result-toggle-query)
          ;; The switches re-show the buffer, point on the same cell.
          (devtools-sql-result-next-result)
          (should (eq (devtools-sql-result--at) 2))
          (should (equal (devtools-sql-result--cell) '(2 . 1)))
          (devtools-sql-result-mark)
          (devtools-sql-result-toggle-show-tables)
          (should-not (string-match-p "tables:" (devtools-test--body)))
          (should (string-match-p "conditions:" (devtools-test--body)))
          (should (equal (devtools-sql-result--cell) '(2 . 1)))
          (should (eq (devtools-sql-result--at) 2))
          (should (equal devtools-sql-result--marks '((2 2 . 1))))
          (devtools-sql-result-toggle-show-conditions)
          (should-not (string-match-p "conditions:" (devtools-test--body)))
          (devtools-sql-result-toggle-show-queries)
          (should (equal (devtools-sql-multi-block-test--numbered (devtools-test--body))
                         (concat "1/2  1 row  #0\n"
                                 "| n                     |\n"
                                 "|-----------------------|\n"
                                 "| select 1 from orders; |\n"
                                 "\n"
                                 "2/2  1 row  #1\n"
                                 "| n                                                      |\n"
                                 "|--------------------------------------------------------|\n"
                                 "| select 2 from customers c join orders o on o.c = c.id; |\n")))
          (should (equal (devtools-sql-result--cell) '(2 . 1)))
          ;; In this buffer only.
          (should (local-variable-p 'devtools-sql-result-show-queries))
          (should (default-value 'devtools-sql-result-show-queries))
          (should (transient-get-suffix 'devtools-sql-result-dispatch "v t"))
          ;; The query on top shows its tables, its statements not shown.
          (should (string-match-p "▸ select 1 from orders;…"
                                  (buffer-substring (point-min) (point-max)))))))))

(ert-deftest devtools-sql-multi-block-test-statements-not-matching ()
  ;; As many statements as results, or none shown: should Postgres read
  ;; them otherwise, the result buffer shows no wrong one.
  (devtools-sql-multi-block-test--with-file (local "app")
    (insert "select 1; select 2;\n")
    (devtools-sql-multi-block-test--stubbed
      (cl-letf* ((run (symbol-function 'devtools-sql-server-run))
                 ((symbol-function 'devtools-sql-server-run)
                  (lambda (conn profile method params callback &optional session)
                    (funcall run conn profile method (plist-put params :sql "select 1;")
                             callback session))))
        (with-current-buffer (devtools-sql-multi-block-test--run)
          (should (equal (devtools-test--body) "| n         |\n|-----------|\n| select 1; |\n")))))))

;;; Against a running Postgres (DEVTOOLS_PG_PORT)

(ert-deftest devtools-sql-multi-block-test-postgres ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-history
    (devtools-sql-multi-block-test--with-file (local "app")
      (insert "--# First\n"
              "select 41 + 1 as n;\n"
              "--!\n"
              "\n"
              "--# Second, on reporting, with the first's result\n"
              "--@@ ds = reporting\n"
              "--@ n = {{(result last 0 \"n\")}}\n"
              "select :n as got, current_setting('default_transaction_read_only') as ro;\n"
              "select count(*) as orders from orders;\n"
              "--!\n")
      (let* ((devtools-saved--results (make-hash-table :test #'eq))
             (result (devtools-sql-multi-block-test--run)))
        (with-current-buffer result
          (should (eq (plist-get devtools-sql-result--info :state) 'done))
          (let ((text (devtools-sql-multi-block-test--text result)))
            ;; The second saw the first's result, ran on reporting.
            (should (string-match-p "| got | ro |\n|-----\\+----|\n|  42 | on |" text))
            ;; Its two statements, each above its result.
            (should (string-match-p "1/2  1 row  #[0-9]+\n▸ select 42 as got.*   app.sql:8\n" text))
            (should (string-match-p "2/2  1 row  #[0-9]+\n▸ select count(\\*) as orders from orders;   app.sql:9\n  tables: orders\n" text)))
          (should (equal (mapcar (lambda (set) (plist-get set :unit))
                                 (plist-get devtools-sql-result--info :results))
                         '(1 2 2))))
        ;; One history entry each.
        (should (equal (mapcar (lambda (entry) (plist-get entry :connection))
                               (seq-take devtools-sql-history--entries 2))
                       '("reporting" "app")))
        ;; g runs both again.
        (with-current-buffer result
          (save-window-excursion (devtools-sql-result-rerun))
          (should (eq (devtools-test--wait-for-result result) 'done))
          (should (string-match-p "|  42 | on |" (devtools-sql-multi-block-test--text result))))
        (should (length= devtools-sql-history--entries 4))
        ;; Stops at the first error: the rest do not run.
        (goto-char (point-max))
        (insert "\n--# Bad\nselect nope from orders;\n--!\n\n--# After\nselect 1;\n--!\n")
        (devtools-sql-multi-block-test--run)
        (with-current-buffer result
          (should (eq (plist-get devtools-sql-result--info :state) 'failed))
          (let ((text (devtools-sql-multi-block-test--text result)))
            (should (string-match-p "|  42 | on |" text))
            (should (string-match-p "▸ --# Bad.*\n  tables: orders\nERROR:  column \"nope\" does not exist\n"
                                    text))
            (should (string-match-p "Not run: query 3 failed\n\\'" text))))
        (should (length= devtools-sql-history--entries 7))))))

;;; devtools-sql-multi-block-test.el ends here
