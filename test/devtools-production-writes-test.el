;;; devtools-production-writes-test.el --- Confirming writes on production  -*- lexical-binding: t; -*-

;; Writes on a production connection that is not read-only ask first.
;; These tests stub the server, so they need no database.

;;; Code:

(require 'ert)
(require 'devtools)

(defmacro devtools-production-writes-test--with-writer (&rest body)
  "Run BODY in the query file of prod/writer, with the server stubbed.
`answer' is what `y-or-n-p' answers, `prompts' the prompts it got,
oldest first, and `sent' the methods that reached the server."
  (declare (indent 0))
  `(devtools-test--with-profiles
     (let* ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
            (devtools-sql-confirm-production-writes t)
            (devtools-sql-run-functions nil)
            (devtools-sql-after-execute-functions nil)
            (answer nil)
            (prompts nil)
            (sent nil)
            (query-buf (save-window-excursion
                         (devtools-sql-query (devtools-test--conn 'prod "writer")
                                             nil nil 'prod))))
       (cl-letf (((symbol-function 'y-or-n-p)
                  (lambda (prompt) (setq prompts (append prompts (list prompt))) answer))
                 ((symbol-function 'devtools-server) #'ignore)
                 ((symbol-function 'devtools-sql-server-run)
                  (lambda (_conn _profile method _params callback &optional _session)
                    (push method sent)
                    (funcall callback
                             (if (equal method "query/export")
                                 (list :exported t :rows 1 :commands ["SELECT 1"])
                               (devtools-test--response
                                (devtools-test--table '("n") '(("1")))))
                             nil))))
         (unwind-protect
             (with-current-buffer query-buf ,@body)
           (when-let* ((result (get-buffer "*SQL Result: prod/writer*")))
             (kill-buffer result))
           (with-current-buffer query-buf (set-buffer-modified-p nil))
           (kill-buffer query-buf)
           (delete-directory devtools-sql-query-directory t))))))

;;; Who is asked

(ert-deftest devtools-production-writes-test-who-is-asked ()
  (devtools-test--with-profiles
    (let ((devtools-sql-confirm-production-writes t)
          (devtools-sql-read-only-in-production t)
          (writer (devtools-test--conn 'prod "writer"))
          (reader (devtools-test--conn 'prod "app"))
          (local (devtools-test--conn 'local "app"))
          (write "delete from orders where id = 0"))
      ;; A write on a writable production connection asks, and no refuses.
      (let ((prompts (devtools-test--answering nil
                       (should-error (devtools-sql-confirm-write writer 'prod write)
                                     :type 'user-error))))
        (should (length= prompts 1))
        (should (string-match-p "\\`Run this write on prod/writer: delete from orders where id = 0\\? \\'"
                                (substring-no-properties (car prompts)))))
      (should (equal (devtools-test--answering t
                       (should (devtools-sql-confirm-write writer 'prod write)))
                     (list (concat "Run this write on prod/writer: " write "? "))))
      ;; Reads, read-only connections and other environments don't ask.
      (should-not (devtools-test--answering nil
                    (should-not (devtools-sql-confirm-write writer 'prod "select * from orders"))
                    (should-not (devtools-sql-confirm-write reader 'prod write))
                    (should-not (devtools-sql-confirm-write local 'local write))))
      ;; Off, nothing asks.
      (let ((devtools-sql-confirm-production-writes nil))
        (should-not (devtools-test--answering nil
                      (should-not (devtools-sql-confirm-write writer 'prod write)))))
      ;; Production connections are writable when the default is off.
      (let ((devtools-sql-read-only-in-production nil))
        (should (length= (devtools-test--answering t
                           (devtools-sql-confirm-write reader 'prod write))
                         1))))))

(ert-deftest devtools-production-writes-test-open-writable-connection-asks ()
  ;; The profile made it read-only, but its server connection was kept
  ;; open writable: the write would go through, so it asks.
  (devtools-test--with-profiles
    (let ((devtools-sql-confirm-production-writes t)
          (reader (devtools-test--conn 'prod "app")))
      (cl-letf (((symbol-function 'devtools-server-opened-params)
                 (lambda (id) (and (equal id "prod/app") '(:readOnly :json-false)))))
        (should (length= (devtools-test--answering t
                           (devtools-sql-confirm-write reader 'prod "truncate orders"))
                         1))))))

(ert-deftest devtools-production-writes-test-query-summary ()
  (should (equal (devtools-sql--query-summary "update orders set status = 'x'")
                 "update orders set status = 'x'"))
  ;; Comments and blank lines are skipped; more lines show as an ellipsis.
  (should (equal (devtools-sql--query-summary
                  "--# Void old orders\n\n  delete from orders\n  where created < now()")
                 "delete from orders …"))
  (should (equal (devtools-sql--query-summary (concat "update orders set note = '"
                                                      (make-string 80 ?x) "'"))
                 (concat "update orders set note = '" (make-string 33 ?x) "…")))
  (should (equal (devtools-sql--query-summary "-- only a comment") "-- only a comment")))

;;; Every way of running a query asks

(ert-deftest devtools-production-writes-test-run ()
  (devtools-production-writes-test--with-writer
    (insert "delete from orders where id = 0\n")
    (goto-char (point-min))
    (save-window-excursion
      (should-error (call-interactively #'devtools-sql-run) :type 'user-error))
    (should (length= prompts 1))
    (should-not sent)
    ;; Refused before the result buffer was touched.
    (should-not (get-buffer "*SQL Result: prod/writer*"))
    (setq answer t)
    (save-window-excursion (call-interactively #'devtools-sql-run))
    (should (length= prompts 2))
    (should (equal sent '("query/execute")))
    ;; A read runs without asking.
    (save-window-excursion (devtools-sql-run-string "select 1"))
    (should (length= prompts 2))
    (should (equal sent '("query/execute" "query/execute")))))

(ert-deftest devtools-production-writes-test-run-string ()
  (devtools-production-writes-test--with-writer
    (save-window-excursion
      (should-error (devtools-sql-run-string "update orders set status = status")
                    :type 'user-error))
    (should (length= prompts 1))
    (should-not sent))
  ;; Outside a query file, on the connection picked.
  (devtools-production-writes-test--with-writer
    (with-temp-buffer
      (let ((devtools--current-profile 'prod))
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "writer")))
          (save-window-excursion
            (should-error (devtools-sql-run-string "update orders set status = status")
                          :type 'user-error)))))
    (should (length= prompts 1))
    (should-not sent)))

(ert-deftest devtools-production-writes-test-rerun ()
  (devtools-production-writes-test--with-writer
    (let ((devtools-sql-result-allow-rerun 'all))
      (setq answer t)
      (save-window-excursion (devtools-sql-run-string "update orders set status = status"))
      (should (equal sent '("query/execute")))
      (setq answer nil)
      (with-current-buffer "*SQL Result: prod/writer*"
        (save-window-excursion
          (should-error (devtools-sql-result-rerun) :type 'user-error)))
      (should (length= prompts 2))
      (should (equal sent '("query/execute"))))))

(ert-deftest devtools-production-writes-test-export-query-asks-before-the-file ()
  (devtools-production-writes-test--with-writer
    (insert "update orders set status = status returning *\n")
    (goto-char (point-min))
    (let ((targets 0))
      (cl-letf (((symbol-function 'devtools-sql-export--read-target)
                 (lambda (&rest _) (setq targets (1+ targets)) (list "csv" "/tmp/x.csv" nil))))
        ;; No: neither the file nor the server is asked anything.
        (should-error (call-interactively #'devtools-sql-export-query) :type 'user-error)
        (should (= targets 0))
        (should (length= prompts 1))
        (should-not sent)
        ;; Yes: asked once, before the file.
        (setq answer t)
        (call-interactively #'devtools-sql-export-query)
        (should (= targets 1))
        (should (length= prompts 2))
        (should (equal sent '("query/export"))))
      ;; Called from Lisp, the run itself asks.
      (setq answer nil)
      (should-error (devtools-sql-export-query (point-min) (point-max) '("csv" "/tmp/x.csv" nil))
                    :type 'user-error)
      (should (length= prompts 3))
      (should (equal sent '("query/export"))))))

(ert-deftest devtools-production-writes-test-export-result-rerun ()
  (devtools-production-writes-test--with-writer
    (let ((devtools-sql-result-allow-rerun 'all)
          (targets 0))
      (cl-letf (((symbol-function 'devtools-sql-server-run)
                 ;; Only the first of 3 rows, so exporting runs it again.
                 (lambda (_conn _profile method _params callback &optional _session)
                   (push method sent)
                   (funcall callback (devtools-test--response
                                      (devtools-test--table '("n") '(("1")) 3))
                            nil)))
                ((symbol-function 'devtools-sql-export--read-target)
                 (lambda (&rest _) (setq targets (1+ targets)) (list "csv" "/tmp/x.csv" nil))))
        (setq answer t)
        (save-window-excursion (devtools-sql-run-string "update orders set n = n returning n"))
        (setq answer nil)
        (with-current-buffer "*SQL Result: prod/writer*"
          (should-error (call-interactively #'devtools-sql-export-result) :type 'user-error)
          (should (= targets 0))
          (should (length= prompts 2))
          (should (equal sent '("query/execute")))
          ;; The rows already fetched are written without running anything.
          (let ((current-prefix-arg '(4))
                (file (make-temp-file "devtools-export" nil ".csv")))
            (unwind-protect
                (cl-letf (((symbol-function 'devtools-sql-export--read-target)
                           (lambda (&rest _) (list "csv" file nil))))
                  (call-interactively #'devtools-sql-export-result))
              (delete-file file)))
          (should (length= prompts 2))
          (should (equal sent '("query/execute"))))))))

(ert-deftest devtools-production-writes-test-history ()
  (devtools-production-writes-test--with-writer
    (let* ((devtools-sql-result-allow-rerun 'all)
           (file (make-temp-file "devtools-export" nil ".csv"))
           (entry (list :time (float-time) :profile 'prod :connection "writer"
                        :sql "delete from orders where id = 0 returning *" :target 'pool
                        :export (list :format "csv" :file file))))
      (unwind-protect
          (progn
            (should-error (devtools-sql-history-run entry) :type 'user-error)
            (should (length= prompts 1))
            ;; The write is asked about before overwriting the file.
            (should-error (devtools-sql-history-export-again entry) :type 'user-error)
            (should (length= prompts 2))
            (should (string-prefix-p "Run this write on prod/writer" (nth 1 prompts)))
            (should-not sent)
            ;; Yes to both: asked once each.
            (setq answer t)
            (devtools-sql-history-export-again entry)
            (should (equal (cddr prompts)
                           (list (concat "Run this write on prod/writer: "
                                         "delete from orders where id = 0 returning *? ")
                                 (format "Overwrite %s? " (abbreviate-file-name file)))))
            (should (equal sent '("query/export"))))
        (delete-file file)))))

(provide 'devtools-production-writes-test)
;;; devtools-production-writes-test.el ends here
