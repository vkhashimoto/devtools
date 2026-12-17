;;; devtools-temp-result-test.el --- Tests for temporary result and response buffers  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el and
;; test/devtools-http-test.el first for their helpers.  C-u C-u C-c C-c
;; runs a query, or sends a request, into a new result or response
;; buffer of its own.  With DEVTOOLS_PG_PORT set (demo database
;; running), the integration tests run queries on Postgres; with
;; devtools-server on the path, they send requests to an HTTP server run
;; by Emacs itself.

;;; Code:

(require 'ert)
(require 'devtools)

(defun devtools-temp-result-test--kill-temporary ()
  "Kill every temporary result or response buffer."
  (dolist (buffer (buffer-list))
    (when (string-match-p " (temp [0-9]+)\\*\\'" (buffer-name buffer))
      (kill-buffer buffer))))

(defun devtools-temp-result-test--temporary-names ()
  "Return the names of the live temporary buffers, sorted."
  (sort (seq-filter (lambda (name) (string-match-p " (temp [0-9]+)\\*\\'" name))
                    (mapcar #'buffer-name (buffer-list)))
        #'string<))

(defun devtools-temp-result-test--quit (buffer quit)
  "Show BUFFER in the selected window and call QUIT there."
  (save-window-excursion
    (switch-to-buffer buffer)
    (funcall quit)))

;;; Names and prefixes

(ert-deftest devtools-temp-result-test-buffer-name ()
  (devtools-temp-result-test--kill-temporary)
  (should (equal (devtools-temporary-buffer-name "*SQL Result: prod/app*")
                 "*SQL Result: prod/app (temp 1)*"))
  (let ((one (get-buffer-create "*SQL Result: prod/app (temp 1)*"))
        (three (get-buffer-create "*SQL Result: prod/app (temp 3)*")))
    (unwind-protect
        (progn
          ;; The smallest number no buffer has.
          (should (equal (devtools-temporary-buffer-name "*SQL Result: prod/app*")
                         "*SQL Result: prod/app (temp 2)*"))
          ;; Another file's buffers do not count.
          (should (equal (devtools-temporary-buffer-name "*HTTP Response: prod/api*")
                         "*HTTP Response: prod/api (temp 1)*"))
          ;; A % in a name is no format directive.
          (should (equal (devtools-temporary-buffer-name "*SQL Result: a%s/b*")
                         "*SQL Result: a%s/b (temp 1)*")))
      (kill-buffer one)
      (kill-buffer three))))

(ert-deftest devtools-temp-result-test-prefixes ()
  ;; C-u C-u asks for a temporary buffer, not for the other connection.
  (should (devtools-sql--prefix-temporary-p '(16)))
  (should-not (devtools-sql--prefix-other-p '(16)))
  (dolist (arg '((4) (64) 2 -))
    (should (devtools-sql--prefix-other-p arg))
    (should-not (devtools-sql--prefix-temporary-p arg)))
  (should-not (devtools-sql--prefix-other-p nil))
  (should-not (devtools-sql--prefix-temporary-p nil))
  (should (devtools-http--prefix-temporary-p '(16)))
  (should-not (devtools-http--prefix-temporary-p '(4)))
  (should-not (devtools-http--prefix-temporary-p nil)))

;;; The result buffer

(ert-deftest devtools-temp-result-test-result-start ()
  (devtools-temp-result-test--kill-temporary)
  (let* ((devtools-profiles '((local)))
         (file-name "*SQL Result: local/app*")
         (one (save-window-excursion
                (devtools-sql-result-start '(:name "app") 'local #'ignore "select 1" nil nil nil nil t)))
         (two (save-window-excursion
                (devtools-sql-result-start '(:name "app") 'local #'ignore "select 2" nil nil nil nil t))))
    (unwind-protect
        (progn
          (should (equal (buffer-name one) "*SQL Result: local/app (temp 1)*"))
          (should (equal (buffer-name two) "*SQL Result: local/app (temp 2)*"))
          ;; The file's result buffer is not made.
          (should-not (get-buffer file-name))
          (with-current-buffer one
            (should devtools-sql-result--temporary)
            (should (string-match-p "app \\[temp\\]  running"
                                    (devtools-sql-result--header-line))))
          ;; A run again in it: the same buffer, still temporary after its
          ;; modes are set again.
          (should (eq (save-window-excursion
                        (devtools-sql-result-start '(:name "app") 'local #'ignore "select 3"
                                                   nil nil nil nil one))
                      one))
          (devtools-sql-result-show one (devtools-test--response
                                         (devtools-test--table '("n") '(("3"))))
                                    0.1)
          (with-current-buffer one
            (should devtools-sql-result--temporary)
            (should (equal (plist-get devtools-sql-result--info :sql) "select 3"))
            (should (eq (key-binding "q") #'devtools-sql-result-quit))
            (should (equal (devtools-sql-result--quit-description) "Kill this temporary buffer")))
          ;; A temporary buffer killed since: a new one.
          (kill-buffer two)
          (setq two (save-window-excursion
                      (devtools-sql-result-start '(:name "app") 'local #'ignore "select 4"
                                                 nil nil nil nil two)))
          (should (equal (buffer-name two) "*SQL Result: local/app (temp 2)*"))
          ;; q kills a temporary buffer...
          (devtools-temp-result-test--quit one #'devtools-sql-result-quit)
          (should-not (buffer-live-p one))
          ;; ...not the file's.
          (let ((file (save-window-excursion
                        (devtools-sql-result-start '(:name "app") 'local #'ignore "select 1"))))
            (unwind-protect
                (progn
                  (should (equal (buffer-name file) file-name))
                  (with-current-buffer file
                    (should-not devtools-sql-result--temporary)
                    (should-not (string-match-p "temp" (devtools-sql-result--header-line)))
                    (should (equal (devtools-sql-result--quit-description) "Close window")))
                  (devtools-temp-result-test--quit file #'devtools-sql-result-quit)
                  (should (buffer-live-p file)))
              (kill-buffer file))))
      (devtools-temp-result-test--kill-temporary))))

;;; Runs from a query file, the server stubbed

(defmacro devtools-temp-result-test--with-stub (&rest body)
  "Run BODY in the local/app query file, the server stubbed.
Each run is answered at once with one row holding the number of the
run, from 1.  `sent' lists the runs, newest first, as (SQL
SESSION-BUFFER)."
  (declare (indent 0))
  `(devtools-test--with-profiles
     (let* ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
            (devtools-sql-query-files-use-session t)
            (devtools-sql-run-functions nil)
            (sent nil)
            (query-buf (save-window-excursion
                         (devtools-sql-query (devtools-test--conn 'local "app")))))
       (cl-letf (((symbol-function 'devtools-server) #'ignore)
                 ((symbol-function 'devtools-sql-server-run)
                  (lambda (_conn _profile _method params callback &optional session-buffer)
                    (push (list (plist-get params :sql) session-buffer) sent)
                    (funcall callback
                             (devtools-test--response
                              (devtools-test--table '("run") (list (list (number-to-string
                                                                          (length sent))))
                                                    100))
                             nil))))
         (unwind-protect
             (with-current-buffer query-buf ,@body)
           (devtools-temp-result-test--kill-temporary)
           (when-let* ((result (get-buffer "*SQL Result: local/app*")))
             (kill-buffer result))
           (with-current-buffer query-buf (set-buffer-modified-p nil))
           (kill-buffer query-buf)
           (delete-directory devtools-sql-query-directory t))))))

(defun devtools-temp-result-test--run-key (prefix)
  "Run the query at point as C-c C-c with the prefix argument PREFIX does."
  (let ((current-prefix-arg prefix))
    (save-window-excursion (call-interactively #'devtools-sql-run))))

(defun devtools-temp-result-test--rows (buffer)
  "Return the body of the result BUFFER."
  (with-current-buffer buffer (devtools-test--body)))

(defun devtools-temp-result-test--shows (buffer run)
  "Return non-nil if the result BUFFER shows the row of the stubbed RUN alone."
  (equal (devtools-temp-result-test--rows buffer)
         (format "| run |\n|-----|\n| %3d |\n" run)))

(ert-deftest devtools-temp-result-test-sql-prefixes ()
  (devtools-temp-result-test--with-stub
    (insert "select 1\n")
    (goto-char (point-min))
    (let ((query (current-buffer))
          (file "*SQL Result: local/app*"))
      ;; No prefix: the session, the file's buffer.
      (devtools-temp-result-test--run-key nil)
      (should (equal (car sent) (list "select 1" query)))
      (should (devtools-temp-result-test--shows file 1))
      ;; C-u C-u: the session still, a new buffer; the file's is untouched.
      (devtools-temp-result-test--run-key '(16))
      (should (equal (car sent) (list "select 1" query)))
      (should (equal (devtools-temp-result-test--temporary-names)
                     '("*SQL Result: local/app (temp 1)*")))
      (should (devtools-temp-result-test--shows "*SQL Result: local/app (temp 1)*" 2))
      (should (devtools-temp-result-test--shows file 1))
      (should (string-match-p "\\[temp\\].*session"
                              (with-current-buffer "*SQL Result: local/app (temp 1)*"
                                (devtools-sql-result--header-line))))
      ;; C-u alone: the pool, in the file's buffer, as before.
      (devtools-temp-result-test--run-key '(4))
      (should (equal (car sent) (list "select 1" nil)))
      (should (devtools-temp-result-test--shows file 3))
      (should (eq (plist-get (buffer-local-value 'devtools-sql-result--info (get-buffer file))
                             :target)
                  'pool))
      ;; With the pool by default, C-u C-u runs on the pool, C-u on the session.
      (let ((devtools-sql-query-files-use-session nil))
        (devtools-temp-result-test--run-key '(16))
        (should (equal (car sent) (list "select 1" nil)))
        (devtools-temp-result-test--run-key '(4))
        (should (equal (car sent) (list "select 1" query))))
      (should (equal (devtools-temp-result-test--temporary-names)
                     '("*SQL Result: local/app (temp 1)*" "*SQL Result: local/app (temp 2)*")))
      (should (devtools-temp-result-test--shows file 5))
      ;; C-u C-u C-c C-t too, the timeout asked for.
      (cl-letf (((symbol-function 'devtools-sql--read-timeout) (lambda (_default) 0)))
        (let ((current-prefix-arg '(16)))
          (save-window-excursion (call-interactively #'devtools-sql-run-with-timeout))))
      (should (equal (car sent) (list "select 1" query)))
      (should (devtools-temp-result-test--shows "*SQL Result: local/app (temp 3)*" 6))
      (should (devtools-temp-result-test--shows file 5)))))

(ert-deftest devtools-temp-result-test-sql-rerun-and-fetch-more ()
  (devtools-temp-result-test--with-stub
    (insert "select 1\n")
    (goto-char (point-min))
    (let ((query (current-buffer))
          (file "*SQL Result: local/app*")
          (temp "*SQL Result: local/app (temp 1)*")
          (devtools-sql-result-max-rows 1))
      (devtools-temp-result-test--run-key nil)
      (devtools-temp-result-test--run-key '(16))
      ;; g in the temporary buffer runs into it, on the session.
      (with-current-buffer temp
        (save-window-excursion (devtools-sql-result-rerun)))
      (should (equal (car sent) (list "select 1" query)))
      (should (devtools-temp-result-test--shows temp 3))
      (should (devtools-temp-result-test--shows file 1))
      ;; M too: the rows it shows are those of the temporary buffer, the
      ;; next ones added to them.
      (with-current-buffer temp
        (save-window-excursion (devtools-sql-result-fetch-more)))
      (should (equal (devtools-temp-result-test--rows temp)
                     "| run |\n|-----|\n|   3 |\n|   4 |\n"))
      (should (equal (devtools-temp-result-test--rows file)
                     "| run |\n|-----|\n|   1 |\n"))
      ;; No other buffer was made, and C-c C-c goes to the file's again.
      (should (equal (devtools-temp-result-test--temporary-names) (list temp)))
      (devtools-temp-result-test--run-key nil)
      (should (devtools-temp-result-test--shows file 5))
      (should (equal (devtools-temp-result-test--rows temp)
                     "| run |\n|-----|\n|   3 |\n|   4 |\n")))))

;;; On Postgres

(ert-deftest devtools-temp-result-test-postgres ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (unwind-protect
        (let ((file (lambda () (get-buffer "*SQL Result: local/app*"))))
          (insert "select 'kept' as which\n\nselect 'temporary' as which\n\nselect pg_sleep(30)\n")
          (goto-char (point-min))
          (devtools-temp-result-test--run-key nil)
          (should (eq (devtools-test--wait-for-result (funcall file)) 'done))
          ;; Two temporary runs, two buffers; the file's keeps its rows.
          (search-forward "'temporary'")
          (devtools-temp-result-test--run-key '(16))
          (should (eq (devtools-test--wait-for-result
                       (get-buffer "*SQL Result: local/app (temp 1)*"))
                      'done))
          (devtools-temp-result-test--run-key '(16))
          (let ((one (get-buffer "*SQL Result: local/app (temp 1)*"))
                (two (get-buffer "*SQL Result: local/app (temp 2)*")))
            (should (eq (devtools-test--wait-for-result two) 'done))
            (should (string-match-p "temporary" (devtools-test--result-text one)))
            (should (string-match-p "temporary" (devtools-test--result-text two)))
            (should (string-match-p "kept" (devtools-test--result-text (funcall file))))
            (should (string-match-p "\\[temp\\].*session" (devtools-test--result-header one)))
            ;; g runs again in the temporary buffer.
            (let ((run (plist-get (buffer-local-value 'devtools-sql-result--info one) :run)))
              (with-current-buffer one
                (save-window-excursion (devtools-sql-result-rerun)))
              (should (eq (devtools-test--wait-for-result one) 'done))
              (should-not (eq run (plist-get (buffer-local-value 'devtools-sql-result--info one)
                                             :run))))
            (should (string-match-p "temporary" (devtools-test--result-text one)))
            (should (string-match-p "kept" (devtools-test--result-text (funcall file))))
            (should (equal (devtools-temp-result-test--temporary-names)
                           '("*SQL Result: local/app (temp 1)*"
                             "*SQL Result: local/app (temp 2)*")))
            ;; q kills it.
            (devtools-temp-result-test--quit one #'devtools-sql-result-quit)
            (should-not (buffer-live-p one)))
          ;; C-c C-k in the file cancels a temporary run.
          (search-forward "pg_sleep")
          (devtools-temp-result-test--run-key '(16))
          (let ((sleep (get-buffer "*SQL Result: local/app (temp 1)*")))
            (should (string-match-p "pg_sleep"
                                    (plist-get (buffer-local-value 'devtools-sql-result--info sleep)
                                               :sql)))
            (accept-process-output nil 0.3)
            (devtools-sql-cancel)
            (should (eq (devtools-test--wait-for-result sleep) 'failed))
            (should (string-match-p "canceling statement" (devtools-test--result-text sleep))))
          (should (string-match-p "kept" (devtools-test--result-text (funcall file)))))
      (devtools-temp-result-test--kill-temporary))))

;;; HTTP

(ert-deftest devtools-temp-result-test-http ()
  (skip-unless (executable-find devtools-server-program))
  (let ((count 0))
    (devtools-http-test--with-server
        (lambda (_request)
          (devtools-http-test--reply "text/plain" (format "reply %d" (cl-incf count))))
      (unwind-protect
          (let ((body (lambda (buffer)
                        ;; The last line, the body.
                        (with-current-buffer buffer
                          (car (last (split-string (string-trim-right (buffer-string)) "\n"))))))
                (send (lambda (prefix)
                        (let ((current-prefix-arg prefix))
                          (save-window-excursion (call-interactively #'devtools-http-send))))))
            (insert "## Get\nGET /orders\n#!\n")
            (devtools-http-test--goto "GET")
            (funcall send nil)
            (should (eq (devtools-http-test--wait (get-buffer response)) 'done))
            (should (equal (funcall body response) "reply 1"))
            ;; Two temporary sends, two buffers; the file's keeps its reply.
            (funcall send '(16))
            (should (eq (devtools-http-test--wait
                         (get-buffer "*HTTP Response: local/api (temp 1)*"))
                        'done))
            (funcall send '(16))
            (let ((one (get-buffer "*HTTP Response: local/api (temp 1)*"))
                  (two (get-buffer "*HTTP Response: local/api (temp 2)*")))
              (should (eq (devtools-http-test--wait two) 'done))
              (should (equal (funcall body one) "reply 2"))
              (should (equal (funcall body two) "reply 3"))
              (should (equal (funcall body response) "reply 1"))
              (with-current-buffer one
                (should (string-match-p "api \\[temp\\]  GET" (devtools-http-response--header-line)))
                (should (eq (key-binding "q") #'devtools-http-response-quit))
                ;; g sends again into it.
                (save-window-excursion (devtools-http-response-rerun)))
              (should (eq (devtools-http-test--wait one) 'done))
              (should (equal (funcall body one) "reply 4"))
              (should (equal (funcall body two) "reply 3"))
              (should (equal (funcall body response) "reply 1"))
              ;; C-u alone sends as without prefix, into the file's buffer.
              (funcall send '(4))
              (should (eq (devtools-http-test--wait (get-buffer response)) 'done))
              (should (equal (funcall body response) "reply 5"))
              (should (equal (devtools-temp-result-test--temporary-names)
                             '("*HTTP Response: local/api (temp 1)*"
                               "*HTTP Response: local/api (temp 2)*")))
              (with-current-buffer response
                (should-not devtools-http-response--temporary)
                (should-not (string-match-p "temp" (devtools-http-response--header-line))))
              ;; q kills a temporary buffer, not the file's.
              (devtools-temp-result-test--quit one #'devtools-http-response-quit)
              (should-not (buffer-live-p one))
              (devtools-temp-result-test--quit response #'devtools-http-response-quit)
              (should (get-buffer response))))
        (devtools-temp-result-test--kill-temporary)))))

(defun devtools-temp-result-test--token ()
  "A cached token, for invalidate-on to drop."
  (devtools-http-cached 'devtools-temp-result-test--token "tok"))

(ert-deftest devtools-temp-result-test-http-resend ()
  ;; Sent once more after invalidate-on: into the temporary buffer again.
  (skip-unless (executable-find devtools-server-program))
  (let ((count 0)
        (devtools-http--cache (make-hash-table :test #'equal)))
    (devtools-http-test--with-server
        (lambda (_)
          (if (= (cl-incf count) 1)
              "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            (devtools-http-test--reply "text/plain" "ok")))
      (unwind-protect
          (progn
            (insert "## Resend\n#@@ invalidate-on = 401\n#@@ resend = true\nGET /r\nX-Token: {{(devtools-temp-result-test--token)}}\n#!\n")
            (devtools-http-test--goto "GET")
            (let ((current-prefix-arg '(16)))
              (save-window-excursion (call-interactively #'devtools-http-send)))
            (let ((temp (get-buffer "*HTTP Response: local/api (temp 1)*")))
              (should (eq (devtools-http-test--wait temp) 'done))
              (should (= count 2))
              (should (string-match-p "\\[temp\\].*200 OK.*resent after 401"
                                      (with-current-buffer temp (devtools-http-response--header-line)))))
            (should (equal (devtools-temp-result-test--temporary-names)
                           '("*HTTP Response: local/api (temp 1)*")))
            (should-not (get-buffer response)))
        (devtools-temp-result-test--kill-temporary)))))

(provide 'devtools-temp-result-test)
;; With what came after: C-c C-s, the time it ran, C-c C-r.
(ert-deftest devtools-temp-result-test-statement-time-and-back ()
  (devtools-temp-result-test--kill-temporary)
  (devtools-parameters-test--in-query-buffer
      "--# Two\n--@ id = 7\nselect 1;\nselect :id;\n--!\n"
    (let (calls)
      (cl-letf (((symbol-function 'devtools-sql-execute)
                 (lambda (&rest args) (push args calls))))
        ;; C-u C-u C-c C-s: the statement alone, into a new buffer, on
        ;; what a run without prefix uses.
        (search-forward "select :id")
        (let ((current-prefix-arg '(16)))
          (call-interactively #'devtools-sql-run-statement))
        (pcase-let ((`(,_ ,_ ,query ,_ ,use-session ,_ ,_ ,_ ,_ ,into) (car calls)))
          (should (equal query "select 7;"))
          (should (eq use-session (devtools-sql--use-session-p nil)))
          (should (eq into t)))
        ;; C-u alone: the pool, the file's buffer.
        (let ((current-prefix-arg '(4)))
          (call-interactively #'devtools-sql-run-statement))
        (pcase-let ((`(,_ ,_ ,_ ,_ ,use-session ,_ ,_ ,_ ,_ ,into) (car calls)))
          (should (eq use-session (devtools-sql--use-session-p t)))
          (should-not into)))))
  ;; A temporary buffer's header line: [temp], and when it ran.
  (let* ((devtools-profiles '((local)))
         (buffer (save-window-excursion
                   (devtools-sql-result-start '(:name "app") 'local #'ignore "select 1"
                                              nil nil nil (float-time) t))))
    (unwind-protect
        (with-current-buffer buffer
          (devtools-sql-result-show buffer (devtools-test--response
                                            (devtools-test--table '("n") '(("1"))))
                                    0.1)
          (should (string-match-p "app \\[temp\\]  1 row  .*  ran [0-9:]+"
                                  (substring-no-properties (devtools-sql-result--header-line)))))
      (kill-buffer buffer))))

;;; devtools-temp-result-test.el ends here

;;; Focus: a new temporary buffer is selected, and closing it goes back

(defmacro devtools-temp-result-test--alone (buffer &rest body)
  "Run BODY with BUFFER alone on the frame, selected; restore the windows after."
  (declare (indent 1))
  `(save-window-excursion
     (delete-other-windows)
     (switch-to-buffer ,buffer)
     ,@body))

(defun devtools-temp-result-test--layout ()
  "Return the buffers of the frame's windows, in order."
  (mapcar #'window-buffer (window-list nil 'no-minibuf (frame-first-window))))

(defun devtools-temp-result-test--press (prefix command)
  "Call COMMAND with PREFIX in the selected window's buffer, as a key would."
  (with-current-buffer (window-buffer)
    (let ((current-prefix-arg prefix))
      (call-interactively command))))

(ert-deftest devtools-temp-result-test-sql-focus-and-q ()
  (devtools-temp-result-test--with-stub
    (insert "select 1\n")
    (goto-char (point-min))
    (let ((query (current-buffer))
          (temp "*SQL Result: local/app (temp 1)*"))
      (devtools-temp-result-test--alone query
        (let ((window (selected-window)))
          ;; C-u C-u C-c C-c: the new buffer's window is selected.
          (devtools-temp-result-test--press '(16) #'devtools-sql-run)
          (should (eq (window-buffer) (get-buffer temp)))
          (should-not (eq (selected-window) window))
          (should (equal (devtools-temp-result-test--layout) (list query (get-buffer temp))))
          ;; The rows arrive there, without moving the focus.
          (should (devtools-temp-result-test--shows temp 1))
          (should (eq (window-buffer) (get-buffer temp)))
          ;; g in it runs there, still selected.
          (devtools-temp-result-test--press nil #'devtools-sql-result-rerun)
          (should (devtools-temp-result-test--shows temp 2))
          (should (eq (window-buffer) (get-buffer temp)))
          ;; q: the buffer and its window go, the file's window is selected.
          (devtools-temp-result-test--press nil #'devtools-sql-result-quit)
          (should-not (get-buffer temp))
          (should (eq (selected-window) window))
          (should (equal (devtools-temp-result-test--layout) (list query)))
          ;; The file's result buffer is only shown, as before.
          (devtools-temp-result-test--press nil #'devtools-sql-run)
          (should (eq (selected-window) window))
          (should (eq (window-buffer) query))
          (should (get-buffer-window "*SQL Result: local/app*")))))))

(ert-deftest devtools-temp-result-test-sql-focus-kill ()
  (devtools-temp-result-test--with-stub
    (insert "select 1\n")
    (goto-char (point-min))
    (let ((query (current-buffer))
          (temp "*SQL Result: local/app (temp 1)*"))
      (devtools-temp-result-test--alone query
        (let ((window (selected-window)))
          ;; Killed from its window (C-x k): as q.
          (devtools-temp-result-test--press '(16) #'devtools-sql-run)
          (should (eq (window-buffer) (get-buffer temp)))
          (kill-buffer temp)
          (should (eq (selected-window) window))
          (should (equal (devtools-temp-result-test--layout) (list query)))
          ;; Killed from the file's window: its window goes, the focus stays.
          (devtools-temp-result-test--press '(16) #'devtools-sql-run)
          (select-window window)
          (kill-buffer temp)
          (should (eq (selected-window) window))
          (should (equal (devtools-temp-result-test--layout) (list query))))))))

(ert-deftest devtools-temp-result-test-sql-focus-layout-back ()
  ;; A window showing another buffer: as it was after q, the file's
  ;; window selected again.
  (devtools-temp-result-test--with-stub
    (insert "select 1\n")
    (goto-char (point-min))
    (let ((query (current-buffer))
          (other (get-buffer-create " *devtools other*")))
      (unwind-protect
          (devtools-temp-result-test--alone query
            (let ((window (selected-window)))
              (set-window-buffer (split-window window nil 'below) other)
              (let ((before (devtools-temp-result-test--layout)))
                (devtools-temp-result-test--press '(16) #'devtools-sql-run)
                (should (eq (window-buffer) (get-buffer "*SQL Result: local/app (temp 1)*")))
                (devtools-temp-result-test--press nil #'devtools-sql-result-quit)
                (should (eq (selected-window) window))
                (should (equal (devtools-temp-result-test--layout) before)))))
        (kill-buffer other)))))

(ert-deftest devtools-temp-result-test-sql-focus-not-stolen ()
  ;; A run again in a temporary buffer (a resend, fetching all rows
  ;; again) shows it without taking the focus from where it went.
  (devtools-temp-result-test--with-stub
    (insert "select 1\n")
    (goto-char (point-min))
    (let ((query (current-buffer))
          (temp "*SQL Result: local/app (temp 1)*"))
      (devtools-temp-result-test--alone query
        (let ((window (selected-window)))
          (devtools-temp-result-test--press '(16) #'devtools-sql-run)
          (select-window window)
          (with-current-buffer temp
            (funcall devtools-sql-result--rerun-function))
          (should (devtools-temp-result-test--shows temp 2))
          (should (eq (selected-window) window))
          (should (get-buffer-window temp))
          ;; Several queries, from a region of --# blocks: selected too.
          (kill-buffer temp)
          (erase-buffer)
          (insert "--# One\nselect 1\n--!\n\n--# Two\nselect 2\n--!\n")
          (let ((transient-mark-mode t))
            (set-mark (point-min))
            (goto-char (point-max))
            (devtools-temp-result-test--press '(16) #'devtools-sql-run))
          (should (eq (window-buffer) (get-buffer temp)))
          (should (= (length (plist-get (buffer-local-value 'devtools-sql-result--info
                                                            (get-buffer temp))
                                        :units))
                     2)))))))

(ert-deftest devtools-temp-result-test-http-focus ()
  (skip-unless (executable-find devtools-server-program))
  (let ((count 0)
        (devtools-http--cache (make-hash-table :test #'equal)))
    (devtools-http-test--with-server
        (lambda (_)
          (if (= (cl-incf count) 2)
              "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            (devtools-http-test--reply "text/plain" "ok")))
      (unwind-protect
          (let ((file (current-buffer))
                (temp "*HTTP Response: local/api (temp 1)*"))
            (insert "## Get\nGET /orders\n#!\n\n## Resend\n#@@ invalidate-on = 401\n#@@ resend = true\nGET /r\nX-Token: {{(devtools-temp-result-test--token)}}\n#!\n")
            (devtools-http-test--goto "/orders")
            (devtools-temp-result-test--alone file
              (let ((window (selected-window)))
                ;; Selected as it is sent; the reply arrives there.
                (devtools-temp-result-test--press '(16) #'devtools-http-send)
                (should (eq (window-buffer) (get-buffer temp)))
                (should (eq (devtools-http-test--wait (get-buffer temp)) 'done))
                (should (eq (window-buffer) (get-buffer temp)))
                ;; q: back to the file's window, the temporary one gone.
                (devtools-temp-result-test--press nil #'devtools-http-response-quit)
                (should-not (get-buffer temp))
                (should (eq (selected-window) window))
                (should (equal (devtools-temp-result-test--layout) (list file)))
                ;; Back in the file before the reply: the resend after
                ;; invalidate-on does not take the focus.
                (with-current-buffer file (devtools-http-test--goto "/r"))
                (devtools-temp-result-test--press '(16) #'devtools-http-send)
                (should (eq (window-buffer) (get-buffer temp)))
                (select-window window)
                (should (eq (devtools-http-test--wait (get-buffer temp)) 'done))
                (should (= count 3))
                (should (eq (selected-window) window))
                ;; Killed from its window: as q.
                (select-window (get-buffer-window temp))
                (kill-buffer temp)
                (should (eq (selected-window) window))
                (should (equal (devtools-temp-result-test--layout) (list file)))
                ;; The file's response buffer is only shown, as before.
                (devtools-temp-result-test--press nil #'devtools-http-send)
                (should (eq (selected-window) window))
                (should (eq (devtools-http-test--wait (get-buffer response)) 'done)))))
        (devtools-temp-result-test--kill-temporary)))))
