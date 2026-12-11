;;; devtools-config-files-test.el --- Tests for the profiles and functions files  -*- lexical-binding: t; -*-

;; Run with run-tests.sh.  `devtools-profiles-file', loaded by
;; `devtools-mode' or at first use, the commands visiting it and the
;; functions file, and `devtools-reload-config'; all in a temporary
;; directory.

;;; Code:

(require 'ert)
(require 'devtools)

(defvar devtools-config-files-test--loads 0
  "How many times the test files were loaded.")

(defmacro devtools-config-files-test--with-files (&rest body)
  "Run BODY with temporary profiles and functions files, not written yet.
BODY sees `dir', the temporary directory, `profiles-file', which
`devtools-profiles-file' names, and `functions-file', functions.el in
`devtools-http-request-directory'.  No profiles, nothing loaded yet, no
open connections."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "devtools-config" t))
          (profiles-file (expand-file-name "profiles.el" dir))
          (functions-file (expand-file-name "http/functions.el" dir))
          (devtools-profiles-file profiles-file)
          (devtools--profiles-file-loaded nil)
          (devtools-profiles nil)
          (devtools--current-profile nil)
          (devtools-default-profile nil)
          (devtools-profile-changed-hook nil)
          (devtools-http-request-directory (expand-file-name "http/" dir))
          (devtools-http-functions-file nil)
          (devtools-http--functions-loaded nil)
          (devtools-config-files-test--loads 0))
     (ignore profiles-file functions-file)
     (unwind-protect
         ;; Connections other tests left open are not reported.
         (cl-letf (((symbol-function 'devtools-server-opened-connections) #'ignore))
           ,@body)
       (dolist (buffer (buffer-list))
         (when (and (buffer-file-name buffer)
                    (file-in-directory-p (buffer-file-name buffer) dir))
           (with-current-buffer buffer
             (set-buffer-modified-p nil)
             (kill-buffer))))
       (delete-directory dir t))))

(defun devtools-config-files-test--write (file &rest forms)
  "Write FILE, a file of Elisp: a header, FORMS, then a count of its loads."
  (make-directory (file-name-directory file) t)
  (with-temp-file file
    (insert ";;; test  -*- lexical-binding: t; -*-\n")
    (dolist (form forms)
      (insert form "\n"))
    (insert "(setq devtools-config-files-test--loads (1+ devtools-config-files-test--loads))\n")))

(defun devtools-config-files-test--error (thunk)
  "Call THUNK and return the message of the `user-error' it signals."
  (condition-case err
      (progn (funcall thunk) nil)
    (user-error (error-message-string err))))

;;; Loading the profiles file

