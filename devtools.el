;;; devtools.el --- Postgres databases and HTTP APIs per environment  -*- lexical-binding: t; -*-

;; Version: 0.0.4
;; Package-Requires: ((emacs "29.1") (transient "0.7"))
;; Keywords: tools, sql

;;; Commentary:

;; Entry point.  Load this, set `devtools-profiles-file' (or
;; `devtools-profiles'), enable `devtools-mode' and bind `devtools-menu'.

;;; Code:

(require 'devtools-profiles)
(require 'devtools-config)
(require 'devtools-sql)
(require 'devtools-sql-schema)
(require 'devtools-sql-history)
(require 'devtools-sql-table)
(require 'devtools-sql-expand-region)
(require 'devtools-block)
(require 'devtools-http)
(require 'devtools-http-block)
(require 'devtools-http-expand-region)
(require 'devtools-http-history)
(require 'devtools-history)
(require 'devtools-http-find)
(require 'devtools-reload)
(require 'devtools-find-open)
(require 'devtools-menu)

(defcustom devtools-display-rules
  '(("\\`\\*\\(SQL\\( Result\\)?\\|HTTP Response\\): "
     (display-buffer-reuse-window display-buffer-at-bottom)
     (window-height . 0.35)))
  "Window placement rules added to `display-buffer-alist' by `devtools-mode'.
Same format as `display-buffer-alist'.  Toggle `devtools-mode' after
changing this to apply it."
  :type 'sexp
  :group 'devtools)

(defvar devtools--installed-display-rules nil
  "Rules `devtools-mode' added to `display-buffer-alist'.")

(defconst devtools--mode-line-entry
  '(devtools-mode (:eval (when devtools-profiles
                           (concat " " (devtools-profile-label)))))
  "Mode line construct showing the current environment.")

;;;###autoload
(define-minor-mode devtools-mode
  "Show the current environment, apply window rules and link query files.
Request files are linked to their API too.
Also record queries and exports in the history (`devtools-sql-history'),
HTTP requests in theirs (`devtools-http-history'),
and report when `devtools-profiles' changes the settings of an open
connection.  Turning it on loads `devtools-profiles-file', if set and
not loaded yet."
  :global t
  :group 'devtools
  (remove-hook 'find-file-hook #'devtools-sql-link-query-file)
  (remove-hook 'find-file-hook #'devtools-http-link-request-file)
  (remove-hook 'devtools-sql-run-functions #'devtools-sql-history-add)
  (remove-hook 'devtools-http-send-functions #'devtools-http-history-add)
  (remove-variable-watcher 'devtools-profiles #'devtools-sql--profiles-watcher)
  (setq display-buffer-alist
        (seq-remove (lambda (rule) (memq rule devtools--installed-display-rules))
                    display-buffer-alist)
        devtools--installed-display-rules nil
        mode-line-misc-info (delete devtools--mode-line-entry mode-line-misc-info))
  (when devtools-mode
    ;; A broken file must not stop the init file.
    (condition-case err
        (devtools--load-profiles-file-once)
      (user-error (display-warning 'devtools (error-message-string err))))
    (setq devtools--installed-display-rules (copy-tree devtools-display-rules)
          display-buffer-alist (append devtools--installed-display-rules
                                       display-buffer-alist))
    (add-hook 'find-file-hook #'devtools-sql-link-query-file)
    (add-hook 'find-file-hook #'devtools-http-link-request-file)
    (add-hook 'devtools-sql-run-functions #'devtools-sql-history-add)
    (add-hook 'devtools-http-send-functions #'devtools-http-history-add)
    (add-variable-watcher 'devtools-profiles #'devtools-sql--profiles-watcher)
    (push devtools--mode-line-entry mode-line-misc-info)))

(provide 'devtools)
;;; devtools.el ends here
