;;; devtools-config.el --- The profiles and functions files  -*- lexical-binding: t; -*-

;;; Commentary:

;; Commands for the files devtools is configured with: the profiles
;; file (`devtools-profiles-file') and the functions file of request
;; files (`devtools-http-functions-file').  `devtools-open-profiles-file'
;; and `devtools-open-functions-file' visit them, and
;; `devtools-reload-config' loads both again once edited, reporting the
;; open connections whose settings changed and the environment in use
;; if it changed.  P, F and R in the top menu.

;;; Code:

(require 'subr-x)
(require 'devtools-profiles)
(require 'devtools-sql)
(require 'devtools-http)

(defun devtools-config--visit (file description)
  "Visit FILE, of Elisp, creating its directory if needed.
A new file starts with a header line holding DESCRIPTION and turning
on lexical binding."
  (make-directory (file-name-directory file) t)
  (prog1 (find-file file)
    (when (and (not (file-exists-p file)) (zerop (buffer-size)))
      (insert (format ";;; %s --- %s  -*- lexical-binding: t; -*-\n\n"
                      (file-name-nondirectory file) description)))))

;;;###autoload
(defun devtools-open-profiles-file ()
  "Visit `devtools-profiles-file', the file that sets `devtools-profiles'.
\\[devtools-reload-config] loads it again once edited."
  (interactive)
  (unless devtools-profiles-file
    (user-error "No profiles file: set `devtools-profiles-file' (M-x customize-option) to the file that sets `devtools-profiles'"))
  (devtools-config--visit (expand-file-name devtools-profiles-file) "Devtools profiles"))

;;;###autoload
(defun devtools-open-functions-file ()
  "Visit the functions file of request files, see `devtools-http-functions-file'.
The next request that calls a function loads it again once changed,
as does \\[devtools-reload-config]."
  (interactive)
  (devtools-config--visit (devtools-http--functions-file) "Functions for devtools request files"))

(defun devtools-config--environment-notes (before)
  "Return notes on the environment in use, BEFORE being the one used before.
A list of strings, empty if it did not change.  When it changed,
`devtools-profile-changed-hook' runs, as after switching."
  (let ((after (devtools--selected-profile)))
    (cond ((null after) (list "no profiles defined"))
          ((not (assq after devtools-profiles))
           (list (format "devtools-default-profile, %s, is not in the profiles" after)))
          ((not (eq before after))
           (run-hooks 'devtools-profile-changed-hook)
           (list (format "environment now %s%s" after
                         (if (and before (not (assq before devtools-profiles)))
                             (format " (%s is no longer in the profiles)" before)
                           "")))))))

;;;###autoload
(defun devtools-reload-config ()
  "Load the profiles file and the functions file again.
That is `devtools-profiles-file', if set, then the functions file of
request files, if it exists (see `devtools-http-functions-file').  One
message says what was reloaded, which open connections have settings
that changed (the next run reopens them, as when `devtools-profiles' is
set), and which environment is in use if that changed: one no longer in
the profiles gives way to the default, as `devtools-current-profile'
does.

If the profiles file signals, `devtools-profiles' keeps its previous
value (what the file set before the error stays set); the functions
file is loaded all the same, and a `user-error' names the file that
failed and the error."
  (interactive)
  (let ((before (devtools--selected-profile))
        reloaded errors)
    (let ((devtools-sql--profiles-watcher-inhibit t))
      (condition-case err
          (when-let* ((file (devtools--load-profiles-file)))
            (push (abbreviate-file-name file) reloaded))
        (user-error (push (concat (error-message-string err) " (the profiles stay as they were)")
                          errors))))
    ;; After the profiles file, which may name another functions file.
    (let ((file (devtools-http--functions-file)))
      (when (file-exists-p file)
        ;; Loaded once more here, and not again until it changes.
        (setq devtools-http--functions-loaded nil)
        (condition-case err
            (progn (devtools-http--load-functions)
                   (push (abbreviate-file-name file) reloaded))
          (user-error (push (error-message-string err) errors)))))
    (force-mode-line-update t)
    (let ((text (string-join
                 (append (nreverse errors)
                         (and reloaded
                              (list (concat "reloaded " (string-join (nreverse reloaded) " and "))))
                         (devtools-config--environment-notes before)
                         (devtools-sql--profile-changes))
                 "; ")))
      (cond (errors (user-error "devtools: %s" text))
            (reloaded (message "devtools: %s" text))
            (t (message "devtools: nothing to reload: no `devtools-profiles-file', and no functions file %s%s"
                        (abbreviate-file-name (devtools-http--functions-file))
                        (if (string-empty-p text) "" (concat "; " text))))))))

(provide 'devtools-config)
;;; devtools-config.el ends here
