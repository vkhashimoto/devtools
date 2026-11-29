;;; devtools-timeout-test.el --- Tests for query timeouts  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers.  With DEVTOOLS_PG_PORT set (demo database running), the
;; integration tests let queries time out on Postgres.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-sql-export)
(require 'devtools-sql-history)

;;; Values

(ert-deftest devtools-timeout-test-parse ()
  (pcase-dolist (`(,value . ,ms)
                 '(("500ms" . 500) ("30s" . 30000) ("10min" . 600000) ("2h" . 7200000)
                   ("1d" . 86400000) ("30" . 30000) (30 . 30000) (1.5 . 1500) ("1.5" . 1500)
                   ("1.5s" . 1500) (" 10 min " . 600000) ("10MIN" . 600000) (".5s" . 500)
                   ("0" . nil) (0 . nil) ("0s" . nil) ("none" . nil) ("None" . nil) (nil . nil)))
    (should (equal (cons value (devtools-sql-parse-timeout value)) (cons value ms))))
  (dolist (value '("" "abc" "10 minutes" "-5" "10x" "0.1ms" "1e3" "30s; drop" -5))
    (should-error (devtools-sql-parse-timeout value) :type 'user-error))
  ;; The message says where the value came from.
  (should (string-match-p "soon. (--@@ timeout)"
                          (cadr (should-error (devtools-sql-parse-timeout "soon" "--@@ timeout")
                                              :type 'user-error)))))

(ert-deftest devtools-timeout-test-format ()
  (pcase-dolist (`(,ms . ,text)
                 '((500 . "500ms") (1500 . "1500ms") (1000 . "1s") (90000 . "90s")
                   (600000 . "10min") (5400000 . "90min") (7200000 . "2h")
                   (86400000 . "24h") (nil . "none")))
    (should (equal (devtools-sql-format-timeout ms) text))))

;;; Which timeout applies

