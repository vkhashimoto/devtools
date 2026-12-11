;;; devtools-reload.el --- Reload devtools from its checkout  -*- lexical-binding: t; -*-

;;; Commentary:

;; For developing devtools: M-x devtools-reload loads the devtools*.el
;; files of the git checkout devtools was loaded from again, without
;; restarting Emacs.  It refuses when devtools was installed otherwise
;; (no .git beside devtools.el).
;;
;; The files are loaded as source, never as .elc, in the order their
;; requires give: those of the features loaded, and the devtools files
;; they require, new ones included.  The state stays (sessions, the
;; server, histories, bound parameters, buffers, the environment, option
;; values), and what a plain `load' would leave stale is updated:
;;
;; - keymaps and syntax tables are made again and their contents put
;;   into the old ones, which buffers, text properties and
;;   `minor-mode-map-alist' keep using;
;; - faces get their new spec;
;; - an option whose default changed gets the new default, unless the
;;   user customized it or gave it another value;
;; - functions, variables and faces a file no longer defines are
;;   removed, and taken out of the hooks, timers and variable watchers;
;; - open devtools buffers are set up again, see
;;   `devtools-reload--minor-modes', and `devtools-mode' is turned off
;;   and on again;
;; - devtools-server is stopped if its program changed since it started,
;;   so that the next query starts the new one.
;;
;; defvars are state and keep their value; data that may change with the
;; code is a defconst.  For reloaded definitions to take effect, devtools
;; installs only named functions in hooks, timers, process sentinels,
;; jsonrpc callbacks and variable watchers.
;;
;; A module keeping state of a structure the new code may not read
;; declares its version in a constant named devtools-...--state-version:
;; when the version changes, the reload says to restart Emacs.

;;; Code:

