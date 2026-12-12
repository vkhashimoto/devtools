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
A real server running is stopped first, since starting another kills its
stderr buffer; the fake one is stopped afterwards."
  (declare (indent 1))
  `(let ((devtools-server-program ,program)
         (devtools-server--connection (progn (devtools-server-stop) nil))
         (devtools-server--process nil)
         (devtools-server--started nil)
         (devtools-server--generation devtools-server--generation)
         (devtools-server--stopped-generation devtools-server--stopped-generation)
         ;; The fake's sentinel may run after this, finding it in none.
         (devtools-server--generations (make-hash-table :test #'eq :weakness 'key)))
     (unwind-protect
         (progn
           ;; The fake answers nothing, not even initialize.
           (cl-letf (((symbol-function 'jsonrpc-request) #'ignore))
             (devtools-server))
           ,@body)
       (devtools-server-stop)
       (when-let* ((stderr (get-buffer "*devtools-server stderr*")))
         (let ((kill-buffer-query-functions nil))
           (kill-buffer stderr))))))

;;; Buffers

(defun devtools-reload-test--query-buffer ()
  "Return a new query buffer of local/app, its schema taken as loaded."
  ;; Completion then does not ask the server.
  (puthash (devtools-sql-schema--key '(:name "app") 'local) nil devtools-sql-schema--cache)
  (let ((buffer (generate-new-buffer "query")))
    (with-current-buffer buffer
      (devtools-sql--link-query-buffer '(:name "app") 'local))
    buffer))

(defun devtools-reload-test--kill (buffers)
  "Kill the live BUFFERS, and forget the schema of local/app."
  (remhash (devtools-sql-schema--key '(:name "app") 'local) devtools-sql-schema--cache)
  (dolist (buffer buffers)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (setq devtools-sql--session nil))
      (kill-buffer buffer))))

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
          (dolist (variable '(devtools-block--bounds-function devtools-block--profile-function
                              devtools-block--transaction-function))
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
         (query (devtools-reload-test--query-buffer))
         (request (generate-new-buffer "request"))
         buffers)
    (unwind-protect
        (devtools-reload-test--with-fake-server program
          (devtools-mode 1)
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
      (devtools-reload-test--kill (list query request (get-buffer "*SQL History*")))
      (delete-file program))))

;;; Reloading from a checkout

(defvar devtools-reload-test--source
  (file-name-directory (expand-file-name (locate-library "devtools")))
  "The directory this test session loaded devtools from.")

(defmacro devtools-reload-test--with-checkout (directory &rest body)
  "Run BODY with DIRECTORY a git checkout of devtools, first on `load-path'.
It holds a copy of the devtools*.el files and an empty .git.  The
session's devtools is loaded again from its own files afterwards, so
that the changes BODY made to the copy go away."
  (declare (indent 1))
  `(let* ((,directory (file-name-as-directory (make-temp-file "devtools-checkout" t)))
          (load-path (cons ,directory load-path)))
     (unwind-protect
         (progn
           (dolist (file (directory-files devtools-reload-test--source t "\\`devtools.*\\.el\\'"))
             (copy-file file ,directory))
           (make-directory (expand-file-name ".git" ,directory))
           ,@body)
       (devtools-reload--directory devtools-reload-test--source)
       (delete-directory ,directory t))))

(defun devtools-reload-test--edit (directory file old new)
  "Replace OLD with NEW in FILE of DIRECTORY; OLD must be there once."
  (let ((file (expand-file-name file directory)))
    (with-temp-file file
      (insert-file-contents file)
      (should (search-forward old nil t))
      (replace-match new t t))))

