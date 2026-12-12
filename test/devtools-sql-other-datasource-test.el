;;; devtools-sql-other-datasource-test.el --- Queries on another datasource  -*- lexical-binding: t; -*-

;; A --@@ datasource = NAME line runs queries of a file on another
;; datasource of its environment.  Run with run-tests.sh, which loads
;; test/devtools-test.el first for its helpers.  With DEVTOOLS_PG_PORT
;; set (demo database running), the integration test runs them on
;; Postgres, through two datasources of the same database.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-sql-export)
(require 'devtools-sql-history)
(require 'devtools-sql-table)

(defun devtools-sql-other-datasource-test--profiles ()
  "Profiles whose local environment has the datasources app and reporting.
Both are the demo database; reporting is read-only, with a timeout."
  (let ((port (string-to-number (or (getenv "DEVTOOLS_PG_PORT") "54329"))))
    `((local :postgres ((:name "app" :host "localhost" :port ,port :user "dev" :database "app")
                        (:name "reporting" :host "localhost" :port ,port :user "dev"
                         :database "app" :read-only t :statement-timeout "5s")))
      (prod :production t
            :postgres ((:name "app" :host "pg.prod" :user "ro" :database "app")
                       (:name "writer" :host "pg.prod" :user "rw"
                        :database "app" :read-only nil))))))

(defmacro devtools-sql-other-datasource-test--with-file (spec &rest body)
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
         (dolist (name '("*SQL Result: local/app*" "*SQL Result: prod/app*"
                         "*SQL Result: local/reporting*" "*SQL Result: prod/writer*"))
           (when-let* ((buffer (get-buffer name)))
             (kill-buffer buffer)))
         (with-current-buffer query-buf (set-buffer-modified-p nil))
         (kill-buffer query-buf)
         (delete-directory devtools-sql-query-directory t)
         ;; Not left open for the tests that look at the open connections.
         (when (devtools-server-opened-params "local/reporting")
           (devtools-server-call "connection/close" (list :id "local/reporting"))
           (remhash "local/reporting" devtools-server--opened))))))

(defmacro devtools-sql-other-datasource-test--stubbed (&rest body)
  "Run BODY with the server stubbed.
`sent' lists what reached it, newest first, each (DATASOURCE METHOD
SESSION-BUFFER); `entries' the runs recorded, newest first; `prompts'
the questions asked, answered with `answer'."
  (declare (indent 0))
  `(let ((sent nil) (entries nil) (prompts nil) (answer t)
         (devtools-sql-confirm-production-writes t)
         (devtools-sql-after-execute-functions nil))
     (let ((devtools-sql-run-functions (list (lambda (entry) (push entry entries)))))
       (cl-letf (((symbol-function 'y-or-n-p)
                  (lambda (prompt) (setq prompts (append prompts (list prompt))) answer))
                 ((symbol-function 'devtools-server) #'ignore)
                 ((symbol-function 'devtools-sql-server-run)
                  (lambda (conn _profile method _params callback &optional session)
                    (push (list (plist-get conn :name) method session) sent)
                    (funcall callback
                             (if (equal method "query/export")
                                 (list :exported t :rows 1 :commands ["SELECT 1"])
                               (devtools-test--response
                                (devtools-test--table '("n") '(("1")))))
                             nil))))
         ,@body))))

(defun devtools-sql-other-datasource-test--goto (text)
  "Put point at the start of the line holding TEXT."
  (goto-char (point-min))
  (search-forward text)
  (forward-line 0))

(defun devtools-sql-other-datasource-test--at (text)
  "Return the name of the datasource the query on the line of TEXT runs on."
  (save-excursion
    (devtools-sql-other-datasource-test--goto text)
    (plist-get (apply #'devtools-sql-query-connection (devtools-sql--query-bounds-at (point)))
               :name)))

;;; Which datasource

(ert-deftest devtools-sql-other-datasource-test-scope ()
  (devtools-sql-other-datasource-test--with-file (local "app")
    (insert "select 1;\n"
            "\n"
            "--# block\n"
            "--@@ ds = reporting\n"
            "select 2;\n"
            "--!\n"
            "\n"
            "select 3;\n"
            "\n"
            "--@@ datasource = reporting\n"
            "select 4;\n"
            "\n"
            "select 5;\n"
            "\n"
            "--# back on the file's own, in this block only\n"
            "--@@ datasource = default\n"
            "select 6;\n"
            "--!\n"
            "\n"
            "select 7;\n"
            "\n"
            "--@@ DS = app\n"
            "select 8;\n"
            "\n"
            "--@@ Datasource = reporting\n"
            "--@@ ds = default\n"
            "select 9;\n"
            "\n"
            "--@ datasource = reporting\n"
            "select 10;\n")
    (should (equal (devtools-sql-other-datasource-test--at "select 1;") "app"))
    ;; A block's line applies to that block only.
    (should (equal (devtools-sql-other-datasource-test--at "select 2;") "reporting"))
    (should (equal (devtools-sql-other-datasource-test--at "--# block") "reporting"))
    (should (equal (devtools-sql-other-datasource-test--at "select 3;") "app"))
    ;; Outside blocks, to the queries below it.
    (should (equal (devtools-sql-other-datasource-test--at "select 4;") "reporting"))
    (should (equal (devtools-sql-other-datasource-test--at "select 5;") "reporting"))
    (should (equal (devtools-sql-other-datasource-test--at "select 6;") "app"))
    (should (equal (devtools-sql-other-datasource-test--at "select 7;") "reporting"))
    ;; The file's own name, any case for the setting.
    (should (equal (devtools-sql-other-datasource-test--at "select 8;") "app"))
    ;; Of both names, the later line wins.
    (should (equal (devtools-sql-other-datasource-test--at "select 9;") "app"))
    ;; A parameter of that name is no setting.
    (should (equal (devtools-sql-other-datasource-test--at "select 10;") "app"))
    ;; The file's own datasource is its connection, as is.
    (should (eq (save-excursion
                  (devtools-sql-other-datasource-test--goto "select 1;")
                  (apply #'devtools-sql-query-connection (devtools-sql--query-bounds-at (point))))
                devtools-sql-connection))))

(ert-deftest devtools-sql-other-datasource-test-unknown ()
  (devtools-sql-other-datasource-test--with-file (local "app")
    (insert "--@@ datasource = nope\nselect 1;\n")
    (let ((message (cadr (should-error (devtools-sql-other-datasource-test--at "select 1;")
                                       :type 'user-error))))
      (should (equal message (format-message
                              "No datasource `nope' in local (--@@ datasource); its datasources: app, reporting"))))
    ;; Nothing is sent, and the result buffer is not touched.
    (devtools-sql-other-datasource-test--stubbed
      (devtools-sql-other-datasource-test--goto "select 1;")
      (save-window-excursion
        (should-error (call-interactively #'devtools-sql-run) :type 'user-error)
        (should-error (devtools-sql-export-query (point) (line-end-position)
                                                 (list "csv" "/tmp/devtools-never.csv" nil))
                      :type 'user-error))
      (should-not sent)
      (should-not (get-buffer "*SQL Result: local/app*")))))

(ert-deftest devtools-sql-other-datasource-test-timeout ()
  (devtools-sql-other-datasource-test--with-file (local "app")
    (insert "select 1;\n"
            "\n"
            "--@@ ds = reporting\n"
            "select 2;\n"
            "\n"
            "--@@ timeout = 1min\n"
            "select 3;\n")
    (cl-flet ((timeout (text)
                (save-excursion
                  (devtools-sql-other-datasource-test--goto text)
                  (apply #'devtools-sql-query-timeout (devtools-sql--query-bounds-at (point))))))
      ;; The datasource's own timeout, unless a --@@ timeout says otherwise.
      (should-not (timeout "select 1;"))
      (should (eql (timeout "select 2;") 5000))
      (should (eql (timeout "select 3;") 60000)))))

;;; Running

(ert-deftest devtools-sql-other-datasource-test-run ()
  (devtools-sql-other-datasource-test--with-file (local "app")
    (insert "select 1;\n\n--@@ ds = reporting\nselect 2;\n")
    (let ((app devtools-sql-connection))
      (devtools-sql-other-datasource-test--stubbed
        ;; The file's own datasource: its session.
        (devtools-sql-other-datasource-test--goto "select 1;")
        (save-window-excursion (call-interactively #'devtools-sql-run))
        (should (equal (car sent) (list "app" "query/execute" (current-buffer))))
        ;; Another one: its pool, session asked for or not.
        (devtools-sql-other-datasource-test--goto "select 2;")
        (save-window-excursion (call-interactively #'devtools-sql-run))
        (should (equal (car sent) '("reporting" "query/execute" nil)))
        (let ((current-prefix-arg '(4)))
          (save-window-excursion (call-interactively #'devtools-sql-run)))
        (should (equal (car sent) '("reporting" "query/execute" nil)))
        ;; The file keeps its own datasource.
        (should (eq devtools-sql-connection app))
        ;; Into the file's result buffer, which says who ran it.
        (should-not (get-buffer "*SQL Result: local/reporting*"))
        (let ((result (get-buffer "*SQL Result: local/app*")))
          (with-current-buffer result
            (should (equal (plist-get (plist-get devtools-sql-result--info :connection) :name)
                           "reporting"))
            (should (eq (plist-get devtools-sql-result--info :target) 'pool))
            (should (eql (plist-get devtools-sql-result--info :timeout) 5000))
            (should (string-match-p "\\` local  app → reporting  1 row .*  pool  timeout 5s"
                                    (substring-no-properties (devtools-sql-result--header-line))))
            ;; `g' runs there again.
            (setq sent nil)
            (save-window-excursion (devtools-sql-result-rerun))
            (should (equal sent '(("reporting" "query/execute" nil))))))
        ;; Recorded where it ran, after the file's own datasource.
        (let ((entry (car entries)))
          (should (equal (plist-get entry :connection) "reporting"))
          (should (equal (plist-get entry :file-connection) "app"))
          (should (eq (plist-get entry :target) 'pool)))
        ;; Not for a query run on the file's own.
        (should-not (plist-member (car (last entries)) :file-connection))
        ;; Back on its own datasource, the header line is as before.
        (devtools-sql-other-datasource-test--goto "select 1;")
        (save-window-excursion (call-interactively #'devtools-sql-run))
        (should (string-match-p "\\` local  app  1 row [^→]*  session"
                                (substring-no-properties
                                 (with-current-buffer "*SQL Result: local/app*"
                                   (devtools-sql-result--header-line)))))))))

(ert-deftest devtools-sql-other-datasource-test-production ()
  ;; The read-only and write rules are the datasource's that runs it.
  (devtools-sql-other-datasource-test--with-file (prod "app")
    (insert "delete from orders where id = 0;\n"
            "\n"
            "--@@ ds = writer\n"
            "delete from orders where id = 1;\n")
    (devtools-sql-other-datasource-test--stubbed
      (setq answer nil)
      ;; The file's own datasource is read-only: Postgres refuses, no question.
      (devtools-sql-other-datasource-test--goto "id = 0")
      (save-window-excursion (call-interactively #'devtools-sql-run))
      (should-not prompts)
      (should (devtools-sql--read-only-p devtools-sql-connection 'prod))
      ;; Writable writer asks, and no sends nothing.
      (devtools-sql-other-datasource-test--goto "id = 1")
      (setq sent nil)
      (save-window-excursion
        (should-error (call-interactively #'devtools-sql-run) :type 'user-error))
      (should (length= prompts 1))
      (should (string-prefix-p "Run this write on prod/writer: delete from orders where id = 1;"
                               (substring-no-properties (car prompts))))
      (should-not sent)
      (setq answer t)
      (save-window-excursion (call-interactively #'devtools-sql-run))
      (should (equal sent '(("writer" "query/execute" nil))))
      (should (equal (plist-get (devtools-sql--server-settings
                                 (devtools-test--conn 'prod "writer") 'prod)
                                :readOnly)
                     :json-false))))
  (devtools-sql-other-datasource-test--with-file (prod "writer")
    (insert "--@@ ds = app\ndelete from orders where id = 1;\n")
    (devtools-sql-other-datasource-test--stubbed
      (setq answer nil)
      (goto-char (point-max))
      (forward-line -1)
      (save-window-excursion (call-interactively #'devtools-sql-run))
      ;; On read-only app: not asked.
      (should-not prompts)
      (should (equal sent '(("app" "query/execute" nil)))))))

(ert-deftest devtools-sql-other-datasource-test-export ()
  (devtools-sql-other-datasource-test--with-file (local "app")
    (insert "--@@ ds = reporting\nselect 1;\n")
    (devtools-sql-other-datasource-test--stubbed
      (goto-char (point-max))
      (forward-line -1)
      (let (asked)
        (cl-letf (((symbol-function 'devtools-sql-export--read-target)
                   (lambda (conn _profile _name _sql what)
                     (setq asked (list (plist-get conn :name) what))
                     (list "csv" "/tmp/devtools-other-datasource.csv" nil))))
          (save-window-excursion (call-interactively #'devtools-sql-export-query)))
        (should (equal asked '("reporting" "all rows (on the pool of reporting)"))))
      (should (equal sent '(("reporting" "query/export" nil))))
      (let ((entry (car entries)))
        (should (equal (plist-get entry :connection) "reporting"))
        (should (equal (plist-get entry :file-connection) "app"))
        (should (eql (plist-get entry :timeout) 5000))))))

;;; The history

(ert-deftest devtools-sql-other-datasource-test-history ()
  (should (equal (devtools-sql-history--datasource
                  (devtools-test--entry "select 1" :connection "reporting" :file-connection "app"
                                        :name "report"))
                 "local/app/report → reporting"))
  (should (equal (devtools-sql-history--datasource (devtools-test--entry "select 1"))
                 "local/app"))
  (devtools-test--with-history
    (devtools-sql-other-datasource-test--with-file (local "app")
      (insert "--@@ ds = reporting\nselect 1;\n")
      (save-buffer)
      (devtools-sql-other-datasource-test--stubbed
        (let ((devtools-sql-run-functions '(devtools-sql-history-add))
              (file buffer-file-name))
          (goto-char (point-max))
          (forward-line -1)
          (save-window-excursion (call-interactively #'devtools-sql-run))
          (let ((entry (car devtools-sql-history--entries)))
            (should (equal (plist-get entry :connection) "reporting"))
            (should (equal (plist-get entry :file-connection) "app"))
            ;; r runs it there again, from its file, whose buffer is gone.
            (set-buffer-modified-p nil)
            (kill-buffer)
            (setq sent nil)
            (save-window-excursion (devtools-sql-history-run entry))
            (should (equal (cl-subseq (car sent) 0 2) '("reporting" "query/execute")))
            (should-not (nth 2 (car sent)))
            (let ((source (find-buffer-visiting file)))
              (should (equal (plist-get (buffer-local-value 'devtools-sql-connection source)
                                        :name)
                             "app"))
              (should (get-buffer "*SQL Result: local/app*"))
              ;; For the cleanup.
              (setq query-buf source))
            ;; e exports there again.
            (setq sent nil)
            (devtools-sql-history-export-again
             (append (list :export (list :format "csv" :file "/tmp/devtools-other-ds-never.csv"))
                     entry))
            (should (equal sent '(("reporting" "query/export" nil))))))))))

;;; Describing a table, completion

(ert-deftest devtools-sql-other-datasource-test-tables ()
  (devtools-sql-other-datasource-test--with-file (local "app")
    (insert "select * from orders;\n\n--@@ ds = reporting\nselect * from orders o where o.\n")
    (let (asked)
      (cl-letf (((symbol-function 'devtools-sql-schema)
                 (lambda (conn _profile)
                   (push (plist-get conn :name) asked)
                   (list (list :schema "public" :name "orders" :type "table"
                               :columns '(("id" . "integer")))))))
        (devtools-sql-other-datasource-test--goto "select * from orders;")
        (search-forward "ord")
        (should (equal (plist-get (car (devtools-sql-table--interactive-args)) :name) "app"))
        (goto-char (point-max))
        (search-backward "orders")
        (should (equal (plist-get (car (devtools-sql-table--interactive-args)) :name)
                       "reporting"))
        ;; Completion offers the tables of the datasource that runs it.
        (setq asked nil)
        (search-forward "o.")
        (should (member "id" (nth 2 (devtools-sql-schema-completion-at-point))))
        (should (equal asked '("reporting")))))))

;;; Against a running Postgres (DEVTOOLS_PG_PORT)

(ert-deftest devtools-sql-other-datasource-test-postgres ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-history
    (devtools-test--with-export-file export-file
      (devtools-sql-other-datasource-test--with-file (local "app")
        (let ((check (concat "select case when current_setting('application_name') = 'devtools_mine'\n"
                             "            then 'mine' else 'other' end as app,\n"
                             "       current_setting('default_transaction_read_only') as ro;\n")))
          (insert "set application_name = 'devtools_mine';\n"
                  "\n"
                  "--# On the session\n" check "--!\n"
                  "\n"
                  "--# On reporting\n"
                  "--@@ ds = reporting\n" check "--!\n"
                  "\n"
                  "--# Orders on reporting\n"
                  "--@@ ds = reporting\n"
                  "select * from orders;\n"
                  "--!\n"))
        (let ((result-name "*SQL Result: local/app*"))
          (cl-flet ((run (text)
                      (devtools-sql-other-datasource-test--goto text)
                      (save-window-excursion (call-interactively #'devtools-sql-run))
                      (should (eq (devtools-test--wait-for-result (get-buffer result-name)) 'done))
                      (devtools-test--result-text (get-buffer result-name))))
            (run "set application_name")
            ;; On reporting's pool: read-only, without the session's SET.
            (should (string-match-p "| other | on |" (run "--# On reporting")))
            (should (string-match-p "app → reporting"
                                    (devtools-test--result-header (get-buffer result-name))))
            ;; The session still has it, on the file's own datasource.
            (should (string-match-p "| mine | off |" (run "--# On the session")))
            ;; `g' on a reporting result runs on reporting again.
            (run "--# On reporting")
            (with-current-buffer result-name
              (save-window-excursion (devtools-sql-result-rerun))
              (should (eq (devtools-test--wait-for-result (current-buffer)) 'done))
              (should (string-match-p "| other | on |" (devtools-test--body))))
            (let ((entry (car devtools-sql-history--entries)))
              (should (equal (plist-get entry :connection) "reporting"))
              (should (equal (plist-get entry :file-connection) "app"))
              (should (eq (plist-get entry :target) 'pool)))
            ;; Exported from reporting.
            (devtools-sql-other-datasource-test--goto "--# On reporting")
            (apply #'devtools-sql-export-query
                   (append (devtools-sql--query-bounds-at (point))
                           (list (list "csv" export-file nil))))
            (should (devtools-test--wait-for-file export-file))
            (should (equal (devtools-test--file-text export-file) "app,ro\nother,on\n"))
            ;; C-c C-d describes the table on reporting.
            (devtools-sql-other-datasource-test--goto "select * from orders;")
            (search-forward "from ord")
            (let ((table (save-window-excursion
                           (save-current-buffer
                             (call-interactively #'devtools-sql-describe-table)))))
              (unwind-protect
                  (progn
                    (should (equal (buffer-name table) "*SQL Table: local/reporting/orders*"))
                    (devtools-test--wait-for
                     (lambda () (with-current-buffer table
                                  (string-match-p "^Columns" (buffer-string)))))
                    (should (string-match-p "^public\\.orders  table$"
                                            (with-current-buffer table (buffer-string)))))
                (kill-buffer table)))))))))

(ert-deftest devtools-sql-other-datasource-test-completion ()
  (devtools-test--with-profiles
    (let ((devtools-profiles (devtools-sql-other-datasource-test--profiles)))
      (with-temp-buffer
        (delay-mode-hooks (sql-mode))
        (devtools-sql--mark-buffer (devtools-test--conn 'local "app") 'local)
        (cl-flet ((complete (text)
                    ;; (CANDIDATES COMPLETED-TEXT ANNOTATIONS) at the end of TEXT.
                    (erase-buffer)
                    (insert text)
                    (pcase-let* ((`(,start ,end ,table . ,props)
                                  (devtools-sql-schema-setting-completion-at-point))
                                 (candidates (all-completions "" table)))
                      ;; Listed in their order, not sorted by the UI.
                      (should (eq (completion-metadata-get (completion-metadata "" table nil)
                                                           'display-sort-function)
                                  #'identity))
                      (list candidates (buffer-substring-no-properties start end)
                            (mapcar (plist-get props :annotation-function) candidates)))))
          ;; Datasources after ds = or datasource =, any case.
          (let ((where (devtools-sql--describe (devtools-test--conn 'local "app"))))
            (should (equal (complete "--@@ ds = re")
                           (list '("default" "app" "reporting") "re"
                                 (list "  this file's, app" (concat "  " where " (this file)")
                                       (concat "  " where))))))
          (should (equal (car (complete "  --@@ DataSource=")) '("default" "app" "reporting")))
          (should (equal (cadr (complete "--@@ datasource = ")) ""))
          ;; Setting names after --@@.
          (should (equal (complete "--@@ da")
                         (list '("timeout" "datasource" "ds") "da"
                               '("  how long a query may run: 30s, 5min, none"
                                 "  the datasource queries run on"
                                 "  the datasource queries run on, shorter"))))
          (should (equal (cadr (complete "--@@ ")) ""))
          ;; Nothing for a timeout's value, parameters, or SQL.
          (dolist (text '("--@@ timeout = 3" "--@ ds = " "select * from " "-- ds = "))
            (should-not (progn (erase-buffer) (insert text)
                               (devtools-sql-schema-setting-completion-at-point)))))
        ;; Picking a name adds " = " and goes to the value; a datasource
        ;; setting with no value then offers the datasources.
        (let (deferred)
          (cl-letf (((symbol-function 'run-at-time)
                     (lambda (_time _repeat function &rest args) (push (cons function args) deferred))))
            (erase-buffer)
            (insert "--@@ ds")
            (devtools-sql-schema--setting-chosen "ds" 'finished)
            (should (equal (buffer-string) "--@@ ds = "))
            (should (eobp))
            (should (equal deferred `((devtools-sql-schema--complete-value ,(current-buffer) ,(point)))))
            (let ((completed nil))
              (cl-letf (((symbol-function 'completion-at-point) (lambda () (setq completed t))))
                (apply (caar deferred) (cdar deferred)))
              (should completed))
            ;; A timeout: " = ", nothing offered.
            (setq deferred nil)
            (erase-buffer)
            (insert "--@@ timeout")
            (devtools-sql-schema--setting-chosen "timeout" 'finished)
            (should (equal (buffer-string) "--@@ timeout = "))
            (should-not deferred)
            ;; A line with its = already: nothing added, point at the value,
            ;; and with a value, nothing offered.
            (erase-buffer)
            (insert "--@@ datasource = reporting")
            (goto-char (+ (point-min) (length "--@@ datasource")))
            (devtools-sql-schema--setting-chosen "datasource" 'finished)
            (should (equal (buffer-string) "--@@ datasource = reporting"))
            (should (looking-at "reporting"))
            (should-not deferred)
            ;; Not done yet: nothing.
            (erase-buffer)
            (insert "--@@ d")
            (devtools-sql-schema--setting-chosen "d" 'exact)
            (should (equal (buffer-string) "--@@ d"))))
        (should (eq (plist-get (nthcdr 3 (progn (erase-buffer) (insert "--@@ ")
                                                (devtools-sql-schema-setting-completion-at-point)))
                               :exit-function)
                    #'devtools-sql-schema--setting-chosen))
        ;; It is on in query files.
        (let ((devtools-sql-query-mode t))
          (cl-letf (((symbol-function 'devtools-sql-schema-load) #'ignore))
            (devtools-sql-schema--setup)))
        (should (memq #'devtools-sql-schema-setting-completion-at-point
                      completion-at-point-functions))))))

;;; devtools-sql-other-datasource-test.el ends here
