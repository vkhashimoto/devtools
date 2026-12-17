;;; devtools-sql-result-time-test.el --- Tests for when queries ran  -*- lexical-binding: t; -*-

;; Uses the helpers of test/devtools-test.el, which run-tests.sh loads
;; first.  The tests at the end run queries on the demo database
;; (DEVTOOLS_PG_PORT).

;;; Code:

(require 'ert)
(require 'devtools)

(defconst devtools-sql-result-time-test--ran
  (float-time (encode-time (list 5 32 14 4 3 2026 nil -1 nil)))
  "2026-03-04 14:32:05, local time, as a float time.")

(defmacro devtools-sql-result-time-test--at (time &rest body)
  "Run BODY with `float-time' of no argument returning TIME."
  (declare (indent 1))
  `(let ((fake-now ,time)
         (real-float-time (symbol-function 'float-time)))
     (cl-letf (((symbol-function 'float-time)
                (lambda (&optional time) (if time (funcall real-float-time time) fake-now))))
       ,@body)))

(defmacro devtools-sql-result-time-test--with-buffer (&rest body)
  "Run BODY in a result buffer of local/app, running since 14:32:05."
  (declare (indent 0))
  `(let* ((devtools-profiles '((local)))
          (buffer (save-window-excursion
                    (devtools-sql-result-start '(:name "app") 'local #'ignore "select 1"
                                               nil nil nil devtools-sql-result-time-test--ran))))
     (unwind-protect
         (with-current-buffer buffer ,@body)
       (when (buffer-live-p buffer) (kill-buffer buffer)))))

(defun devtools-sql-result-time-test--header-line (seconds)
  "Return this buffer's header line SECONDS after the query ran, without faces."
  (devtools-sql-result-time-test--at (+ devtools-sql-result-time-test--ran seconds)
    (substring-no-properties (devtools-sql-result--header-line))))

(defun devtools-sql-result-time-test--show ()
  "Show a one-row result in this buffer, as if it took 0.1s."
  (devtools-sql-result-show (current-buffer)
                            (devtools-test--response (devtools-test--table '("n") '(("1"))))
                            0.1))

;;; Shared with response buffers

(ert-deftest devtools-sql-result-time-test-texts ()
  (let ((ran devtools-sql-result-time-test--ran))
    (pcase-dolist (`(,seconds . ,text)
                   '((0 . nil) (0.9 . nil) (1 . "1s") (3.4 . "3s") (59.9 . "59s")
                     (60 . "1min 00s") (125 . "2min 05s") (3725 . "62min 05s")))
      (should (equal (cons seconds (devtools-header-time-running-text ran (+ ran seconds)))
                     (cons seconds text))))
    (should (equal (devtools-header-time-text ran (+ ran 3600)) "14:32:05"))
    ;; Before today: the date first.
    (should (equal (devtools-header-time-text ran (+ ran 86400)) "2026-03-04 14:32:05"))
    (let ((devtools-header-time-format "%H:%M"))
      (should (equal (devtools-header-time-text ran ran) "14:32"))
      (should (equal (devtools-header-time-text ran (+ ran (* 3 86400))) "2026-03-04 14:32")))
    ;; The response buffer's former option sets it still.
    (with-suppressed-warnings ((obsolete devtools-http-response-time-format))
      (let ((devtools-http-response-time-format "%R"))
        (should (equal (devtools-header-time-text ran ran) "14:32"))))))

;;; The header line

(ert-deftest devtools-sql-result-time-test-header-line ()
  (devtools-sql-result-time-test--with-buffer
    (should (string-suffix-p "app  running...  ran 14:32:05"
                             (devtools-sql-result-time-test--header-line 0.5)))
    (let ((line (devtools-sql-result-time-test--at (+ devtools-sql-result-time-test--ran 3.4)
                  (devtools-sql-result--header-line))))
      (should (string-suffix-p "app  running... 3s  ran 14:32:05" (substring-no-properties line)))
      (should (eq (get-text-property (- (length line) 1) 'face line) 'shadow)))
    (should (string-suffix-p "app  running... 2min 05s  ran 14:32:05"
                             (devtools-sql-result-time-test--header-line 125)))
    ;; Done: the outcome and the time taken as before, then when it ran,
    ;; before where it ran and the marks.
    (devtools-sql-result-time-test--show)
    (should (string-search "app  1 row  0.10s  ran 14:32:05   Marked: "
                           (devtools-sql-result-time-test--header-line 3.4)))
    (should (string-search "app  1 row  0.10s  ran 2026-03-04 14:32:05   Marked: "
                           (devtools-sql-result-time-test--header-line 86400)))
    (setq devtools-sql-result--info
          (thread-first devtools-sql-result--info
                        (plist-put :target 'pool) (plist-put :timeout 5000)))
    (should (string-search "app  1 row  0.10s  ran 14:32:05  pool  timeout 5s   Marked: "
                           (devtools-sql-result-time-test--header-line 3.4)))
    (let ((devtools-header-time-format "%H:%M"))
      (should (string-search "0.10s  ran 14:32  pool  timeout 5s   Marked: "
                             (devtools-sql-result-time-test--header-line 3.4))))
    ;; Failed: when it ran all the same.
    (devtools-sql-result-show-error (current-buffer) '(:code -32001 :message "boom") 0.1)
    (should (string-suffix-p "app  failed  ran 14:32:05  pool  timeout 5s"
                             (devtools-sql-result-time-test--header-line 3.4)))))

(ert-deftest devtools-sql-result-time-test-started-default ()
  ;; Without a time given, now.
  (let ((buffer (devtools-sql-result-time-test--at devtools-sql-result-time-test--ran
                  (save-window-excursion
                    (devtools-sql-result-start '(:name "app") 'local #'ignore "select 1")))))
    (unwind-protect
        (should (eql (plist-get (buffer-local-value 'devtools-sql-result--info buffer) :started)
                     devtools-sql-result-time-test--ran))
      (kill-buffer buffer))))

;;; The timer

(ert-deftest devtools-sql-result-time-test-timer-stops ()
  ;; Done, or failed.
  (dolist (end (list #'devtools-sql-result-time-test--show
                     (lambda () (devtools-sql-result-show-error
                                 (current-buffer) '(:code -32001 :message "boom") 0.1))))
    (devtools-sql-result-time-test--with-buffer
      (let ((timer devtools-sql-result--timer))
        (should (memq timer timer-list))
        (funcall end)
        (should-not devtools-sql-result--timer)
        (should-not (memq timer timer-list)))))
  ;; Run again while it runs: the run before's timer goes, though
  ;; `org-mode' starts anew.
  (devtools-sql-result-time-test--with-buffer
    (let ((timer devtools-sql-result--timer))
      (save-window-excursion
        (devtools-sql-result-start '(:name "app") 'local #'ignore "select 1"))
      (should-not (memq timer timer-list))
      (should (memq devtools-sql-result--timer timer-list))
      (should-not (eq devtools-sql-result--timer timer))
      (should (> (plist-get devtools-sql-result--info :started) devtools-sql-result-time-test--ran))
      ;; Its hook too, so killing it stops the new one.
      (setq timer devtools-sql-result--timer)
      (kill-buffer)
      (should-not (memq timer timer-list))))
  ;; Killed while it runs.
  (let (timer)
    (devtools-sql-result-time-test--with-buffer
      (setq timer devtools-sql-result--timer)
      (kill-buffer))
    (should timer)
    (should-not (memq timer timer-list))))

(ert-deftest devtools-sql-result-time-test-tick ()
  (devtools-sql-result-time-test--with-buffer
    (let ((updates 0)
          (timer devtools-sql-result--timer))
      (cl-letf (((symbol-function 'force-mode-line-update)
                 (lambda (&optional _) (cl-incf updates))))
        ;; Hidden, nothing to refresh, but it keeps ticking.
        (funcall (timer--function timer))
        (should (= updates 0))
        (should (memq timer timer-list))
        (save-window-excursion
          (set-window-buffer (selected-window) (current-buffer))
          (funcall (timer--function timer))
          (should (= updates 1)))
        ;; No longer running, however that came: it stops.
        (setq devtools-sql-result--info (plist-put devtools-sql-result--info :state 'done))
        (funcall (timer--function timer))
        (should (= updates 1))
        (should-not (memq timer timer-list))
        (should-not devtools-sql-result--timer)))))

;;; Against a running Postgres (DEVTOOLS_PG_PORT)

(defmacro devtools-sql-result-time-test--with-query-file (&rest body)
  "Run BODY in the local/app query file, its schema loaded.
`entries' holds what `devtools-sql-run-functions' got, newest first."
  (declare (indent 0))
  `(let* ((entries nil)
          (devtools-sql-run-functions (list (lambda (entry) (push entry entries)))))
     (devtools-test--with-query-file
       (devtools-test--wait-for-schema conn 'local)
       ,@body)))

(defun devtools-sql-result-time-test--started (buffer)
  "Return when the query of the result BUFFER ran."
  (plist-get (buffer-local-value 'devtools-sql-result--info buffer) :started))

(defun devtools-sql-result-time-test--check (buffer entries before)
  "Check the run of BUFFER started after BEFORE, as ENTRIES' first says.
Return when it ran."
  (let ((started (devtools-sql-result-time-test--started buffer)))
    (should (<= before started (float-time)))
    ;; The history says the same.
    (should (eql (plist-get (car entries) :time) started))
    (should (string-match-p (concat "  [0-9.]+s  ran " (regexp-quote (format-time-string "%T" started))
                                    "  session")
                            (devtools-test--result-header buffer)))
    started))

(ert-deftest devtools-sql-result-time-test-postgres-run ()
  (skip-unless (devtools-test--server-p))
  (devtools-sql-result-time-test--with-query-file
    (let* ((devtools-sql-result-max-rows 2)
           (devtools-sql-result-allow-rerun 'reads)
           (before (float-time))
           (result (devtools-test--run "select generate_series(1, 5) as n"))
           (started (devtools-sql-result-time-test--check result entries before)))
      (with-current-buffer result
        (should-not devtools-sql-result--timer)
        ;; `g' runs it anew, now.
        (save-window-excursion (devtools-sql-result-rerun))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (> (devtools-sql-result-time-test--started result) started))
        (setq started (devtools-sql-result-time-test--check result entries started))
        ;; So does `M'.
        (save-window-excursion (devtools-sql-result-fetch-more))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (string-match-p "first 4 rows, more to fetch" (devtools-test--result-header result)))
        (should (> (devtools-sql-result-time-test--started result) started))
        (devtools-sql-result-time-test--check result entries started)))))

(ert-deftest devtools-sql-result-time-test-postgres-failed-and-running ()
  (skip-unless (devtools-test--server-p))
  (devtools-sql-result-time-test--with-query-file
    (let* ((before (float-time))
           (result (devtools-test--run "select nope")))
      (should (eq (plist-get (buffer-local-value 'devtools-sql-result--info result) :state) 'failed))
      (let ((started (devtools-sql-result-time-test--started result)))
        (should (<= before started (float-time)))
        (should (eql (plist-get (car entries) :time) started))
        (should (string-match-p (concat "  failed  ran " (regexp-quote (format-time-string "%T" started)))
                                (devtools-test--result-header result)))))
    ;; While it runs: when it ran, then cancelled.
    (save-window-excursion (devtools-sql-run-string "select pg_sleep(30)"))
    (let ((result (get-buffer "*SQL Result: local/app*")))
      (with-current-buffer result
        (should (eq (plist-get devtools-sql-result--info :state) 'running))
        (should (memq devtools-sql-result--timer timer-list))
        (should (string-match-p (concat "  running\\.\\.\\.[ 0-9s]*  ran "
                                        (regexp-quote (format-time-string
                                                       "%T" (devtools-sql-result-time-test--started result)))
                                        "  session")
                                (devtools-test--result-header result))))
      ;; Cancelled once Postgres runs it, as a cancel before does nothing.
      (devtools-test--wait-for
       (lambda ()
         (seq-some (lambda (id) (eq (plist-get (gethash id devtools-sql--runs) :state) 'sent))
                   (devtools-sql--source-runs (current-buffer)))))
      (let ((deadline (+ (float-time) 0.3)))
        (while (< (float-time) deadline)
          (accept-process-output nil 0.05)))
      (devtools-sql-cancel)
      (should (eq (devtools-test--wait-for-result result) 'failed))
      (with-current-buffer result
        (should-not devtools-sql-result--timer)
        (should (string-match-p "  failed  ran " (devtools-test--result-header result))))
      (should (eql (plist-get (car entries) :time) (devtools-sql-result-time-test--started result))))))

(provide 'devtools-sql-result-time-test)
;;; devtools-sql-result-time-test.el ends here