(ert-deftest devtools-config-files-test-mode-loads-profiles ()
  (devtools-config-files-test--with-files
    (devtools-config-files-test--write profiles-file "(setq devtools-profiles '((local) (staging)))")
    (let ((devtools-mode-was devtools-mode))
      (unwind-protect
          (progn
            (devtools-mode 1)
            (should (equal devtools-profiles '((local) (staging))))
            ;; Turning it on again: the file is loaded already.
            (devtools-mode 1)
            (should (= devtools-config-files-test--loads 1))
            ;; Another file is loaded, and a broken one only warns, the
            ;; profiles as they were.
            (let ((devtools-profiles-file (expand-file-name "broken.el" dir))
                  warnings)
              (devtools-config-files-test--write devtools-profiles-file
                                                 "(setq devtools-profiles '((other)))" "(car 1)")
              (cl-letf (((symbol-function 'display-warning)
                         (lambda (_type message &rest _) (push message warnings))))
                (devtools-mode 1))
              (should (equal devtools-profiles '((local) (staging))))
              (should (string-match-p "\\`Loading .*/broken\\.el failed: Wrong type argument"
                                      (car warnings)))))
        (devtools-mode (if devtools-mode-was 1 -1))))))

(ert-deftest devtools-config-files-test-first-use-loads-profiles ()
  (devtools-config-files-test--with-files
    ;; No profiles, no file: say what to set.
    (let ((devtools-profiles-file nil))
      (should (string-match-p "set .devtools-profiles. or .devtools-profiles-file."
                              (devtools-config-files-test--error #'devtools-current-profile))))
    ;; A file that sets no profiles: loaded once, and named.
    (devtools-config-files-test--write profiles-file "(setq devtools-default-profile nil)")
    (dotimes (_ 2)
      (should (string-match-p (concat "set .devtools-profiles. in " (regexp-quote profiles-file))
                              (devtools-config-files-test--error #'devtools-current-profile))))
    (should (= devtools-config-files-test--loads 1))
    ;; Without profiles, the first use loads the file.
    (devtools-config-files-test--write profiles-file "(setq devtools-profiles '((local) (staging)))")
    (setq devtools--profiles-file-loaded nil)
    (should (eq (devtools-current-profile) 'local))
    (should (eq (devtools-current-profile) 'local))
    (should (= devtools-config-files-test--loads 2))))

;;; Visiting the files

(ert-deftest devtools-config-files-test-open-profiles-file ()
  (devtools-config-files-test--with-files
    (let ((devtools-profiles-file nil))
      (should (string-match-p "No profiles file: set .devtools-profiles-file."
                              (devtools-config-files-test--error #'devtools-open-profiles-file))))
    ;; A new file, in a directory made for it, starts with the header.
    (let ((devtools-profiles-file (expand-file-name "sub/profiles.el" dir)))
      (with-current-buffer (save-window-excursion (devtools-open-profiles-file))
        (should (equal buffer-file-name devtools-profiles-file))
        (should (file-directory-p (expand-file-name "sub" dir)))
        (should (equal (buffer-string)
                       ";;; profiles.el --- Devtools profiles  -*- lexical-binding: t; -*-\n\n"))))
    ;; An existing one is left as it is.
    (devtools-config-files-test--write profiles-file "(setq devtools-profiles '((local)))")
    (let ((text (with-temp-buffer (insert-file-contents profiles-file) (buffer-string))))
      (with-current-buffer (save-window-excursion (devtools-open-profiles-file))
        (should (equal buffer-file-name profiles-file))
        (should (equal (buffer-string) text))
        (should-not (buffer-modified-p))))))

(ert-deftest devtools-config-files-test-open-functions-file ()
  (devtools-config-files-test--with-files
    (should-not (file-exists-p devtools-http-request-directory))
    (with-current-buffer (save-window-excursion (devtools-open-functions-file))
      (should (equal buffer-file-name functions-file))
      (should (file-directory-p devtools-http-request-directory))
      (should (equal (buffer-string)
                     ";;; functions.el --- Functions for devtools request files  -*- lexical-binding: t; -*-\n\n"))
      ;; Not saved: nothing to load until it is.
      (should-not (file-exists-p functions-file))
      (set-buffer-modified-p nil)
      (kill-buffer))
    ;; `devtools-http-functions-file' names another one.
    (let ((devtools-http-functions-file (expand-file-name "elisp/fns.el" dir)))
      (with-current-buffer (save-window-excursion (devtools-open-functions-file))
        (should (equal buffer-file-name devtools-http-functions-file))))))

;;; Reloading

(ert-deftest devtools-config-files-test-reload ()
  (devtools-config-files-test--with-files
    (devtools-config-files-test--write profiles-file "(setq devtools-profiles '((local) (staging)))")
    (devtools-config-files-test--write functions-file
                                       "(defun devtools-config-files-test--fn () \"one\")")
    (let ((devtools-profiles '((local) (prod)))
          (devtools--current-profile 'prod)
          (changed 0))
      (add-hook 'devtools-profile-changed-hook (lambda () (setq changed (1+ changed))))
      ;; prod is gone: the default applies, as after switching.
      (should (equal (devtools-test--messages-after #'devtools-reload-config)
                     (list (format "devtools: reloaded %s and %s; environment now local (prod is no longer in the profiles)"
                                   profiles-file functions-file))))
      (should (equal devtools-profiles '((local) (staging))))
      (should (eq (devtools-current-profile) 'local))
      (should (= changed 1))
      (should (= devtools-config-files-test--loads 2))
      (should (equal (devtools-config-files-test--fn) "one"))
      ;; A request calling a function does not load the file once more.
      (devtools-http--load-functions)
      (should (= devtools-config-files-test--loads 2))
      ;; Again: the environment stays.
      (devtools-config-files-test--write functions-file
                                         "(defun devtools-config-files-test--fn () \"two\")")
      (should (equal (devtools-test--messages-after #'devtools-reload-config)
                     (list (format "devtools: reloaded %s and %s" profiles-file functions-file))))
      (should (equal (devtools-config-files-test--fn) "two"))
      (should (= changed 1))
      (fmakunbound 'devtools-config-files-test--fn))))

(ert-deftest devtools-config-files-test-reload-functions-file-from-profiles ()
  ;; The profiles file may name the functions file: loaded first, it says
  ;; which one to load.
  (devtools-config-files-test--with-files
    (let ((other (expand-file-name "elisp/fns.el" dir)))
      (devtools-config-files-test--write
       profiles-file "(setq devtools-profiles '((local)))"
       (format "(setq devtools-http-functions-file %S)" other))
      (devtools-config-files-test--write other)
      (should (equal (devtools-test--messages-after #'devtools-reload-config)
                     (list (format "devtools: reloaded %s and %s; environment now local"
                                   profiles-file other))))
      (should (equal devtools-http--functions-loaded
                     (cons other (file-attribute-modification-time (file-attributes other))))))))

(ert-deftest devtools-config-files-test-reload-errors ()
  (devtools-config-files-test--with-files
    (devtools-config-files-test--write profiles-file
                                       "(setq devtools-profiles '((other)))" "(car 1)")
    (devtools-config-files-test--write functions-file)
    (let ((devtools-profiles '((local))))
      ;; The profiles stay; the functions file is loaded all the same.
      (should (string-match-p
               (concat "\\`devtools: Loading " (regexp-quote profiles-file)
                       " failed: Wrong type argument: listp, 1 (the profiles stay as they were); reloaded "
                       (regexp-quote functions-file) "\\'")
               (devtools-config-files-test--error #'devtools-reload-config)))
      (should (equal devtools-profiles '((local))))
      (should (= devtools-config-files-test--loads 1))
      ;; A broken functions file: loaded again at the next call, which
      ;; says why it fails.
      (devtools-config-files-test--write profiles-file "(setq devtools-profiles '((local)))")
      (devtools-config-files-test--write functions-file "(defun broken (")
      (should (string-match-p
               (concat "\\`devtools: Loading " (regexp-quote functions-file)
                       " failed: End of file during parsing.*; reloaded "
                       (regexp-quote profiles-file) "\\'")
               (devtools-config-files-test--error #'devtools-reload-config)))
      (should-not devtools-http--functions-loaded))))

(ert-deftest devtools-config-files-test-reload-nothing ()
  (devtools-config-files-test--with-files
    (let ((devtools-profiles-file nil)
          (devtools-profiles '((local))))
      (should (equal (devtools-test--messages-after #'devtools-reload-config)
                     (list (format-message "devtools: nothing to reload: no `devtools-profiles-file', and no functions file %s"
                                           functions-file)))))))

(ert-deftest devtools-config-files-test-reload-default-profile-gone ()
  (devtools-config-files-test--with-files
    (devtools-config-files-test--write profiles-file "(setq devtools-profiles '((local)))")
    (let ((devtools-profiles '((local) (prod)))
          (devtools-default-profile 'prod))
      (should (equal (devtools-test--messages-after #'devtools-reload-config)
                     (list (format "devtools: reloaded %s; devtools-default-profile, prod, is not in the profiles"
                                   profiles-file)))))))

(ert-deftest devtools-config-files-test-reload-reports-connections-once ()
  ;; The changes to open connections are in the reload's message, not in
  ;; another one from `devtools-mode' after it.
  (devtools-config-files-test--with-files
    (devtools-config-files-test--write profiles-file "(setq devtools-profiles '((local)))")
    (let ((devtools-profiles '((local)))
          (devtools-mode-was devtools-mode))
      (unwind-protect
          (cl-letf (((symbol-function 'devtools-sql--profile-changes)
                     (lambda () (list "local/app settings changed (port: 1 → 2); the next run reopens it"))))
            (devtools-mode 1)
            (should (equal (devtools-test--messages-after #'devtools-reload-config)
                           (list (format "devtools: reloaded %s; local/app settings changed (port: 1 → 2); the next run reopens it"
                                         profiles-file))))
            ;; Setting the profiles otherwise reports them on its own.
            (should (equal (devtools-test--messages-after
                            (lambda () (setq devtools-profiles '((local)))))
                           '("devtools: local/app settings changed (port: 1 → 2); the next run reopens it"))))
        (devtools-mode (if devtools-mode-was 1 -1))))))

;;; The menu

(ert-deftest devtools-config-files-test-menu ()
  (pcase-dolist (`(,key . ,command) '(("P" . devtools-open-profiles-file)
                                      ("F" . devtools-open-functions-file)
                                      ("R" . devtools-reload-config)))
    (should (eq (devtools-test--menu-command 'devtools-menu key) command)))
  ;; The profiles entry says when there is no file.
  (let ((devtools-profiles-file nil))
    (should (equal (substring-no-properties (devtools-menu--profiles-file-description))
                   "Profiles file (not set)")))
  (let ((devtools-profiles-file "/tmp/profiles.el"))
    (should (equal (devtools-menu--profiles-file-description) "Profiles file"))))

(provide 'devtools-config-files-test)
;;; devtools-config-files-test.el ends here