(defmacro devtools-timeout-test--with-file (env-timeout conn-timeout text &rest body)
  "Run BODY in a query buffer of local/app holding TEXT, point at its start.
The local environment has the :statement-timeout ENV-TIMEOUT and the
app connection CONN-TIMEOUT, each left out when it is `unset'."
  (declare (indent 3))
  `(let* ((devtools--current-profile nil)
          (devtools-default-profile nil)
          (conn (append (list :name "app" :host "localhost" :database "app")
                        (unless (eq ,conn-timeout 'unset)
                          (list :statement-timeout ,conn-timeout))))
          (devtools-profiles
           (list (append (list 'local)
                         (unless (eq ,env-timeout 'unset)
                           (list :statement-timeout ,env-timeout))
                         (list :postgres (list conn))))))
     (with-temp-buffer
       (sql-mode)
       (setq-local devtools-sql-connection conn
                   devtools-sql-profile 'local)
       (insert ,text)
       (goto-char (point-min))
       ,@body)))

(defun devtools-timeout-test--at (line)
  "Return the timeout of the query at LINE of this buffer."
  (save-excursion
    (goto-char (point-min))
    (forward-line (1- line))
    (apply #'devtools-sql-query-timeout (devtools-sql--query-bounds-at (point)))))

(ert-deftest devtools-timeout-test-precedence ()
  ;; Nothing set: no limit.
  (devtools-timeout-test--with-file 'unset 'unset "select 1\n"
    (should-not (devtools-timeout-test--at 1)))
  ;; The environment's, the connection's over it.
  (devtools-timeout-test--with-file "30s" 'unset "select 1\n"
    (should (eql (devtools-timeout-test--at 1) 30000)))
  (devtools-timeout-test--with-file 60 "5s" "select 1\n"
    (should (eql (devtools-timeout-test--at 1) 5000)))
  ;; No limit for the connection, whatever its environment says.
  (dolist (none '("none" 0 nil))
    (devtools-timeout-test--with-file "30s" none "select 1\n"
      (should-not (devtools-timeout-test--at 1))))
  ;; --@@ timeout wins over both, with the parameters' scoping.
  (devtools-timeout-test--with-file
      "30s" "5s"
      (concat "select 1\n"                          ; 1
              "\n"
              "--@@ timeout = 10min\n"              ; 3
              "select 2\n"
              "\n"
              "--# block\n"                         ; 6
              "--@@ Timeout = 2h\n"
              "select 3\n"
              "--!\n"
              "\n"
              "select 4\n"                          ; 11
              "\n"
              "--@@ timeout = none\n"               ; 13
              "select 5\n"
              "\n"
              "--@ timeout = 1s\n"                  ; 16, a parameter
              "select 6\n")
    (should (eql (devtools-timeout-test--at 1) 5000))
    (should (eql (devtools-timeout-test--at 4) 600000))
    (should (eql (devtools-timeout-test--at 8) 7200000))
    (should (eql (devtools-timeout-test--at 11) 600000))
    (should-not (devtools-timeout-test--at 14))
    (should-not (devtools-timeout-test--at 17))))

(ert-deftest devtools-timeout-test-invalid-values ()
  (devtools-timeout-test--with-file "soon" 'unset "select 1\n"
    (should (string-match-p ":statement-timeout of local"
                            (cadr (should-error (devtools-timeout-test--at 1) :type 'user-error)))))
  (devtools-timeout-test--with-file 'unset "later" "select 1\n"
    (should (string-match-p ":statement-timeout of local/app"
                            (cadr (should-error (devtools-timeout-test--at 1) :type 'user-error)))))
  (devtools-timeout-test--with-file "30s" 'unset "--@@ timeout = 10 minutes\nselect 1\n"
    (should (string-match-p "--@@ timeout"
                            (cadr (should-error (devtools-timeout-test--at 2) :type 'user-error))))))

;;; What runs

(defmacro devtools-timeout-test--recording (&rest body)
  "Run BODY with `devtools-sql-execute' and the export recording calls in `calls'."
  (declare (indent 0))
  `(let (calls)
     (cl-letf (((symbol-function 'devtools-sql-execute)
                (lambda (&rest args) (push (cons 'execute args) calls)))
               ((symbol-function 'devtools-sql-export--run)
                (lambda (&rest args) (push (cons 'export args) calls))))
       ,@body)))

(defun devtools-timeout-test--sent-timeout (call)
  "Return the timeout CALL, recorded by `devtools-timeout-test--recording', had."
  (pcase (car call)
    ('execute (nth 8 (cdr call)))
    ('export (nth 9 (cdr call)))))

(ert-deftest devtools-timeout-test-run-and-export ()
  (devtools-timeout-test--with-file "30s" 'unset "--@@ timeout = 2min\nselect 1\n\nselect 2\n"
    (devtools-timeout-test--recording
      (call-interactively #'devtools-sql-run)
      (should (eql (devtools-timeout-test--sent-timeout (car calls)) 120000))
      (forward-line 3)
      (call-interactively #'devtools-sql-run)
      (should (equal (nth 3 (car calls)) "select 2"))
      (should (eql (devtools-timeout-test--sent-timeout (car calls)) 120000))
      (devtools-sql-export-query (point-min) (line-end-position 2) '("csv" "/tmp/x.csv" nil))
      (should (eq (caar calls) 'export))
      (should (eql (devtools-timeout-test--sent-timeout (car calls)) 120000))
      ;; Not the file's settings: the connection's or environment's.
      (devtools-sql-run-string "select 3")
      (should (eql (devtools-timeout-test--sent-timeout (car calls)) 30000))))
  (devtools-timeout-test--with-file 'unset 'unset "select 1\n"
    (devtools-timeout-test--recording
      (call-interactively #'devtools-sql-run)
      (should-not (devtools-timeout-test--sent-timeout (car calls)))))
  ;; An invalid value runs nothing, and asks nothing.
  (devtools-timeout-test--with-file "30s" 'unset "--@@ timeout = soon\nselect 1\n"
    (devtools-timeout-test--recording
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) (error "Asked for an export format"))))
        (should-error (call-interactively #'devtools-sql-run) :type 'user-error)
        (should-error (call-interactively #'devtools-sql-export-query) :type 'user-error)
        (should-error (devtools-sql-export-query (point-min) (point-max) '("csv" "/tmp/x.csv" nil))
                      :type 'user-error))
      (should-not calls))))

(ert-deftest devtools-timeout-test-run-with-timeout ()
  (with-temp-buffer
    (devtools-sql-query-mode 1)
    (should (eq (key-binding (kbd "C-c C-t")) #'devtools-sql-run-with-timeout)))
  (devtools-timeout-test--with-file "30s" 'unset "--@@ timeout = 10min\nselect 1\n"
    (devtools-timeout-test--recording
      (pcase-dolist (`(,answer . ,sent) '(("" . 600000) ("5s" . 5000) ("90" . 90000)
                                          ("0" . nil) ("none" . nil)))
        (let (prompt)
          (cl-letf (((symbol-function 'read-string)
                     (lambda (text &rest _) (setq prompt text) answer)))
            (call-interactively #'devtools-sql-run-with-timeout))
          (should (equal prompt "Timeout for this run (default 10min): "))
          (should (equal (cons answer (devtools-timeout-test--sent-timeout (car calls)))
                         (cons answer sent)))))
      (should (length= calls 5))
      ;; On the pool with a prefix argument, like C-c C-c.
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "1s")))
        (let ((current-prefix-arg '(4))
              (devtools-sql-query-files-use-session t))
          (call-interactively #'devtools-sql-run-with-timeout)))
      (should-not (nth 4 (cdar calls)))
      ;; An invalid answer runs nothing.
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "soon")))
        (should-error (call-interactively #'devtools-sql-run-with-timeout) :type 'user-error))
      (should (length= calls 6))))
  ;; With no timeout applying, the default offered is none.
  (devtools-timeout-test--with-file 'unset 'unset "select 1\n"
    (devtools-timeout-test--recording
      (let (prompt)
        (cl-letf (((symbol-function 'read-string)
                   (lambda (text &rest _) (setq prompt text) "")))
          (call-interactively #'devtools-sql-run-with-timeout))
        (should (equal prompt "Timeout for this run (default none): "))
        (should-not (devtools-timeout-test--sent-timeout (car calls))))))
  ;; A parameter without a value stops it before the question.
  (devtools-timeout-test--with-file 'unset 'unset "select :id\n"
    (devtools-timeout-test--recording
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) (error "Asked"))))
        (should-error (call-interactively #'devtools-sql-run-with-timeout) :type 'user-error))
      (should-not calls))))

;;; What the server gets, and what is kept

(defmacro devtools-timeout-test--with-fake-server (&rest body)
  "Run BODY with a fake server that records its requests in `requests'.
query/execute and query/export reply at once."
  (declare (indent 0))
  `(let ((requests nil)
         (devtools-sql--runs (make-hash-table :test #'equal)))
     (cl-letf (((symbol-function 'devtools-server) #'ignore)
               ((symbol-function 'devtools-server-running-p) #'ignore)
               ((symbol-function 'devtools-server-ensure-open)
                (lambda (_id _params callback) (funcall callback nil)))
               ((symbol-function 'devtools-server-request)
                (lambda (method params callback)
                  (push (cons method params) requests)
                  (funcall callback
                           (if (equal method "query/export")
                               (list :exported t :rows 1 :commands ["SELECT 1"])
                             (devtools-test--response (devtools-test--table '("n") '(("1")))))
                           nil))))
       ,@body)))

(ert-deftest devtools-timeout-test-execute-keeps-the-timeout ()
  (devtools-test--with-profiles
    (devtools-test--with-history
      (devtools-timeout-test--with-fake-server
        (let* ((conn (devtools-test--conn 'local "app"))
               (result (save-window-excursion
                         (devtools-sql-execute conn 'local "select 1" nil nil nil nil nil 30000)
                         (get-buffer "*SQL Result: local/app*"))))
          (unwind-protect
              (progn
                (should (equal (car (car requests)) "query/execute"))
                (should (eql (plist-get (cdr (car requests)) :timeoutMs) 30000))
                (should (eql (plist-get (buffer-local-value 'devtools-sql-result--info result)
                                        :timeout)
                             30000))
                (should (string-match-p "timeout 30s" (devtools-test--result-header result)))
                (should (eql (plist-get (car devtools-sql-history--entries) :timeout) 30000))
                ;; g repeats it.
                (with-current-buffer result
                  (let ((devtools-sql-result-allow-rerun 'all))
                    (save-window-excursion (devtools-sql-result-rerun))))
                (should (length= requests 2))
                (should (eql (plist-get (cdr (car requests)) :timeoutMs) 30000))
                ;; So does exporting all rows again.
                (with-current-buffer result
                  (let ((cut (devtools-test--table '("n") '(("1")) 5000)))
                    (setq devtools-sql-result--info
                          (thread-first devtools-sql-result--info
                                        (plist-put :results (list cut))
                                        (plist-put :result cut))))
                  (let ((devtools-sql-result-allow-rerun 'all))
                    (devtools-sql-export-result '("csv" "/tmp/devtools-timeout.csv" nil))))
                (should (equal (car (car requests)) "query/export"))
                (should (eql (plist-get (cdr (car requests)) :timeoutMs) 30000))
                (should (eql (plist-get (car devtools-sql-history--entries) :timeout) 30000))
                ;; Without one, none is sent, kept or shown.
                (save-window-excursion (devtools-sql-execute conn 'local "select 1"))
                (should-not (plist-member (cdr (car requests)) :timeoutMs))
                (should-not (string-match-p "timeout" (devtools-test--result-header result)))
                (should-not (plist-member (car devtools-sql-history--entries) :timeout)))
            (kill-buffer result)))))))

(ert-deftest devtools-timeout-test-history-reuses-the-timeout ()
  (devtools-test--with-profiles
    (let ((devtools-sql-result-allow-rerun 'all))
      (devtools-timeout-test--recording
        (devtools-sql-history-run (devtools-test--entry "select 1" :timeout 1500))
        (should (eql (devtools-timeout-test--sent-timeout (car calls)) 1500))
        (devtools-sql-history-run (devtools-test--entry "select 1"))
        (should-not (devtools-timeout-test--sent-timeout (car calls)))
        (devtools-sql-history-export-again
         (devtools-test--entry "select 1" :timeout 600000
                               :export '(:format "csv" :file "/tmp/devtools-timeout-none.csv")))
        (should (eq (caar calls) 'export))
        (should (eql (devtools-timeout-test--sent-timeout (car calls)) 600000)))))
  (let ((buffer (devtools-sql-history--show-entry (devtools-test--entry "select 1" :timeout 600000))))
    (unwind-protect
        (with-current-buffer buffer
          (should (string-match-p "^Timeout +10min$" (buffer-string))))
      (kill-buffer buffer))))

;;; Against a running Postgres (DEVTOOLS_PG_PORT)

(defmacro devtools-timeout-test--with-query-file (&rest body)
  "Open the local/app query file and run BODY in it, its schema loaded.
See `devtools-cancel-test--with-query-file'."
  (declare (indent 0))
  `(devtools-test--with-query-file
     (devtools-test--wait-for-schema conn 'local)
     ,@body))

(ert-deftest devtools-timeout-test-postgres-session ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-history
    (devtools-timeout-test--with-query-file
      (devtools-test--run "create temp table devtools_timeout_kept as select 1 as n")
      (insert "--@@ timeout = 300ms\nselect pg_sleep(30)\n")
      (goto-char (point-max))
      (forward-line -1)
      (let ((started (float-time)))
        (save-window-excursion (call-interactively #'devtools-sql-run))
        (let ((result (get-buffer "*SQL Result: local/app*")))
          (should (eq (devtools-test--wait-for-result result) 'failed))
          (should (< (- (float-time) started) 5))
          (should (string-match-p
                   "canceling statement due to statement timeout (devtools timeout 300ms)"
                   (devtools-test--result-text result)))
          (should (string-match-p "timeout 300ms" (devtools-test--result-header result)))
          (should (eql (plist-get (car devtools-sql-history--entries) :timeout) 300))
          (should-not devtools-sql--session-busy)
          (should (equal devtools-sql--tx-status "idle"))
          ;; The session is still there, temp table and all.
          (devtools-test--run "select n from devtools_timeout_kept")
          (should (eq (plist-get (buffer-local-value 'devtools-sql-result--info result) :state)
                      'done))
          (should (string-match-p "| 1 |" (devtools-test--result-text result))))))))

(ert-deftest devtools-timeout-test-postgres-key-overrides ()
  (skip-unless (devtools-test--server-p))
  (devtools-timeout-test--with-query-file
    ;; The file's timeout would stop it; none for this run lets it end.
    (insert "--@@ timeout = 100ms\nselect pg_sleep(0.5), 'slept'\n")
    (goto-char (point-max))
    (forward-line -1)
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "none")))
      (save-window-excursion (call-interactively #'devtools-sql-run-with-timeout)))
    (let ((result (get-buffer "*SQL Result: local/app*")))
      (should (eq (devtools-test--wait-for-result result) 'done))
      (should (string-match-p "slept" (devtools-test--result-text result)))
      (should-not (string-match-p "timeout" (devtools-test--result-header result))))))

(ert-deftest devtools-timeout-test-postgres-pool-export ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-export-file file
    (devtools-timeout-test--with-query-file
      (devtools-test--change-local-app :statement-timeout "300ms")
      (insert "select pg_sleep(30)\n")
      (let (messages)
        (cl-letf (((symbol-function 'message)
                   (lambda (format &rest args) (push (apply #'format-message format args) messages))))
          (devtools-sql-export-query (point-min) (point-max) (list "csv" file nil) t)
          (devtools-test--wait-for (lambda () (not (devtools-sql--source-runs (current-buffer))))))
        (should (seq-some (lambda (text)
                            (string-match-p "Export failed: .*statement timeout (devtools timeout 300ms)"
                                            text))
                          messages)))
      (should-not (file-exists-p file)))))

;;; devtools-timeout-test.el ends here
