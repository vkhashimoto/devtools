;;; devtools-test.el --- Tests for devtools  -*- lexical-binding: t; -*-

;; Run: emacs -Q --batch -L . -l test/devtools-test.el -f ert-run-tests-batch-and-exit
;; With DEVTOOLS_PG_PORT set (demo database running), the integration
;; test connects to Postgres too.

;;; Code:

(require 'ert)
(require 'devtools)

;; Tests that turn on `devtools-mode' must not record in the real history.
(setq devtools-sql-history-file (make-temp-file "devtools-history" nil ".eld"))
(add-hook 'kill-emacs-hook (lambda () (delete-file devtools-sql-history-file)))
(setq devtools-http-history-file (make-temp-file "devtools-http-history" nil ".eld"))
(add-hook 'kill-emacs-hook (lambda () (delete-file devtools-http-history-file)))
;; Nor keep responses and result sets in the real directory.
(setq devtools-saved-directory (make-temp-file "devtools-saved" t))
(add-hook 'kill-emacs-hook (lambda () (delete-directory devtools-saved-directory t)))

(defmacro devtools-test--with-profiles (&rest body)
  "Run BODY with sample profiles and a temporary authinfo file."
  (declare (indent 0))
  `(let* ((authinfo (make-temp-file "devtools-authinfo"))
          (auth-sources (list authinfo))
          (devtools--current-profile nil)
          (devtools-default-profile nil)
          (devtools-profiles
           '((local :postgres ((:name "app" :host "localhost"
                                :port ,(string-to-number (or (getenv "DEVTOOLS_PG_PORT") "54329"))
                                :user "dev" :database "app")))
             (empty)
             (prod :production t
                   :postgres ((:name "app" :host "pg.prod" :user "ro" :database "app")
                              (:name "writer" :host "pg.prod" :user "rw"
                               :database "app" :read-only nil))))))
     (unwind-protect
         (progn
           (with-temp-file authinfo
             (insert (format "machine localhost port %s login dev password devpass\n"
                             (or (getenv "DEVTOOLS_PG_PORT") "54329"))))
           (auth-source-forget-all-cached)
           ,@body)
       (delete-file authinfo)
       (auth-source-forget-all-cached))))

(defun devtools-test--conn (profile name)
  (seq-find (lambda (c) (equal (plist-get c :name) name))
            (devtools-env :postgres profile)))

