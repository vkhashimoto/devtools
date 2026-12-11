;;; devtools-reload-test.el --- Tests for reloading devtools  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers (`devtools-test--with-result').

;;; Code:

(require 'ert)
(require 'devtools)

;;; A fake devtools-server

(defun devtools-reload-test--fake-program ()
  "Return a new executable that reads its input and never answers."
  (let ((file (make-temp-file "devtools-fake-server" nil nil "#!/bin/sh\nexec cat >/dev/null\n")))
    (set-file-modes file #o700)
    file))

(defmacro devtools-reload-test--with-fake-server (program &rest body)
  "Run BODY with devtools-server started from PROGRAM, a fake one.
The server is stopped afterwards."
  (declare (indent 1))
  `(let ((devtools-server-program ,program)
         (devtools-server--connection nil)
         (devtools-server--process nil))
     (unwind-protect
         (progn
           ;; The fake answers nothing, not even initialize.
           (cl-letf (((symbol-function 'jsonrpc-request) #'ignore))
             (devtools-server))
           ,@body)
       (when (process-live-p devtools-server--process)
         (jsonrpc-shutdown devtools-server--connection t))
       (when-let* ((stderr (get-buffer "*devtools-server stderr*")))
         (let ((kill-buffer-query-functions nil))
           (kill-buffer stderr))))))

;;; Only named functions in hooks, timers, sentinels and watchers

(defun devtools-reload-test--hooks ()
  "Return the hooks devtools touches: Emacs' and its own.
Its own are found by name; their elements that are no functions, as in
the alist `devtools-http-functions', are left out by the caller."
  (let ((hooks (list 'find-file-hook 'kill-buffer-hook 'post-command-hook
                     'completion-at-point-functions 'tabulated-list-revert-hook)))
    (mapatoms (lambda (symbol)
                (when (and (boundp symbol)
                           (string-match-p "\\`devtools-.*-\\(hook\\|functions\\)\\'"
                                           (symbol-name symbol)))
                  (push symbol hooks))))
    hooks))

(defun devtools-reload-test--anonymous (buffers timers)
  "Return the anonymous functions devtools installed, with where they are.
BUFFERS are the devtools buffers to look at, TIMERS the timers made
since the setup began."
  (let (found)
    (cl-flet ((check (where function)
                (unless (symbolp function)
                  (push (cons where function) found))))
      (dolist (hook (devtools-reload-test--hooks))
        (dolist (function (default-value hook))
          (when (functionp function)
            (check hook function)))
        (dolist (buffer buffers)
          (with-current-buffer buffer
            (when (local-variable-p hook)
              (dolist (function (symbol-value hook))
                (when (functionp function)
                  (check (list hook buffer) function)))))))
      (dolist (buffer buffers)
        (with-current-buffer buffer
          (dolist (variable '(devtools-block--bounds-function devtools-block--profile-function))
            (when (local-variable-p variable)
              (check (list variable buffer) (symbol-value variable))))))
      (dolist (timer timers)
        (check 'timer (timer--function timer)))
      (dolist (watcher (get-variable-watchers 'devtools-profiles))
        (check 'watcher watcher))
      (check 'devtools-sql-command-profile-function devtools-sql-command-profile-function)
      (pcase-dolist (`(,_ . ,setup) devtools-block--modes)
        (check 'devtools-block--modes setup))
      (when devtools-server--process
        (check 'sentinel (process-sentinel devtools-server--process))
        (check 'filter (process-filter devtools-server--process))
        (check :on-shutdown (jsonrpc--on-shutdown devtools-server--connection))))
    found))

(ert-deftest devtools-reload-test-only-named-functions-installed ()
  ;; Reloaded definitions must take effect: a lambda installed once would
  ;; keep running the code it was made with.
  (let* ((program (devtools-reload-test--fake-program))
         (timers (append timer-list timer-idle-list))
         (devtools-profiles '((local :postgres ((:name "app")) :http ((:name "api" :base-url "http://x")))))
         (devtools--current-profile nil)
         (display-buffer-alist display-buffer-alist)
         (mode-line-misc-info mode-line-misc-info)
         (devtools--installed-display-rules nil)
         (query (generate-new-buffer "query"))
         (request (generate-new-buffer "request"))
         buffers)
    (unwind-protect
        (devtools-reload-test--with-fake-server program
          (devtools-mode 1)
          (with-current-buffer query
            ;; Already loaded: completion does not ask the server.
            (puthash (devtools-sql-schema--key '(:name "app") 'local) nil devtools-sql-schema--cache)
            (devtools-sql--link-query-buffer '(:name "app") 'local))
          (with-current-buffer request
            (devtools-http--link-request-buffer '(:name "api" :base-url "http://x") 'local))
          (save-window-excursion (devtools-sql-history))
          ;; The watcher of the profiles starts a timer.
          (setq devtools-profiles (copy-tree devtools-profiles))
          (devtools-test--with-result
              (devtools-test--response (devtools-test--table '("n") '(("1"))))
            (setq buffers (list query request (current-buffer) (get-buffer "*SQL History*")))
            (should (memq #'devtools-sql-result--track-point post-command-hook))
            (should-not (devtools-reload-test--anonymous
                         buffers
                         (seq-difference (append timer-list timer-idle-list) timers)))))
      (devtools-mode -1)
      (remhash (devtools-sql-schema--key '(:name "app") 'local) devtools-sql-schema--cache)
      (dolist (buffer (list query request (get-buffer "*SQL History*")))
        (when (buffer-live-p buffer)
          (kill-buffer buffer)))
      (delete-file program))))

(provide 'devtools-reload-test)
;;; devtools-reload-test.el ends here