(ert-deftest devtools-reload-test-refuses-outside-a-checkout ()
  (devtools-reload-test--with-checkout directory
    (devtools-reload-test--edit directory "devtools-sql.el" "(provide 'devtools-sql)"
                                "(defun devtools-reload-test--marker ())\n(provide 'devtools-sql)")
    (delete-directory (expand-file-name ".git" directory))
    (should-not (devtools-reload-checkout))
    (should-error (devtools-reload) :type 'user-error)
    (should-not (fboundp 'devtools-reload-test--marker))
    ;; A git worktree has a .git file.
    (with-temp-file (expand-file-name ".git" directory)
      (insert "gitdir: /elsewhere\n"))
    (should (equal (devtools-reload-checkout) directory))))

(ert-deftest devtools-reload-test-keeps-state ()
  (let* ((program (devtools-reload-test--fake-program))
         (devtools--current-profile 'prod)
         (devtools-sql-history-file (make-temp-file "devtools-history" nil ".eld"))
         (devtools-sql-history--entries (list (devtools-test--entry "select 1")
                                              (devtools-test--entry "select 2")))
         (devtools-sql-history--loaded t)
         (query (devtools-reload-test--query-buffer))
         (request (generate-new-buffer "request"))
         history)
    (unwind-protect
        (devtools-reload-test--with-fake-server program
          (with-current-buffer query
            (setq devtools-sql--session (cons (devtools-server-generation) "s1")
                  devtools-sql--tx-status "transaction"
                  devtools-sql-parameters-bound '(("id" . "7"))))
          (with-current-buffer request
            (devtools-http--link-request-buffer '(:name "api") 'local)
            (setq devtools-http-parameters-bound '(("user" . "ann"))))
          (setq history (save-window-excursion (devtools-sql-history)))
          (with-current-buffer history
            (devtools-sql-history-filter-text "select 2"))
          (let ((process devtools-server--process)
                (generation (devtools-server-generation)))
            (devtools-reload-test--with-checkout directory
              (devtools-test--with-result
                  (devtools-test--response (devtools-test--table '("n") '(("1") ("2"))))
                (setq devtools-sql-result--marks '((1 2 . 1)))
                (should (string-match-p "\\`Reloaded [0-9]+ devtools files from "
                                        (devtools-reload)))
                ;; The result buffer keeps its marks.
                (should devtools-sql-result-mode)
                (should (equal devtools-sql-result--marks '((1 2 . 1))))
                (should (memq #'devtools-sql-result--track-point post-command-hook)))
              (should (eq devtools--current-profile 'prod))
              (should (equal (mapcar (lambda (entry) (plist-get entry :sql))
                                     devtools-sql-history--entries)
                             '("select 1" "select 2")))
              (with-current-buffer query
                (should devtools-sql-query-mode)
                (should (equal devtools-sql--session (cons generation "s1")))
                (should (equal devtools-sql--tx-status "transaction"))
                (should (equal devtools-sql-parameters-bound '(("id" . "7"))))
                (should (equal devtools-sql-connection '(:name "app"))))
              (with-current-buffer request
                (should devtools-http-request-mode)
                (should (eq major-mode 'devtools-http-mode))
                (should (equal devtools-http-parameters-bound '(("user" . "ann"))))
                (should (equal devtools-http-api '(:name "api"))))
              ;; The history buffer, set up again, keeps its filter.
              (with-current-buffer history
                (should (eq major-mode 'devtools-sql-history-mode))
                (should (equal devtools-sql-history--filters '(:text "select 2")))
                (should (= (length tabulated-list-entries) 1)))
              ;; The server was not restarted: its program did not change.
              (should (eq devtools-server--process process))
              (should (devtools-server-running-p))
              (should (= (devtools-server-generation) generation)))))
      (devtools-reload-test--kill (list query request history))
      (delete-file devtools-sql-history-file)
      (delete-file program))))

(ert-deftest devtools-reload-test-updates-keymaps-and-faces ()
  (let ((query (devtools-reload-test--query-buffer))
        (map devtools-sql-query-mode-map)
        (devtools-sql-history-file (make-temp-file "devtools-history" nil ".eld"))
        (devtools-sql-history--entries nil)
        (devtools-sql-history--loaded t)
        history)
    (unwind-protect
        (devtools-reload-test--with-checkout directory
          (setq history (save-window-excursion (devtools-sql-history)))
          (with-current-buffer query
            (should (eq (key-binding (kbd "C-c C-z")) 'devtools-sql-repl-for-buffer)))
          (devtools-reload-test--edit directory "devtools-sql.el"
                                      "\"C-c C-z\" #'devtools-sql-repl-for-buffer"
                                      "\"C-c C-z\" #'ignore")
          (devtools-reload-test--edit directory "devtools-sql-history.el"
                                      "\"v\" #'devtools-sql-history-view" "\"v\" #'ignore")
          (devtools-reload-test--edit directory "devtools-block.el"
                                      "'((t :inherit font-lock-keyword-face))"
                                      "'((t :inherit warning))")
          (devtools-reload)
          ;; The same keymap, with the new binding, in the open buffer.
          (should (eq devtools-sql-query-mode-map map))
          (should (eq (cdr (assq 'devtools-sql-query-mode minor-mode-map-alist)) map))
          (with-current-buffer query
            (should (eq (key-binding (kbd "C-c C-z")) 'ignore)))
          ;; A major mode's keymap keeps its parent.
          (with-current-buffer history
            (should (eq (key-binding "v") 'ignore))
            (should (eq (key-binding "g") 'revert-buffer)))
          (should (eq (face-attribute 'devtools-block :inherit) 'warning)))
      (devtools-reload-test--kill (list query history))
      (delete-file devtools-sql-history-file))
    ;; The session's own files again.
    (should (eq devtools-sql-query-mode-map map))
    (should (eq (keymap-lookup map "C-c C-z") 'devtools-sql-repl-for-buffer))
    (should (eq (face-attribute 'devtools-block :inherit) 'font-lock-keyword-face))))

(ert-deftest devtools-reload-test-new-defaults ()
  (unwind-protect
      (devtools-reload-test--with-checkout directory
        (let ((devtools-http-max-body-size 1234))
          (put 'devtools-sql-history-size 'customized-value '(1000))
          (devtools-reload-test--edit directory "devtools-sql-result.el"
                                      "(defcustom devtools-sql-result-max-rows 1000"
                                      "(defcustom devtools-sql-result-max-rows 500")
          (devtools-reload-test--edit directory "devtools-sql-history.el"
                                      "(defcustom devtools-sql-history-size 1000"
                                      "(defcustom devtools-sql-history-size 2000")
          (devtools-reload-test--edit directory "devtools-http.el"
                                      "(defcustom devtools-http-max-body-size (* 10 1024 1024)"
                                      "(defcustom devtools-http-max-body-size (* 20 1024 1024)")
          (let ((message (devtools-reload)))
            (should (string-match-p "options set to their new default: devtools-sql-result-max-rows\\(;\\|\\'\\)"
                                    message)))
          ;; Still the old default: the new one.
          (should (= devtools-sql-result-max-rows 500))
          ;; Customized, or set to another value: kept.
          (should (= devtools-sql-history-size 1000))
          (should (= devtools-http-max-body-size 1234))))
    (put 'devtools-sql-history-size 'customized-value nil))
  (should (= devtools-sql-result-max-rows 1000))
  (should (= devtools-sql-history-size 1000)))

(ert-deftest devtools-reload-test-removes-definitions ()
  (unwind-protect
      (devtools-reload-test--with-checkout directory
        (let ((original (with-temp-buffer
                          (insert-file-contents (expand-file-name "devtools-sql.el" directory))
                          (buffer-string))))
          (devtools-reload-test--edit
           directory "devtools-sql.el" "(provide 'devtools-sql)"
           (concat "(defvar devtools-sql--reload-test-variable 1)\n"
                   "(defun devtools-sql--reload-test-function (&rest _))\n"
                   "(add-hook 'devtools-sql-run-functions #'devtools-sql--reload-test-function)\n"
                   "(provide 'devtools-sql)"))
          (devtools-reload)
          (should (fboundp 'devtools-sql--reload-test-function))
          (should (boundp 'devtools-sql--reload-test-variable))
          (should (memq 'devtools-sql--reload-test-function devtools-sql-run-functions))
          (with-temp-file (expand-file-name "devtools-sql.el" directory)
            (insert original))
          (should (string-match-p
                   "removed: devtools-sql--reload-test-variable, devtools-sql--reload-test-function"
                   (devtools-reload)))
          (should-not (fboundp 'devtools-sql--reload-test-function))
          (should-not (boundp 'devtools-sql--reload-test-variable))
          (should-not (memq 'devtools-sql--reload-test-function devtools-sql-run-functions))))
    (remove-hook 'devtools-sql-run-functions 'devtools-sql--reload-test-function)
    (fmakunbound 'devtools-sql--reload-test-function)
    (makunbound 'devtools-sql--reload-test-variable)))

(ert-deftest devtools-reload-test-loads-new-files ()
  (unwind-protect
      (devtools-reload-test--with-checkout directory
        (let ((count (length (devtools-reload--files directory))))
          (with-temp-file (expand-file-name "devtools-reload-test-new.el" directory)
            (insert ";;; -*- lexical-binding: t; -*-\n"
                    "(defun devtools-reload-test-new-hello () 'hello)\n"
                    "(provide 'devtools-reload-test-new)\n"))
          (devtools-reload-test--edit directory "devtools-menu.el" "(require 'devtools-reload)"
                                      "(require 'devtools-reload)\n(require 'devtools-reload-test-new)")
          (should (string-match-p (format "\\`Reloaded %d devtools files" (1+ count))
                                  (devtools-reload)))
          (should (featurep 'devtools-reload-test-new))
          (should (eq (devtools-reload-test-new-hello) 'hello))
          ;; Before the file requiring it.
          (let ((features (mapcar #'car (devtools-reload--files directory))))
            (should (memq 'devtools-menu (memq 'devtools-reload-test-new features))))))
    (fmakunbound 'devtools-reload-test-new-hello)
    (setq features (delq 'devtools-reload-test-new features)
          load-history (seq-remove (lambda (element)
                                     (member '(provide . devtools-reload-test-new) element))
                                   load-history))))

(ert-deftest devtools-reload-test-state-versions ()
  (devtools-reload-test--with-checkout directory
    (should-not (string-match-p "restart Emacs" (devtools-reload)))
    (devtools-reload-test--edit directory "devtools-sql-history.el"
                                "(defconst devtools-sql-history--state-version 1"
                                "(defconst devtools-sql-history--state-version 2")
    (should (string-match-p "restart Emacs for devtools-sql-history (its state changed shape)"
                            (devtools-reload)))))

(ert-deftest devtools-reload-test-restarts-a-changed-server ()
  (let ((program (devtools-reload-test--fake-program)))
    (unwind-protect
        (devtools-reload-test--with-fake-server program
          ;; Unchanged: left alone, without asking.
          (should-not (devtools-server-changed-p))
          (should-not (devtools-test--answering nil
                        (should-not (devtools-reload--restart-server))))
          (should (devtools-server-running-p))
          ;; Rebuilt while a query file has a transaction open: asks first.
          (set-file-times program (time-add (current-time) 10))
          (should (devtools-server-changed-p))
          (with-temp-buffer
            (rename-buffer "query with a transaction" t)
            (setq devtools-sql--session (cons (devtools-server-generation) "s1")
                  devtools-sql--tx-status "transaction")
            (let ((prompts (devtools-test--answering nil
                             (should (eq (devtools-reload--restart-server) 'skipped)))))
              (should (string-match-p "\\`Restart devtools-server\\?  It rolls back the open transaction of query with a transaction"
                                      (car prompts))))
            (should (devtools-server-running-p))
            (devtools-test--answering t
              (should (eq (devtools-reload--restart-server) 'restarted)))
            (should-not (devtools-server-running-p))
            (should-not devtools-sql--tx-status))
          ;; Through a reload, with no transaction: no question.
          (cl-letf (((symbol-function 'jsonrpc-request) #'ignore))
            (devtools-server))
          (set-file-times program (time-add (current-time) 20))
          (should-not (devtools-test--answering nil
                        (should (string-match-p "devtools-server stopped, the next use starts the new one"
                                                (devtools-reload--directory devtools-reload-test--source)))))
          (should-not (devtools-server-running-p)))
      (delete-file program))))

(defun devtools-reload-test--menu-keys ()
  "Return the keys of the entries `devtools-menu' shows."
  (transient--init-objects 'devtools-menu nil nil)
  ;; Newer transients keep the hidden ones, marked inactive.
  (mapcan (lambda (suffix)
            (unless (and (slot-exists-p suffix 'inactive) (oref suffix inactive))
              (list (oref suffix key))))
          transient--suffixes))

(ert-deftest devtools-reload-test-menu-entry-only-in-a-checkout ()
  (devtools-reload-test--with-checkout directory
    (should (member "L" (devtools-reload-test--menu-keys)))
    (should (eq (devtools-test--menu-command 'devtools-menu "L") 'devtools-reload))
    (delete-directory (expand-file-name ".git" directory))
    (should-not (member "L" (devtools-reload-test--menu-keys)))))

(provide 'devtools-reload-test)
;;; devtools-reload-test.el ends here
