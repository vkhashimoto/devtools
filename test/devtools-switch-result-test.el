;;; devtools-switch-result-test.el --- Tests for C-c C-r between a file and its result  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el and
;; test/devtools-http-test.el first for their helpers.  C-c C-r in a
;; query or request file goes to its result or response buffer, and
;; there back to the file, point where it was.

;;; Code:

(require 'ert)
(require 'devtools)

(defmacro devtools-switch-result-test--one-window (&rest body)
  "Run BODY in a single window, the window configuration restored after.
`switch-to-buffer' there shows a buffer at its point: not at the one
it had when the window showed it last, as a file opened in it had."
  (declare (indent 0))
  `(save-window-excursion
     (delete-other-windows)
     (let ((switch-to-buffer-preserve-window-point nil))
       ,@body)))

(defun devtools-switch-result-test--sql-result (source location &optional name connection)
  "Show a result of the local/app file NAME run from SOURCE; return its buffer.
LOCATION is where the query is in its file.  CONNECTION, when given, is
the datasource that ran it, the file's own being app."
  (let* ((app (devtools-test--conn 'local "app"))
         (buffer (save-window-excursion
                   (devtools-sql-result-start (or connection app) 'local #'ignore "select 1"
                                              name location (and connection app)))))
    (with-current-buffer buffer
      (setq devtools-sql-result--info (plist-put devtools-sql-result--info :source source)))
    (devtools-sql-result-show buffer (devtools-test--response (devtools-test--table '("n") '(("1"))))
                              0.1)
    buffer))

(defun devtools-switch-result-test--response (source location)
  "Show a response of local/api's default file sent from SOURCE; return its buffer.
LOCATION is where the request is in its file."
  (let ((buffer (save-window-excursion
                  (devtools-http-response-start '(:name "api") 'local
                                                '(:method "GET" :url "http://api.test/x")
                                                nil #'ignore location))))
    (with-current-buffer buffer
      (setq devtools-http-response--info (plist-put devtools-http-response--info :source source)))
    (devtools-http-response-show buffer devtools-http-test--response-json 0.1)
    buffer))

(ert-deftest devtools-switch-result-test-keys ()
  (should (eq (lookup-key devtools-sql-query-mode-map (kbd "C-c C-r"))
              #'devtools-sql-switch-to-result))
  (should (eq (lookup-key devtools-sql-result-mode-map (kbd "C-c C-r"))
              #'devtools-sql-result-switch-to-file))
  ;; While the query runs too.
  (should (eq (lookup-key devtools-sql-result-running-mode-map (kbd "C-c C-r"))
              #'devtools-sql-result-switch-to-file))
  (should (eq (lookup-key devtools-http-request-mode-map (kbd "C-c C-r"))
              #'devtools-http-switch-to-response))
  (should (eq (lookup-key devtools-http-response-mode-map (kbd "C-c C-r"))
              #'devtools-http-response-switch-to-file)))

;;; Query files

(ert-deftest devtools-switch-result-test-sql-both-ways ()
  (devtools-test--with-query-file
    (insert "select 1;\n\nselect 2;\n")
    (goto-char 12)
    (let ((query-buffer (current-buffer))
          (result (devtools-switch-result-test--sql-result (current-buffer) nil)))
      (should (equal (buffer-name result) "*SQL Result: local/app*"))
      (devtools-switch-result-test--one-window
        (switch-to-buffer query-buffer)
        ;; Not shown: shown, in a window of its own, and selected.
        (devtools-sql-switch-to-result)
        (should (eq (window-buffer (selected-window)) result))
        (should (get-buffer-window query-buffer))
        (should (= (length (window-list)) 2))
        ;; Back to the file's window, point where it was.
        (devtools-sql-result-switch-to-file)
        (should (eq (window-buffer (selected-window)) query-buffer))
        (should (= (point) 12))
        (should (= (length (window-list)) 2))))))

(ert-deftest devtools-switch-result-test-sql-selects-shown-window ()
  (devtools-test--with-query-file
    (let* ((query-buffer (current-buffer))
           (result (devtools-switch-result-test--sql-result query-buffer nil)))
      (devtools-switch-result-test--one-window
        (switch-to-buffer query-buffer)
        (let ((file-window (selected-window))
              (result-window (split-window)))
          (set-window-buffer result-window result)
          (devtools-sql-switch-to-result)
          (should (eq (selected-window) result-window))
          (devtools-sql-result-switch-to-file)
          (should (eq (selected-window) file-window))
          (should (= (length (window-list)) 2)))))))

(ert-deftest devtools-switch-result-test-sql-full ()
  "C-u C-c C-r shows the other buffer in the frame's only window."
  (devtools-test--with-query-file
    (insert "select 1;\n\nselect 2;\n")
    (goto-char 12)
    (let* ((query-buffer (current-buffer))
           (result (devtools-switch-result-test--sql-result query-buffer nil)))
      (with-current-buffer result (goto-char (point-max)))
      (devtools-switch-result-test--one-window
        (switch-to-buffer query-buffer)
        (let ((other (split-window)))
          (set-window-buffer other (messages-buffer))
          ;; Not shown: in the selected window, the others gone.
          (let ((current-prefix-arg '(4)))
            (call-interactively #'devtools-sql-switch-to-result))
          (should (eq (window-buffer (selected-window)) result))
          (should (one-window-p))
          (should (= (point) (with-current-buffer result (point-max))))
          ;; Back, point where it was.
          (let ((current-prefix-arg '(4)))
            (call-interactively #'devtools-sql-result-switch-to-file))
          (should (eq (window-buffer (selected-window)) query-buffer))
          (should (one-window-p))
          (should (= (point) 12))
          ;; Shown in another window: that one stays, alone.
          (let ((result-window (split-window)))
            (set-window-buffer result-window result)
            (devtools-sql-switch-to-result t)
            (should (eq (selected-window) result-window))
            (should (one-window-p))))))))

(ert-deftest devtools-switch-result-test-sql-nothing-ran ()
  (devtools-test--with-query-file
    (should (equal (devtools-http-test--error #'devtools-sql-switch-to-result)
                   "No result buffer for this file yet; run a query with C-c C-c")))
  ;; Elsewhere than in a query file.
  (with-temp-buffer
    (should (string-match-p "not linked to a connection"
                            (devtools-http-test--error #'devtools-sql-switch-to-result)))))

(ert-deftest devtools-switch-result-test-sql-other-datasource ()
  ;; A query run on another datasource shows in the file's result
  ;; buffer: C-c C-r goes there.
  (devtools-test--with-query-file
    (let ((result (devtools-switch-result-test--sql-result
                   (current-buffer) nil nil '(:name "reporting"))))
      (should (equal (buffer-name result) "*SQL Result: local/app*"))
      (devtools-switch-result-test--one-window
        (devtools-sql-switch-to-result)
        (should (eq (current-buffer) result))))))

(ert-deftest devtools-switch-result-test-sql-source-killed ()
  (devtools-test--with-profiles
    (let* ((directory (make-temp-file "devtools-switch-result" t))
           (file (expand-file-name "app.sql" directory))
           result)
      (unwind-protect
          (progn
            (write-region "select 1;\n\nselect 2;\n" nil file nil 'silent)
            (let ((source (find-file-noselect file)))
              (setq result (devtools-switch-result-test--sql-result
                            source (with-current-buffer source
                                     (devtools-sql--query-location 12))))
              (kill-buffer source))
            ;; The file is visited again.
            (devtools-switch-result-test--one-window
              (switch-to-buffer result)
              (devtools-sql-result-switch-to-file)
              (should (equal buffer-file-name file))
              (should (eq (window-buffer (selected-window)) (current-buffer))))
            ;; Visited already: that buffer.
            (let ((visiting (find-buffer-visiting file)))
              (should visiting)
              (devtools-switch-result-test--one-window
                (switch-to-buffer result)
                (devtools-sql-result-switch-to-file)
                (should (eq (current-buffer) visiting)))
              (kill-buffer visiting))
            ;; Gone since.
            (delete-file file)
            (with-current-buffer result
              (should (equal (devtools-http-test--error #'devtools-sql-result-switch-to-file)
                             (format "%s no longer exists" file)))))
        (when-let* ((visiting (find-buffer-visiting file)))
          (kill-buffer visiting))
        (when (buffer-live-p result)
          (kill-buffer result))
        (delete-directory directory t)))))

(ert-deftest devtools-switch-result-test-sql-no-file ()
  ;; A query typed with `devtools-sql-run-string' outside query files.
  (devtools-test--with-profiles
    (let ((result (devtools-switch-result-test--sql-result nil nil)))
      (unwind-protect
          (with-current-buffer result
            (should (equal (devtools-http-test--error #'devtools-sql-result-switch-to-file)
                           "This query was not run from a file"))
            (should (devtools-sql-result--no-file-p)))
        (kill-buffer result)))))

(ert-deftest devtools-switch-result-test-sql-run ()
  ;; A query run from the file: the result buffer knows where to go back.
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (insert "select 1;\n")
    (goto-char (point-min))
    (save-window-excursion (call-interactively #'devtools-sql-run))
    (let ((query-buffer (current-buffer))
          (result (get-buffer "*SQL Result: local/app*")))
      (should (eq (devtools-test--wait-for-result result) 'done))
      (goto-char (point-max))
      (devtools-switch-result-test--one-window
        (switch-to-buffer query-buffer)
        (devtools-sql-switch-to-result)
        (should (eq (current-buffer) result))
        (should-not (devtools-sql-result--no-file-p))
        (devtools-sql-result-switch-to-file)
        (should (eq (current-buffer) query-buffer))
        (should (= (point) (point-max)))))))

;;; Request files

(ert-deftest devtools-switch-result-test-http-both-ways ()
  (devtools-http-test--response-with-request-file
    (let* ((request-buffer (current-buffer))
           (response (devtools-switch-result-test--response
                      request-buffer (devtools-http-test--response-location "Create"))))
      (unwind-protect
          (progn
            (goto-char 20)
            (should (equal (buffer-name response) "*HTTP Response: local/api*"))
            (devtools-switch-result-test--one-window
              (switch-to-buffer request-buffer)
              (devtools-http-switch-to-response)
              (should (eq (window-buffer (selected-window)) response))
              (should (get-buffer-window request-buffer))
              (should (= (length (window-list)) 2))
              (devtools-http-response-switch-to-file)
              (should (eq (window-buffer (selected-window)) request-buffer))
              ;; Point where it was, not at the request.
              (should (= (point) 20))
              (should (= (length (window-list)) 2))))
        (kill-buffer response)))))

(ert-deftest devtools-switch-result-test-http-selects-shown-window ()
  (devtools-http-test--response-with-request-file
    (let* ((request-buffer (current-buffer))
           (response (devtools-switch-result-test--response request-buffer nil)))
      (unwind-protect
          (devtools-switch-result-test--one-window
            (switch-to-buffer request-buffer)
            (let ((file-window (selected-window))
                  (response-window (split-window)))
              (set-window-buffer response-window response)
              (devtools-http-switch-to-response)
              (should (eq (selected-window) response-window))
              (devtools-http-response-switch-to-file)
              (should (eq (selected-window) file-window))
              (should (= (length (window-list)) 2))))
        (kill-buffer response)))))

(ert-deftest devtools-switch-result-test-http-full ()
  "C-u C-c C-r shows the other buffer in the frame's only window."
  (devtools-http-test--response-with-request-file
    (let* ((request-buffer (current-buffer))
           (response (devtools-switch-result-test--response request-buffer nil)))
      (unwind-protect
          (progn
            (goto-char 20)
            (devtools-switch-result-test--one-window
              (switch-to-buffer request-buffer)
              (set-window-buffer (split-window) (messages-buffer))
              (let ((current-prefix-arg '(4)))
                (call-interactively #'devtools-http-switch-to-response))
              (should (eq (window-buffer (selected-window)) response))
              (should (one-window-p))
              (let ((current-prefix-arg '(4)))
                (call-interactively #'devtools-http-response-switch-to-file))
              (should (eq (window-buffer (selected-window)) request-buffer))
              (should (one-window-p))
              (should (= (point) 20))))
        (kill-buffer response)))))

(ert-deftest devtools-switch-result-test-http-nothing-sent ()
  (devtools-http-test--response-with-request-file
    (should (equal (devtools-http-test--error #'devtools-http-switch-to-response)
                   "No response buffer for this file yet; send a request with C-c C-c")))
  (with-temp-buffer
    (should (string-match-p "not linked to an API"
                            (devtools-http-test--error #'devtools-http-switch-to-response)))))

(ert-deftest devtools-switch-result-test-http-source-killed ()
  (devtools-http-test--response-with-request-file
    (let ((response (devtools-switch-result-test--response
                     (current-buffer) (devtools-http-test--response-location "Get"))))
      (unwind-protect
          (progn
            (set-buffer-modified-p nil)
            (kill-buffer (current-buffer))
            (devtools-switch-result-test--one-window
              (switch-to-buffer response)
              (devtools-http-response-switch-to-file)
              (should (equal buffer-file-name file))
              (should (eq (window-buffer (selected-window)) (current-buffer)))))
        (kill-buffer response))))
  ;; From no file.
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (let ((response (devtools-switch-result-test--response nil nil)))
      (unwind-protect
          (with-current-buffer response
            (should (equal (devtools-http-test--error #'devtools-http-response-switch-to-file)
                           "This request was not sent from a file")))
        (kill-buffer response)))))

(ert-deftest devtools-switch-result-test-http-send ()
  ;; A request sent from the file: the response buffer knows its buffer.
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-test--with-server
      (lambda (_request) (devtools-http-test--reply "text/plain" "ok"))
    (insert "## Get\nGET /x\n#!\n")
    (devtools-http-test--goto "GET")
    (save-window-excursion (devtools-http-send))
    (let ((request-buffer (current-buffer)))
      (should (eq (devtools-http-test--wait (get-buffer response)) 'done))
      (should (eq (plist-get (buffer-local-value 'devtools-http-response--info (get-buffer response))
                             :source)
                  request-buffer))
      (goto-char (point-max))
      (devtools-switch-result-test--one-window
        (switch-to-buffer request-buffer)
        (devtools-http-switch-to-response)
        (should (equal (buffer-name) response))
        (devtools-http-response-switch-to-file)
        (should (eq (current-buffer) request-buffer))
        (should (= (point) (point-max)))))))

;;; How the window is split

(defun devtools-switch-result-test--layout (to-result back)
  "Go both ways from one window and return where the other buffer went.
TO-RESULT goes from the file to its result, BACK from the result to the
file; the selected window shows the file at first.  Return (RESULT-SIDE
FILE-SIDE): which side of the file's window TO-RESULT put the result,
and which side of the result's window BACK put the file, once the file's
window is deleted: `below', `right', `above' or `left'."
  (let ((file-window (selected-window))
        result-side file-side)
    (funcall to-result)
    (should (= (length (window-list)) 2))
    (should-not (eq (selected-window) file-window))
    (setq result-side (seq-find (lambda (side)
                                  (eq (window-in-direction side file-window) (selected-window)))
                                '(below right above left)))
    (delete-other-windows)
    (let ((result-window (selected-window)))
      (funcall back)
      (should (= (length (window-list)) 2))
      (should-not (eq (selected-window) result-window))
      (setq file-side (seq-find (lambda (side)
                                  (eq (window-in-direction side result-window) (selected-window)))
                                '(below right above left))))
    (list result-side file-side)))

(ert-deftest devtools-switch-result-test-split-default ()
  (should (eq (default-value 'devtools-switch-split) 'stacked)))

(ert-deftest devtools-switch-result-test-sql-split ()
  (devtools-test--with-query-file
    (let ((query-buffer (current-buffer))
          (result (devtools-switch-result-test--sql-result (current-buffer) nil)))
      (pcase-dolist (`(,value . ,layout) '((stacked below above)
                                           (side-by-side right left)))
        (let ((devtools-switch-split value))
          (devtools-switch-result-test--one-window
            (switch-to-buffer query-buffer)
            (should (equal (devtools-switch-result-test--layout
                            (lambda ()
                              (devtools-sql-switch-to-result)
                              (should (eq (current-buffer) result)))
                            (lambda ()
                              (devtools-sql-result-switch-to-file)
                              (should (eq (current-buffer) query-buffer))))
                           layout))))))))

(ert-deftest devtools-switch-result-test-http-split ()
  (devtools-http-test--response-with-request-file
    (let* ((request-buffer (current-buffer))
           (response (devtools-switch-result-test--response request-buffer nil)))
      (unwind-protect
          (pcase-dolist (`(,value . ,layout) '((stacked below above)
                                               (side-by-side right left)))
            (let ((devtools-switch-split value))
              (devtools-switch-result-test--one-window
                (switch-to-buffer request-buffer)
                (should (equal (devtools-switch-result-test--layout
                                (lambda ()
                                  (devtools-http-switch-to-response)
                                  (should (eq (current-buffer) response)))
                                (lambda ()
                                  (devtools-http-response-switch-to-file)
                                  (should (eq (current-buffer) request-buffer))))
                               layout)))))
        (kill-buffer response)))))

(ert-deftest devtools-switch-result-test-split-over-display-rules ()
  ;; Rules of `display-buffer-alist', as `devtools-mode' adds, give way
  ;; to the split; with nil, they apply.
  (devtools-test--with-query-file
    (let ((query-buffer (current-buffer))
          (result (devtools-switch-result-test--sql-result (current-buffer) nil))
          (display-buffer-alist '(("\\`\\*SQL Result: "
                                   (display-buffer-in-direction)
                                   (direction . left)))))
      (pcase-dolist (`(,value . ,side) '((stacked . below) (nil . left)))
        (let ((devtools-switch-split value))
          (devtools-switch-result-test--one-window
            (switch-to-buffer query-buffer)
            (let ((file-window (selected-window)))
              (devtools-sql-switch-to-result)
              (should (eq (current-buffer) result))
              (should (eq (window-in-direction side file-window) (selected-window))))))))))

(ert-deftest devtools-switch-result-test-split-shown-window ()
  ;; A window showing the other buffer is selected, whatever the value.
  (devtools-test--with-query-file
    (let* ((query-buffer (current-buffer))
           (result (devtools-switch-result-test--sql-result query-buffer nil))
           (devtools-switch-split 'stacked))
      (devtools-switch-result-test--one-window
        (switch-to-buffer query-buffer)
        (let ((file-window (selected-window))
              (result-window (split-window-right)))
          (set-window-buffer result-window result)
          (devtools-sql-switch-to-result)
          (should (eq (selected-window) result-window))
          (devtools-sql-result-switch-to-file)
          (should (eq (selected-window) file-window))
          (should (= (length (window-list)) 2)))))))

(ert-deftest devtools-switch-result-test-cycle-split ()
  (let ((devtools-switch-split 'stacked)
        (inhibit-message t))
    (devtools-cycle-switch-split)
    (should (eq devtools-switch-split 'side-by-side))
    (should (equal (devtools-menu--switch-split-description) "C-c C-r splits side by side"))
    (devtools-cycle-switch-split)
    (should (null devtools-switch-split))
    (should (equal (devtools-menu--switch-split-description)
                   "C-c C-r splits as display rules say"))
    (devtools-cycle-switch-split)
    (should (eq devtools-switch-split 'stacked))
    (should (equal (devtools-menu--switch-split-description) "C-c C-r splits stacked")))
  ;; In the top menu, which stays open.
  (should (eq (devtools-test--menu-command 'devtools-menu "w") 'devtools-cycle-switch-split)))

;;; devtools-switch-result-test.el ends here
