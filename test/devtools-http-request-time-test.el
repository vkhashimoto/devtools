;;; devtools-http-request-time-test.el --- Tests for when requests were sent  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers.  With devtools-server on the path, the integration tests send
;; requests to an HTTP server run by Emacs itself.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-http-test
         (expand-file-name "devtools-http-test" (file-name-directory (or load-file-name buffer-file-name))))

(defconst devtools-http-request-time-test--sent
  (float-time (encode-time (list 5 32 14 4 3 2026 nil -1 nil)))
  "2026-03-04 14:32:05, local time, as a float time.")

(defmacro devtools-http-request-time-test--at (time &rest body)
  "Run BODY with `float-time' of no argument returning TIME."
  (declare (indent 1))
  `(let ((fake-now ,time)
         (real-float-time (symbol-function 'float-time)))
     (cl-letf (((symbol-function 'float-time)
                (lambda (&optional time) (if time (funcall real-float-time time) fake-now))))
       ,@body)))

(defmacro devtools-http-request-time-test--with-buffer (&rest body)
  "Run BODY in a response buffer of local/api, sending since 14:32:05."
  (declare (indent 0))
  `(let ((buffer (save-window-excursion
                   (devtools-http-response-start
                    '(:name "api") 'local '(:method "GET" :url "http://api.test/x")
                    nil #'ignore nil devtools-http-request-time-test--sent))))
     (unwind-protect
         (with-current-buffer buffer ,@body)
       (when (buffer-live-p buffer) (kill-buffer buffer)))))

(defun devtools-http-request-time-test--header-line (seconds)
  "Return this buffer's header line SECONDS after the request was sent."
  (devtools-http-request-time-test--at (+ devtools-http-request-time-test--sent seconds)
    (devtools-http-response--header-line)))

(defun devtools-http-request-time-test--tick ()
  "Run this buffer's timer as it would run, once."
  (funcall (timer--function devtools-http-response--timer)))

;;; The header line

(ert-deftest devtools-http-request-time-test-texts ()
  (let ((sent devtools-http-request-time-test--sent))
    (pcase-dolist (`(,seconds . ,text)
                   '((0 . nil) (0.9 . nil) (1 . "1s") (3.4 . "3s") (59.9 . "59s")
                     (60 . "1min 00s") (125 . "2min 05s") (3725 . "62min 05s")))
      (should (equal (cons seconds (devtools-http-response--running-text sent (+ sent seconds)))
                     (cons seconds text))))
    (should (equal (devtools-http-response--sent-text sent (+ sent 3600)) "14:32:05"))
    ;; Sent before today: the date first.
    (should (equal (devtools-http-response--sent-text sent (+ sent 86400)) "2026-03-04 14:32:05"))
    (let ((devtools-http-response-time-format "%H:%M"))
      (should (equal (devtools-http-response--sent-text sent sent) "14:32"))
      (should (equal (devtools-http-response--sent-text sent (+ sent (* 3 86400))) "2026-03-04 14:32")))))

(ert-deftest devtools-http-request-time-test-header-line ()
  (devtools-http-request-time-test--with-buffer
    (should (string-suffix-p "GET http://api.test/x  sending…  sent 14:32:05"
                             (devtools-http-request-time-test--header-line 0.5)))
    (let ((line (devtools-http-request-time-test--header-line 3.4)))
      (should (string-suffix-p "  sending… 3s  sent 14:32:05" line))
      (should (eq (get-text-property (- (length line) 1) 'face line) 'shadow)))
    ;; Answered: the outcome as before, then when it was sent.
    (devtools-http-test--response-show devtools-http-test--response-json)
    (should (string-suffix-p "  200 OK  5 ms  7 B  sent 14:32:05"
                             (devtools-http-request-time-test--header-line 3.4)))
    (should (string-suffix-p "  sent 2026-03-04 14:32:05"
                             (devtools-http-request-time-test--header-line 86400)))
    (setq devtools-http-response--info
          (thread-first devtools-http-response--info
                        (plist-put :resent 401) (plist-put :dropped 1)
                        (plist-put :request '(:method "GET" :url "http://api.test/x" :timeout 5000))))
    (should (string-suffix-p "  200 OK  5 ms  7 B  sent 14:32:05  resent after 401  1 cached value dropped  timeout 5s"
                             (devtools-http-request-time-test--header-line 3.4)))
    (devtools-http-response-show-error (current-buffer) '(:code -32001 :message "request cancelled") 0.1)
    (should (string-match-p "  failed  sent 14:32:05  resent after 401"
                            (devtools-http-request-time-test--header-line 3.4)))))

(ert-deftest devtools-http-request-time-test-started-default ()
  ;; Without a time given, now.
  (let ((buffer (devtools-http-request-time-test--at devtools-http-request-time-test--sent
                  (save-window-excursion
                    (devtools-http-response-start '(:name "api") 'local '(:method "GET" :url "/x")
                                                  nil #'ignore)))))
    (unwind-protect
        (should (eql (plist-get (buffer-local-value 'devtools-http-response--info buffer) :started)
                     devtools-http-request-time-test--sent))
      (kill-buffer buffer))))

;;; The timer

(ert-deftest devtools-http-request-time-test-timer-stops ()
  ;; Answered, failed, or sent again while it runs.
  (dolist (end (list (lambda () (devtools-http-test--response-show devtools-http-test--response-json))
                     (lambda () (devtools-http-response-show-error
                                 (current-buffer) '(:code -32001 :message "request cancelled") 0.1))))
    (devtools-http-request-time-test--with-buffer
      (let ((timer devtools-http-response--timer))
        (should (memq timer timer-list))
        (funcall end)
        (should-not devtools-http-response--timer)
        (should-not (memq timer timer-list)))))
  (devtools-http-request-time-test--with-buffer
    (let ((timer devtools-http-response--timer))
      (save-window-excursion
        (devtools-http-response-start '(:name "api") 'local '(:method "GET" :url "http://api.test/x")
                                      nil #'ignore))
      (should-not (memq timer timer-list))
      (should (memq devtools-http-response--timer timer-list))
      (should-not (eq devtools-http-response--timer timer))
      (should (> (plist-get devtools-http-response--info :started) devtools-http-request-time-test--sent))))
  ;; Killed while it runs.
  (let (timer)
    (devtools-http-request-time-test--with-buffer
      (setq timer devtools-http-response--timer)
      (kill-buffer))
    (should timer)
    (should-not (memq timer timer-list))))

(ert-deftest devtools-http-request-time-test-tick ()
  (devtools-http-request-time-test--with-buffer
    (let ((updates 0)
          (timer devtools-http-response--timer))
      (cl-letf (((symbol-function 'force-mode-line-update)
                 (lambda (&optional _) (cl-incf updates))))
        ;; Hidden, nothing to refresh, but it keeps ticking.
        (devtools-http-request-time-test--tick)
        (should (= updates 0))
        (should (memq timer timer-list))
        (save-window-excursion
          (set-window-buffer (selected-window) (current-buffer))
          (devtools-http-request-time-test--tick)
          (should (= updates 1)))
        ;; No longer waiting, however that came: it stops.
        (setq devtools-http-response--info (plist-put devtools-http-response--info :state 'done))
        (devtools-http-request-time-test--tick)
        (should (= updates 1))
        (should-not (memq timer timer-list))
        (should-not devtools-http-response--timer))))
  ;; Its buffer gone without the hook: it stops too.
  (devtools-http-request-time-test--with-buffer
    (let ((timer devtools-http-response--timer))
      (remove-hook 'kill-buffer-hook #'devtools-http-response--stop-timer t)
      (kill-buffer)
      (should (memq timer timer-list))
      (funcall (timer--function timer))
      (should-not (memq timer timer-list)))))

;;; Against devtools-server

(defvar devtools-http-request-time-test--timers nil
  "Timers `devtools-http-response--start-timer' made, newest first.")

(defun devtools-http-request-time-test--record-timer (timer)
  "Record TIMER, made by `devtools-http-response--start-timer'; return it."
  (push timer devtools-http-request-time-test--timers)
  timer)

(defmacro devtools-http-request-time-test--with-server (respond &rest body)
  "Run BODY as `devtools-http-test--with-server' does, then check no timer is left.
`entries' holds what `devtools-http-send-functions' got, newest first."
  (declare (indent 1))
  `(let ((devtools-http-request-time-test--timers nil)
         (entries nil))
     (advice-add 'devtools-http-response--start-timer :filter-return
                 #'devtools-http-request-time-test--record-timer)
     (unwind-protect
         (let ((devtools-http-send-functions (list (lambda (entry) (push entry entries)))))
           (devtools-http-test--with-server ,respond ,@body))
       (advice-remove 'devtools-http-response--start-timer
                      #'devtools-http-request-time-test--record-timer))
     (should devtools-http-request-time-test--timers)
     (should-not (seq-some (lambda (timer) (memq timer timer-list))
                           devtools-http-request-time-test--timers))))

(defun devtools-http-request-time-test--started (buffer)
  "Return when the request of the response BUFFER was sent."
  (plist-get (buffer-local-value 'devtools-http-response--info buffer) :started))

(ert-deftest devtools-http-request-time-test-send ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-request-time-test--with-server
      (lambda (request) (devtools-http-test--reply "text/plain" request))
    (insert "## Get\nGET /orders\n#!\n")
    (devtools-http-test--goto "GET")
    (let ((before (float-time)))
      (save-window-excursion (devtools-http-send))
      (with-current-buffer response
        (should devtools-http-response--timer)
        (should (eq (devtools-http-test--wait (current-buffer)) 'done))
        (should-not devtools-http-response--timer)
        (let ((started (devtools-http-request-time-test--started (current-buffer))))
          (should (<= before started (float-time)))
          ;; The history says the same.
          (should (eql (plist-get (car entries) :time) started))
          (should (string-match-p (concat "  200 OK  [0-9]+ ms  [0-9.]+ [k]?B  #[0-9]+  sent "
                                          (regexp-quote (format-time-string "%T" started)))
                                  (devtools-http-response--header-line)))
          ;; g sends it anew, now.
          (save-window-excursion (devtools-http-response-rerun))
          (should (eq (devtools-http-test--wait (current-buffer)) 'done))
          (should (> (devtools-http-request-time-test--started (current-buffer)) started))
          (should (eql (plist-get (car entries) :time)
                       (devtools-http-request-time-test--started (current-buffer)))))))))

(ert-deftest devtools-http-request-time-test-cancel-and-kill ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-request-time-test--with-server #'ignore
    (insert "## Slow\nGET /slow\n#!\n")
    (devtools-http-test--goto "GET")
    ;; Cancelled.
    (save-window-excursion (devtools-http-send))
    (should (buffer-local-value 'devtools-http-response--timer (get-buffer response)))
    (accept-process-output nil 0.1)
    (devtools-http-cancel)
    (should (eq (devtools-http-test--wait (get-buffer response)) 'error))
    (with-current-buffer response
      (should-not devtools-http-response--timer)
      (should (string-match-p "  failed  sent " (devtools-http-response--header-line))))
    ;; Its buffer killed while it runs.
    (save-window-excursion (devtools-http-send))
    (let ((timer (buffer-local-value 'devtools-http-response--timer (get-buffer response))))
      (should (memq timer timer-list))
      (kill-buffer response)
      (should-not (memq timer timer-list)))
    (accept-process-output nil 0.1)
    (devtools-http-cancel)
    (let ((deadline (+ (float-time) 10)))
      (while (and (< (float-time) deadline) (< (length entries) 2))
        (accept-process-output nil 0.05)))
    (should (= (length entries) 2))))

(defvar devtools-http-request-time-test--count 0
  "How many times `devtools-http-request-time-test--token' computed a token.")

(defun devtools-http-request-time-test--token ()
  "Return a new token, cached."
  (devtools-http-cached 'devtools-http-request-time-test--token
    (format "tok-%d" (cl-incf devtools-http-request-time-test--count))))

(ert-deftest devtools-http-request-time-test-resend ()
  (skip-unless (executable-find devtools-server-program))
  (let ((devtools-http--cache (make-hash-table :test #'equal))
        (devtools-http-request-time-test--count 0))
    (devtools-http-request-time-test--with-server
        (lambda (request)
          (if (string-match-p "^Authorization: Bearer tok-1\r$" request)
              "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            (devtools-http-test--reply "text/plain" "ok")))
      (insert "## Resend\n#@@ invalidate-on = 401\n#@@ resend = true\nGET /orders\nAuthorization: Bearer {{(devtools-http-request-time-test--token)}}\n#!\n")
      (devtools-http-test--goto "GET")
      (save-window-excursion (devtools-http-send))
      (should (eq (devtools-http-test--wait (get-buffer response)) 'done))
      ;; Sent twice: the response buffer says when the second one was.
      (should (= (length entries) 2))
      (pcase-let ((`(,second ,first) entries))
        (should (eql (plist-get first :status) 401))
        (should (eql (plist-get second :resent) 401))
        (should (> (plist-get second :time) (plist-get first :time)))
        (should (eql (devtools-http-request-time-test--started (get-buffer response))
                     (plist-get second :time))))
      (should (= (length devtools-http-request-time-test--timers) 2)))))

(provide 'devtools-http-request-time-test)
;;; devtools-http-request-time-test.el ends here