(require 'cl-lib)
(require 'tabulated-list)
(require 'devtools-server)
(require 'devtools-sql)
(require 'devtools-http)

(defvar devtools-mode)
(declare-function devtools-mode "devtools" (&optional arg))

(defun devtools-reload-checkout ()
  "Return the git checkout devtools was loaded from, or nil.
That is the directory of devtools.el when a .git is beside it: a
directory, or the file of a git worktree."
  (when-let* ((library (locate-library "devtools"))
              (directory (file-name-directory (expand-file-name library)))
              ((file-exists-p (expand-file-name ".git" directory))))
    directory))

;;; The files

(defun devtools-reload--requires (file)
  "Return the devtools features FILE requires, in order."
  (with-temp-buffer
    (insert-file-contents file)
    (let (features)
      (while (re-search-forward "^(require '\\(devtools[[:alnum:]-]*\\))" nil t)
        (push (intern (match-string 1)) features))
      (nreverse features))))

(defun devtools-reload--files (directory)
  "Return the devtools files of DIRECTORY to load, as (FEATURE . FILE).
Those of the devtools features loaded, oldest first, and of the devtools
features they require, each after the files it requires."
  (let (files seen)
    (cl-labels ((visit (feature)
                  (let ((file (expand-file-name (format "%s.el" feature) directory)))
                    (when (and (not (memq feature seen)) (file-exists-p file))
                      (push feature seen)
                      (mapc #'visit (devtools-reload--requires file))
                      (push (cons feature file) files)))))
      (dolist (feature (reverse features))
        (when (string-prefix-p "devtools" (symbol-name feature))
          (visit feature))))
    (nreverse files)))

(defun devtools-reload--history-element (feature)
  "Return the `load-history' element of the file that provided FEATURE."
  (let ((provide (cons 'provide feature)))
    (seq-find (lambda (element) (member provide (cdr element))) load-history)))

;;; Keymaps and syntax tables

(defun devtools-reload--table-p (value)
  "Return non-nil if VALUE is a keymap or a syntax table."
  (or (and (consp value) (keymapp value))
      (and (char-table-p value) (eq (char-table-subtype value) 'syntax-table))))

(defun devtools-reload--release-tables (definitions)
  "Make the keymap and syntax table variables of DEFINITIONS void.
Their file then defines them again.  DEFINITIONS are those of a
`load-history' element.  Return the old tables, as (VARIABLE . TABLE)."
  (let (tables)
    (dolist (variable definitions)
      (when (and (symbolp variable) (boundp variable)
                 (devtools-reload--table-p (symbol-value variable)))
        (push (cons variable (symbol-value variable)) tables)
        (makunbound variable)))
    tables))

(defun devtools-reload--copy-table (new old)
  "Put the contents of the keymap or syntax table NEW into OLD.
OLD keeps its parent if NEW has none: a derived mode sets it when it
first runs."
  (if (keymapp old)
      (let ((parent (keymap-parent old)))
        (setcdr old (cdr new))
        (when (and parent (not (keymap-parent old)))
          (set-keymap-parent old parent)))
    (set-char-table-range old t nil)
    (map-char-table (lambda (key value) (set-char-table-range old key value)) new)
    (set-char-table-parent old (or (char-table-parent new) (char-table-parent old)))))

(defun devtools-reload--keep-tables (tables)
  "Give the variables of TABLES their old table back, with the new contents.
TABLES are as `devtools-reload--release-tables' returns them; a variable
the file did not define again gets its old table.  Return the keymaps
replaced, as (NEW . OLD)."
  (let (replaced)
    (pcase-dolist (`(,variable . ,old) tables)
      (let ((new (and (boundp variable) (symbol-value variable))))
        (when (and new (not (eq new old))
                   (eq (keymapp new) (keymapp old))
                   (devtools-reload--table-p new))
          (devtools-reload--copy-table new old)
          (when (keymapp old)
            (push (cons new old) replaced)
            (dolist (entry minor-mode-map-alist)
              (when (eq (cdr entry) new)
                (setcdr entry old)))))
        (set variable old)))
    replaced))

(defun devtools-reload--fix-parents (replaced)
  "Make the keymaps of REPLACED, (NEW . OLD), inherit from old keymaps.
A keymap made with a new parent while its file loaded gets the old one."
  (pcase-dolist (`(,_ . ,old) replaced)
    (when-let* ((parent (cdr (assq (keymap-parent old) replaced))))
      (set-keymap-parent old parent))))

;;; Options

(defun devtools-reload--defaults (definitions)
  "Return the options of DEFINITIONS with their default, as (OPTION . VALUE)."
  (let (defaults)
    (dolist (variable definitions)
      (when-let* (((symbolp variable))
                  (standard (get variable 'standard-value)))
        (condition-case nil
            (push (cons variable (eval (car standard) t)) defaults)
          (error nil))))
    defaults))

(defun devtools-reload--apply-defaults (defaults)
  "Give the options of DEFAULTS whose default changed the new one.
DEFAULTS are as `devtools-reload--defaults' returns them, before the
reload.  An option the user customized, or set to another value than
its old default, keeps its value.  Return the options set."
  (let (set)
    (pcase-dolist (`(,option . ,old) defaults)
      (when-let* ((standard (get option 'standard-value))
                  (new (condition-case nil
                           (list (eval (car standard) t))
                         (error nil))))
        (unless (or (equal (car new) old)
                    (get option 'saved-value)
                    (get option 'customized-value)
                    (get option 'theme-value)
                    (not (equal (default-value option) old)))
          (funcall (or (get option 'custom-set) #'set-default) option (car new))
          (push option set))))
    set))

;;; Definitions removed

(defun devtools-reload--hooks-and-variables ()
  "Return the hooks devtools uses and its variables, as (HOOKS . VARIABLES)."
  (let ((hooks (list 'find-file-hook 'kill-buffer-hook 'post-command-hook
                     'completion-at-point-functions 'tabulated-list-revert-hook))
        variables)
    (mapatoms (lambda (symbol)
                (when (and (boundp symbol) (string-prefix-p "devtools-" (symbol-name symbol)))
                  (push symbol variables)
                  (when (string-match-p "-\\(hook\\|functions\\)\\'" (symbol-name symbol))
                    (push symbol hooks)))))
    (cons hooks variables)))

(defun devtools-reload--unhook (function hooks variables)
  "Take FUNCTION out of HOOKS, of the watchers of VARIABLES and of timers."
  (dolist (hook hooks)
    (when (listp (default-value hook))
      (remove-hook hook function))
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (and (local-variable-p hook) (listp (symbol-value hook)))
          (remove-hook hook function t)))))
  (dolist (variable variables)
    (when (memq function (get-variable-watchers variable))
      (remove-variable-watcher variable function)))
  (dolist (timer (append timer-list timer-idle-list))
    (when (eq (timer--function timer) function)
      (cancel-timer timer))))

(defun devtools-reload--ungroup (symbol)
  "Take SYMBOL out of the devtools customization group."
  (put 'devtools 'custom-group
       (seq-remove (lambda (member) (eq (car member) symbol))
                   (get 'devtools 'custom-group))))

(defun devtools-reload--remove (before)
  "Remove the devtools definitions of BEFORE that no file defines now.
BEFORE are definitions of `load-history' elements before the reload.
Return the symbols removed."
  (let ((defined (make-hash-table :test #'equal))
        (hooks-and-variables nil)
        removed)
    (dolist (element load-history)
      (dolist (definition (cdr element))
        (puthash definition t defined)
        ;; A derived mode defines these only while they are void.
        (when (and (eq (car-safe definition) 'defun)
                   (get (cdr definition) 'derived-mode-parent))
          (dolist (suffix '("-map" "-syntax-table" "-abbrev-table"))
            (puthash (intern (format "%s%s" (cdr definition) suffix)) t defined)))))
    (dolist (definition (delete-dups before))
      (pcase-let ((`(,kind . ,symbol) (if (symbolp definition)
                                          (cons 'defvar definition)
                                        definition)))
        (when (and (memq kind '(defvar defun defface))
                   (symbolp symbol)
                   (string-prefix-p "devtools-" (symbol-name symbol))
                   (not (gethash definition defined)))
          (pcase kind
            ('defun
             (unless hooks-and-variables
               (setq hooks-and-variables (devtools-reload--hooks-and-variables)))
             (devtools-reload--unhook symbol (car hooks-and-variables) (cdr hooks-and-variables))
             (fmakunbound symbol))
            ('defvar
             (dolist (buffer (buffer-list))
               (with-current-buffer buffer
                 (kill-local-variable symbol)))
             (makunbound symbol)
             (put symbol 'standard-value nil)
             (devtools-reload--ungroup symbol))
            ;; Emacs cannot undefine a face: it loses its spec instead.
            ('defface
             (put symbol 'face-defface-spec nil)
             (put symbol 'face-documentation nil)
             (devtools-reload--ungroup symbol)))
          (push symbol removed))))
    (nreverse (delete-dups removed))))

;;; Loading

(defun devtools-reload--load (files)
  "Load FILES, as (FEATURE . FILE), keeping devtools' state.
Return a plist: :options, the options set to their new default;
:removed, the symbols no file defines any more."
  (let (before options replaced)
    (pcase-dolist (`(,feature . ,file) files)
      (let* ((element (and (featurep feature) (devtools-reload--history-element feature)))
             (old (cdr element))
             (defaults (devtools-reload--defaults old))
             (tables (devtools-reload--release-tables old)))
        ;; `defface' leaves a face with a spec alone.
        (dolist (definition old)
          (when (eq (car-safe definition) 'defface)
            (put (cdr definition) 'face-defface-spec nil)))
        (unwind-protect
            (load file nil t t)
          (setq replaced (nconc (devtools-reload--keep-tables tables) replaced)))
        ;; The element of a file loaded from elsewhere, or compiled.
        (unless (equal (car element) file)
          (setq load-history (delq element load-history)))
        (setq options (nconc (devtools-reload--apply-defaults defaults) options)
              before (append old before))))
    (devtools-reload--fix-parents replaced)
    (list :options (nreverse options)
          :removed (devtools-reload--remove before))))

;;; Open buffers

(defconst devtools-reload--minor-modes
  '((devtools-sql-query-mode . devtools-reload--refresh-query-file)
    (devtools-http-request-mode . devtools-reload--refresh-request-file)
    (devtools-sql-result-mode . devtools-reload--refresh-result))
  "Minor modes of devtools buffers, with the function setting one up again.")

(defconst devtools-reload--kept-major-modes '(devtools-http-mode)
  "devtools major modes not run again in their buffers.
Request files are files: running their mode again would run the user's
`prog-mode-hook' and lose the local variables of other packages.")

(defun devtools-reload--refresh-query-file ()
  "Set this query file up again, as when it is opened.
Its session, transaction and bound parameters stay: they are permanent
or untouched, the major mode does not run again."
  (if devtools-sql-connection
      (devtools-sql--link-query-buffer devtools-sql-connection devtools-sql-profile
                                       devtools-sql-query-name)
    (devtools-sql-query-mode 1)))

(defun devtools-reload--refresh-request-file ()
  "Set this request file up again, as when it is opened, and its highlighting."
  (if devtools-http-api
      (devtools-http--link-request-buffer devtools-http-api devtools-http-profile
                                          devtools-http-request-name)
    (devtools-http-request-mode 1))
  (when font-lock-mode
    (font-lock-refresh-defaults)))

(defun devtools-reload--refresh-result ()
  "Set this result buffer up again.
Turning `devtools-sql-result-mode' on again would unmark the cells, so
only the point tracking of the header line is installed again."
  (add-hook 'post-command-hook #'devtools-sql-result--track-point nil t)
  (devtools-sql-result--track-point))

(defun devtools-reload--rerun-major-mode ()
  "Run this buffer's devtools major mode again, keeping its devtools state.
Its devtools-... local variables are set back after the mode function;
the text stays; a tabulated list is filled and printed again."
  (let ((state (seq-filter (lambda (binding)
                             (and (consp binding)
                                  (string-prefix-p "devtools-" (symbol-name (car binding)))))
                           (buffer-local-variables)))
        (inhibit-read-only t))
    (funcall major-mode)
    (pcase-dolist (`(,variable . ,value) state)
      (set (make-local-variable variable) value))
    (when (derived-mode-p 'tabulated-list-mode)
      (tabulated-list-revert))))

(defun devtools-reload--refresh-buffers ()
  "Set the open devtools buffers up again with the new code."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (let ((refresh (delq nil (mapcar (pcase-lambda (`(,mode . ,function))
                                         (and (boundp mode) (symbol-value mode) function))
                                       devtools-reload--minor-modes))))
        (when (and (string-prefix-p "devtools-" (symbol-name major-mode))
                   (not (memq major-mode devtools-reload--kept-major-modes))
                   (fboundp major-mode))
          (push #'devtools-reload--rerun-major-mode refresh))
        (when refresh
          (condition-case err
              (progn
                (mapc #'funcall refresh)
                (when font-lock-mode
                  (font-lock-flush)))
            (error (message "devtools: could not set %s up again: %s"
                            (buffer-name) (error-message-string err)))))))))

;;; devtools-server

(defun devtools-reload--transaction-buffers ()
  "Return the query buffers whose session has a transaction open."
  (seq-filter (lambda (buffer)
                (with-current-buffer buffer
                  (and devtools-sql--session
                       (eql (car devtools-sql--session) (devtools-server-generation))
                       (member devtools-sql--tx-status '("transaction" "failed")))))
              (buffer-list)))

(defun devtools-reload--restart-server ()
  "Stop devtools-server if its program changed since it started.
The next request starts the new one.  If a query buffer has a
transaction open, which stopping rolls back, ask first.  Return
`restarted', `skipped' if the user declined, or nil if the program did
not change."
  (when (devtools-server-changed-p)
    (let ((buffers (devtools-reload--transaction-buffers)))
      (if (and buffers
               (not (y-or-n-p (format "Restart devtools-server?  It rolls back the open transaction of %s "
                                      (mapconcat #'buffer-name buffers ", ")))))
          'skipped
        (devtools-server-stop)
        (dolist (buffer buffers)
          (with-current-buffer buffer
            (setq devtools-sql--tx-status nil)
            (force-mode-line-update)))
        'restarted))))

;;; State versions

(defun devtools-reload--state-versions ()
  "Return the state versions modules declare, as (CONSTANT . VERSION)."
  (let (versions)
    (mapatoms (lambda (symbol)
                (when (and (boundp symbol)
                           (string-match-p "\\`devtools-.*--state-version\\'" (symbol-name symbol)))
                  (push (cons symbol (symbol-value symbol)) versions))))
    versions))

(defun devtools-reload--changed-modules (versions)
  "Return the modules whose state version differs from VERSIONS, sorted."
  (let (modules)
    (pcase-dolist (`(,constant . ,version) versions)
      (unless (and (boundp constant) (equal (symbol-value constant) version))
        (push (string-remove-suffix "--state-version" (symbol-name constant)) modules)))
    (sort modules #'string<)))

;;; The command

(defun devtools-reload--directory (directory)
  "Reload devtools from DIRECTORY; return the message telling what was done."
  (let ((files (devtools-reload--files directory))
        (versions (devtools-reload--state-versions))
        (mode (bound-and-true-p devtools-mode))
        report)
    ;; Off with the old code, which knows what it installed.
    (when mode
      (devtools-mode -1))
    (unwind-protect
        (setq report (devtools-reload--load files))
      (when mode
        (devtools-mode 1)))
    (devtools-reload--refresh-buffers)
    (let ((server (devtools-reload--restart-server))
          (modules (devtools-reload--changed-modules versions))
          (options (plist-get report :options))
          (removed (plist-get report :removed)))
      (string-join
       (delq nil
             (list (format "Reloaded %d devtools files from %s"
                           (length files) (abbreviate-file-name directory))
                   (pcase server
                     ('restarted "devtools-server stopped, the next use starts the new one")
                     ('skipped "devtools-server restart skipped"))
                   (when options
                     (format "options set to their new default: %s"
                             (mapconcat #'symbol-name options ", ")))
                   (when removed
                     (format "removed: %s" (mapconcat #'symbol-name removed ", ")))
                   (when modules
                     (format "restart Emacs for %s (its state changed shape)"
                             (string-join modules ", ")))))
       "; "))))

;;;###autoload
(defun devtools-reload ()
  "Load devtools again from the git checkout it was loaded from.
For developing devtools: the devtools*.el files are loaded again in
the order their requires give, keeping the state (sessions, the server,
histories, bound parameters, buffers, option values), and open devtools
buffers are set up again.  devtools-server is stopped if its program
changed, so that the next use starts the new one.  See devtools-reload.el."
  (interactive)
  (let ((directory (or (devtools-reload-checkout)
                       (user-error "devtools was not loaded from a git checkout; reload is for developing it"))))
    (message "%s" (devtools-reload--directory directory))))

(provide 'devtools-reload)
;;; devtools-reload.el ends here
