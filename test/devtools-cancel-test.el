;;; devtools-cancel-test.el --- Tests for cancelling queries  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers.  With DEVTOOLS_PG_PORT set (demo database running), the
;; integration tests cancel queries on Postgres.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-sql-export)

(ert-deftest devtools-cancel-test-keys ()
  (with-temp-buffer
    (devtools-sql-query-mode 1)
    (should (eq (key-binding (kbd "C-c C-k")) #'devtools-sql-cancel)))
  (let ((buffer (save-window-excursion
                  (devtools-sql-result-start '(:name "app") 'local #'ignore "select 1"))))
    (unwind-protect
        (with-current-buffer buffer
          ;; While the query runs, the result keys are off, but not `k'.
          (should devtools-sql-result-running-mode)
          (should-not devtools-sql-result-mode)
          (should (eq (key-binding "k") #'devtools-sql-result-cancel))
          (should (eq (key-binding "?") #'devtools-sql-result-dispatch))
          (let ((devtools-profiles '((local))))
            (devtools-sql-result-show buffer (devtools-test--response
                                              (devtools-test--table '("n") '(("1"))))
                                      0.1))
          (should-not devtools-sql-result-running-mode)
          (should devtools-sql-result-mode)
          (should (eq (key-binding "k") #'devtools-sql-result-cancel))
          (should (eq (key-binding "n") #'devtools-sql-result-next-row)))
      (kill-buffer buffer))))

(ert-deftest devtools-cancel-test-nothing-running ()
  (with-temp-buffer
    (devtools-sql-query-mode 1)
    (should-error (devtools-sql-cancel) :type 'user-error))
  (devtools-test--with-result (devtools-test--response (devtools-test--table '("n") '(("1"))))
    (setq devtools-sql-result--cancel-function (lambda () t))
    (should-error (devtools-sql-result-cancel) :type 'user-error))
  (let ((buffer (save-window-excursion
                  (devtools-sql-result-start '(:name "app") 'local #'ignore "select 1"))))
    (unwind-protect
        (with-current-buffer buffer
          ;; Running, but nothing to cancel, or it ended meanwhile.
          (should-error (devtools-sql-result-cancel) :type 'user-error)
          (setq devtools-sql-result--cancel-function #'ignore)
          (should-error (devtools-sql-result-cancel) :type 'user-error)
          (let (cancelled)
            (setq devtools-sql-result--cancel-function (lambda () (setq cancelled t)))
            (devtools-sql-result-cancel)
            (should cancelled)))
      (kill-buffer buffer))))

(ert-deftest devtools-cancel-test-before-it-is-sent ()
  ;; Cancelled while the connection opens: it is never sent.
  (devtools-test--with-profiles
    (let ((devtools-sql--runs (make-hash-table :test #'equal))
          (source (generate-new-buffer " query"))
          opened sent reply)
      (unwind-protect
          (cl-letf (((symbol-function 'devtools-server-ensure-open)
                     (lambda (_id _params callback) (setq opened callback)))
                    ((symbol-function 'devtools-server-request)
                     (lambda (&rest args) (push args sent))))
            (let ((id (devtools-sql-new-run-id source)))
              (devtools-sql-server-run (devtools-test--conn 'local "app") 'local "query/execute"
                                       (list :sql "select 1" :runId id)
                                       (lambda (result error) (setq reply (list result error))))
              (should (equal (devtools-sql--source-runs source) (list id)))
              (with-current-buffer source (devtools-sql-cancel))
              (funcall opened nil)
              (should-not sent)
              (should (equal reply (list nil devtools-sql--cancelled-error)))
              (should-not (devtools-sql-cancel-run id))
              (should-not (devtools-sql--source-runs source))))
        (kill-buffer source)))))

(ert-deftest devtools-cancel-test-sent-run ()
  ;; Once sent, cancelling asks the server; the run ends with its reply.
  (devtools-test--with-profiles
    (let ((devtools-sql--runs (make-hash-table :test #'equal))
          sent finish)
      (cl-letf (((symbol-function 'devtools-server-ensure-open)
                 (lambda (_id _params callback) (funcall callback nil)))
                ((symbol-function 'devtools-server-running-p) (lambda () t))
                ((symbol-function 'devtools-server-request)
                 (lambda (method params callback)
                   (push (list method params) sent)
                   (when (equal method "query/execute") (setq finish callback)))))
        (let ((id (devtools-sql-new-run-id)))
          (devtools-sql-server-run (devtools-test--conn 'local "app") 'local "query/execute"
                                   (list :sql "select 1" :runId id) #'ignore)
          (should (devtools-sql-cancel-run id))
          (should (equal (car sent) (list "query/cancel" (list :runId id))))
          (funcall finish nil '(:message "canceling statement due to user request"))
          (should-not (devtools-sql-cancel-run id)))))))

;;; Against a running Postgres (DEVTOOLS_PG_PORT)

(defun devtools-cancel-test--wait-until-sent (buffer)
  "Wait until a run started from BUFFER is on the server, and has started."
  (devtools-test--wait-for
   (lambda ()
     (seq-some (lambda (id) (eq (plist-get (gethash id devtools-sql--runs) :state) 'sent))
               (devtools-sql--source-runs buffer))))
  (let ((deadline (+ (float-time) 0.3)))
    (while (< (float-time) deadline)
      (accept-process-output nil 0.05))))

(defmacro devtools-cancel-test--with-query-file (&rest body)
  "Open the local/app query file and run BODY in it, its schema loaded.
Loading the schema opens the connection; a run started meanwhile would
open it a second time, which can close the session it just opened."
  (declare (indent 0))
  `(devtools-test--with-query-file
     (devtools-test--wait-for-schema conn 'local)
     ,@body))

(defun devtools-cancel-test--start (query &optional other)
  "Start QUERY in the current query buffer; return its result buffer.
OTHER is as for `devtools-sql-run-string'.  It returns once the server
runs the query."
  (save-window-excursion (devtools-sql-run-string query other))
  (devtools-cancel-test--wait-until-sent (current-buffer))
  (get-buffer "*SQL Result: local/app*"))

(ert-deftest devtools-cancel-test-postgres-session-keeps-state ()
  (skip-unless (devtools-test--server-p))
  (devtools-cancel-test--with-query-file
    (devtools-test--run "create temp table devtools_cancel_kept as select 1 as n")
    (let ((result (devtools-cancel-test--start "select pg_sleep(30)")))
      (should devtools-sql--session-busy)
      (devtools-sql-cancel)
      (should (eq (devtools-test--wait-for-result result) 'failed))
      (should (string-match-p "canceling statement due to user request"
                              (devtools-test--result-text result)))
      (should-not devtools-sql--session-busy)
      (should-not (devtools-sql--source-runs (current-buffer)))
      ;; The session is still there, temp table and all.
      (should (eq (plist-get (buffer-local-value 'devtools-sql-result--info
                                                 (devtools-test--run "select n from devtools_cancel_kept"))
                             :state)
                  'done))
      (should (string-match-p "| 1 |" (devtools-test--result-text result))))
    (should-error (devtools-sql-cancel) :type 'user-error)))

(ert-deftest devtools-cancel-test-postgres-transaction-fails ()
  (skip-unless (devtools-test--server-p))
  (devtools-cancel-test--with-query-file
    (devtools-test--run "begin")
    (let ((result (devtools-cancel-test--start "select pg_sleep(30)")))
      ;; `k' in the result buffer, while it runs.
      (with-current-buffer result
        (call-interactively (key-binding "k")))
      (should (eq (devtools-test--wait-for-result result) 'failed))
      (should (string-match-p "transaction failed" (devtools-test--result-header result)))
      (should (equal devtools-sql--tx-status "failed"))
      (devtools-test--run "rollback")
      (should (equal devtools-sql--tx-status "idle")))))

(ert-deftest devtools-cancel-test-postgres-pool-run ()
  (skip-unless (devtools-test--server-p))
  (devtools-cancel-test--with-query-file
    (let ((result (devtools-cancel-test--start "select pg_sleep(30)" t)))
      (should (eq (plist-get (buffer-local-value 'devtools-sql-result--info result) :target) 'pool))
      (devtools-sql-cancel)
      (should (eq (devtools-test--wait-for-result result) 'failed))
      (should (string-match-p "canceling statement" (devtools-test--result-text result)))
      (with-current-buffer result
        (should-error (devtools-sql-result-cancel) :type 'user-error)))))

(ert-deftest devtools-cancel-test-postgres-export ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-export-file file
    (devtools-cancel-test--with-query-file
      (insert "select pg_sleep(30)\n")
      (devtools-sql-export-query (point-min) (point-max) (list "csv" file nil))
      (devtools-cancel-test--wait-until-sent (current-buffer))
      (devtools-sql-cancel)
      (devtools-test--wait-for (lambda () (not (devtools-sql--source-runs (current-buffer)))))
      (should-not (devtools-sql--source-runs (current-buffer)))
      (should-not devtools-sql--session-busy)
      (should-not (file-exists-p file)))))

;;; devtools-cancel-test.el ends here