(ert-deftest devtools-test-default-profile-is-first ()
  (devtools-test--with-profiles
    (should (eq (devtools-current-profile) 'local))
    (let ((devtools-default-profile 'prod))
      (should (eq (devtools-current-profile) 'prod)))))

(ert-deftest devtools-test-switch-profile ()
  (devtools-test--with-profiles
    (devtools-switch-profile 'prod)
    (should (eq (devtools-current-profile) 'prod))
    (should (devtools-production-p))
    (should (eq (get-text-property 1 'face (devtools-profile-label)) 'devtools-production))
    (should-error (devtools-switch-profile 'nope) :type 'user-error)))

(ert-deftest devtools-test-renamed-profile-falls-back ()
  (devtools-test--with-profiles
    (let ((devtools-profiles (copy-tree devtools-profiles)))
      (devtools-switch-profile 'prod)
      (setf (car (assq 'prod devtools-profiles)) 'production)
      (should (eq (devtools-current-profile) 'local)))))

(ert-deftest devtools-test-profile-with-empty-plist ()
  (devtools-test--with-profiles
    (should-not (devtools-env :postgres 'empty))
    (should-error (devtools-sql--connections 'empty) :type 'user-error)))

(ert-deftest devtools-test-no-profiles ()
  (let ((devtools-profiles nil) (devtools--current-profile nil) (devtools-default-profile nil))
    (should-error (devtools-current-profile) :type 'user-error)))

(ert-deftest devtools-test-read-only-rules ()
  (devtools-test--with-profiles
    (should-not (devtools-sql--read-only-p (devtools-test--conn 'local "app") 'local))
    (should (devtools-sql--read-only-p (devtools-test--conn 'prod "app") 'prod))
    ;; An explicit :read-only nil wins over the production default.
    (should-not (devtools-sql--read-only-p (devtools-test--conn 'prod "writer") 'prod))
    (let ((devtools-sql-read-only-in-production nil))
      (should-not (devtools-sql--read-only-p (devtools-test--conn 'prod "app") 'prod)))))

(ert-deftest devtools-test-environment ()
  (devtools-test--with-profiles
    (should (equal (devtools-sql--environment (devtools-test--conn 'local "app") 'local)
                   '("PGPASSWORD=devpass")))
    (should (equal (devtools-sql--environment (devtools-test--conn 'prod "app") 'prod)
                   '("PGOPTIONS=-c default_transaction_read_only=on")))))

(ert-deftest devtools-test-buffer-name ()
  (devtools-test--with-profiles
    (should (equal (devtools-sql--buffer-name (devtools-test--conn 'prod "app") 'prod)
                   "*SQL: prod/app*"))))

(ert-deftest devtools-test-mode-installs-and-removes-rules ()
  (let ((display-buffer-alist '(("other" display-buffer-same-window)))
        (mode-line-misc-info nil)
        (devtools--installed-display-rules nil))
    (devtools-mode 1)
    (should (assoc "\\`\\*\\(SQL\\( Result\\)?\\|HTTP Response\\): " display-buffer-alist))
    (should (seq-every-p (lambda (name) (string-match-p (caar display-buffer-alist) name))
                         '("*SQL: local/app*" "*SQL Result: local/app*" "*HTTP Response: local/api*")))
    (should (memq #'devtools-http-link-request-file find-file-hook))
    (should (member devtools--mode-line-entry mode-line-misc-info))
    (should (memq #'devtools-sql--profiles-watcher (get-variable-watchers 'devtools-profiles)))
    (devtools-mode 1)                   ; re-enabling must not duplicate
    (should (= (length display-buffer-alist) 2))
    (devtools-mode -1)
    (should (equal display-buffer-alist '(("other" display-buffer-same-window))))
    (should-not mode-line-misc-info)
    (should-not (memq #'devtools-http-link-request-file find-file-hook))
    (should-not (memq #'devtools-sql--profiles-watcher (get-variable-watchers 'devtools-profiles)))))

;;; Result buffer

(defun devtools-test--body ()
  "The current result buffer's text below its query."
  (buffer-substring-no-properties
   (if (get-text-property (point-min) 'devtools-sql-result-query)
       (min (point-max)
            (1+ (next-single-property-change (point-min) 'devtools-sql-result-query
                                             nil (point-max))))
     (point-min))
   (point-max)))

(defun devtools-test--response (&rest sets)
  "A query/execute reply holding SETS, as the server sends it."
  (list :elapsedMs 1 :results (vconcat sets)))

(defun devtools-test--table (columns rows &optional total)
  "A result set with COLUMNS (names) and ROWS (lists, nil for NULL)."
  (list :columns (vconcat (mapcar (lambda (name) (list :name name :type "text")) columns))
        :rows (vconcat (mapcar #'vconcat rows))
        :totalRows (or total (length rows))
        :command (format "SELECT %d" (or total (length rows)))))

(defmacro devtools-test--with-result (response &rest body)
  "Show the server RESPONSE in a result buffer and run BODY there."
  (declare (indent 1))
  `(let ((buffer (save-window-excursion
                   (devtools-sql-result-start '(:name "app") 'local #'ignore "select 1"))))
     (unwind-protect
         (let ((devtools-profiles '((local))))
           (devtools-sql-result-show buffer ,response 0.1)
           (with-current-buffer buffer ,@body))
       (kill-buffer buffer))))

(ert-deftest devtools-test-result-table-is-aligned ()
  (devtools-test--with-result
      (devtools-test--response
       (devtools-test--table '("id" "customer" "note")
                             '(("1" "acme" nil) ("22" "globex" "a|b") ("3" "initech" ""))))
    (should (equal (devtools-test--body)
                   (concat "| id | customer | note   |\n"
                           "|----+----------+--------|\n"
                           "|  1 | acme     | [NULL] |\n"
                           "| 22 | globex   | a¦b    |\n"
                           "|  3 | initech  |        |\n")))
    (should devtools-sql-result-mode)
    (should (equal devtools-sql-result--table-size '(3 . 3)))
    (should truncate-lines)
    (should buffer-read-only)
    (goto-char (point-min))
    (search-forward "[NULL]")
    (should (seq-some (lambda (o) (overlay-get o 'devtools-sql-result-null))
                      (overlays-at (1- (point)))))))

(ert-deftest devtools-test-result-command-and-statements ()
  (devtools-test--with-result
      (devtools-test--response (devtools-test--table '("n") '(("1")))
                               (list :totalRows 0 :command "UPDATE 3"))
    (should (equal (devtools-test--body) "1/2  1 row\n| n |\n|---|\n| 1 |\n\n2/2  UPDATE 3\n"))
    (should (string-match-p "result 1/2: 1 row " (devtools-sql-result--header-line))))
  (devtools-test--with-result (devtools-test--response)
    (should (equal (devtools-test--body) "No statements"))))

(ert-deftest devtools-test-result-error ()
  (let ((buffer (save-window-excursion
                  (devtools-sql-result-start '(:name "app") 'local #'ignore
                                             "select 1;\nselect nope from orders"))))
    (unwind-protect
        (with-current-buffer buffer
          (devtools-sql-result-show-error
           buffer '(:code -32001 :message "column \"nope\" does not exist"
                    :data (:sqlstate "42703" :position 18 :hint "Check the name."))
           0.1)
          (should (equal (devtools-test--body)
                         (concat "ERROR:  column \"nope\" does not exist\n"
                                 "LINE 2: select nope from orders\n"
                                 "               ^\n"
                                 "HINT:  Check the name.")))
          (should (eq (plist-get devtools-sql-result--info :state) 'failed))
          ;; `g' and the `?' menu still work after a failure.
          (should (eq (key-binding "g") #'devtools-sql-result-rerun))
          (should (eq (key-binding "?") #'devtools-sql-result-dispatch)))
      (kill-buffer buffer))))

(ert-deftest devtools-test-result-truncated ()
  (devtools-test--with-result
      (devtools-test--response (devtools-test--table '("n") '(("1") ("2")) 3))
    (should (equal devtools-sql-result--table-size '(2 . 1)))
    (should (eq (plist-get devtools-sql-result--info :total-rows) 3))
    (should (string-match-p "first 2 of 3 rows" (devtools-sql-result--header-line)))))

(ert-deftest devtools-test-result-copy ()
  (devtools-test--with-result
      (devtools-test--response
       (devtools-test--table '("id" "customer" "note") '(("1" "acme" nil) ("2" "globex" "x"))))
    (let ((kill-ring nil)
          (devtools-sql-result-copy-null-as "")
          (devtools-sql-result-copy-header nil)
          (devtools-sql-result-copy-delimiter "\t"))
      (devtools-sql-result--goto-first-row)
      (org-table-goto-column 2)
      (devtools-sql-result-copy)
      (should (equal (car kill-ring) "acme"))
      (devtools-sql-result-copy-row)
      (should (equal (car kill-ring) "1\tacme\t"))
      (devtools-sql-result-mark-whole-column)
      (let ((devtools-sql-result-copy-header t))
        (devtools-sql-result-copy))
      (should (equal (car kill-ring) "customer\nacme\nglobex"))
      (devtools-sql-result-unmark-all)
      (should-not devtools-sql-result--marks))))

;;; Query files

(ert-deftest devtools-test-query-file-links-on-open ()
  (devtools-test--with-profiles
    (let* ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
           (file (devtools-sql--query-file (devtools-test--conn 'prod "writer") 'prod))
           (find-file-hook '(devtools-sql-link-query-file)))
      (unwind-protect
          (progn
            (make-directory (file-name-directory file) t)
            (write-region "" nil file)
            (with-current-buffer (find-file-noselect file)
              (unwind-protect
                  (progn
                    (should devtools-sql-query-mode)
                    (should (eq devtools-sql-profile 'prod))
                    (should (equal (plist-get devtools-sql-connection :name) "writer"))
                    (should (eq (key-binding (kbd "C-c C-c")) #'devtools-sql-run)))
                (kill-buffer))))
        (delete-directory devtools-sql-query-directory t)))))

;;; Against a running Postgres (DEVTOOLS_PG_PORT)

(defun devtools-test--server-p ()
  "Non-nil when the demo database and devtools-server are available."
  (and (getenv "DEVTOOLS_PG_PORT") (executable-find devtools-server-program)))

(defun devtools-test--wait-for-result (buffer)
  "Wait up to 10s for the query in result BUFFER to finish."
  (let ((deadline (+ (float-time) 10)))
    (while (and (< (float-time) deadline)
                (eq (plist-get (buffer-local-value 'devtools-sql-result--info buffer) :state)
                    'running))
      (accept-process-output nil 0.05))
    (plist-get (buffer-local-value 'devtools-sql-result--info buffer) :state)))

(defmacro devtools-test--with-query-file (&rest body)
  "Open the local/app query file and run BODY in it."
  (declare (indent 0))
  `(devtools-test--with-profiles
     (let* ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
            (conn (devtools-test--conn 'local "app"))
            (query-buf (save-window-excursion (devtools-sql-query conn))))
       (unwind-protect
           (with-current-buffer query-buf ,@body)
         (let ((result (get-buffer "*SQL Result: local/app*")))
           (when result (kill-buffer result)))
         (with-current-buffer query-buf
           (set-buffer-modified-p nil)
           ;; Left in a transaction, it would ask before being killed.
           (remove-hook 'kill-buffer-query-functions #'devtools-sql--confirm-kill t))
         (kill-buffer query-buf)
         (delete-directory devtools-sql-query-directory t)))))

(ert-deftest devtools-test-postgres-run-into-result ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (insert "select id, customer,\n       total\nfrom orders\norder by id;\n\nselect 1;\n")
    (goto-char (point-min))
    (save-window-excursion (call-interactively #'devtools-sql-run))
    (let ((result (get-buffer "*SQL Result: local/app*")))
      (should (eq (devtools-test--wait-for-result result) 'done))
      (with-current-buffer result
        (should (equal (devtools-test--body)
                       (concat "| id | customer |  total |\n"
                               "|----+----------+--------|\n"
                               "|  1 | acme     | 120.50 |\n"
                               "|  2 | globex   |  89.90 |\n"
                               "|  3 | initech  |  42.00 |\n")))
        (should (eq (plist-get devtools-sql-result--info :total-rows) 3))
        ;; `g' runs the same query again.
        (save-window-excursion (devtools-sql-result-rerun))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (string-match-p "initech" (devtools-test--body)))))))

(defun devtools-test--server-call (method params)
  "Send METHOD with PARAMS to the server and wait; return (RESULT . ERROR)."
  (let (reply)
    (devtools-server-request method params (lambda (result error) (setq reply (cons result error))))
    (let ((deadline (+ (float-time) 10)))
      (while (and (not reply) (< (float-time) deadline))
        (accept-process-output nil 0.05)))
    reply))

(defun devtools-test--run (query &optional other)
  "Run QUERY in the current query buffer, wait, and return the result buffer."
  (save-window-excursion (devtools-sql-run-string query other))
  (let ((result (get-buffer "*SQL Result: local/app*")))
    (devtools-test--wait-for-result result)
    result))

(defun devtools-test--result-text (buffer)
  (with-current-buffer buffer (devtools-test--body)))

(defun devtools-test--result-header (buffer)
  (with-current-buffer buffer (devtools-sql-result--header-line)))

(defun devtools-test--change-local-app (key value)
  "Set KEY to VALUE in the local/app connection of the profiles."
  (setq devtools-profiles (copy-tree devtools-profiles))
  (let ((conns (plist-get (cdr (assq 'local devtools-profiles)) :postgres)))
    (setcar conns (plist-put (copy-sequence (car conns)) key value))))

(ert-deftest devtools-test-postgres-errors-and-read-only ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (let ((result (devtools-test--run "select nope from orders")))
      (should (eq (plist-get (buffer-local-value 'devtools-sql-result--info result) :state) 'failed))
      (should (string-match-p "column \"nope\" does not exist" (devtools-test--result-text result)))
      ;; Made read-only in the profile: the next run reopens (no session
      ;; state to lose, so without asking) and writes are refused.
      (devtools-test--change-local-app :read-only t)
      (should (string-match-p "read-only transaction"
                              (devtools-test--result-text (devtools-test--run "delete from orders"))))
      (should (string-match-p "read-only" (devtools-sql--header-line)))
      (devtools-test--change-local-app :read-only nil)
      (should (equal (devtools-test--result-text (devtools-test--run "update orders set status = status"))
                     "UPDATE 3")))))

(ert-deftest devtools-test-postgres-rerun-discards-stale-result ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    ;; On the pool; a session would refuse the second query as busy.
    (save-window-excursion
      (devtools-sql-run-string "select pg_sleep(2), 'slow' as which" t)
      (devtools-sql-run-string "select 'fast' as which" t))
    (let ((result (get-buffer "*SQL Result: local/app*")))
      (should (eq (devtools-test--wait-for-result result) 'done))
      (accept-process-output nil 0.3)
      (should (string-match-p "fast" (with-current-buffer result (devtools-test--body))))
      (should-not (string-match-p "slow" (with-current-buffer result (devtools-test--body)))))))

(ert-deftest devtools-test-postgres-server-features ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (let ((result (lambda () (get-buffer "*SQL Result: local/app*"))))
      ;; NULL and the empty string differ.
      (save-window-excursion (devtools-sql-run-string "select null::text as a, '' as b"))
      (should (eq (devtools-test--wait-for-result (funcall result)) 'done))
      (should (equal (with-current-buffer (funcall result) (devtools-test--body))
                     "| a      | b |\n|--------+---|\n| [NULL] |   |\n"))
      ;; Errors point at the failing spot.
      (save-window-excursion (devtools-sql-run-string "select 1;\nselect nope from orders"))
      (should (eq (devtools-test--wait-for-result (funcall result)) 'failed))
      (should (string-match-p "^LINE 2: select nope from orders\n +\\^$"
                              (with-current-buffer (funcall result) (devtools-test--body))))
      ;; After the server is stopped, the next query starts it and reopens
      ;; the connection.
      (devtools-server-stop)
      (save-window-excursion (devtools-sql-run-string "select 'back' as state"))
      (should (eq (devtools-test--wait-for-result (funcall result)) 'done))
      (should (string-match-p "back" (with-current-buffer (funcall result) (devtools-test--body)))))))

(ert-deftest devtools-test-postgres-repl ()
  (skip-unless (getenv "DEVTOOLS_PG_PORT"))
  (devtools-test--with-profiles
    (let* ((conn (devtools-test--conn 'local "app"))
           (repl (save-window-excursion (devtools-sql--start conn 'local))))
      (unwind-protect
          (progn
            (should (comint-check-proc repl))
            (should (eq (devtools-sql--start conn 'local) repl)))
        (let ((kill-buffer-query-functions nil)) (kill-buffer repl))))))

;;; Completion

(defconst devtools-test--describe-reply
  '(:tables [(:schema "public" :name "orders" :type "BASE TABLE"
             :columns [(:name "id" :type "integer") (:name "customer" :type "text")])
            (:schema "public" :name "customers" :type "BASE TABLE"
             :columns [(:name "id" :type "integer") (:name "email" :type "text")])
            (:schema "sales" :name "leads" :type "VIEW"
             :columns [(:name "score" :type "numeric")])])
  "A schema/describe reply, as the server sends it.")

(ert-deftest devtools-test-schema-tables ()
  (should (equal (devtools-sql-schema--tables devtools-test--describe-reply)
                 '((:schema "public" :name "orders" :type "BASE TABLE"
                    :columns (("id" . "integer") ("customer" . "text")))
                   (:schema "public" :name "customers" :type "BASE TABLE"
                    :columns (("id" . "integer") ("email" . "text")))
                   (:schema "sales" :name "leads" :type "VIEW"
                    :columns (("score" . "numeric")))))))

(ert-deftest devtools-test-schema-statement-tables ()
  (with-temp-buffer
    (insert "select o.id\nfrom orders o\njoin public.customers as c on c.id = o.id\n"
            "left join items where x = 1")
    (should (equal (devtools-sql-schema--statement-tables (point-min) (point-max))
                   '(("orders" . "o") ("public.customers" . "c") ("items"))))))

(defun devtools-test--complete (text)
  "Return the completions at `|' in TEXT, with fake schema data."
  (let ((devtools-sql-schema--cache (make-hash-table :test #'equal)))
    (puthash '(local . "app") (devtools-sql-schema--tables devtools-test--describe-reply)
             devtools-sql-schema--cache)
    (with-temp-buffer
      (sql-mode)
      (setq devtools-sql-connection '(:name "app") devtools-sql-profile 'local)
      (insert text)
      (goto-char (point-min))
      (search-forward "|")
      (delete-char -1)
      (when-let* ((capf (devtools-sql-schema-completion-at-point)))
        (pcase-let ((`(,start ,end ,candidates . ,props) capf))
          (list (buffer-substring start end)
                (mapcar (lambda (c) (concat c (funcall (plist-get props :annotation-function) c)))
                        candidates)))))))

(ert-deftest devtools-test-complete-columns-after-alias ()
  (should (equal (devtools-test--complete "select o.cu| from orders o")
                 '("cu" ("id integer" "customer text")))))

(ert-deftest devtools-test-complete-columns-after-table ()
  (should (equal (cadr (devtools-test--complete "select customers.| from customers"))
                 '("id integer" "email text"))))

(ert-deftest devtools-test-complete-tables-of-schema ()
  (should (equal (devtools-test--complete "select * from sales.|")
                 '("" ("leads view")))))

(ert-deftest devtools-test-complete-tables-and-statement-columns ()
  ;; Columns of the statement's tables first, then every table.
  (should (equal (cadr (devtools-test--complete "select | from orders"))
                 '("id integer" "customer text"
                   "orders table" "customers table" "sales.leads view")))
  ;; With several tables, columns name their table.
  (should (member "email text  customers"
                  (cadr (devtools-test--complete
                         "select | from orders o join customers c on c.id = o.id")))))

(ert-deftest devtools-test-complete-not-in-strings ()
  (should-not (devtools-test--complete "select 'o.|' from orders o")))

(defun devtools-test--wait-for-schema (conn profile)
  "Wait up to 10s for the schema of CONN in PROFILE to load."
  (let ((key (devtools-sql-schema--key conn profile))
        (deadline (+ (float-time) 10)))
    (while (and (gethash key devtools-sql-schema--loading) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (gethash key devtools-sql-schema--cache)))

(ert-deftest devtools-test-postgres-schema-completion ()
  (skip-unless (devtools-test--server-p))
  (let ((devtools-sql-schema--cache (make-hash-table :test #'equal))
        (devtools-sql-schema--loading (make-hash-table :test #'equal)))
    (devtools-test--with-query-file
      ;; Opening the file starts loading the schema.
      (should (gethash '(local . "app") devtools-sql-schema--loading))
      (should (equal (plist-get (devtools-sql-schema--find-table
                                 (devtools-test--wait-for-schema conn 'local) "orders")
                                :columns)
                     '(("id" . "integer") ("customer" . "text") ("total" . "numeric")
                       ("status" . "text") ("created_at" . "timestamp with time zone"))))
      (insert "select o.sta from orders o")
      (goto-char (point-min))
      (search-forward "o.sta")
      (should (member "status" (nth 2 (devtools-sql-schema-completion-at-point)))))))

(ert-deftest devtools-test-postgres-schema-reloads-after-ddl ()
  (skip-unless (devtools-test--server-p))
  (let ((devtools-sql-schema--cache (make-hash-table :test #'equal))
        (devtools-sql-schema--loading (make-hash-table :test #'equal)))
    (devtools-test--with-query-file
      (let ((result (lambda () (get-buffer "*SQL Result: local/app*"))))
        (unwind-protect
            (progn
              (devtools-test--wait-for-schema conn 'local)
              (save-window-excursion
                (devtools-sql-run-string "create table devtools_tmp (note text)"))
              (should (eq (devtools-test--wait-for-result (funcall result)) 'done))
              (should (devtools-sql-schema--find-table
                       (devtools-test--wait-for-schema conn 'local) "devtools_tmp")))
          (save-window-excursion
            (devtools-sql-run-string "drop table if exists devtools_tmp"))
          (devtools-test--wait-for-result (funcall result))
          (should-not (devtools-sql-schema--find-table
                       (devtools-test--wait-for-schema conn 'local) "devtools_tmp")))))))

;;; Sessions

(ert-deftest devtools-test-use-session-p ()
  (let ((devtools-sql-query-files-use-session t))
    (should (devtools-sql--use-session-p nil))
    (should-not (devtools-sql--use-session-p '(4))))
  (let ((devtools-sql-query-files-use-session nil))
    (should-not (devtools-sql--use-session-p nil))
    (should (devtools-sql--use-session-p '(4)))))

(ert-deftest devtools-test-session-header-lines ()
  (devtools-test--with-profiles
    (with-temp-buffer
      (devtools-sql--mark-buffer (devtools-test--conn 'local "app") 'local)
      (should-not (string-match-p "transaction" (devtools-sql--header-line)))
      (setq devtools-sql--tx-status "transaction")
      (should (string-match-p "in transaction" (devtools-sql--header-line)))
      (setq devtools-sql--tx-status "failed")
      (should (string-match-p "transaction failed" (devtools-sql--header-line)))))
  (devtools-test--with-result (devtools-test--response (devtools-test--table '("n") '(("1"))))
    (setq devtools-sql-result--info (plist-put devtools-sql-result--info :target 'pool))
    (should (string-match-p "  pool" (devtools-sql-result--header-line)))
    (setq devtools-sql-result--info (plist-put (plist-put devtools-sql-result--info :target 'session)
                                               :tx "transaction"))
    (should (string-match-p "session · in transaction" (devtools-sql-result--header-line)))))

(ert-deftest devtools-test-postgres-session-keeps-state ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (let ((result (devtools-test--run "begin")))
      (should (string-match-p "session · in transaction" (devtools-test--result-header result)))
      (should (equal devtools-sql--tx-status "transaction"))
      (should (string-match-p "in transaction" (devtools-sql--header-line)))
      (devtools-test--run "create temp table notes (x int); insert into notes values (7)")
      ;; The session sees its uncommitted temp table; a pooled run does not.
      (should (string-match-p "| 7 |" (devtools-test--result-text (devtools-test--run "select x from notes"))))
      (setq result (devtools-test--run "select x from notes" t))
      (should (eq (plist-get (buffer-local-value 'devtools-sql-result--info result) :state) 'failed))
      (should (string-match-p "  pool" (devtools-test--result-header result)))
      ;; An error fails the transaction, and both header lines say so.
      (setq result (devtools-test--run "select nope"))
      (should (string-match-p "transaction failed" (devtools-test--result-header result)))
      (should (equal devtools-sql--tx-status "failed"))
      (devtools-test--run "rollback")
      (should (equal devtools-sql--tx-status "idle"))
      (should-not (string-match-p "transaction" (devtools-sql--header-line))))))

(ert-deftest devtools-test-postgres-session-busy ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (save-window-excursion (devtools-sql-run-string "select pg_sleep(1)"))
    ;; The session is busy: refused at once, the running query is kept.
    (should-error (devtools-sql-run-string "select 1") :type 'user-error)
    (should (eq (plist-get (buffer-local-value 'devtools-sql-result--info
                                               (get-buffer "*SQL Result: local/app*"))
                           :state)
                'running))
    (let ((result (get-buffer "*SQL Result: local/app*")))
      (should (eq (devtools-test--wait-for-result result) 'done))
      (should (string-match-p "pg_sleep" (devtools-test--result-text result))))
    ;; Free again.
    (should (eq (plist-get (buffer-local-value 'devtools-sql-result--info
                                               (devtools-test--run "select 1"))
                           :state)
                'done))))

(ert-deftest devtools-test-postgres-session-closes-with-buffer ()
  (skip-unless (devtools-test--server-p))
  (let (session)
    (devtools-test--with-query-file
      (devtools-test--run "select 1")
      (setq session (cdr devtools-sql--session))
      (should session))
    ;; The macro killed the query buffer, which closed its session.
    (let ((reply (devtools-test--server-call "query/execute" (list :session session :sql "select 1"))))
      (should (eq (plist-get (cdr reply) :code) -32003)))))

(ert-deftest devtools-test-postgres-session-after-server-stop ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (devtools-test--run "create temp table notes (x int)")
    (devtools-server-stop)
    ;; A new session: the temp table is gone.
    (let ((result (devtools-test--run "select * from notes")))
      (should (string-match-p "relation \"notes\" does not exist" (devtools-test--result-text result))))
    (should (eql (car devtools-sql--session) (devtools-server-generation)))))

(ert-deftest devtools-test-postgres-session-lost ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (let* ((result (devtools-test--run "select pg_backend_pid()"))
           (pid (with-current-buffer result
                  (devtools-sql-result--goto-first-row)
                  (string-trim (cadr (split-string (thing-at-point 'line t) "|"))))))
      (devtools-test--run (format "select pg_terminate_backend(%s)" pid) t)
      (setq result (devtools-test--run "select 1"))
      (should (string-match-p "Run again to start a new session" (devtools-test--result-text result)))
      (should-not devtools-sql--session)
      (setq result (devtools-test--run "select 'again' as state"))
      (should (string-match-p "again" (devtools-test--result-text result))))))

(ert-deftest devtools-test-postgres-pool-by-default-when-sessions-off ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (let ((devtools-sql-query-files-use-session nil))
      (should (string-match-p "  pool" (devtools-test--result-header (devtools-test--run "select 1"))))
      (should-not devtools-sql--session)
      (should (string-match-p "  session" (devtools-test--result-header (devtools-test--run "select 1" t)))))))

;;; Profile changes and open connections

(ert-deftest devtools-test-settings-changes ()
  (let ((old '(:driver "postgres" :host "localhost" :port 54329 :user "dev"
               :password "a" :database "app" :readOnly :json-false)))
    (should-not (devtools-sql--settings-changes old old))
    (should-not (devtools-sql--settings-changes old (plist-put (copy-sequence old) :password "b")))
    (should (equal (devtools-sql--settings-changes old (plist-put (copy-sequence old) :readOnly t))
                   "read-only: off → on"))
    (should (equal (devtools-sql--settings-changes
                    old (thread-first (copy-sequence old)
                                      (plist-put :host "pg.staging") (plist-put :port 0)))
                   "host: localhost → pg.staging, port: 54329 → default"))))

(ert-deftest devtools-test-current-connection ()
  (devtools-test--with-profiles
    (let ((linked (devtools-test--conn 'local "app")))
      (devtools-test--change-local-app :read-only t)
      (should (eq (plist-get (devtools-sql--current-connection linked 'local) :read-only) t))
      ;; A connection no longer in the profile stays as it was.
      (let ((gone (list :name "gone")))
        (should (eq (devtools-sql--current-connection gone 'local) gone))))))

(defmacro devtools-test--answering (answer &rest body)
  "Run BODY with `y-or-n-p' answering ANSWER; return the prompts asked."
  (declare (indent 1))
  `(let (prompts)
     (cl-letf (((symbol-function 'y-or-n-p)
                (lambda (prompt) (push prompt prompts) ,answer)))
       ,@body)
     (nreverse prompts)))

(ert-deftest devtools-test-postgres-reopen-without-state-is-silent ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (devtools-test--run "select 1")
    (let ((session (cdr devtools-sql--session)))
      (devtools-test--change-local-app :read-only t)
      (should-not (devtools-test--answering nil
                    ;; A new session, without any "session gone" error.
                    (should (string-match-p "read-only"
                                            (devtools-test--result-text
                                             (devtools-test--run "delete from orders where false"))))))
      (should-not (equal (cdr devtools-sql--session) session)))))

(ert-deftest devtools-test-postgres-reopen-with-state-asks ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (devtools-test--run "create temp table notes (x int); begin")
    (let ((session (cdr devtools-sql--session)))
      (devtools-test--change-local-app :read-only t)
      ;; Declined: same session, old settings, transaction still open.
      (let ((prompts (devtools-test--answering nil
                       (devtools-test--run "insert into notes values (1)"))))
        (should (length= prompts 1))
        (should (string-match-p "Settings of local/app changed (read-only: off → on)" (car prompts)))
        (should (string-match-p "app.sql: open transaction, temp table notes" (car prompts))))
      (should (equal (cdr devtools-sql--session) session))
      (should (equal devtools-sql--tx-status "transaction"))
      ;; Asked again on the next run; accepted: a new session, read-only.
      (should (length= (devtools-test--answering t (devtools-test--run "select 1")) 1))
      (should-not (equal (cdr devtools-sql--session) session))
      (should (equal devtools-sql--tx-status "idle"))
      (should (string-match-p "read-only"
                              (devtools-test--result-text
                               (devtools-test--run "delete from orders where false")))))))

(ert-deftest devtools-test-postgres-password-change-keeps-session ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (let ((authinfo (car auth-sources))
          (port (getenv "DEVTOOLS_PG_PORT")))
      (unwind-protect
          (progn
            (devtools-test--run "create temp table notes (x int)")
            (let ((session (cdr devtools-sql--session)))
              (devtools-test--run "alter role dev password 'rotated'")
              (with-temp-file authinfo
                (insert (format "machine localhost port %s login dev password rotated\n" port)))
              (auth-source-forget-all-cached)
              (should-not (devtools-test--answering nil
                            (should (string-match-p "| x |" (devtools-test--result-text
                                                             (devtools-test--run "select * from notes"))))))
              (should (equal (cdr devtools-sql--session) session))
              ;; New connections use the new password.
              (should (equal (devtools-test--result-text (devtools-test--run "select 'pool' as via" t))
                             "| via  |\n|------|\n| pool |\n"))))
        (devtools-server-call "query/execute" (list :connection "local/app"
                                                    :sql "alter role dev password 'devpass'"))
        (with-temp-file authinfo
          (insert (format "machine localhost port %s login dev password devpass\n" port)))
        (auth-source-forget-all-cached)))))

(ert-deftest devtools-test-postgres-background-never-reopens ()
  (skip-unless (devtools-test--server-p))
  (let ((devtools-sql-schema--cache (make-hash-table :test #'equal))
        (devtools-sql-schema--loading (make-hash-table :test #'equal)))
    (devtools-test--with-query-file
      (devtools-test--run "begin")
      (devtools-test--change-local-app :read-only t)
      (should-not (devtools-test--answering nil
                    (devtools-sql-schema-load (devtools-sql--current-connection conn 'local) 'local t)
                    (devtools-test--wait-for-schema conn 'local)))
      (should (eq (plist-get (devtools-server-opened-params "local/app") :readOnly) :json-false))
      (should (equal devtools-sql--tx-status "transaction")))))

(defun devtools-test--messages-after (thunk)
  "Call THUNK, let timers run, and return the messages shown meanwhile."
  (let (messages)
    (cl-letf (((symbol-function 'message)
               (lambda (format &rest args)
                 (when format (push (apply #'format-message format args) messages)))))
      (funcall thunk)
      (accept-process-output nil 0.1))
    (nreverse messages)))

(ert-deftest devtools-test-postgres-profile-watcher ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (devtools-test--run "select 1")
    (let ((devtools-mode-was devtools-mode))
      (unwind-protect
          (progn
            (devtools-mode 1)
            ;; Nothing relevant changed: quiet.
            (should-not (seq-find (lambda (m) (string-prefix-p "devtools:" m))
                                  (devtools-test--messages-after
                                   (lambda () (setq devtools-profiles (copy-tree devtools-profiles))))))
            (let ((messages (devtools-test--messages-after
                             (lambda () (devtools-test--change-local-app :read-only t)))))
              (should (member "devtools: local/app settings changed (read-only: off → on); the next run reopens it, asking first if a session holds state"
                              messages)))
            ;; The connection itself was not touched.
            (should (eq (plist-get (devtools-server-opened-params "local/app") :readOnly) :json-false))
            (let ((messages (devtools-test--messages-after
                             (lambda () (setq devtools-profiles
                                              (assq-delete-all 'local (copy-tree devtools-profiles)))))))
              (should (seq-find (lambda (m) (string-match-p "local/app is no longer in the profiles" m))
                                messages))))
        (unless devtools-mode-was (devtools-mode -1))))))

;;; Several query files per datasource

(ert-deftest devtools-test-query-file-paths ()
  (let ((devtools-sql-query-directory "/q/"))
    (should (equal (devtools-sql--query-file '(:name "app") 'prod) "/q/prod/app.sql"))
    (should (equal (devtools-sql--query-file '(:name "app") 'prod "cleanup") "/q/prod/app/cleanup.sql")))
  (should (equal (devtools-sql-result-buffer-name '(:name "app") 'prod) "*SQL Result: prod/app*"))
  (should (equal (devtools-sql-result-buffer-name '(:name "app") 'prod "cleanup")
                 "*SQL Result: prod/app/cleanup*")))

(ert-deftest devtools-test-named-query-file-links-on-open ()
  (devtools-test--with-profiles
    (let* ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
           (file (devtools-sql--query-file (devtools-test--conn 'prod "writer") 'prod "cleanup"))
           (find-file-hook '(devtools-sql-link-query-file)))
      (unwind-protect
          (progn
            (make-directory (file-name-directory file) t)
            (write-region "" nil file)
            (write-region "" nil (expand-file-name "other.sql" (file-name-directory file)))
            (should (equal (sort (devtools-sql--query-names (devtools-test--conn 'prod "writer") 'prod)
                                 #'string<)
                           '("cleanup" "other")))
            (with-current-buffer (find-file-noselect file)
              (unwind-protect
                  (progn
                    (should devtools-sql-query-mode)
                    (should (equal (plist-get devtools-sql-connection :name) "writer"))
                    (should (equal devtools-sql-query-name "cleanup"))
                    (should (string-match-p "writer/cleanup" (devtools-sql--header-line))))
                (kill-buffer))))
        (delete-directory devtools-sql-query-directory t)))))

(ert-deftest devtools-test-read-query-name ()
  (devtools-test--with-profiles
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) " cleanup ")))
      (should (equal (devtools-sql--read-query-name (devtools-test--conn 'local "app") 'local) "cleanup")))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "banana.sql")))
      (should (equal (devtools-sql--read-query-name (devtools-test--conn 'local "app") 'local) "banana")))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) ".sql")))
      (should-error (devtools-sql--read-query-name (devtools-test--conn 'local "app") 'local)
                    :type 'user-error))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "a/b")))
      (should-error (devtools-sql--read-query-name (devtools-test--conn 'local "app") 'local)
                    :type 'user-error))))

(ert-deftest devtools-test-postgres-query-files-are-independent ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-profiles
    (let* ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
           (conn (devtools-test--conn 'local "app"))
           (default (save-window-excursion (devtools-sql-query conn)))
           (named (save-window-excursion (devtools-sql-query conn "report"))))
      (unwind-protect
          (progn
            (should (string-suffix-p "/local/app/report.sql" (buffer-file-name named)))
            (with-current-buffer default
              (save-window-excursion (devtools-sql-run-string "begin")))
            (with-current-buffer named
              (save-window-excursion (devtools-sql-run-string "select 'report' as source")))
            (let ((default-result (get-buffer "*SQL Result: local/app*"))
                  (named-result (get-buffer "*SQL Result: local/app/report*")))
              (should (eq (devtools-test--wait-for-result default-result) 'done))
              (should (eq (devtools-test--wait-for-result named-result) 'done))
              (should (string-match-p "report" (devtools-test--result-text named-result)))
              (should (string-match-p "local  app/report  1 row " (devtools-test--result-header named-result))))
            ;; Separate sessions: the transaction is only in the default file.
            (should (equal (buffer-local-value 'devtools-sql--tx-status default) "transaction"))
            (should (equal (buffer-local-value 'devtools-sql--tx-status named) "idle"))
            (should-not (equal (buffer-local-value 'devtools-sql--session default)
                               (buffer-local-value 'devtools-sql--session named))))
        (dolist (buffer (list default named
                              (get-buffer "*SQL Result: local/app*")
                              (get-buffer "*SQL Result: local/app/report*")))
          (when (buffer-live-p buffer)
            (with-current-buffer buffer
              (set-buffer-modified-p nil)
              ;; The default file is left in a transaction: no question.
              (remove-hook 'kill-buffer-query-functions #'devtools-sql--confirm-kill t))
            (kill-buffer buffer)))
        (delete-directory devtools-sql-query-directory t)))))

;;; Descriptions and finding query files

(defun devtools-test--write (file text)
  (make-directory (file-name-directory file) t)
  (write-region text nil file nil 'silent))

(ert-deftest devtools-test-file-description ()
  (let ((file (make-temp-file "devtools-desc" nil ".sql")))
    (unwind-protect
        (progn
          (devtools-test--write file "--  Monthly revenue  \nselect 1;\n")
          (should (equal (devtools-sql--file-description file) "Monthly revenue"))
          (devtools-test--write file "---Cleanup\n")
          (should (equal (devtools-sql--file-description file) "Cleanup"))
          (devtools-test--write file "select 1; -- not a description\n")
          (should-not (devtools-sql--file-description file))
          (devtools-test--write file "--\nselect 1;\n")
          (should-not (devtools-sql--file-description file))
          (devtools-test--write file "")
          (should-not (devtools-sql--file-description file)))
      (delete-file file))))

(ert-deftest devtools-test-new-query-file-gets-description ()
  (devtools-test--with-profiles
    (let ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
          (conn (devtools-test--conn 'local "app")))
      (unwind-protect
          (let ((buffer (save-window-excursion (devtools-sql-query conn "report" "Monthly revenue"))))
            (with-current-buffer buffer
              (should (equal (buffer-string) "-- Monthly revenue\n\n"))
              (should (eobp))
              (kill-buffer))
            ;; An existing file keeps its first line.
            (setq buffer (save-window-excursion (devtools-sql-query conn "report" "Something else")))
            (with-current-buffer buffer
              (should (equal (buffer-string) "-- Monthly revenue\n\n"))
              (kill-buffer)))
        (delete-directory devtools-sql-query-directory t)))))

(ert-deftest devtools-test-find-query-file ()
  (devtools-test--with-profiles
    (let* ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
           (app (devtools-test--conn 'local "app"))
           (writer (devtools-test--conn 'prod "writer"))
           collection)
      (unwind-protect
          (progn
            (devtools-test--write (devtools-sql--query-file app 'local) "select 1;\n")
            (devtools-test--write (devtools-sql--query-file app 'local "cleanup")
                                  "-- Delete orphaned sessions older than 30 days\n")
            (devtools-test--write (devtools-sql--query-file app 'local "report") "select 2;\n")
            (devtools-test--write (devtools-sql--query-file writer 'prod "fix") "-- Fix totals\n")
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt candidates &rest _)
                         (setq collection (mapcar (lambda (c) (substring-no-properties (car c)))
                                                  candidates))
                         ;; Pick the file whose description mentions "orphaned".
                         (seq-find (lambda (c) (string-match-p "orphaned" c)) collection))))
              (let ((buffer (save-window-excursion (devtools-sql-find-file))))
                (should (equal collection
                               '("app          (default file)"
                                 "app/cleanup  Delete orphaned sessions older than 30 days"
                                 "app/report")))
                (with-current-buffer buffer
                  (should (string-suffix-p "/local/app/cleanup.sql" buffer-file-name))
                  (should devtools-sql-query-mode)
                  (should (equal devtools-sql-query-name "cleanup"))
                  (kill-buffer))))
            ;; Every environment, prefixed with its name.
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt candidates &rest _)
                         (setq collection (mapcar (lambda (c) (substring-no-properties (car c)))
                                                  candidates))
                         (car collection))))
              (kill-buffer (save-window-excursion (devtools-sql-find-file t)))
              (should (member "prod/writer/fix    Fix totals" collection))
              (should (member "local/app/report" collection))))
        (delete-directory devtools-sql-query-directory t)))))

(ert-deftest devtools-test-find-query-by-description ()
  (devtools-test--with-profiles
    (let* ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
           (app (devtools-test--conn 'local "app"))
           (writer (devtools-test--conn 'prod "writer"))
           collection)
      (unwind-protect
          (progn
            (devtools-test--write (devtools-sql--query-file app 'local)
                                  (concat "--# Orders of today\nselect * from orders;\n\n"
                                          "-- a plain comment\nselect 1;\n\n"
                                          "  --#   Unpaid invoices  \nselect * from invoices;\n"
                                          "--#\nselect 'no description';\n"))
            ;; A --# first line describes its query, not the file.
            (devtools-test--write (devtools-sql--query-file app 'local "report")
                                  "--# Monthly revenue\nselect 2;\n")
            (should-not (devtools-sql--file-description (devtools-sql--query-file app 'local "report")))
            (devtools-test--write (devtools-sql--query-file writer 'prod "fix")
                                  "-- Fix totals\n\n--# Recompute totals\nupdate orders set total = 0;\n")
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt candidates &rest _)
                         (setq collection (mapcar (lambda (c) (substring-no-properties (car c)))
                                                  candidates))
                         (seq-find (lambda (c) (string-match-p "Unpaid" c)) collection))))
              (let ((buffer (save-window-excursion (devtools-sql-find-query))))
                (should (equal collection
                               '("Orders of today  app:1"
                                 "Unpaid invoices  app:7"
                                 "Monthly revenue  app/report:1")))
                (with-current-buffer buffer
                  (should (string-suffix-p "/local/app.sql" buffer-file-name))
                  (should devtools-sql-query-mode)
                  (should (equal (buffer-substring (point) (line-end-position))
                                 "  --#   Unpaid invoices  "))
                  ;; Read from the buffer, unsaved changes included.
                  (goto-char (point-max))
                  (insert "\n--# Not saved yet\nselect 3;\n")
                  (should (equal (cdr (car (last (devtools-sql--marked-queries buffer-file-name))))
                                 "Not saved yet"))
                  (set-buffer-modified-p nil)
                  (kill-buffer))))
            ;; Every environment, prefixed with its name.
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt candidates &rest _)
                         (setq collection (mapcar (lambda (c) (substring-no-properties (car c)))
                                                  candidates))
                         (car collection))))
              (kill-buffer (save-window-excursion (devtools-sql-find-query t)))
              (should (member "Recompute totals  prod/writer/fix:3" collection))
              (should (member "Orders of today   local/app:1" collection))))
        (delete-directory devtools-sql-query-directory t)))
    (let ((devtools--current-profile 'empty))
      (should-error (devtools-sql-find-query) :type 'user-error))))

(ert-deftest devtools-test-find-query-file-without-datasources ()
  (devtools-test--with-profiles
    (let ((devtools--current-profile 'empty))
      (should-error (devtools-sql-find-file) :type 'user-error))))

(ert-deftest devtools-test-find-lists-default-files-not-created-yet ()
  (devtools-test--with-profiles
    (let ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
          collection)
      (unwind-protect
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt candidates &rest _)
                       (setq collection (mapcar (lambda (c) (substring-no-properties (car c)))
                                                candidates))
                       (seq-find (lambda (c) (string-prefix-p "prod/writer " c)) collection))))
            (let ((buffer (save-window-excursion (devtools-sql-find-file t))))
              (should (equal collection
                             '("local/app    (default file)"
                               "prod/app     (default file)"
                               "prod/writer  (default file)")))
              (with-current-buffer buffer
                (should (string-suffix-p "/prod/writer.sql" buffer-file-name))
                (should (equal (plist-get devtools-sql-connection :name) "writer"))
                (should (eq devtools-sql-profile 'prod))
                (kill-buffer))))
        (delete-directory devtools-sql-query-directory t)))))

(ert-deftest devtools-test-menu-commands-without-prefix ()
  (devtools-test--with-profiles
    (let ((devtools-sql-query-directory (make-temp-file "devtools-sql" t)))
      (unwind-protect
          (progn
            ;; The named file entry asks for a name, as C-c d p C-u q would.
            (cl-letf (((symbol-function 'devtools-sql--read-connection)
                       (lambda (&rest _) (devtools-test--conn 'local "app")))
                      ((symbol-function 'completing-read) (lambda (&rest _) "report"))
                      ((symbol-function 'read-string) (lambda (&rest _) "Monthly revenue")))
              (with-current-buffer (save-window-excursion (devtools-sql-query-named))
                (should (string-suffix-p "/local/app/report.sql" buffer-file-name))
                (should (equal (buffer-string) "-- Monthly revenue\n\n"))
                (kill-buffer)))
            ;; Finding everywhere lists other environments too.
            (let (collection)
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (_prompt candidates &rest _)
                           (setq collection (mapcar (lambda (c) (substring-no-properties (car c)))
                                                    candidates))
                           (car collection))))
                (kill-buffer (save-window-excursion (devtools-sql-find-file-everywhere))))
              (should (seq-find (lambda (c) (string-prefix-p "prod/writer" c)) collection))))
        (delete-directory devtools-sql-query-directory t)))))

(defun devtools-test--menu-command (prefix key)
  "Return the command of KEY in the transient PREFIX."
  (let ((suffix (transient-get-suffix prefix key)))
    ;; Older transients keep suffixes as [LEVEL CLASS PLIST].
    (plist-get (if (vectorp suffix) (aref suffix 2) (cdr suffix)) :command)))

(ert-deftest devtools-test-menu-entries ()
  ;; The top menu has the environment and one submenu per module.
  (should (eq (devtools-test--menu-command 'devtools-menu "e") 'devtools-switch-profile))
  (should (transient-get-suffix 'devtools-menu "-e"))
  (should (eq (devtools-test--menu-command 'devtools-menu "p") 'devtools-menu-postgres))
  (should (eq (devtools-test--menu-command 'devtools-menu "h") 'devtools-menu-http))
  (should (eq (devtools-test--menu-command 'devtools-menu "H") 'devtools-history))
  (pcase-dolist (`(,key . ,command) '(("p" . devtools-sql-connect)
                                      ("q" . devtools-sql-query)
                                      ("n" . devtools-sql-query-named)
                                      ("f" . devtools-sql-find-file)
                                      ("F" . devtools-sql-find-file-everywhere)
                                      ("s" . devtools-sql-find-query)
                                      ("S" . devtools-sql-find-query-everywhere)
                                      ("h" . devtools-sql-history)))
    (should (eq (devtools-test--menu-command 'devtools-menu-postgres key) command)))
  (pcase-dolist (`(,key . ,command) '(("q" . devtools-http-request)
                                      ("n" . devtools-http-request-named)
                                      ("f" . devtools-http-find-file)
                                      ("F" . devtools-http-find-file-everywhere)
                                      ("s" . devtools-http-find-request)
                                      ("S" . devtools-http-find-request-everywhere)
                                      ("h" . devtools-http-history)))
    (should (eq (devtools-test--menu-command 'devtools-menu-http key) command)))
  ;; HTTP has no REPL.
  (should-error (transient-get-suffix 'devtools-menu-http "p")))

(ert-deftest devtools-test-menu-old-keys-gone ()
  ;; The module commands are only in the submenus, with no aliases (F and
  ;; R are the functions file and reloading now).
  (dolist (key '("q" "n" "f" "s" "S" "r"))
    (should-error (transient-get-suffix 'devtools-menu key)))
  (dolist (command '(devtools-sql-connect devtools-sql-query devtools-sql-query-named
                     devtools-sql-find-file devtools-sql-find-file-everywhere
                     devtools-sql-find-query devtools-sql-find-query-everywhere
                     devtools-sql-history devtools-http-request devtools-http-request-named
                     devtools-http-find-file devtools-http-find-file-everywhere
                     devtools-http-find-request devtools-http-find-request-everywhere
                     devtools-http-history))
    (should-error (transient-get-suffix 'devtools-menu command))))

(ert-deftest devtools-test-menu-loads-on-its-own ()
  ;; devtools-menu.el requires every command it binds.
  (let ((default-directory (file-name-directory (locate-library "devtools-menu"))))
    (should (zerop (call-process
                    (expand-file-name invocation-name invocation-directory) nil nil nil
                    "-Q" "--batch" "-L" "."
                    "--eval" (format "(setq load-path (append load-path '%S))" load-path)
                    "--eval" "(require 'devtools-menu)"
                    "--eval"
                    (format "(dolist (command '%S) (unless (fboundp command) (error \"Unbound: %%s\" command)))"
                            '(devtools-switch-profile devtools-menu-postgres devtools-menu-http
                              devtools-history devtools-sql-connect devtools-sql-query
                              devtools-sql-query-named devtools-sql-find-file
                              devtools-sql-find-file-everywhere devtools-sql-find-query
                              devtools-sql-find-query-everywhere devtools-sql-history
                              devtools-http-request devtools-http-request-named
                              devtools-http-find-file devtools-http-find-file-everywhere
                              devtools-http-find-request devtools-http-find-request-everywhere
                              devtools-http-history devtools-find-open-environment
                              devtools-find-open-module devtools-find-open-query-files
                              devtools-find-open-request-files devtools-find-open-previous)))))))

;;; Commands follow the current buffer

(ert-deftest devtools-test-command-profile ()
  (devtools-test--with-profiles
    ;; The current environment is local; buffers of prod say prod.
    (should (eq (devtools-sql-command-profile) 'local))
    (with-temp-buffer
      (devtools-sql--mark-buffer (devtools-test--conn 'prod "writer") 'prod)
      (should (eq (devtools-sql-command-profile) 'prod)))
    (with-temp-buffer
      (setq-local devtools-sql-result--info
                  (list :profile 'prod :connection (devtools-test--conn 'prod "app")))
      (should (eq (devtools-sql-command-profile) 'prod)))
    ;; A buffer of an environment no longer in the profiles does not count.
    (with-temp-buffer
      (devtools-sql--mark-buffer '(:name "x") 'gone)
      (should (eq (devtools-sql-command-profile) 'local)))))

(ert-deftest devtools-test-read-connection-defaults-to-buffer ()
  (devtools-test--with-profiles
    (let (asked)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt _collection &rest args)
                   (setq asked (list prompt (nth 4 args)))
                   (nth 4 args))))
        (with-temp-buffer
          (devtools-sql--mark-buffer (devtools-test--conn 'prod "writer") 'prod)
          (should (equal (plist-get (devtools-sql--read-connection) :name) "writer"))
          (should (equal asked '("Datasource [prod] (default writer): " "writer")))
          ;; Another environment than the buffer's: no default.
          (setq devtools-profiles
                (append devtools-profiles
                        '((other :postgres ((:name "a") (:name "b"))))))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (prompt &rest args) (setq asked (list prompt (nth 5 args))) "b")))
            (should (equal (plist-get (devtools-sql--read-connection 'other) :name) "b"))
            (should (equal asked '("Datasource [other]: " nil)))))))))

(ert-deftest devtools-test-commands-follow-buffer ()
  (devtools-test--with-profiles
    (let ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
          collection)
      (unwind-protect
          (with-temp-buffer
            (devtools-sql--mark-buffer (devtools-test--conn 'prod "writer") 'prod)
            ;; Finding looks in prod, though the current environment is local.
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt candidates &rest _)
                         (setq collection (mapcar (lambda (c) (substring-no-properties (car c)))
                                                  candidates))
                         (car collection))))
              (kill-buffer (save-window-excursion (devtools-sql-find-file))))
            (should (equal collection '("app     (default file)" "writer  (default file)")))
            ;; A named file goes to prod/writer, the buffer's datasource.
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (prompt collection &rest args)
                         (if (string-prefix-p "Datasource" prompt) (nth 4 args) "fix")))
                      ((symbol-function 'read-string) (lambda (&rest _) "")))
              (with-current-buffer (save-window-excursion (devtools-sql-query-named))
                (should (string-suffix-p "/prod/writer/fix.sql" buffer-file-name))
                (should (eq devtools-sql-profile 'prod))
                (kill-buffer))))
        (delete-directory devtools-sql-query-directory t)))))

;;; The menu's one-shot environment option

(defun devtools-test--press (keys)
  "Press KEYS in the active transient menu, running each command found."
  (setq unread-command-events (listify-key-sequence (kbd keys)))
  (let (sequence)
    (while unread-command-events
      (setq sequence (vconcat sequence (vector (read-event))))
      (let ((command (lookup-key transient--transient-map sequence)))
        (when (and command (not (keymapp command)))
          (setq last-command-event (aref sequence (1- (length sequence)))
                sequence nil)
          (let ((this-command command))
            (run-hooks 'pre-command-hook)
            (command-execute command)
            (run-hooks 'post-command-hook)))))))

(ert-deftest devtools-test-menu-environment-option ()
  (devtools-test--with-profiles
    (let ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
          prompts)
      (unwind-protect
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (prompt collection &rest _)
                       (push prompt prompts)
                       (if (string-prefix-p "Query file" prompt)
                           (car (car collection))
                         "prod"))))
            (save-window-excursion
              (call-interactively #'devtools-menu)
              (devtools-test--press "-e")
              (devtools-test--press "p")
              ;; The submenu says which environment applies.
              (should (eq (oref transient--prefix command) 'devtools-menu-postgres))
              (let ((title (devtools-menu--submenu-title "Postgres")))
                (should (string-match-p " prod " title))
                (should (string-match-p "for this command" title)))
              (devtools-test--press "f"))
            (should (member "Query file [prod]: " prompts))
            ;; The current environment did not change.
            (should (eq (devtools-current-profile) 'local))
            ;; Next time, the option is unset again.
            (setq prompts nil)
            (save-window-excursion
              (call-interactively #'devtools-menu)
              (devtools-test--press "p")
              (let ((title (devtools-menu--submenu-title "Postgres")))
                (should (string-match-p " local " title))
                (should-not (string-match-p "for this command" title)))
              (devtools-test--press "f"))
            (should (member "Query file [local]: " prompts)))
        (dolist (buffer (buffer-list))
          (when (and (buffer-file-name buffer)
                     (string-prefix-p devtools-sql-query-directory (buffer-file-name buffer)))
            (kill-buffer buffer)))
        (delete-directory devtools-sql-query-directory t)))))

(ert-deftest devtools-test-menu-environment-into-http ()
  ;; -e set in the top menu reaches the HTTP submenu's commands too.
  (devtools-test--with-profiles
    (setq devtools-profiles
          (append devtools-profiles '((staging :http ((:name "api" :base-url "http://x"))))))
    (let (used)
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "staging"))
                ((symbol-function 'devtools-http-request)
                 (lambda () (interactive) (setq used (devtools-http-command-profile)))))
        (save-window-excursion
          (call-interactively #'devtools-menu)
          (devtools-test--press "-e")
          (devtools-test--press "h")
          (should (eq (oref transient--prefix command) 'devtools-menu-http))
          (devtools-test--press "q")))
      (should (eq used 'staging)))))

(ert-deftest devtools-test-menu-environment-into-http-find ()
  ;; -e reaches the HTTP submenu's find commands, not the current environment.
  (devtools-test--with-profiles
    (setq devtools-profiles
          (append devtools-profiles
                  '((staging :http ((:name "api" :base-url "http://127.0.0.1:8088")))
                    (other :http ((:name "api" :base-url "http://127.0.0.1:8088"))))))
    (let ((devtools--current-profile 'other)
          (devtools-http-request-directory (file-name-as-directory
                                            (make-temp-file "devtools-http" t)))
          prompts)
      (unwind-protect
          (progn
            (make-directory (expand-file-name "staging" devtools-http-request-directory))
            (write-region "## Status\nGET /status/200\n#!\n" nil
                          (expand-file-name "staging/api.http" devtools-http-request-directory)
                          nil 'silent)
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (prompt collection &rest _)
                         (push prompt prompts)
                         (if (string-prefix-p "Request" prompt)
                             (car (car collection))
                           "staging"))))
              (dolist (key '("f" "s"))
                (save-window-excursion
                  (call-interactively #'devtools-menu)
                  (devtools-test--press "-e")
                  (devtools-test--press "h")
                  (devtools-test--press key)
                  (should (eq devtools-http-profile 'staging)))))
            (should (member "Request file [staging]: " prompts))
            (should (member "Request [staging]: " prompts))
            (should (eq (devtools-current-profile) 'other)))
        (dolist (buffer (buffer-list))
          (when (and (buffer-file-name buffer)
                     (string-prefix-p (file-truename devtools-http-request-directory)
                                      (file-truename (buffer-file-name buffer))))
            (kill-buffer buffer)))
        (delete-directory devtools-http-request-directory t)))))

(ert-deftest devtools-test-menu-prefix-argument-in-submenu ()
  ;; C-c d p C-u q is the same as C-c d p n: the prefix argument reaches q.
  (devtools-test--with-profiles
    (let ((devtools-sql-query-directory (make-temp-file "devtools-sql" t)))
      (unwind-protect
          (cl-letf (((symbol-function 'devtools-sql--read-connection)
                     (lambda (&rest _) (devtools-test--conn 'local "app")))
                    ((symbol-function 'completing-read) (lambda (&rest _) "report"))
                    ((symbol-function 'read-string) (lambda (&rest _) "Monthly revenue")))
            ;; Unlike the command loop, `devtools-test--press' does not
            ;; reset the prefix argument: bound here, the C-u cannot reach
            ;; the tests that run after this one.
            (let (prefix-arg current-prefix-arg)
              (save-window-excursion
                (call-interactively #'devtools-menu)
                (devtools-test--press "p")
                (devtools-test--press "C-u q")
                (should (string-suffix-p "/local/app/report.sql" buffer-file-name)))))
        (dolist (buffer (buffer-list))
          (when (and (buffer-file-name buffer)
                     (string-prefix-p devtools-sql-query-directory (buffer-file-name buffer)))
            (kill-buffer buffer)))
        (delete-directory devtools-sql-query-directory t)))))

(ert-deftest devtools-test-menu-chosen-environment ()
  (devtools-test--with-profiles
    (cl-letf (((symbol-function 'transient-args)
               (lambda (_prefix) '("--environment=prod"))))
      ;; Only for commands run from the menu.
      (should-not (devtools-menu--chosen-environment))
      (let ((transient-current-command 'devtools-menu))
        (should (eq (devtools-menu--chosen-environment) 'prod))
        ;; It wins over the buffer's environment.
        (with-temp-buffer
          (devtools-sql--mark-buffer (devtools-test--conn 'local "app") 'local)
          (should (eq (devtools-sql-command-profile) 'prod))))
      (cl-letf (((symbol-function 'transient-args)
                 (lambda (_prefix) '("--environment=gone"))))
        (let ((transient-current-command 'devtools-menu))
          (should-not (devtools-menu--chosen-environment)))))
    ;; In a submenu, the -e carried from the top menu.
    (dolist (submenu '(devtools-menu-postgres devtools-menu-http))
      (let ((transient-current-command submenu)
            (transient-current-prefix (make-instance 'transient-prefix :command submenu
                                                     :scope 'prod)))
        (should (eq (devtools-menu--chosen-environment) 'prod))
        (with-temp-buffer
          (devtools-sql--mark-buffer (devtools-test--conn 'local "app") 'local)
          (should (eq (devtools-sql-command-profile) 'prod)))
        (oset transient-current-prefix scope nil)
        (should-not (devtools-menu--chosen-environment))
        (oset transient-current-prefix scope 'gone)
        (should-not (devtools-menu--chosen-environment))))
    ;; The label says which environment applies when it is not set.
    (should (string-match-p "(default local)" (devtools-menu--environment-description)))
    (with-temp-buffer
      (devtools-sql--mark-buffer (devtools-test--conn 'prod "writer") 'prod)
      (should (string-match-p "(default prod)" (devtools-menu--environment-description))))))

;;; Running again from the result buffer

(ert-deftest devtools-test-read-only-query-p ()
  (dolist (sql '("select 1"
                 "SELECT * FROM orders WHERE note = 'delete me'; show search_path"
                 "with t as (select 1) select * from t"
                 "explain select * from orders"
                 "values (1), (2)"
                 "table orders"
                 "-- update orders set x = 1\nselect 1"
                 "/* drop table orders */ select \"update\" from t"
                 "select $$ insert into x $$, $tag$ delete $tag$"
                 "select 'it''s; update orders' as s"))
    (should (devtools-sql-read-only-query-p sql)))
  (dolist (sql '("update orders set status = 'x'"
                 "select 1; delete from orders"
                 "with gone as (delete from orders returning *) select * from gone"
                 "select * into backup from orders"
                 "explain analyze delete from orders"
                 "select * from orders for update"
                 "insert into orders values (1)"
                 "set search_path = x"
                 "begin"
                 ""
                 "-- only a comment"))
    (should-not (devtools-sql-read-only-query-p sql))))

(defmacro devtools-test--with-rerun (sql &rest body)
  "Run BODY in a result buffer for SQL whose re-run sets `ran'."
  (declare (indent 1))
  `(let ((ran nil)
         (devtools-profiles '((local))))
     (with-temp-buffer
       (setq devtools-sql-result--info (list :sql ,sql)
             devtools-sql-result--rerun-function (lambda () (setq ran t)))
       ,@body)))

(ert-deftest devtools-test-rerun-setting ()
  (let ((devtools-sql-result-allow-rerun 'reads))
    (devtools-test--with-rerun "select 1"
      (devtools-sql-result-rerun)
      (should ran))
    (devtools-test--with-rerun "update orders set status = status"
      (should-error (devtools-sql-result-rerun) :type 'user-error)
      (should-not ran)))
  (let ((devtools-sql-result-allow-rerun 'all))
    (devtools-test--with-rerun "update orders set status = status"
      (devtools-sql-result-rerun)
      (should ran)))
  (let ((devtools-sql-result-allow-rerun nil))
    (devtools-test--with-rerun "select 1"
      (should-error (devtools-sql-result-rerun) :type 'user-error)
      (should-not ran))))

(ert-deftest devtools-test-result-table-below-other-text ()
  ;; The table code finds the table wherever it starts.
  (devtools-test--with-result
      (devtools-test--response
       (devtools-test--table '("id" "customer") '(("1" "acme") ("2" "globex"))))
    (let ((inhibit-read-only t))
      (goto-char (point-min))
      (insert "select id, customer from orders\n\n"))
    (devtools-sql-result-mode 1)
    (should (equal devtools-sql-result--table-size '(2 . 2)))
    (let ((kill-ring nil)
          (devtools-sql-result-copy-header t)
          (devtools-sql-result-copy-delimiter "\t"))
      (search-forward "acme")
      (devtools-sql-result-mark-whole-column)
      (devtools-sql-result-copy)
      (should (equal (car kill-ring) "customer\nacme\nglobex")))))

;;; The query in the result buffer

(defmacro devtools-test--with-query-result (sql location &rest body)
  "Show a two-row result of SQL, run from LOCATION, and run BODY there."
  (declare (indent 2))
  `(let ((devtools-profiles '((local)))
         (devtools-sql-result-query-expanded nil)
         (buffer (save-window-excursion
                   (devtools-sql-result-start '(:name "app") 'local #'ignore ,sql nil ,location))))
     (unwind-protect
         (progn
           (devtools-sql-result-show
            buffer (devtools-test--response
                    (devtools-test--table '("id" "customer") '(("1" "acme") ("2" "globex"))))
            0.1)
           (with-current-buffer buffer ,@body))
       (kill-buffer buffer))))

(defun devtools-test--query-text ()
  "The text of the query line(s) at the top of the result buffer."
  (buffer-substring-no-properties
   (point-min) (next-single-property-change (point-min) 'devtools-sql-result-query nil (point-max))))

(ert-deftest devtools-test-result-query-collapsed-and-expanded ()
  (devtools-test--with-query-result
      "select id, customer\nfrom orders\norder by id" '(:file "/q/local/app/report.sql" :line 12)
    ;; Under it, the tables it uses (see devtools-sql-parse.el).
    (should (equal (devtools-test--query-text)
                   "▸ select id, customer…   report.sql:12\n  tables: orders\n"))
    ;; Point starts on the first row, so the table keys work at once.
    (should (equal (devtools-sql-result--cell) '(2 . 1)))
    (devtools-sql-result-mark-whole-column)
    (devtools-sql-result-toggle-query)
    (should (equal (devtools-test--query-text)
                   "▾ report.sql:12\n  select id, customer\n  from orders\n  order by id\n  tables: orders\n"))
    ;; The table and its marks are untouched.
    (should (equal (devtools-test--body) "| id | customer |\n|----+----------|\n|  1 | acme     |\n|  2 | globex   |\n"))
    (should (equal devtools-sql-result--table-size '(2 . 2)))
    (let ((kill-ring nil) (devtools-sql-result-copy-header nil))
      (devtools-sql-result-copy)
      (should (equal (car kill-ring) "1\n2")))
    (devtools-sql-result-toggle-query)
    (should (string-prefix-p "▸ select id, customer…" (devtools-test--query-text)))))

(ert-deftest devtools-test-result-query-long-line-and-no-location ()
  (devtools-test--with-query-result (concat "select " (make-string 100 ?x)) nil
    (should (equal (devtools-test--query-text)
                   (concat "▸ select " (make-string 65 ?x) "…\n")))
    (should-error (devtools-sql-result-visit-query) :type 'user-error)))

(ert-deftest devtools-test-result-query-keys ()
  (devtools-test--with-query-result "select 1" nil
    ;; Org's font-lock, which runs once the buffer shows, keeps RET working.
    (font-lock-ensure)
    (goto-char (point-min))
    (should (eq (key-binding (kbd "RET")) #'devtools-sql-result-visit-query))
    (devtools-sql-result-toggle-query)
    (font-lock-ensure)
    (goto-char (point-min))
    (forward-line 1)
    (should (eq (key-binding (kbd "RET")) #'devtools-sql-result-visit-query))
    (devtools-sql-result--goto-first-row)
    (should-not (eq (key-binding (kbd "RET")) #'devtools-sql-result-visit-query))
    (should (eq (key-binding (kbd "TAB")) #'devtools-sql-result-toggle-query))
    (should (eq (key-binding [tab]) #'devtools-sql-result-toggle-query))))

(ert-deftest devtools-test-result-query-stays-expanded ()
  (devtools-test--with-query-result "select 1" nil
    (devtools-sql-result-toggle-query)
    ;; The next run in the same buffer keeps it expanded.
    (devtools-sql-result-start '(:name "app") 'local #'ignore "select 2")
    (should (string-prefix-p "▾ query\n  select 2" (devtools-test--query-text)))))

(ert-deftest devtools-test-result-visit-query ()
  (let ((file (make-temp-file "devtools-query" nil ".sql" "-- report\n\nselect 1;\n\nselect id\nfrom orders;\n")))
    (unwind-protect
        (let* ((source (find-file-noselect file))
               (marker (with-current-buffer source
                         (goto-char (point-min)) (search-forward "select id")
                         (copy-marker (match-beginning 0)))))
          (devtools-test--with-query-result "select id\nfrom orders" (list :file file :line 5 :marker marker)
            ;; Lines added above the query since: the marker follows.
            (with-current-buffer source
              (goto-char (point-min)) (insert "-- new line\n"))
            (save-window-excursion
              (devtools-sql-result-visit-query)
              (should (eq (current-buffer) source))
              (should (looking-at "select id"))
              (should (= (line-number-at-pos) 6)))
            ;; The file closed: its recorded line.
            (with-current-buffer source (set-buffer-modified-p nil))
            (kill-buffer source)
            (save-window-excursion
              (devtools-sql-result-visit-query)
              (should (equal buffer-file-name file))
              (should (= (line-number-at-pos) 5))
              (kill-buffer))))
      (delete-file file))))

(ert-deftest devtools-test-postgres-result-records-location ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (insert "-- first\n\nselect 1;\n\nselect id,\n       customer\nfrom orders;\n")
    (goto-char (point-min))
    (search-forward "customer")
    (save-window-excursion (call-interactively #'devtools-sql-run))
    (let ((result (get-buffer "*SQL Result: local/app*")))
      (should (eq (devtools-test--wait-for-result result) 'done))
      (with-current-buffer result
        (should (string-match-p "\\`▸ select id,…   app.sql:5\n" (devtools-test--query-text)))
        (font-lock-ensure)
        (save-window-excursion
          (goto-char (point-min))
          (call-interactively (key-binding (kbd "RET")))
          (should (equal (buffer-name) "app.sql"))
          (should (looking-at "select id,")))))))

(ert-deftest devtools-test-result-colors-survive-font-lock ()
  ;; Org's font-lock removes `face' text properties; `font-lock-face' stays.
  (let ((devtools-profiles '((local)))
        (buffer (save-window-excursion
                  (devtools-sql-result-start '(:name "app") 'local #'ignore "select nope"))))
    (unwind-protect
        (with-current-buffer buffer
          (font-lock-ensure)
          (goto-char (point-min))
          (search-forward "Running")
          (should (eq (get-text-property (1- (point)) 'font-lock-face) 'shadow))
          (devtools-sql-result-show-error buffer '(:code -32001 :message "boom") 0.1)
          (font-lock-ensure)
          (goto-char (point-min))
          (search-forward "ERROR")
          (should (eq (get-text-property (1- (point)) 'font-lock-face) 'error)))
      (kill-buffer buffer))))

;;; Export

(require 'devtools-sql-export)

(defun devtools-test--file-text (file)
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(defmacro devtools-test--with-export-file (var &rest body)
  "Bind VAR to the name of a file that does not exist yet and run BODY."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "devtools-export" t))
          (,var (expand-file-name "out" dir)))
     (unwind-protect (progn ,@body)
       (delete-directory dir t))))

(ert-deftest devtools-test-export-csv ()
  (should (equal (devtools-sql-export--csv
                  (devtools-test--table '("id" "note, text")
                                        '(("1" nil) ("2" "") ("3" "a,\"b\"\nc|d")))
                  nil)
                 (concat "id,\"note, text\"\n"
                         "1,\n"
                         "2,\"\"\n"
                         "3,\"a,\"\"b\"\"\nc|d\"\n"))))

(ert-deftest devtools-test-export-inserts ()
  (let ((set (list :columns [(:name "id" :type "int4") (:name "order" :type "text")
                             (:name "Paid" :type "bool") (:name "total" :type "numeric")]
                   :rows [["1" "it's" "t" "NaN"] ["2" nil "f" "-1.5e3"]])))
    (should (equal (devtools-sql-export--inserts set "public.orders")
                   (concat "INSERT INTO public.orders (id, \"order\", \"Paid\", total) VALUES (1, 'it''s', TRUE, 'NaN');\n"
                           "INSERT INTO public.orders (id, \"order\", \"Paid\", total) VALUES (2, NULL, FALSE, -1.5e3);\n")))))

(ert-deftest devtools-test-export-query-table ()
  (should (equal (devtools-sql-export--query-table "select * from orders where id = 1") "orders"))
  (should (equal (devtools-sql-export--query-table "SELECT 1\nFROM\n  sales.\"Big Orders\" o")
                 "sales.\"Big Orders\""))
  ;; A FROM in a comment, a function call or a subquery comes after the main one.
  (should (equal (devtools-sql-export--query-table
                  "-- revenue from customers\nselect extract(year from created_at), (select 1 from x)\nfrom orders")
                 "orders"))
  (should (equal (devtools-sql-export--query-table "select * from (select * from orders) t") "orders"))
  (should-not (devtools-sql-export--query-table "update orders set status = 'x'")))

(ert-deftest devtools-test-export-result ()
  (devtools-test--with-export-file file
    (devtools-test--with-result
        (devtools-test--response (devtools-test--table '("id" "note") '(("1" "a|b") ("2" nil))))
      (should (equal (devtools-sql-export--result-description nil) "all 2 rows"))
      (should (equal (devtools-sql-export--result-description t) "all 2 rows"))
      (devtools-sql-export-result (list "csv" file nil))
      ;; The values as the server sent them, not as the table shows them.
      (should (equal (devtools-test--file-text file) "id,note\n1,a|b\n2,\n"))
      (devtools-sql-export-result (list "sql" file "t"))
      (should (equal (devtools-test--file-text file)
                     (concat "INSERT INTO t (id, note) VALUES ('1', 'a|b');\n"
                             "INSERT INTO t (id, note) VALUES ('2', NULL);\n"))))))

(ert-deftest devtools-test-export-last-result-with-rows ()
  ;; The buffer ends with COMMIT; the rows exported are the SELECT's.
  (devtools-test--with-export-file file
    (devtools-test--with-result
        (devtools-test--response (list :totalRows 0 :command "BEGIN")
                                 (devtools-test--table '("n") '(("1") ("2")))
                                 (list :totalRows 0 :command "COMMIT"))
      (should (string-suffix-p "3/3  COMMIT\n" (devtools-test--body)))
      (devtools-sql-export-result (list "csv" file nil))
      (should (equal (devtools-test--file-text file) "n\n1\n2\n")))))

(ert-deftest devtools-test-export-truncated-result ()
  (devtools-test--with-export-file file
    (devtools-test--with-result
        (devtools-test--response (devtools-test--table '("n") '(("1") ("2")) 3))
      ;; Getting all rows needs a run again, which a write may not do.
      (setq devtools-sql-result--info
            (plist-put devtools-sql-result--info :sql "delete from orders returning id"))
      (let ((devtools-sql-result-allow-rerun 'reads))
        (should-error (devtools-sql-export-result (list "csv" file nil)) :type 'user-error))
      (let ((devtools-sql-result-allow-rerun nil))
        (setq devtools-sql-result--info (plist-put devtools-sql-result--info :sql "select 1"))
        (should-error (devtools-sql-export-result (list "csv" file nil)) :type 'user-error))
      (should-not (file-exists-p file))
      ;; The prompts say which rows are exported.
      (let ((devtools-sql-result-allow-rerun 'all)
            (devtools-sql-export--last-format nil)
            prompts)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (prompt &rest _) (push prompt prompts) (user-error "Stop"))))
          (should-error (call-interactively #'devtools-sql-export-result) :type 'user-error)
          (let ((current-prefix-arg '(4)))
            (should-error (call-interactively #'devtools-sql-export-result) :type 'user-error)))
        (should (equal (reverse prompts)
                       '("Export all 3 rows (runs the query again) as (default csv): "
                         "Export only the 2 fetched of 3 rows as (default csv): "))))
      ;; With a prefix argument, the rows already fetched.
      (devtools-sql-export-result (list "csv" file nil) t)
      (should (equal (devtools-test--file-text file) "n\n1\n2\n")))))

(ert-deftest devtools-test-export-nothing-to-export ()
  (devtools-test--with-result (devtools-test--response (list :totalRows 0 :command "UPDATE 3"))
    (should-error (devtools-sql-export-result (list "csv" "/nonexistent/x" nil)) :type 'user-error))
  (let ((buffer (save-window-excursion
                  (devtools-sql-result-start '(:name "app") 'local #'ignore "select 1"))))
    (unwind-protect
        (with-current-buffer buffer
          (should-error (devtools-sql-export-result (list "csv" "/nonexistent/x" nil))
                        :type 'user-error))
      (kill-buffer buffer))))

(ert-deftest devtools-test-export-query-prompt ()
  ;; The prompt says where the query runs, which the prefix argument swaps.
  (with-temp-buffer
    (insert "select 1\n")
    (goto-char (point-min))
    (setq-local devtools-sql-connection '(:name "app")
                devtools-sql-profile 'local)
    (let ((devtools-sql-query-files-use-session t)
          (devtools-sql-export--last-format nil)
          prompts)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt &rest _) (push prompt prompts) (user-error "Stop"))))
        (should-error (call-interactively #'devtools-sql-export-query) :type 'user-error)
        (let ((current-prefix-arg '(4)))
          (should-error (call-interactively #'devtools-sql-export-query) :type 'user-error)))
      (should (equal (reverse prompts)
                     '("Export all rows (on the session) as (default csv): "
                       "Export all rows (on the pool) as (default csv): "))))))

(ert-deftest devtools-test-export-keys ()
  (with-temp-buffer
    (devtools-sql-query-mode 1)
    (should (eq (key-binding (kbd "C-c C-e")) #'devtools-sql-export-query)))
  (devtools-test--with-result (devtools-test--response (devtools-test--table '("n") '(("1"))))
    (should (eq (key-binding "e") #'devtools-sql-export-result))))

(defun devtools-test--wait-for-file (file)
  "Wait up to 10s for FILE to exist."
  (let ((deadline (+ (float-time) 10)))
    (while (and (not (file-exists-p file)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (file-exists-p file)))

(ert-deftest devtools-test-postgres-export-query ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-export-file file
    (devtools-test--with-query-file
      (let ((devtools-sql-result-max-rows 2))
        (insert "select id, customer from orders order by id\n\nselect 1\n")
        (devtools-sql-export-query (point-min) 45 (list "csv" file nil))
        (should (devtools-test--wait-for-file file))
        ;; Every row, past `devtools-sql-result-max-rows'; no result buffer.
        (should (equal (devtools-test--file-text file)
                       "id,customer\n1,acme\n2,globex\n3,initech\n"))
        (should-not (get-buffer "*SQL Result: local/app*"))))))

(ert-deftest devtools-test-postgres-export-truncated-result ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-export-file file
    (devtools-test--with-query-file
      (let* ((devtools-sql-result-max-rows 2)
             (devtools-sql-result-allow-rerun 'reads)
             (result (devtools-test--run "select customer from orders order by id limit 3")))
        (with-current-buffer result
          (should (string-match-p "first 2 rows, more to fetch" (devtools-sql-result--header-line)))
          ;; Runs again for all rows, which the query's LIMIT still bounds.
          (devtools-sql-export-result (list "csv" file nil))
          (should (devtools-test--wait-for-file file))
          (should (equal (devtools-test--file-text file) "customer\nacme\nglobex\ninitech\n")))))))

;;; History

(defmacro devtools-test--with-history (&rest body)
  "Run BODY with an empty history in a file of its own, recording runs."
  (declare (indent 0))
  `(let* ((devtools-sql-history-file (make-temp-file "devtools-history" nil ".eld"))
          (devtools-sql-history--entries nil)
          (devtools-sql-history--loaded nil)
          (devtools-sql-history--file-count 0)
          (devtools-sql-run-functions '(devtools-sql-history-add)))
     (unwind-protect (progn ,@body)
       (delete-file devtools-sql-history-file)
       (when-let* ((buffer (get-buffer "*SQL History*"))) (kill-buffer buffer)))))

(defun devtools-test--wait-for (predicate)
  "Wait up to 10s for PREDICATE to return non-nil."
  (let ((deadline (+ (float-time) 10)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.05))))

(defun devtools-test--entry (sql &rest props)
  "A history entry for SQL on local/app, with PROPS."
  (append props (list :time 1764400000.0 :profile 'local :connection "app" :sql sql
                      :target 'pool :elapsed 0.25 :rows 3 :commands '("SELECT 3"))))

(ert-deftest devtools-test-history-description ()
  ;; A query's --# line is its description, in its location and its entry.
  (with-temp-buffer
    (setq buffer-file-name (expand-file-name "devtools-description.sql" temporary-file-directory))
    (insert "--# Unpaid invoices\nselect 1\n--!\n\nselect 2;\n\n--#\nselect 3;\n")
    (let ((location (devtools-sql--query-location (point-min) 31 "select 1")))
      (should (equal (plist-get location :description) "Unpaid invoices"))
      (should (equal (plist-get (devtools-sql-run-entry '(:name "app") 'local nil location
                                                        "select 1" 'pool (float-time))
                                :description)
                     "Unpaid invoices")))
    (should-not (plist-member (devtools-sql--query-location 33 42) :description))
    ;; An empty --# line describes nothing.
    (should-not (plist-member (devtools-sql--query-location 44 (point-max)) :description))
    (should-not (plist-member (devtools-sql-run-entry '(:name "app") 'local nil nil "select 1" 'pool
                                                      (float-time))
                              :description))
    (set-buffer-modified-p nil)))

(ert-deftest devtools-test-history-file ()
  (devtools-test--with-history
    (let ((devtools-sql-history-size 3))
      (devtools-sql-history-add (devtools-test--entry "select 1\nfrom \"x\""))
      ;; Saved on one line, readable by the user only, read back whole.
      (with-temp-buffer
        (insert-file-contents devtools-sql-history-file)
        (should (= (count-lines (point-min) (point-max)) 1)))
      (should (= (file-modes devtools-sql-history-file) #o600))
      (should (equal (devtools-sql-history--read-file)
                     (list (devtools-test--entry "select 1\nfrom \"x\""))))
      ;; Only the newest are kept; the file is trimmed now and then.
      (dotimes (i 13)
        (devtools-sql-history-add (devtools-test--entry (format "select %d" i))))
      (should (equal (mapcar (lambda (e) (plist-get e :sql)) devtools-sql-history--entries)
                     '("select 12" "select 11" "select 10")))
      (should (= (length (devtools-sql-history--read-file)) 3))
      ;; A line cut off, as by a crash, is skipped; the next entry still
      ;; starts on a line of its own.
      (write-region "(:sql \"broken" nil devtools-sql-history-file 'append 'silent)
      (devtools-sql-history-add (devtools-test--entry "select 'after'"))
      (should (equal (mapcar (lambda (e) (plist-get e :sql)) (devtools-sql-history--read-file))
                     '("select 'after'" "select 12" "select 11" "select 10")))
      ;; Another Emacs reads the same history.
      (let ((devtools-sql-history--loaded nil))
        (devtools-sql-history--load)
        (should (equal (plist-get (car devtools-sql-history--entries) :sql) "select 'after'")))))
  (devtools-test--with-history
    (let ((devtools-sql-history-size 0))
      (devtools-sql-history-add (devtools-test--entry "select 1"))
      (should-not (devtools-sql-history--read-file)))))

(ert-deftest devtools-test-history-records-exports ()
  (devtools-test--with-history
    (devtools-test--with-export-file file
      (devtools-test--with-result
          (devtools-test--response (devtools-test--table '("n") '(("1") ("2")) 5))
        (devtools-sql-export-result (list "csv" file nil) t)))
    (let ((entry (car devtools-sql-history--entries)))
      (should (equal (plist-get entry :sql) "select 1"))
      (should (eq (plist-get entry :profile) 'local))
      (should (equal (plist-get entry :connection) "app"))
      ;; Nothing ran: the fetched rows were written.
      (should-not (plist-get entry :target))
      (should (eql (plist-get entry :rows) 2))
      (should (equal (plist-get (plist-get entry :export) :format) "csv")))))

(ert-deftest devtools-test-history-buffer ()
  (devtools-test--with-history
    (let ((devtools-profiles '((local) (prod :production t))))
      (devtools-sql-history-add (devtools-test--entry "select id\n  from orders"))
      (devtools-sql-history-add (devtools-test--entry "delete from orders" :profile 'prod
                                                      :error "permission denied"))
      ;; Described: its --# line has a column of its own.
      (devtools-sql-history-add (devtools-test--entry "--# Users report\nselect * from users"
                                                      :name "report" :description "Users report"
                                                      :export '(:format "sql" :file "/tmp/u.sql")))
      (save-window-excursion (devtools-sql-history))
      (with-current-buffer "*SQL History*"
        (let ((rows (lambda ()
                      (mapcar (lambda (row) (append (cadr row) nil)) tabulated-list-entries))))
          (should (equal (mapcar (lambda (row) (list (nth 1 row) (substring-no-properties (nth 4 row))
                                                     (nth 5 row) (nth 6 row)))
                                 (funcall rows))
                         '(("local/app/report" "→ sql" "Users report" "select * from users")
                           ("prod/app" "error" "" "delete from orders")
                           ("local/app" "SELECT 3" "" "select id from orders"))))
          (should (eq (get-text-property 0 'face (nth 1 (nth 1 (funcall rows))))
                      'devtools-production))
          (devtools-sql-history-filter-text "ORDERS")
          (should (= (length (funcall rows)) 2))
          (devtools-sql-history-filter-environment "local")
          (should (= (length (funcall rows)) 1))
          (should (equal mode-line-process " [text \"ORDERS\", local]"))
          (devtools-sql-history-clear-filters)
          (devtools-sql-history-filter-exports)
          (should (equal (nth 6 (car (funcall rows))) "select * from users"))
          (devtools-sql-history-clear-filters)
          ;; Delete the entry at point, from the file too, once confirmed.
          (goto-char (point-min))
          (search-forward "prod/app")
          (let (prompt)
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (p) (setq prompt p) nil)))
              (should-error (devtools-sql-history-delete (tabulated-list-get-id)) :type 'user-error))
            (should (equal prompt "Delete the entry of prod/app, delete from orders? ")))
          (should (= (length (funcall rows)) 3))
          (should (= (length (devtools-sql-history--read-file)) 3))
          (cl-letf (((symbol-function 'y-or-n-p) #'always))
            (devtools-sql-history-delete (tabulated-list-get-id)))
          (should (= (length (funcall rows)) 2))
          (should (= (length (devtools-sql-history--read-file)) 2))
          (let ((kill-ring nil))
            (goto-char (point-min))
            (devtools-sql-history-copy (tabulated-list-get-id))
            (should (equal (car kill-ring) "--# Users report\nselect * from users"))))))))

(ert-deftest devtools-test-history-entry-navigation ()
  (devtools-test--with-history
    (let ((devtools-profiles '((local)))
          (file (make-temp-file "devtools-query" nil ".sql" "select 'old'\n")))
      (unwind-protect
          (save-window-excursion
            (devtools-sql-history-add (devtools-test--entry "select 'old'" :file file :line 1))
            (devtools-sql-history-add (devtools-test--entry "select 'middle'"))
            (devtools-sql-history-add (devtools-test--entry "select 'new'"))
            (devtools-sql-history)
            (let ((list (current-buffer))
                  (shown (lambda ()
                           (with-current-buffer "*SQL History Entry*"
                             (plist-get devtools-sql-history--shown :sql))))
                  (at-point (lambda ()
                              (with-current-buffer "*SQL History*"
                                (plist-get (tabulated-list-get-id) :sql)))))
              ;; n/p only move while no entry is shown.
              (should (eq (key-binding "n") #'devtools-sql-history-next-line))
              (goto-char (point-min))
              (devtools-sql-history-next-line)
              (should (equal (funcall at-point) "select 'middle'"))
              (should-not (get-buffer "*SQL History Entry*"))
              (devtools-sql-history-previous-line)
              (should-error (devtools-sql-history-previous-line) :type 'user-error)
              ;; With the entry shown, n/p show the entry they move to.
              (devtools-sql-history-view (tabulated-list-get-id))
              (should (equal (funcall shown) "select 'new'"))
              (with-current-buffer list (devtools-sql-history-next-line))
              (should (equal (funcall shown) "select 'middle'"))
              ;; In the entry buffer, M-n/M-p move the list along.
              (with-current-buffer "*SQL History Entry*"
                (should (eq (key-binding (kbd "M-n")) #'devtools-sql-history-entry-next))
                (should (eq (key-binding "p") #'devtools-sql-history-entry-previous))
                (devtools-sql-history-entry-next)
                (should (equal (funcall shown) "select 'old'"))
                (should (equal (funcall at-point) "select 'old'"))
                (should-error (devtools-sql-history-entry-next) :type 'user-error)
                (devtools-sql-history-entry-previous 2)
                (should (equal (funcall shown) "select 'new'"))
                (should (equal (funcall at-point) "select 'new'"))
                (devtools-sql-history-entry-next 2)
                ;; RET goes to the query in its file.
                (should (eq (key-binding (kbd "RET")) #'devtools-sql-history-entry-visit))
                (devtools-sql-history-entry-visit)
                (should (equal buffer-file-name file))
                (kill-buffer))
              (kill-buffer "*SQL History Entry*")))
        (delete-file file)))))

(ert-deftest devtools-test-history-rerun-and-visit ()
  (let ((devtools-sql-result-allow-rerun 'reads))
    (should-error (devtools-sql-history-run (devtools-test--entry "delete from orders"))
                  :type 'user-error)
    (should-error (devtools-sql-history-run (devtools-test--entry "delete from orders"
                                                                  :export '(:format "csv" :file "/tmp/x.csv")))
                  :type 'user-error))
  (should-error (devtools-sql-history-export-again (devtools-test--entry "select 1"))
                :type 'user-error)
  (should-error (devtools-sql-history-visit (devtools-test--entry "select 1")) :type 'user-error)
  ;; Found by its text, though lines were added above it since.
  (let ((file (make-temp-file "devtools-query" nil ".sql" "\n\nselect 2\n\nselect 1\n")))
    (unwind-protect
        (save-window-excursion
          (devtools-sql-history-visit (devtools-test--entry "select 1" :file file :line 1))
          (should (equal (buffer-substring (point) (line-end-position)) "select 1"))
          (kill-buffer))
      (delete-file file))))

(ert-deftest devtools-test-postgres-history ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-history
    (devtools-test--with-export-file export-file
      (devtools-test--with-query-file
        (insert "-- orders\n\nselect customer\nfrom orders order by id\n")
        (goto-char (point-max))
        (forward-line -1)
        (save-window-excursion (call-interactively #'devtools-sql-run))
        (devtools-test--wait-for-result (get-buffer "*SQL Result: local/app*"))
        (let ((entry (car devtools-sql-history--entries)))
          (should (equal (plist-get entry :sql) "select customer\nfrom orders order by id"))
          (should (eq (plist-get entry :target) 'session))
          (should (equal (plist-get entry :file) buffer-file-name))
          (should (eql (plist-get entry :line) 3))
          (should (eql (plist-get entry :rows) 3))
          (should (equal (plist-get entry :commands) '("SELECT 3")))
          ;; Run again from the history, into the same result buffer.
          (save-window-excursion (devtools-sql-history-run entry))
          (devtools-test--wait-for-result (get-buffer "*SQL Result: local/app*"))
          (should (= (length devtools-sql-history--entries) 2))
          (should (eq (plist-get (car devtools-sql-history--entries) :target) 'session)))
        (devtools-sql-export-query (point-min) (point-max) (list "csv" export-file nil))
        (devtools-test--wait-for (lambda () (plist-get (car devtools-sql-history--entries) :export)))
        (let ((entry (car devtools-sql-history--entries)))
          (should (equal (plist-get (plist-get entry :export) :file) export-file))
          (should (eql (plist-get entry :rows) 3))
          ;; Exported again from the history, to the same file.
          (delete-file export-file)
          (devtools-sql-history-export-again entry)
          (should (devtools-test--wait-for-file export-file))
          (should (equal (devtools-test--file-text export-file)
                         "customer\nacme\nglobex\ninitech\n")))))))

;;; expand-region

(defconst devtools-test--er-sql
  (concat "-- orders\n"
          "select o.id, c.name, sum(o.total) as total -- with tax\n"
          "from orders o\n"
          "left join customers c on c.id = o.customer_id\n"
          "where o.status = 'paid, from cart' and o.total between 10 and 20\n"
          "  and o.id in (select order_id from items where qty > 1)\n"
          "  and o.created_at::timestamp with time zone > now()\n"
          "group by o.id, c.name;\n"
          "select 2;\n"
          "\n"
          "select 3;\n"))

(defun devtools-test--er (needle mark &optional region-end)
  "In `devtools-test--er-sql', select from NEEDLE to REGION-END and call MARK.
With no REGION-END, start from point at NEEDLE's start.  Return the
text selected after, or nil if nothing was."
  (with-temp-buffer
    (insert devtools-test--er-sql)
    (sql-mode)
    (transient-mark-mode 1)
    (goto-char (point-min))
    (search-forward needle)
    (goto-char (match-beginning 0))
    (deactivate-mark)
    (when region-end
      (set-mark (+ (point) (length region-end)))
      (activate-mark))
    (let ((before (and (use-region-p) (cons (region-beginning) (region-end)))))
      (funcall mark)
      (when (and (use-region-p)
                 (not (equal before (cons (region-beginning) (region-end)))))
        (buffer-substring-no-properties (region-beginning) (region-end))))))

(ert-deftest devtools-test-er-item ()
  (should (equal (devtools-test--er "customer_id" #'devtools-sql-er-mark-item)
                 "c.id = o.customer_id"))
  ;; A separator inside a string is not one.
  (should (equal (devtools-test--er "cart" #'devtools-sql-er-mark-item "cart")
                 "o.status = 'paid, from cart'"))
  ;; Up to the comment, not into it.
  (should (equal (devtools-test--er "sum" #'devtools-sql-er-mark-item)
                 "sum(o.total) as total"))
  (should (equal (devtools-test--er "10" #'devtools-sql-er-mark-item)
                 "o.total between 10 and 20"))
  (should (equal (devtools-test--er "o.created_at" #'devtools-sql-er-mark-item)
                 "o.created_at::timestamp with time zone > now()"))
  ;; Inside parentheses, then around them once the inside is selected.
  (should (equal (devtools-test--er "qty" #'devtools-sql-er-mark-item) "qty > 1"))
  (should (equal (devtools-test--er "(select order_id" #'devtools-sql-er-mark-item
                                    "(select order_id from items where qty > 1)")
                 "o.id in (select order_id from items where qty > 1)"))
  ;; A selected clause is not an item.
  (should-not (devtools-test--er "left join" #'devtools-sql-er-mark-item
                                 "left join customers c on c.id = o.customer_id")))

(ert-deftest devtools-test-er-clause ()
  (should (equal (devtools-test--er "customer_id" #'devtools-sql-er-mark-clause)
                 "left join customers c on c.id = o.customer_id"))
  (should (equal (devtools-test--er "c.name;" #'devtools-sql-er-mark-clause)
                 "group by o.id, c.name"))
  (should (equal (devtools-test--er "qty" #'devtools-sql-er-mark-clause) "where qty > 1"))
  ;; The WHERE of the statement: neither the subquery's keywords, nor a
  ;; keyword in a string, nor WITH in a type end it.
  (should (string-prefix-p "where o.status"
                           (devtools-test--er "'paid" #'devtools-sql-er-mark-clause)))
  (should (string-suffix-p "with time zone > now()"
                           (devtools-test--er "'paid" #'devtools-sql-er-mark-clause)))
  ;; Spanning the subquery's clauses: the clause around the subquery.
  (should (string-prefix-p "where o.status"
                           (devtools-test--er "order_id" #'devtools-sql-er-mark-clause
                                              "order_id from items where qty > 1"))))

(ert-deftest devtools-test-er-statement-and-block ()
  (let ((statement (devtools-test--er "customer_id" #'devtools-sql-er-mark-statement)))
    ;; Without the comment above it, up to its ;.
    (should (string-prefix-p "select o.id" statement))
    (should (string-suffix-p "group by o.id, c.name;" statement)))
  (should (equal (devtools-test--er "2;" #'devtools-sql-er-mark-statement) "select 2;"))
  (let ((block (devtools-test--er "customer_id" #'devtools-sql-er-mark-block)))
    (should (string-prefix-p "-- orders" block))
    (should (string-suffix-p "select 2;" block)))
  (should (equal (devtools-test--er "3;" #'devtools-sql-er-mark-block) "select 3;")))

(ert-deftest devtools-test-er-expand-region ()
  (skip-unless (require 'expand-region nil t))
  (with-temp-buffer
    (insert devtools-test--er-sql)
    (sql-mode)
    (transient-mark-mode 1)
    (should (memq 'devtools-sql-er-mark-clause er/try-expand-list))
    (should-not (memq 'er/mark-defun er/try-expand-list))
    (goto-char (point-min))
    (search-forward "customer_id")
    (goto-char (match-beginning 0))
    (let ((last-command nil)
          (steps nil))
      (dotimes (_ 8)
        (setq this-command 'er/expand-region)
        (let ((inhibit-message t)) (er/expand-region 1))
        (setq last-command 'er/expand-region)
        (let ((text (buffer-substring-no-properties (region-beginning) (region-end))))
          (unless (equal text (car steps)) (push text steps))))
      (setq steps (nreverse steps))
      (should (equal (seq-take steps 5)
                     '("customer" "customer_id" "o.customer_id" "c.id = o.customer_id"
                       "left join customers c on c.id = o.customer_id")))
      (should (string-prefix-p "select o.id" (nth 5 steps)))
      (should (string-prefix-p "-- orders" (nth 6 steps)))
      (should (string-suffix-p "select 2;" (nth 6 steps))))))

;;; The bar beside the query that would run

(defmacro devtools-test--with-block-buffer (profile &rest body)
  "Run BODY in a query buffer of PROFILE holding three queries."
  (declare (indent 1))
  `(let ((devtools-profiles '((local) (prod :production t)))
         (devtools-block-indicator 'margin))
     (with-temp-buffer
       (insert "select 1;\n\n-- orders\nselect *\nfrom orders\n\n\nselect 3;")
       (delay-mode-hooks (sql-mode))
       (setq-local devtools-sql-connection '(:name "app")
                   devtools-sql-profile ,profile)
       (transient-mark-mode 1)
       (let ((devtools-sql-query-mode-hook '(devtools-block--setup)))
         (devtools-sql-query-mode 1))
       ,@body)))

(defun devtools-test--block-lines ()
  "Return the line numbers the bar is on, and its display spec."
  (let ((overlays (seq-filter (lambda (o) (overlay-get o 'before-string))
                              (overlays-in (point-min) (point-max)))))
    (list (sort (mapcar (lambda (o) (line-number-at-pos (overlay-start o))) overlays) #'<)
          (and overlays (get-text-property 0 'display (overlay-get (car overlays) 'before-string))))))

(ert-deftest devtools-test-block-bar ()
  (devtools-test--with-block-buffer 'local
    (should (= left-margin-width 1))
    (should (memq #'devtools-block-update post-command-hook))
    (goto-char (point-min))
    (search-forward "orders")
    (devtools-block-update)
    ;; The comment and the query, not the blank lines around them.
    (should (equal (devtools-test--block-lines)
                   (list '(3 4 5)
                         (list '(margin left-margin) (propertize "▎" 'face 'devtools-block)))))
    ;; It follows point, and covers the region when there is one.
    (goto-char (point-max))
    (devtools-block-update)
    (should (equal (car (devtools-test--block-lines)) '(8)))
    (goto-char (point-min))
    (set-mark (point))
    (search-forward "select *")
    (activate-mark)
    (devtools-block-update)
    (should (equal (car (devtools-test--block-lines)) '(1 2 3 4)))
    (deactivate-mark)
    ;; Off: no bar, no margin.
    (let ((devtools-block-indicator nil))
      (devtools-block--setup)
      (should-not (car (devtools-test--block-lines)))
      (should-not (local-variable-p 'left-margin-width))))
  (devtools-test--with-block-buffer 'prod
    (goto-char (point-min))
    (devtools-block-update)
    (should (eq (get-text-property 0 'face (nth 1 (cadr (devtools-test--block-lines))))
                'devtools-block-production))
    ;; In the fringe on a graphical display; a terminal gets the margin.
    (let ((devtools-block-indicator 'fringe))
      (devtools-block--setup)
      (should (equal (car (cadr (devtools-test--block-lines))) '(margin left-margin)))
      (cl-letf (((symbol-function 'display-graphic-p) #'always))
        (devtools-block--setup)
        (should (equal (cadr (devtools-test--block-lines))
                       '(left-fringe devtools-block devtools-block-production)))
        (should-not (local-variable-p 'left-margin-width))))))

;;; The query at point: --# ... --! blocks and paragraphs

(defconst devtools-test--marked-sql
  (concat "select 1;\n"                        ; 1
          "--!\n"                              ; 2  a stray end: an edge only
          "select 2;\n"                        ; 3
          "\n"                                 ; 4
          "--# Monthly revenue\n"              ; 5
          "with paid as (\n"                   ; 6
          "  select * from invoices where paid\n" ; 7
          ")\n"                                ; 8
          "\n"                                 ; 9  a blank line inside
          "select sum(total) from paid\n"      ; 10
          "--!\n"                              ; 11
          "select 'right after';\n"            ; 12
          "--# Unclosed\n"                     ; 13
          "select 'no end';\n"                 ; 14
          "\n"                                 ; 15
          "select 'last';\n")                  ; 16
  "Query file text for the query-at-point tests; lines numbered.")

(defun devtools-test--query-lines (line)
  "Return the first and last line of the query at LINE of the marked SQL."
  (with-temp-buffer
    (insert devtools-test--marked-sql)
    (goto-char (point-min))
    (forward-line (1- line))
    (pcase-let ((`(,start ,end) (devtools-sql--query-bounds-at (point))))
      ;; Leave out the blank lines a paragraph keeps at either end.
      (goto-char start)
      (skip-chars-forward " \t\n" end)
      (let ((first (line-number-at-pos)))
        (goto-char end)
        (skip-chars-backward " \t\n" start)
        (list first (line-number-at-pos))))))

(ert-deftest devtools-test-query-at-point ()
  ;; From --# to --!, blank line included, wherever point is in it.
  (dolist (line '(5 6 9 10 11))
    (should (equal (devtools-test--query-lines line) '(5 11))))
  ;; Right after a --!, the query starts below it, and stops before a --#.
  (should (equal (devtools-test--query-lines 12) '(12 12)))
  (should (equal (devtools-test--query-lines 3) '(3 3)))
  (should (equal (devtools-test--query-lines 1) '(1 1)))
  ;; A --# with no --!: up to the blank line, as before.
  (should (equal (devtools-test--query-lines 14) '(13 14)))
  (should (equal (devtools-test--query-lines 16) '(16 16))))

(ert-deftest devtools-test-marked-query-runs-whole ()
  ;; What C-c C-c runs, the bar and expand-region's block step agree.
  (devtools-test--with-block-buffer 'local
    (erase-buffer)
    (insert devtools-test--marked-sql)
    (goto-char (point-min))
    (forward-line 9)
    (should (equal (apply #'buffer-substring-no-properties (devtools-sql--query-bounds))
                   (concat "--# Monthly revenue\nwith paid as (\n  select * from invoices where paid\n"
                           ")\n\nselect sum(total) from paid\n--!")))
    (devtools-block-update)
    (should (equal (car (devtools-test--block-lines)) '(5 6 7 8 9 10 11)))
    (search-forward "sum")
    (deactivate-mark)
    (devtools-sql-er-mark-block)
    (should (string-prefix-p "--# Monthly revenue" (buffer-substring (region-beginning) (region-end))))
    (should (string-suffix-p "--!" (buffer-substring (region-beginning) (region-end))))
    ;; The statement ends before the --! when it has no ;.
    (goto-char (point-min))
    (search-forward "sum")
    (deactivate-mark)
    (devtools-sql-er-mark-statement)
    (should (equal (buffer-substring (region-beginning) (region-end))
                   (concat "with paid as (\n  select * from invoices where paid\n"
                           ")\n\nselect sum(total) from paid")))))

;;; Copying a query to another query file

(defun devtools-test--insert-query (text point-line &optional at-end)
  "Insert \"select 9;\" into TEXT, from POINT-LINE, and return the result."
  (with-temp-buffer
    (insert text)
    (delay-mode-hooks (sql-mode))
    (goto-char (point-min))
    (forward-line (1- point-line))
    (devtools-sql--insert-query "select 9;" at-end)
    (buffer-string)))

(ert-deftest devtools-test-insert-query ()
  ;; After the query at point, between it and the next.
  (should (equal (devtools-test--insert-query "select 1;\n\nselect 2;\n" 1)
                 "select 1;\n\nselect 9;\n\nselect 2;\n"))
  ;; On a blank line: after the query above.
  (should (equal (devtools-test--insert-query "select 1;\n\n\nselect 2;\n" 2)
                 "select 1;\n\nselect 9;\n\n\nselect 2;\n"))
  ;; After a --# ... --! block, apart from a query right below it.
  (should (equal (devtools-test--insert-query "--# a\nselect 1;\n\nselect 2;\n--!\nselect 3;\n" 1)
                 "--# a\nselect 1;\n\nselect 2;\n--!\n\nselect 9;\n\nselect 3;\n"))
  ;; At the end, or alone in an empty file.
  (should (equal (devtools-test--insert-query "select 1;\n\nselect 2;" 1 t)
                 "select 1;\n\nselect 2;\n\nselect 9;\n"))
  (should (equal (devtools-test--insert-query "" 1 t) "select 9;\n")))

(defmacro devtools-test--with-copy-files (&rest body)
  "Run BODY with a query directory of its own and local/app/report open as `source'."
  (declare (indent 0))
  `(devtools-test--with-profiles
     (let* ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
            (devtools-sql-query-mode-hook nil)
            (find-file-hook nil)
            (source (save-window-excursion
                      (devtools-sql-query (devtools-test--conn 'local "app") "report" nil 'local))))
       (unwind-protect
           (save-window-excursion
             (delete-other-windows)
             (switch-to-buffer source)
             (insert "--# Paid orders\nselect * from orders\n\nwhere paid;\n--!\n\nselect 2;\n")
             (goto-char (point-min))
             (forward-line 2)
             ,@body)
         (dolist (buffer (buffer-list))
           (when (and (buffer-file-name buffer)
                      (string-prefix-p devtools-sql-query-directory (buffer-file-name buffer)))
             (with-current-buffer buffer (set-buffer-modified-p nil))
             (kill-buffer buffer)))
         (delete-directory devtools-sql-query-directory t)))))

(ert-deftest devtools-test-copy-query-to-visible-buffer ()
  (devtools-test--with-copy-files
    (let ((target (save-window-excursion
                    (devtools-sql-query (devtools-test--conn 'prod "app") "report" nil 'prod))))
      (with-current-buffer target
        (insert "select 'a';\n\nselect 'b';\n")
        (goto-char (point-min)))
      (set-window-buffer (split-window) target)
      (should (eq (key-binding (kbd "C-c C-w")) #'devtools-sql-copy-query))
      ;; The --# ... --! block at point, after the query at point there.
      (call-interactively #'devtools-sql-copy-query)
      (should (eq (current-buffer) target))
      (should (equal (buffer-string)
                     (concat "select 'a';\n\n"
                             "--# Paid orders\nselect * from orders\n\nwhere paid;\n--!\n\n"
                             "select 'b';\n")))
      (should (looking-at "--# Paid orders"))
      ;; The region, when one is active.
      (select-window (get-buffer-window source))
      (goto-char (point-max))
      (search-backward "select 2")
      (set-mark (point))
      (end-of-line)
      (transient-mark-mode 1)
      (activate-mark)
      (goto-char (point-max))
      (set-window-point (get-buffer-window target) (with-current-buffer target (point-max)))
      (call-interactively #'devtools-sql-copy-query)
      (should (string-suffix-p "select 'b';\n\nselect 2;\n" (buffer-string))))))

(ert-deftest devtools-test-copy-query-to-environment ()
  (devtools-test--with-copy-files
    (let (prompts)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt collection &rest _)
                   (push (cons prompt (all-completions "" collection)) prompts)
                   "prod")))
        ;; No other query file shown: the same file in the environment
        ;; picked, opened and copied to at its end.
        (let ((file (devtools-sql--query-file (devtools-test--conn 'prod "app") 'prod "report")))
          (write-region "select 'old';\n" nil (progn (make-directory (file-name-directory file) t)
                                                    file))
          (call-interactively #'devtools-sql-copy-query)
          (should (equal (car prompts) '("Copy to environment: " "empty" "prod")))
          (should (equal buffer-file-name file))
          (should (equal devtools-sql-profile 'prod))
          (should (equal (plist-get devtools-sql-connection :name) "app"))
          (should (equal (buffer-string)
                         (concat "select 'old';\n\n"
                                 "--# Paid orders\nselect * from orders\n\nwhere paid;\n--!\n")))
          ;; With C-u it asks though a query file is shown; the file
          ;; being open, the copy goes after the query at point there.
          (goto-char (point-min))
          (let ((target (current-buffer)))
            (switch-to-buffer source)
            (set-window-buffer (split-window) (get-buffer-create "*scratch*"))
            (goto-char (point-max))
            (let ((current-prefix-arg '(4)))
              (call-interactively #'devtools-sql-copy-query))
            (should (eq (current-buffer) target))
            (should (string-prefix-p "select 'old';\n\nselect 2;\n\n--# Paid orders"
                                     (buffer-string)))))))))

;;; Environment colors

(ert-deftest devtools-test-profile-colors ()
  (let ((devtools-profiles '((local)
                             (prod :production t)
                             (staging :color "orange")
                             (live :production t :color "#d33682")
                             (demo :face (:foreground "white" :background "purple"))
                             (named :face bold :color "green"))))
    ;; Without :color or :face, as before.
    (should (eq (devtools-profile-face 'local) 'devtools-profile))
    (should (eq (devtools-profile-face 'prod) 'devtools-production))
    ;; :color: bold, inverted in production.
    (let ((face (devtools-profile-face 'staging)))
      (should (equal (face-attribute face :foreground) "orange"))
      (should (eq (face-attribute face :weight) 'bold))
      (should-not (eq (face-attribute face :inverse-video) t)))
    (should (eq (face-attribute (devtools-profile-face 'live) :inverse-video) t))
    (should (equal (face-attribute (devtools-profile-face 'live) :foreground) "#d33682"))
    ;; :face wins over :color, as a face or as attributes.
    (should (eq (devtools-profile-face 'named) 'bold))
    (should (equal (face-attribute (devtools-profile-face 'demo) :background) "purple"))
    ;; The label uses it; the production tag stays red.
    (should (eq (get-text-property 1 'face (devtools-profile-label 'staging))
                (devtools-profile-face 'staging)))
    (should (eq (get-text-property 2 'face (devtools--annotate-profile "live")) 'error))
    ;; A new colour updates the face.
    (let ((devtools-profiles '((staging :color "gold"))))
      (should (equal (face-attribute (devtools-profile-face 'staging) :foreground) "gold")))
    ;; An environment gone from the profiles gets the default, no error.
    (should (eq (devtools-profile-face 'gone) 'devtools-profile))))

(ert-deftest devtools-test-profile-colors-elsewhere ()
  ;; The query bar takes the colour.
  (devtools-test--with-block-buffer 'local
    (let ((devtools-profiles '((local :color "orange"))))
      (goto-char (point-min))
      (devtools-block--clear)
      (devtools-block-update)
      (let ((face (get-text-property 0 'face (nth 1 (cadr (devtools-test--block-lines))))))
        (should (equal (face-attribute face :foreground) "orange")))))
  ;; The history list, where a removed environment no longer breaks it.
  (devtools-test--with-history
    (let ((devtools-profiles '((local :color "orange"))))
      (devtools-sql-history-add (devtools-test--entry "select 1"))
      (devtools-sql-history-add (devtools-test--entry "select 2" :profile 'gone))
      (save-window-excursion (devtools-sql-history))
      (with-current-buffer "*SQL History*"
        (let ((faces (mapcar (lambda (row) (get-text-property 0 'face (aref (cadr row) 1)))
                             tabulated-list-entries)))
          (should (equal faces (list 'devtools-profile (devtools-profile-face 'local)))))))))

(ert-deftest devtools-test-profile-colors-in-completion ()
  (let ((devtools-profiles '((local) (staging :color "orange") (prod :production t :color "red")))
        (devtools--current-profile 'local)
        collections)
    ;; Underlined in the :color only; the rest plain.
    (should (equal (get-text-property 0 'face (devtools-profile-candidate 'staging))
                   '(:underline (:color "orange" :style line))))
    (should-not (text-properties-at 0 (devtools-profile-candidate 'local)))
    ;; With :face, its background, else its foreground; :face wins over :color.
    (let ((devtools-profiles '((demo :face (:foreground "white" :background "purple"))
                               (fg :face (:foreground "gold") :color "blue")
                               (named :face devtools-test--env-face))))
      (face-spec-set 'devtools-test--env-face '((t :background "navy")))
      (should (equal (get-text-property 0 'face (devtools-profile-candidate 'demo))
                     '(:underline (:color "purple" :style line))))
      (should (equal (get-text-property 0 'face (devtools-profile-candidate 'fg))
                     '(:underline (:color "gold" :style line))))
      (should (equal (get-text-property 0 'face (devtools-profile-candidate 'named))
                     '(:underline (:color "navy" :style line)))))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt collection &rest _)
                 (push collection collections)
                 (car (last collection)))))
      ;; Switching, -e in the menu and copying to an environment.
      (call-interactively #'devtools-switch-profile)
      (should (eq (devtools-current-profile) 'prod))
      (should (equal (get-text-property 0 'face (nth 1 (car collections)))
                     '(:underline (:color "orange" :style line))))
      (let ((value (devtools-menu--read-environment "Environment: " nil nil)))
        (should (equal value "prod"))
        (should-not (text-properties-at 0 value)))
      (should (equal (get-text-property 0 'face (nth 2 (car collections)))
                     '(:underline (:color "red" :style line))))
      ;; The production tag stays red.
      (should (eq (get-text-property 2 'face (devtools--annotate-profile "prod")) 'error)))))

;;; devtools-test.el ends here
