;;; devtools-menu.el --- Transient menu for devtools  -*- lexical-binding: t; -*-

;;; Commentary:

;; One entry point for every devtools command.  Bind `devtools-menu' to
;; a key of your choice; add or rebind entries with `transient-append-suffix'
;; and friends.  Each module has a submenu of its own: p for Postgres
;; (`devtools-menu-postgres'), h for HTTP (`devtools-menu-http'), so that
;; C-c d p q opens a query file and C-c d h q a request file.  Both use
;; the same letters: q and n open files, f F s S find them, h is the
;; module's history.  H, in the top menu, lists both histories together
;; (`devtools-history'); P and F visit the profiles and functions files,
;; R loads them again (devtools-config.el).  L reloads devtools, when it
;; was loaded from its git checkout (`devtools-reload').
;; o goes back to the open file shown before, E lists the open files of
;; the environment, and o in a submenu those of that module in every
;; environment (devtools-find-open.el).
;; w goes through how C-c C-r, between a file and its result, splits
;; the window (`devtools-switch-split'); the menu stays open.
;;
;; A prefix argument typed before the menu key does not reach the
;; commands; type it in the submenu (C-u before the entry's key) instead.
;;
;; The -e option picks an environment for the next command only, leaving
;; the current environment as it is.  Set it in the top menu; it carries
;; into the submenu, whose heading says which environment applies.

;;; Code:

(require 'transient)
(require 'devtools-profiles)
(require 'devtools-sql)
(require 'devtools-http)
(require 'devtools-sql-history)
(require 'devtools-http-find)
(require 'devtools-http-history)
(require 'devtools-history)
(require 'devtools-reload)
(require 'devtools-config)
(require 'devtools-find-open)

(defun devtools-menu--title ()
  "Menu heading with the current environment."
  (concat "Devtools  environment:" (devtools-profile-label)))

(defun devtools-menu--default-environment ()
  "Return the environment commands use when -e is not set."
  (let ((devtools-sql-command-profile-function nil))
    (devtools-sql-command-profile)))

(defun devtools-menu--environment-description (&optional option)
  "Label of the -e OPTION: the environment set, or the one used if unset."
  (let ((value (and option (slot-boundp option 'value) (oref option value))))
    (concat "For this command"
            (if value
                (concat ": " (propertize value 'face 'transient-value))
              (propertize (format " (default %s)" (devtools-menu--default-environment))
                          'face 'shadow)))))

(defun devtools-menu--read-environment (prompt initial-input history)
  "Read an environment for the -e option; see `transient-infix-read'.
PROMPT, INITIAL-INPUT and HISTORY are passed to `completing-read'."
  (substring-no-properties
   (completing-read prompt (mapcar (lambda (profile) (devtools-profile-candidate (car profile)))
                                   devtools-profiles)
                    nil t initial-input history)))

(transient-define-argument devtools-menu--environment ()
  "Environment for the next command only."
  :description #'devtools-menu--environment-description
  :class 'transient-option
  ;; The label shows the value.
  :format " %k %d"
  :argument "--environment="
  :reader #'devtools-menu--read-environment)

(defconst devtools-menu--submenus '(devtools-menu-postgres devtools-menu-http)
  "Module submenus of `devtools-menu', which carry its -e into their commands.")

(defun devtools-menu--valid-environment (profile)
  "Return PROFILE, a symbol or name, if it is an environment, else nil."
  (when-let* ((profile (if (stringp profile) (intern profile) profile))
              ((assq profile devtools-profiles)))
    profile))

(defun devtools-menu--chosen-environment ()
  "Return the environment set with -e for the running menu command, or nil.
In a submenu, that is the -e set in `devtools-menu' before entering it."
  (devtools-menu--valid-environment
   (cond ((eq transient-current-command 'devtools-menu)
          (transient-arg-value "--environment=" (transient-args 'devtools-menu)))
         ((memq transient-current-command devtools-menu--submenus)
          (oref transient-current-prefix scope)))))

(setq devtools-sql-command-profile-function #'devtools-menu--chosen-environment)

(defun devtools-menu--setup-submenu (submenu)
  "Show SUBMENU, carrying the -e of `devtools-menu' into it as its scope."
  (transient-setup submenu nil nil :scope (devtools-menu--chosen-environment)))

(defun devtools-menu--submenu-title (module)
  "Heading of the MODULE submenu with the environment its commands use."
  (let ((chosen (devtools-menu--valid-environment (transient-scope))))
    (concat module "  environment:"
            (devtools-profile-label (or chosen (devtools-menu--default-environment)))
            (and chosen (propertize "  for this command (-e)" 'face 'shadow)))))

;;;###autoload (autoload 'devtools-menu-postgres "devtools-menu" nil t)
(transient-define-prefix devtools-menu-postgres ()
  "Postgres commands; the -e of `devtools-menu' applies to them."
  [:description (lambda () (devtools-menu--submenu-title "Postgres"))
   ("p" "REPL" devtools-sql-connect)
   ("q" "Query file" devtools-sql-query)
   ("n" "Named query file" devtools-sql-query-named)
   ("f" "Find query file" devtools-sql-find-file)
   ("F" "Find in all environments" devtools-sql-find-file-everywhere)
   ("s" "Find query by description" devtools-sql-find-query)
   ("S" "Find query in all environments" devtools-sql-find-query-everywhere)
   ("o" "Open query files, every environment" devtools-find-open-query-files)
   ("h" "History of queries and exports" devtools-sql-history)]
  (interactive)
  (devtools-menu--setup-submenu 'devtools-menu-postgres))

;;;###autoload (autoload 'devtools-menu-http "devtools-menu" nil t)
(transient-define-prefix devtools-menu-http ()
  "HTTP commands; the -e of `devtools-menu' applies to them."
  [:description (lambda () (devtools-menu--submenu-title "HTTP"))
   ("q" "Request file" devtools-http-request)
   ("n" "Named request file" devtools-http-request-named)
   ("f" "Find request file" devtools-http-find-file)
   ("F" "Find in all environments" devtools-http-find-file-everywhere)
   ("s" "Find request by description" devtools-http-find-request)
   ("S" "Find request in all environments" devtools-http-find-request-everywhere)
   ("o" "Open request files, every environment" devtools-find-open-request-files)
   ("h" "History of requests" devtools-http-history)]
  (interactive)
  (devtools-menu--setup-submenu 'devtools-menu-http))

(defun devtools-menu--switch-split-description ()
  "Label of the w entry, with how C-c C-r splits the window now.
See `devtools-switch-split'."
  (concat "C-c C-r splits "
          (propertize (devtools-switch-split-description) 'face 'transient-value)))

(defun devtools-menu--profiles-file-description ()
  "Label of the profiles file entry, noting when `devtools-profiles-file' is nil."
  (concat "Profiles file"
          (unless devtools-profiles-file
            (propertize " (not set)" 'face 'shadow))))

;;;###autoload (autoload 'devtools-menu "devtools-menu" nil t)
(transient-define-prefix devtools-menu ()
  "Postgres databases and HTTP APIs for the current environment."
  [:description devtools-menu--title
   ["Environment"
    ("e" "Switch" devtools-switch-profile :transient t)
    ("E" "Open files" devtools-find-open-environment)
    ("-e" devtools-menu--environment)]
   ["Modules"
    ("p" "Postgres" devtools-menu-postgres)
    ("h" "HTTP" devtools-menu-http)]
   ["Open files"
    ("o" "Previous" devtools-find-open-previous)]
   ["History"
    ("H" "Queries and requests" devtools-history)]
   ["Windows"
    ("w" devtools-cycle-switch-split
     :description devtools-menu--switch-split-description :transient t)]
   ["Config"
    ("P" devtools-open-profiles-file
     :description devtools-menu--profiles-file-description)
    ("F" "Functions file" devtools-open-functions-file)
    ("R" "Reload both" devtools-reload-config)]
   ["Development"
    ("L" "Reload devtools" devtools-reload :if devtools-reload-checkout)]])

(provide 'devtools-menu)
;;; devtools-menu.el ends here
