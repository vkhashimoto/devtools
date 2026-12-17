;;; devtools-sql.el --- Postgres connections per environment  -*- lexical-binding: t; -*-

;;; Commentary:

;; Each profile lists its Postgres connections under :postgres:
;;
;;   (:name "app" :host "localhost" :port 5432 :user "dev" :database "app")
;;
;; Optional :read-only overrides `devtools-sql-read-only-in-production',
;; and :statement-timeout the environment's (see `devtools-profiles').
;; On a production connection that is not read-only, a query that may
;; write asks first, however it is run; see
;; `devtools-sql-confirm-production-writes'.
;; Passwords come from auth-source (~/.authinfo.gpg), matched on host,
;; port and user, or from a sops file with :password (sops KEY), see
;; devtools-sops.el.  Without one, psql asks for it in the minibuffer.
;;
;; `devtools-sql-connect' opens a psql REPL.  `devtools-sql-query' opens
;; a saved .sql file per environment/connection; in it, C-c C-c runs the
;; query at point (or the region) through devtools-server and shows the
;; rows in a result buffer, see `devtools-sql-result-mode' (C-u C-u
;; C-c C-c: in a new, temporary one of its own); C-c C-s
;; runs only the statement at point, even in a --# ... --! query, see
;; `devtools-sql-run-statement'; C-c C-e
;; exports all of its rows to a file, see devtools-sql-export.el;
;; C-c C-k cancels what the file is running; C-c C-w copies the query
;; to another query file, of another environment say; C-c C-d
;; describes the table at point, see devtools-sql-table.el; M-n and M-p
;; move to the next and previous query, and M-S-n and M-S-p move the
;; line at point (or the region's) down and up, see
;; devtools-move-line.el; C-S-o goes to a query of the
;; file, by its --# description, see `devtools-imenu'.  M-f, M-b, M-d
;; and M-DEL take a run of * as a word, see `devtools-sql-forward-word'.
;; C-c C-S-c comments out the query at point, or uncomments it, see
;; devtools-sql-comment.el.
;; C-c C-o goes to another open file of the environment, see
;; devtools-find-open.el.  C-c C-b begins a transaction on the file's
;; session, see `devtools-sql-begin'.
;; Parameters (:name, set with @set or --@ lines) are replaced before a
;; query runs, see devtools-sql-parameters.el; C-c C-v shows the query
;; as it would run, or a parameter's value, see devtools-show-value.el.
;;
;; A run stops after its timeout, if it has one, see
;; `devtools-sql-query-timeout': a --@@ timeout = 10min line in the
;; file, else the connection's or environment's :statement-timeout.
;; C-c C-t runs the query at point once with a timeout typed in.
;;
;; A --@@ datasource = NAME line (or --@@ ds = NAME) runs the queries
;; it applies to on another datasource of the environment, on its pool,
;; into the file's result buffer, see `devtools-sql-query-connection'.
;;
;; From Elisp, `devtools-sql-fetch' runs a query on the pool and waits
;; for its rows; `devtools-sql-fetch-value' returns its first value and
;; `devtools-sql-fetch-json' its rows as JSON.  Request files, and the
;; values of parameters, call them as {{(sql ...)}} and
;; {{(sql-json ...)}}, see `devtools-http-functions'.

;;; Code:

(require 'cl-lib)
(require 'sql)
(require 'auth-source)
(require 'pulse)
(require 'imenu)
(require 'devtools-profiles)
(require 'devtools-sops)
(require 'devtools-sql-result)
(require 'devtools-server)
(require 'devtools-sql-parameters)
(require 'devtools-saved)

(defcustom devtools-sql-psql-program "psql"
  "Name or path of the psql executable.
It is looked up from the buffer the command runs in, so a project's
envrc/nix shell is respected."
  :type 'string
  :group 'devtools)

(defcustom devtools-sql-query-directory (locate-user-emacs-file "devtools/sql/")
  "Directory for query files, one per environment and connection."
  :type 'directory
  :group 'devtools)

(defcustom devtools-sql-read-only-in-production t
  "When non-nil, production connections use read-only transactions.
A connection's :read-only key overrides this.  To write on purpose,
wrap the statements in one run: BEGIN READ WRITE; ...; COMMIT;
In a session or the psql REPL, SET default_transaction_read_only = off;
lasts for that session.  On a production connection that is not
read-only, `devtools-sql-confirm-production-writes' asks before writes."
  :type 'boolean
  :group 'devtools)

(defcustom devtools-sql-confirm-production-writes t
  "When non-nil, ask before a write on a writable production connection.
That is a connection of a production environment that is not
read-only, see `devtools-sql-read-only-in-production'.  A write is any
query `devtools-sql-read-only-query-p' does not take for a read.  It
is asked however the query runs: C-c C-c, g in a result buffer, an
export, the history.  Read-only connections are not asked about,
Postgres refuses the write anyway; nor are other environments."
  :type 'boolean
  :group 'devtools)

(defcustom devtools-sql-query-files-use-session t
  "When non-nil, queries of a query file run on its own session.
A session keeps SET, temp tables and transactions between runs, like a
psql session.  When nil, they run on the connection pool, each run
starting clean.  A prefix argument to `devtools-sql-run' runs a query
the other way (\\[universal-argument] \\[universal-argument] excepted: it asks for a temporary
result buffer).  COMMIT, ROLLBACK... run on the session while it is in
a transaction, see `devtools-sql--transaction-session-p'."
  :type 'boolean
  :group 'devtools)

(defvar-local devtools-sql-connection nil
  "Connection plist of the current query or REPL buffer.")
(put 'devtools-sql-connection 'permanent-local t)

(defvar-local devtools-sql-profile nil
  "Profile name of the current query or REPL buffer.")
(put 'devtools-sql-profile 'permanent-local t)

(defvar-local devtools-sql-query-name nil
  "Name of this query file, or nil for its datasource's default file.")
(put 'devtools-sql-query-name 'permanent-local t)

(defvar-local devtools-sql--session nil
  "The server session of this query buffer, as (GENERATION . ID).
GENERATION is `devtools-server-generation' when it was opened.")
(put 'devtools-sql--session 'permanent-local t)

(defvar-local devtools-sql--tx-status nil
  "Transaction state of this buffer's session: \"idle\", \"transaction\"
or \"failed\", or nil before its first run and once it is gone.
Set it with `devtools-sql--set-tx-status', which refreshes what shows it.")
(put 'devtools-sql--tx-status 'permanent-local t)

(defvar devtools-sql-transaction-changed-hook nil
  "Hook run in a query buffer when the transaction state of its session changes.
See `devtools-sql--tx-status'.  The bar of devtools-block.el uses it.")

(defvar-local devtools-sql--session-busy nil
  "Non-nil while this buffer's session runs a query.")
(put 'devtools-sql--session-busy 'permanent-local t)

(defun devtools-sql--describe (conn)
  "Return a user@host:port/database summary of CONN."
  (format "%s@%s:%s/%s"
          (or (plist-get conn :user) "")
          (or (plist-get conn :host) "localhost")
          (or (plist-get conn :port) 5432)
          (or (plist-get conn :database) "")))

(defun devtools-sql--connections (&optional profile)
  "Return the Postgres connections of PROFILE."
  (or (devtools-env :postgres profile)
      (user-error "Environment `%s' has no :postgres connections"
                  (or profile (devtools-current-profile)))))

(defun devtools-sql--buffer-context ()
  "Return (PROFILE . CONN) of the current query, REPL or result buffer.
Return nil elsewhere, or if PROFILE is no longer in the profiles."
  (let ((context (cond (devtools-sql-connection
                        (cons devtools-sql-profile devtools-sql-connection))
                       ((bound-and-true-p devtools-sql-result--info)
                        (cons (plist-get devtools-sql-result--info :profile)
                              (plist-get devtools-sql-result--info :connection))))))
    (and (car context) (assq (car context) devtools-profiles) context)))

(defvar devtools-sql-command-profile-function nil
  "Function returning the environment chosen for the running command.
It returns nil when none was chosen.  `devtools-menu' sets it, for its
one-shot environment option.")

(defun devtools-sql-command-profile ()
  "Return the environment for a devtools command run now.
That is the one chosen for this command in the menu, if any, else the
current buffer's environment in a query, REPL or result buffer, else
the current environment."
  (or (and devtools-sql-command-profile-function
           (funcall devtools-sql-command-profile-function))
      (car (devtools-sql--buffer-context))
      (devtools-current-profile)))

(defun devtools-sql--read-connection (&optional profile)
  "Pick a Postgres connection of PROFILE.
PROFILE defaults to `devtools-sql-command-profile'.  The current
buffer's datasource, when of PROFILE, is the default choice."
  (let* ((profile (or profile (devtools-sql-command-profile)))
         (conns (devtools-sql--connections profile))
         (context (devtools-sql--buffer-context))
         (default (and (eq (car context) profile) (plist-get (cdr context) :name))))
    (if (length= conns 1)
        (car conns)
      (let* ((find (lambda (name)
                     (seq-find (lambda (c) (equal (plist-get c :name) name)) conns)))
             (completion-extra-properties
              `(:annotation-function
                ,(lambda (name)
                   (propertize (concat "  " (devtools-sql--describe (funcall find name)))
                               'face 'completions-annotations)))))
        (funcall find (completing-read
                       (format-prompt "Datasource [%s]" default profile)
                       (mapcar (lambda (c) (plist-get c :name)) conns)
                       nil t nil nil default))))))

(defun devtools-sql--read-only-p (conn profile)
  "Return non-nil if CONN in PROFILE should be read-only."
  (if (plist-member conn :read-only)
      (plist-get conn :read-only)
    (and devtools-sql-read-only-in-production
         (devtools-production-p profile))))

(defun devtools-sql--password (conn)
  "Return the password for CONN, or nil.
That is the secret its :password stands for, (sops KEY) or (sops KEY
FILE), else auth-source's for its host, port and user."
  (if-let* ((spec (plist-get conn :password)))
      (devtools-sops-value spec (format ":password of %s" (plist-get conn :name)))
    (apply #'auth-source-pick-first-password
           :host (or (plist-get conn :host) "localhost")
           :port (format "%s" (or (plist-get conn :port) 5432))
           (when-let* ((user (plist-get conn :user)))
             (list :user user)))))

(defun devtools-sql--environment (conn profile)
  "Return the extra environment variables for psql on CONN in PROFILE."
  (delq nil
        (list (when-let* ((password (devtools-sql--password conn)))
                (concat "PGPASSWORD=" password))
              (when (devtools-sql--read-only-p conn profile)
                "PGOPTIONS=-c default_transaction_read_only=on"))))

(defun devtools-sql--buffer-name (conn profile)
  "Return the REPL buffer name for CONN in PROFILE."
  (format "*SQL: %s/%s*" profile (plist-get conn :name)))

(defun devtools-sql--set-tx-status (status)
  "Set the transaction state of this buffer's session to STATUS.
See `devtools-sql--tx-status'.  When it changes, the mode line is
redrawn, the result buffers of the runs in the transaction follow (see
`devtools-sql--follow-transaction') and
`devtools-sql-transaction-changed-hook' runs."
  (unless (equal status devtools-sql--tx-status)
    (setq devtools-sql--tx-status status)
    (devtools-sql--follow-transaction (current-buffer) status)
    (force-mode-line-update)
    (run-hooks 'devtools-sql-transaction-changed-hook)))

(defun devtools-sql--header-line ()
  "Header line showing which environment and database a buffer targets."
  (when devtools-sql-connection
    (concat (devtools-profile-label devtools-sql-profile)
            " " (plist-get devtools-sql-connection :name)
            (when devtools-sql-query-name (concat "/" devtools-sql-query-name))
            "  " (propertize (devtools-sql--describe devtools-sql-connection) 'face 'shadow)
            (when (devtools-sql--read-only-p devtools-sql-connection devtools-sql-profile)
              (propertize "  read-only" 'face 'warning))
            (pcase devtools-sql--tx-status
              ("transaction" (propertize "  in transaction" 'face 'warning))
              ("failed" (propertize "  transaction failed" 'face 'error)))
            ;; The parameters that apply at point, bound ones and the
            ;; block's, so their values are never a surprise.
            (devtools-sql-parameters-header))))

(defun devtools-sql--mark-buffer (conn profile)
  "Tag the current buffer as targeting CONN in PROFILE."
  (setq devtools-sql-connection conn
        devtools-sql-profile profile
        header-line-format '(:eval (devtools-sql--header-line))))

(defun devtools-sql--start (conn profile)
  "Return a live psql buffer for CONN in PROFILE, starting it if needed."
  (let ((existing (get-buffer (devtools-sql--buffer-name conn profile))))
    (if (and existing (comint-check-proc existing))
        existing
      (let ((program (or (executable-find devtools-sql-psql-program)
                         (user-error "Cannot find `%s'; install the PostgreSQL client or set `devtools-sql-psql-program'"
                                     devtools-sql-psql-program)))
            (env (devtools-sql--environment conn profile))
            buf)
        ;; Start from a temp buffer: sql.el switches to the new buffer
        ;; before launching psql, so variables bound in a buffer with a
        ;; local environment (envrc) would not reach the process.
        (with-temp-buffer
          (let ((default-directory (expand-file-name "~/"))
                (process-environment (append env process-environment))
                (sql-postgres-program program)
                (sql-postgres-login-params nil)
                (sql-user (or (plist-get conn :user) ""))
                (sql-server (or (plist-get conn :host) ""))
                (sql-database (or (plist-get conn :database) ""))
                (sql-port (or (plist-get conn :port) 0))
                (sql-password ""))
            (setq buf (sql-product-interactive
                       'postgres (devtools-sql--buffer-name conn profile)))))
        (with-current-buffer buf
          (devtools-sql--mark-buffer conn profile))
        buf))))

;;;###autoload
(defun devtools-sql-connect (conn &optional profile)
  "Open a psql REPL for CONN in PROFILE.
PROFILE defaults to the current environment; interactively, to
`devtools-sql-command-profile'."
  (interactive (let ((profile (devtools-sql-command-profile)))
                 (list (devtools-sql--read-connection profile) profile)))
  (pop-to-buffer (devtools-sql--start conn (or profile (devtools-current-profile)))))

;;;###autoload
(defun devtools-sql-query (conn &optional name description profile)
  "Open a query file of CONN in PROFILE.
Without NAME, the datasource's default file; with NAME, its file NAME,
created if new, with DESCRIPTION as its first line.  PROFILE defaults
to the current environment; interactively, to
`devtools-sql-command-profile'.  Interactively, a prefix argument asks
for NAME, and for DESCRIPTION if the file is new.
\\<devtools-sql-query-mode-map>\\[devtools-sql-run] runs the query at point, or the region."
  (interactive
   (let* ((profile (devtools-sql-command-profile))
          (conn (devtools-sql--read-connection profile))
          (name (and current-prefix-arg (devtools-sql--read-query-name conn profile))))
     (list conn name
           (and name (not (file-exists-p (devtools-sql--query-file conn profile name)))
                (read-string "Description (first line of the file): "))
           profile)))
  (let* ((profile (or profile (devtools-current-profile)))
         (file (devtools-sql--query-file conn profile name))
         (created (and name description (not (string-blank-p description))
                       (not (file-exists-p file)))))
    (make-directory (file-name-directory file) t)
    (when created
      (write-region (format "-- %s\n\n" (string-trim description)) nil file nil 'silent))
    (prog1 (find-file file)
      (devtools-sql--link-query-buffer conn profile name)
      (when created
        (goto-char (point-max))))))

(defun devtools-sql--query-file (conn profile &optional name)
  "Return the query file of CONN in PROFILE.
That is PROFILE/CONN.sql, or PROFILE/CONN/NAME.sql given NAME."
  (expand-file-name (if name
                        (format "%s/%s/%s.sql" profile (plist-get conn :name) name)
                      (format "%s/%s.sql" profile (plist-get conn :name)))
                    devtools-sql-query-directory))

(defun devtools-sql--query-names (conn profile)
  "Return the names of the query files of CONN in PROFILE.
The default file is not among them."
  (let ((dir (file-name-sans-extension (devtools-sql--query-file conn profile))))
    (and (file-directory-p dir)
         (mapcar #'file-name-base (directory-files dir nil "\\.sql\\'")))))

(defun devtools-sql--read-query-name (conn profile)
  "Ask for the name of a query file of CONN in PROFILE, new or existing.
A \".sql\" typed at the end is dropped: the file gets it anyway."
  (let ((name (string-remove-suffix
               ".sql"
               (string-trim
                (completing-read (format "Query file of %s/%s: " profile (plist-get conn :name))
                                 (devtools-sql--query-names conn profile))))))
    (when (or (string-empty-p name) (string-search "/" name))
      (user-error "A query file name cannot be empty or contain a slash"))
    name))

(defun devtools-sql--link-query-buffer (conn profile &optional name)
  "Make the current buffer run its queries on CONN in PROFILE.
NAME is the query file's name, nil for the default file."
  (unless (derived-mode-p 'sql-mode)
    (sql-mode))
  (sql-set-product 'postgres)
  (devtools-sql--mark-buffer conn profile)
  (setq devtools-sql-query-name name)
  (add-hook 'kill-buffer-hook #'devtools-sql--close-session nil t)
  (add-hook 'kill-buffer-query-functions #'devtools-sql--confirm-kill nil t)
  (devtools-sql-query-mode 1))

(defun devtools-sql-link-query-file ()
  "Link a file under `devtools-sql-query-directory' to its connection.
Files are PROFILE/CONNECTION.sql or PROFILE/CONNECTION/NAME.sql; for
`find-file-hook'."
  (when-let* ((file buffer-file-name)
              ((string-suffix-p ".sql" file))
              (dir (file-name-as-directory (expand-file-name devtools-sql-query-directory)))
              ((string-prefix-p dir (expand-file-name file)))
              (parts (split-string (file-relative-name file dir) "/"))
              ((memq (length parts) '(2 3)))
              (profile (intern (car parts)))
              ((assq profile devtools-profiles))
              (conn-name (if (length= parts 2) (file-name-base (cadr parts)) (cadr parts)))
              (conn (seq-find (lambda (c) (equal (plist-get c :name) conn-name))
                              (devtools-env :postgres profile))))
    (devtools-sql--link-query-buffer conn profile
                                     (and (length= parts 3) (file-name-base (nth 2 parts))))))

(defun devtools-sql--description ()
  "Return the description of the query file in the current buffer, or nil.
That is its first line, if a comment.  A --# line names the query below
it instead, see `devtools-sql-find-query'; a --@ line sets a parameter,
see `devtools-sql-resolve-query'.  Unsaved changes count."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (when (and (not (looking-at "[ \t]*--[#@]"))
                 (looking-at "[ \t]*--+[ \t]*\\(.*?\\)[ \t]*$"))
        (let ((text (match-string-no-properties 1)))
          (unless (string-empty-p text) text))))))

(defun devtools-sql--file-description (file)
  "Return the description of the query FILE, see `devtools-sql--description'."
  (with-temp-buffer
    (insert-file-contents file nil 0 4096)
    (devtools-sql--description)))

(defun devtools-sql--query-files (profiles)
  "Return the query files of the datasources of PROFILES.
Each is a list (FILE PROFILE CONN NAME), NAME being nil for a
datasource's default file, which is listed even before it exists."
  (let (files)
    (dolist (profile profiles)
      (dolist (conn (devtools-env :postgres profile))
        (push (list (devtools-sql--query-file conn profile) profile conn nil) files)
        (dolist (name (devtools-sql--query-names conn profile))
          (push (list (devtools-sql--query-file conn profile name) profile conn name)
                files))))
    (nreverse files)))

(defun devtools-sql--file-label (profile conn name with-profile)
  "Return \"CONN[/NAME]\" for a query file, PROFILE/ in front WITH-PROFILE."
  (concat (if with-profile (format "%s/" profile) "")
          (plist-get conn :name)
          (if name (concat "/" name) "")))

(defun devtools-sql--find-file-candidates (files with-profile)
  "Return completion candidates for FILES, as (CANDIDATE . FILE) pairs.
A candidate is the file's name followed by its description, so both
can be matched.  WITH-PROFILE puts the environment in front."
  (let* ((labels (mapcar (pcase-lambda (`(,_ ,profile ,conn ,name))
                           (devtools-sql--file-label profile conn name with-profile))
                         files))
         (width (apply #'max (mapcar #'length labels))))
    (cl-mapcar (lambda (label file)
                 (let ((description (or (and (file-exists-p (car file))
                                             (devtools-sql--file-description (car file)))
                                        (and (null (nth 3 file)) "(default file)"))))
                   (cons (if description
                             (concat label (make-string (- width (length label)) ?\s) "  "
                                     (propertize description 'face 'completions-annotations))
                           label)
                         file)))
               labels files)))

;;;###autoload
(defun devtools-sql-find-file (&optional all)
  "Open a query file, found by name or description.
It looks in the environment of `devtools-sql-command-profile', or in
every environment with a prefix argument ALL.  The description is a
file's first line, when it is a comment."
  (interactive "P")
  (let* ((profiles (if all (mapcar #'car devtools-profiles) (list (devtools-sql-command-profile))))
         (files (or (devtools-sql--query-files profiles)
                    (user-error "No datasources in %s"
                                (if all "the profiles" (car profiles)))))
         (candidates (devtools-sql--find-file-candidates files all))
         (choice (completing-read (if all "Query file: "
                                    (format "Query file [%s]: " (car profiles)))
                                  candidates nil t)))
    (pcase-let ((`(,file ,profile ,conn ,name) (cdr (assoc choice candidates))))
      (make-directory (file-name-directory file) t)
      (prog1 (find-file file)
        (devtools-sql--link-query-buffer conn profile name)))))

;;;###autoload
(defun devtools-sql-query-named ()
  "Open a named query file of a datasource, new or existing.
Like `devtools-sql-query' with a prefix argument."
  (interactive)
  (let ((current-prefix-arg '(4)))
    (call-interactively #'devtools-sql-query)))

;;;###autoload
(defun devtools-sql-find-file-everywhere ()
  "Open a query file of any environment, found by name or description.
Like `devtools-sql-find-file' with a prefix argument."
  (interactive)
  (devtools-sql-find-file t))

;;; Finding queries

(defconst devtools-sql--query-marker-regexp "^[ \t]*--#[ \t]*\\(.*?\\)[ \t]*$"
  "A line describing the query below it: --# DESCRIPTION.")

(defun devtools-sql--marked-queries (file)
  "Return the queries of FILE marked with a --# DESCRIPTION line.
Each is (LINE . DESCRIPTION), LINE being the marker's.  A buffer
visiting FILE is read instead, with its unsaved changes."
  (let ((buffer (find-buffer-visiting file)))
    (when (or buffer (file-exists-p file))
      (with-temp-buffer
        (if buffer
            (insert (with-current-buffer buffer
                      (save-restriction
                        (widen)
                        (buffer-substring-no-properties (point-min) (point-max)))))
          (insert-file-contents file))
        (goto-char (point-min))
        (let ((line 1)
              (counted (point-min))
              queries)
          (while (re-search-forward devtools-sql--query-marker-regexp nil t)
            (setq line (+ line (count-lines counted (match-beginning 0)))
                  counted (match-beginning 0))
            (unless (string-empty-p (match-string 1))
              (push (cons line (match-string-no-properties 1)) queries)))
          (nreverse queries))))))

(defun devtools-sql--find-query-candidates (files with-profile)
  "Return completion candidates for the marked queries of FILES.
FILES are as `devtools-sql--query-files' returns them.  Each candidate
is (CANDIDATE FILE LINE PROFILE CONN NAME); CANDIDATE is the query's
description followed by where it is, so both can be matched.
WITH-PROFILE puts the environment in front."
  (let* ((queries
          (mapcan (pcase-lambda (`(,file ,profile ,conn ,name))
                    (mapcar (pcase-lambda (`(,line . ,description))
                              (list description
                                    (format "%s:%d" (devtools-sql--file-label
                                                     profile conn name with-profile)
                                            line)
                                    file line profile conn name))
                            (devtools-sql--marked-queries file)))
                  files))
         (width (apply #'max 0 (mapcar (lambda (query) (string-width (car query))) queries))))
    (mapcar (pcase-lambda (`(,description ,where . ,rest))
              (cons (concat description
                            (make-string (- width (string-width description)) ?\s) "  "
                            (propertize where 'face 'completions-annotations))
                    rest))
            queries)))

;;;###autoload
(defun devtools-sql-find-query (&optional all)
  "Go to a query, found by its description or the file it is in.
A query has a description when the line above it is a comment
starting with --#:

  --# Unpaid invoices of the month
  select * from invoices where ...

It looks in the query files of the environment of
`devtools-sql-command-profile', or of every environment with a prefix
argument ALL."
  (interactive "P")
  (let* ((profiles (if all (mapcar #'car devtools-profiles) (list (devtools-sql-command-profile))))
         (candidates (or (devtools-sql--find-query-candidates
                          (devtools-sql--query-files profiles) all)
                         (user-error "No query described with a --# line in %s"
                                     (if all "any environment" (car profiles)))))
         (choice (completing-read (if all "Query: " (format "Query [%s]: " (car profiles)))
                                  candidates nil t)))
    (pcase-let ((`(,file ,line ,profile ,conn ,name) (cdr (assoc choice candidates))))
      (find-file file)
      (devtools-sql--link-query-buffer conn profile name)
      (goto-char (point-min))
      (forward-line (1- line))
      (recenter 1)
      (pulse-momentary-highlight-one-line (point))
      (current-buffer))))

;;;###autoload
(defun devtools-sql-find-query-everywhere ()
  "Go to a query of any environment, found by its description.
Like `devtools-sql-find-query' with a prefix argument."
  (interactive)
  (devtools-sql-find-query t))

;;; Running queries into a result buffer

(defvar devtools-sql-after-execute-functions nil
  "Functions called after a query run with `devtools-sql-execute' ends.
Each is called with the connection, the profile, and the command tags
of the statements (such as \"CREATE TABLE\"), or nil if the run failed.")

(defvar devtools-sql-run-functions nil
  "Functions called when a query run or an export ends.
Each is called with a plist describing it, made by
`devtools-sql-run-entry'.")

(defun devtools-sql-run-entry (conn profile name location sql target started &rest props)
  "Return the plist describing a run, for `devtools-sql-run-functions'.
It has :time (STARTED, a float time) :profile (PROFILE) :connection
\(CONN's name) :name (NAME, the query file's name, nil for the default
file) :file and :line (from LOCATION, where SQL is in its file, if it
came from one) :sql (SQL, as it ran) :target (TARGET, `session' or
`pool', nil when nothing ran) :elapsed (seconds since STARTED), then
PROPS: :rows (rows of the last statement that returned rows, nil if
none) :commands (command tags) :error (its message, on failure)
:timeout (the run's timeout in milliseconds, left out when nil)
:file-connection (the name of the query file's own datasource when
the query ran on another one, see `devtools-sql-query-connection';
left out when nil) and, for an export, :export, a plist (:format
:file :table).  When the query as written in its file differs from
SQL (parameters replaced, see `devtools-sql-resolve-query'),
:file-sql has it, from LOCATION's :text; when the query has a --#
line, :description has its text, from LOCATION's :description."
  (append (list :time started :profile profile :connection (plist-get conn :name)
                :name name :file (plist-get location :file) :line (plist-get location :line)
                :sql sql :target target
                :elapsed (and target (- (float-time) started)))
          (when-let* ((text (plist-get location :text)))
            (list :file-sql text))
          (when-let* ((description (plist-get location :description)))
            (list :description description))
          (cl-loop for (key value) on props by #'cddr
                   unless (and (memq key '(:timeout :file-connection)) (null value))
                   append (list key value))))

(defun devtools-sql--server-settings (conn profile)
  "Return the server's connection settings for CONN in PROFILE.
They are the connection/open parameters, the password aside."
  (list :driver "postgres"
        :host (or (plist-get conn :host) "")
        :port (or (plist-get conn :port) 0)
        :user (or (plist-get conn :user) "")
        :database (or (plist-get conn :database) "")
        :readOnly (if (devtools-sql--read-only-p conn profile) t :json-false)))

(defun devtools-sql--server-params (conn profile)
  "Return the server's connection/open parameters for CONN in PROFILE."
  (append (devtools-sql--server-settings conn profile)
          (list :password (or (devtools-sql--password conn) ""))))

(defun devtools-sql--server-id (conn profile)
  "Return the server's id for CONN in PROFILE."
  (format "%s/%s" profile (plist-get conn :name)))

(defun devtools-sql-server-request (conn profile method params callback)
  "Send METHOD with PARAMS about CONN in PROFILE to devtools-server.
The connection is opened first if needed, and PARAMS get its
:connection.  CALLBACK is called with the result and nil, or with nil
and the error plist."
  (let ((id (devtools-sql--server-id conn profile)))
    (devtools-server-ensure-open
     id (devtools-sql--server-params conn profile)
     (lambda (error)
       (if error
           (funcall callback nil error)
         (devtools-server-request method (append (list :connection id) params)
                                  callback))))))

;;; Sessions

(defun devtools-sql--use-session-p (other)
  "Return non-nil if a query file run should use its session.
OTHER (the prefix argument) asks for the other choice than
`devtools-sql-query-files-use-session'."
  (if other
      (not devtools-sql-query-files-use-session)
    devtools-sql-query-files-use-session))

(defun devtools-sql--prefix-temporary-p (arg)
  "Return non-nil if the prefix argument ARG asks for a temporary result buffer.
That is \\[universal-argument] \\[universal-argument], (16): the run shows its rows in a new result
buffer, see `devtools-sql-result-start', on the session or pool a run
without prefix would use."
  (equal arg '(16)))

(defun devtools-sql--prefix-other-p (arg)
  "Return non-nil if the prefix argument ARG asks for the other connection.
That is any prefix but \\[universal-argument] \\[universal-argument], which asks for a temporary result
buffer instead (see `devtools-sql--prefix-temporary-p'); see
`devtools-sql--use-session-p' for what the other connection is."
  (and arg (not (devtools-sql--prefix-temporary-p arg))))

(defun devtools-sql--with-session (buffer conn profile callback)
  "Call CALLBACK with the session id of BUFFER, opening one if needed.
On failure, call it with nil and the error."
  (let ((session (buffer-local-value 'devtools-sql--session buffer))
        (generation (devtools-server-generation)))
    (if (eql (car session) generation)
        (funcall callback (cdr session) nil)
      (when session
        (message "devtools: the server stopped, ending the session of %s; starting a new one"
                 (buffer-name buffer)))
      (devtools-server-request
       "session/open" (list :connection (devtools-sql--server-id conn profile))
       (lambda (result error)
         (if error
             (funcall callback nil error)
           (let ((id (plist-get result :session)))
             (if (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (setq devtools-sql--session (cons generation id))
                   (devtools-sql--set-tx-status "idle"))
               ;; The buffer was killed meanwhile.
               (devtools-server-request "session/close" (list :session id) #'ignore))
             (funcall callback id nil))))))))

(defun devtools-sql--transaction-statement (sql)
  "Return what the first transaction statement of SQL does, or nil.
`begin' for BEGIN or START TRANSACTION; `act' for a statement acting on
the transaction in progress: COMMIT, END, ROLLBACK and ABORT, which end
it, SAVEPOINT, RELEASE, ROLLBACK TO and PREPARE TRANSACTION.  COMMIT
PREPARED and ROLLBACK PREPARED, which run outside of a transaction, are
neither.  Nil when SQL has none of them."
  (seq-some (lambda (statement)
              (pcase (split-string (downcase (car statement)) "[^a-z_]+" t)
                (`(,(or "commit" "rollback") "prepared" . ,_) nil)
                (`(,(or "commit" "end" "rollback" "abort" "savepoint" "release") . ,_) 'act)
                (`("prepare" "transaction" . ,_) 'act)
                (`("begin" . ,_) 'begin)
                (`("start" "transaction" . ,_) 'begin)))
            (devtools-sql--split-sql sql)))

(defun devtools-sql--transaction-session-p (source sql)
  "Return non-nil if SQL must run on the session of SOURCE, for its transaction.
That is when the session of SOURCE, a query buffer, is in a transaction
or a failed one, and SQL acts on it (COMMIT, ROLLBACK...) before
beginning one of its own, see `devtools-sql--transaction-statement'.
On the pool there is no transaction for SQL to end: it would be left
open."
  (and (buffer-live-p source)
       (member (buffer-local-value 'devtools-sql--tx-status source) '("transaction" "failed"))
       (eq (devtools-sql--transaction-statement sql) 'act)))

(defun devtools-sql--note-transaction-session (source)
  "Say that a query asked to run on the pool runs on the session of SOURCE.
See `devtools-sql--transaction-session-p'."
  (message "devtools: run on the session of %s, which holds the transaction"
           (buffer-name source)))

(defun devtools-sql--follow-transaction (source status)
  "Show STATUS in the result buffers of the runs in SOURCE's transaction.
SOURCE is a query buffer whose session is now in the transaction state
STATUS, see `devtools-sql--tx-status'.  Its runs on the session that
show a transaction, or a failed one, ran in the transaction it was in
until now: once it fails or ends, so do they in their header lines.
The others ran outside of it, and are left as they are."
  (dolist (buffer (buffer-list))
    (let ((info (buffer-local-value 'devtools-sql-result--info buffer))
          (open (lambda (run)
                  (and (eq (plist-get run :target) 'session)
                       (member (plist-get run :tx) '("transaction" "failed"))
                       (not (equal (plist-get run :tx) status))))))
      (when (and info (eq (plist-get info :source) source))
        (with-current-buffer buffer
          (if-let* ((units (plist-get info :units)))
              (cl-loop for cell on units
                       when (funcall open (car cell))
                       do (setcar cell (devtools-sql--plist-update (car cell) :tx status)))
            (when (funcall open info)
              (setq devtools-sql-result--info (plist-put info :tx status))))
          (force-mode-line-update))))))

(defun devtools-sql--session-gone-p (error)
  "Return non-nil if ERROR says the session and its state are gone."
  (memq (plist-get error :code) '(-32003 -32005)))

(defun devtools-sql--note-session-run (buffer id result error)
  "Record in BUFFER how a run on its session ID ended.
RESULT or ERROR is the server's reply."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq devtools-sql--session-busy nil)
      (cond ((devtools-sql--session-gone-p error)
             (when (equal (cdr devtools-sql--session) id)
               (setq devtools-sql--session nil)
               (devtools-sql--set-tx-status nil)))
            (result (devtools-sql--set-tx-status (plist-get result :txStatus)))
            (error (when-let* ((status (plist-get (plist-get error :data) :txStatus)))
                     (devtools-sql--set-tx-status status))))
      (force-mode-line-update))))

(defun devtools-sql--session-live-p ()
  "Return non-nil if the current buffer has a session on the running server."
  (and devtools-sql--session
       (devtools-server-running-p)
       (eql (car devtools-sql--session) (devtools-server-generation))))

(defun devtools-sql--close-session ()
  "Close the session of the current buffer, if its server still runs."
  (when (devtools-sql--session-live-p)
    (devtools-server-request "session/close" (list :session (cdr devtools-sql--session))
                             #'ignore))
  (setq devtools-sql--session nil)
  (devtools-sql--set-tx-status nil))
(put 'devtools-sql--close-session 'permanent-local-hook t)

(defun devtools-sql--confirm-kill ()
  "Ask before killing a query buffer whose session is in a transaction.
Killing it closes the session, which rolls the transaction back.  For
`kill-buffer-query-functions'."
  (or (not (equal devtools-sql--tx-status "transaction"))
      (not (devtools-sql--session-live-p))
      (y-or-n-p (format "Kill %s and roll back its open transaction on %s? "
                        (buffer-name)
                        (devtools-sql--server-id devtools-sql-connection devtools-sql-profile)))))
(put 'devtools-sql--confirm-kill 'permanent-local-hook t)

(defun devtools-sql--confirm-quit ()
  "Ask before quitting Emacs while query files are in a transaction.
Quitting stops the server, which rolls them back.  For
`kill-emacs-query-functions'."
  (let ((open (seq-filter (lambda (buffer)
                            (with-current-buffer buffer
                              (and (equal devtools-sql--tx-status "transaction")
                                   (devtools-sql--session-live-p))))
                          (buffer-list))))
    (or (null open)
        (y-or-n-p (format "%d open transaction%s (%s); quit and roll %s back? "
                          (length open) (if (cdr open) "s" "")
                          (mapconcat (lambda (buffer)
                                       (with-current-buffer buffer
                                         (concat (format "%s/%s" devtools-sql-profile
                                                         (plist-get devtools-sql-connection :name))
                                                 (and devtools-sql-query-name
                                                      (concat "/" devtools-sql-query-name)))))
                                     open ", ")
                          (if (cdr open) "them" "it"))))))

(add-hook 'kill-emacs-query-functions #'devtools-sql--confirm-quit)

(defun devtools-sql--server-stopped ()
  "Forget the transaction state of the sessions of a server that stopped.
Their connections closed with it, which rolled their transactions back.
For `devtools-server-stopped-hook'."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (and devtools-sql--tx-status (not (devtools-sql--session-live-p)))
        (devtools-sql--set-tx-status nil)))))

(add-hook 'devtools-server-stopped-hook #'devtools-sql--server-stopped)

;;; Keeping connections up to date with the profiles

(defun devtools-sql--current-connection (conn profile)
  "Return CONN as PROFILE currently defines it, found by name.
Query buffers keep the connection they were linked with; the profile
may have been edited since.  Return CONN if it is no longer there."
  (or (seq-find (lambda (c) (equal (plist-get c :name) (plist-get conn :name)))
                (devtools-env :postgres profile))
      conn))

(defconst devtools-sql--setting-labels
  '((:host . "host") (:port . "port") (:user . "user") (:database . "database")
    (:readOnly . "read-only"))
  "Connection settings that need a new connection when they change.")

(defun devtools-sql--setting-text (key value)
  "Return VALUE of the setting KEY as shown to the user."
  (cond ((eq key :readOnly) (if (eq value t) "on" "off"))
        ((member value '("" 0 nil)) "default")
        (t (format "%s" value))))

(defun devtools-sql--settings-changes (old new)
  "Describe how the settings changed from OLD to NEW server parameters.
Return nil when they are the same, the password aside."
  (let (changes)
    (pcase-dolist (`(,key . ,label) devtools-sql--setting-labels)
      (let ((before (plist-get old key))
            (after (plist-get new key)))
        (unless (equal before after)
          (push (format "%s: %s → %s" label
                        (devtools-sql--setting-text key before)
                        (devtools-sql--setting-text key after))
                changes))))
    (and changes (string-join (nreverse changes) ", "))))

(defun devtools-sql--session-buffers (id)
  "Return the query buffers with a session on the server connection ID."
  (seq-filter (lambda (buffer)
                (with-current-buffer buffer
                  (and devtools-sql--session
                       (eql (car devtools-sql--session) (devtools-server-generation))
                       devtools-sql-connection
                       (equal (devtools-sql--server-id devtools-sql-connection
                                                       devtools-sql-profile)
                              id))))
              (buffer-list)))

(defun devtools-sql--count-text (names singular plural)
  "Return \"SINGULAR a\" or \"PLURAL a, b\" for NAMES, or nil if none."
  (when (length> names 0)
    (format "%s %s" (if (length= names 1) singular plural)
            (string-join (append names nil) ", "))))

(defun devtools-sql--session-state-text (buffer)
  "Describe what the session of BUFFER holds, or return nil if nothing."
  (let* ((reply (devtools-server-call "session/state"
                                      (list :session (cdr (buffer-local-value
                                                           'devtools-sql--session buffer)))))
         (state (plist-get reply :result))
         (error (plist-get reply :error)))
    (cond
     ;; Already gone: nothing to lose.
     ((eql (plist-get error :code) -32003) nil)
     ((eql (plist-get error :code) -32004) "a query running")
     (error (format "unknown state (%s)" (plist-get error :message)))
     (t
      (let ((parts
             (delq nil
                   (list (pcase (plist-get state :transaction)
                           ("transaction" "open transaction")
                           ("failed" "failed transaction"))
                         (devtools-sql--count-text (plist-get state :tempTables)
                                                   "temp table" "temp tables")
                         (devtools-sql--count-text (plist-get state :settings) "SET" "SET")
                         (devtools-sql--count-text (plist-get state :prepared)
                                                   "prepared statement" "prepared statements")
                         (devtools-sql--count-text (plist-get state :cursors) "cursor" "cursors")
                         (devtools-sql--count-text (plist-get state :listening) "LISTEN" "LISTEN")
                         (let ((locks (or (plist-get state :advisoryLocks) 0)))
                           (when (> locks 0)
                             (format "%d advisory lock%s" locks (if (= locks 1) "" "s"))))))))
        (and parts (string-join parts ", ")))))))

(defun devtools-sql--refresh-connection (conn profile)
  "Bring the server connection of CONN in PROFILE up to date, if open.
Called before interactive runs.  A new password is passed on without
closing anything.  Other changes need a new connection, which closes
its sessions: that happens at once if no session holds state, else
only if the user agrees; otherwise the current connection stays."
  (let* ((id (devtools-sql--server-id conn profile))
         (old (devtools-server-opened-params id))
         (new (devtools-sql--server-params conn profile)))
    (when (and old (not (equal old new)))
      (let ((changes (devtools-sql--settings-changes old new)))
        (if (null changes)
            (devtools-server-open id new)
          (let* ((buffers (devtools-sql--session-buffers id))
                 (held (delq nil (mapcar (lambda (buffer)
                                           (when-let* ((text (devtools-sql--session-state-text buffer)))
                                             (format "  %s: %s" (buffer-name buffer) text)))
                                         buffers))))
            (if (and held
                     (not (y-or-n-p
                           (format "Settings of %s changed (%s).  Reopening loses:\n%s\nReopen now? "
                                   id changes (string-join held "\n")))))
                (message "devtools: %s keeps its current connection and settings" id)
              (devtools-server-open id new)
              ;; The server closed their sessions; the next runs open new ones.
              (dolist (buffer buffers)
                (with-current-buffer buffer
                  (setq devtools-sql--session nil)
                  (devtools-sql--set-tx-status nil)))
              (message "devtools: reopened %s (%s)" id changes))))))))

(defun devtools-sql--profile-changes ()
  "Return reports of the open connections whose settings differ from the profiles.
A list of strings, one per connection."
  (let (reports)
    (pcase-dolist (`(,id . ,params) (devtools-server-opened-connections))
      (when (string-match "\\`\\([^/]+\\)/\\(.*\\)\\'" id)
        (let* ((profile (intern (match-string 1 id)))
               (name (match-string 2 id))
               (conn (and (assq profile devtools-profiles)
                          (seq-find (lambda (c) (equal (plist-get c :name) name))
                                    (devtools-env :postgres profile)))))
          (if (null conn)
              (push (format "%s is no longer in the profiles (its connection stays open until the server stops)"
                            id)
                    reports)
            (when-let* ((changes (devtools-sql--settings-changes
                                  params (devtools-sql--server-settings conn profile))))
              (push (format "%s settings changed (%s); the next run reopens it%s"
                            id changes
                            (if (devtools-sql--session-buffers id)
                                ", asking first if a session holds state"
                              ""))
                    reports))))))
    (nreverse reports)))

(defun devtools-sql--report-profile-changes ()
  "Report the open connections whose settings differ from the profiles.
Nothing is reopened here: the next interactive run does that."
  (when-let* ((reports (devtools-sql--profile-changes)))
    (message "devtools: %s" (string-join reports "; "))))

(defvar devtools-sql--profiles-watcher-inhibit nil
  "Non-nil while whoever sets `devtools-profiles' reports the changes itself.")

(defun devtools-sql--profiles-watcher (_symbol _value operation _where)
  "Report profile changes to open connections once `devtools-profiles' is set.
OPERATION is the kind of change, see `add-variable-watcher'."
  (when (and (eq operation 'set) (not devtools-sql--profiles-watcher-inhibit))
    ;; Watchers run before the new value is in place.
    (run-at-time 0 nil #'devtools-sql--report-profile-changes)))

;;; Another datasource of the environment

(defconst devtools-sql--datasource-settings '("datasource" "ds")
  "Names of the --@@ setting choosing the datasource a query runs on.")

(defun devtools-sql-query-connection (start end)
  "Return the datasource the query between START and END runs on.
That is the file's own, `devtools-sql-connection', unless a
--@@ datasource = NAME line (or --@@ ds = NAME) applies to the query,
scoped as `devtools-sql-query-settings' says: then the datasource NAME
of the same environment, as the profiles define it now.  NAME
\"default\", or the file's own datasource's, means the file's own.
Signal a `user-error' listing the environment's datasources if none is
named NAME."
  (let ((case-fold-search t))
    (if-let* (((save-excursion
                 (goto-char (point-min))
                 (re-search-forward "^[ \t]*--@@[ \t]*\\(?:datasource\\|ds\\)[ \t]*=" nil t)))
              (setting (seq-find (lambda (setting)
                                   (member-ignore-case (car setting)
                                                       devtools-sql--datasource-settings))
                                 (devtools-sql-query-settings start end 'setting)))
              (name (cdr setting))
              ((not (or (string-equal-ignore-case name "default")
                        (equal name (plist-get devtools-sql-connection :name))))))
        (let ((conns (devtools-env :postgres devtools-sql-profile)))
          (or (seq-find (lambda (conn) (equal (plist-get conn :name) name)) conns)
              (user-error "No datasource `%s' in %s (--@@ %s); its datasources: %s"
                          name devtools-sql-profile (car setting)
                          (mapconcat (lambda (conn) (plist-get conn :name)) conns ", "))))
      devtools-sql-connection)))

(defun devtools-sql--file-connection (conn source)
  "Return the datasource of the query buffer SOURCE if it is not CONN.
Nil when SOURCE is nil or its datasource is CONN.  A query of SOURCE
run on CONN is then on another datasource than its file's, see
`devtools-sql-query-connection'."
  (when-let* (((buffer-live-p source))
              (own (buffer-local-value 'devtools-sql-connection source))
              ((not (equal (plist-get own :name) (plist-get conn :name)))))
    own))

;;; Timeouts

(defconst devtools-sql--timeout-units
  '(("ms" . 1) ("s" . 1000) ("min" . 60000) ("h" . 3600000) ("d" . 86400000))
  "Units of a timeout as Postgres writes them, in milliseconds.")

(defun devtools-sql-parse-timeout (value &optional where)
  "Return the timeout VALUE in milliseconds, or nil for no limit.
VALUE is a duration as Postgres writes them, such as \"500ms\",
\"30s\", \"10min\", \"2h\" or \"1d\", or a number of seconds, as a
number or a string.  0, \"none\" and nil mean no limit.  Signal a
`user-error' if VALUE is none of these, saying it came from WHERE,
such as \"--@@ timeout\"."
  (let ((text (string-trim (format "%s" (or value 0))))
        (case-fold-search t))
    (cond
     ((string-equal-ignore-case text "none") nil)
     ((string-match "\\`\\([0-9]+\\(?:\\.[0-9]*\\)?\\|\\.[0-9]+\\)[ \t]*\\([[:alpha:]]*\\)\\'" text)
      (let* ((number (string-to-number (match-string 1 text)))
             (unit (match-string 2 text))
             (factor (if (string-empty-p unit)
                         1000
                       (cdr (assoc-string unit devtools-sql--timeout-units t))))
             (ms (and factor (round (* number factor)))))
        (cond ((null factor) (devtools-sql--bad-timeout text where))
              ((zerop number) nil)
              ((< ms 1) (devtools-sql--bad-timeout text where))
              (t ms))))
     (t (devtools-sql--bad-timeout text where)))))

(defun devtools-sql--bad-timeout (text where)
  "Signal a `user-error' for the invalid timeout TEXT, from WHERE."
  (user-error "Invalid timeout `%s'%s: use a duration such as 500ms, 30s, 10min or 2h, a number of seconds, or 0 or none for no limit"
              text (if where (format " (%s)" where) "")))

(defun devtools-sql-format-timeout (ms)
  "Return the timeout MS, in milliseconds, as text: 500ms, 30s, 10min, 2h.
The largest unit that divides it is used, as devtools-server does.
Nil, no limit, is \"none\"."
  (if (null ms)
      "none"
    (or (seq-some (pcase-lambda (`(,name . ,factor))
                    (and (zerop (% ms factor)) (format "%d%s" (/ ms factor) name)))
                  '(("h" . 3600000) ("min" . 60000) ("s" . 1000)))
        (format "%dms" ms))))

(defun devtools-sql--default-timeout (conn profile)
  "Return the timeout of runs on CONN in PROFILE, in milliseconds, or nil.
That is the :statement-timeout of CONN, as PROFILE defines it now, else
PROFILE's; 0, \"none\" or nil in CONN means no limit, whatever PROFILE says."
  ;; Not `devtools-env': a profile gone from the profiles has no timeout,
  ;; and the run reports it is gone.
  (let* ((plist (cdr (assq profile devtools-profiles)))
         (conn (or (seq-find (lambda (c) (equal (plist-get c :name) (plist-get conn :name)))
                             (plist-get plist :postgres))
                   conn)))
    (if (plist-member conn :statement-timeout)
        (devtools-sql-parse-timeout (plist-get conn :statement-timeout)
                                    (format ":statement-timeout of %s/%s"
                                            profile (plist-get conn :name)))
      (devtools-sql-parse-timeout (plist-get plist :statement-timeout)
                                  (format ":statement-timeout of %s" profile)))))

(defun devtools-sql-query-timeout (start end)
  "Return the timeout of the query between START and END, or nil for none.
It is in milliseconds.  A --@@ timeout = VALUE line that applies to the
query (see `devtools-sql-query-settings') wins; else the
:statement-timeout of the datasource it runs on (see
`devtools-sql-query-connection'), else its environment's.  Signal a
`user-error' if the value that applies is not a timeout, see
`devtools-sql-parse-timeout'."
  (if-let* ((setting (assoc-string "timeout" (devtools-sql-query-settings start end 'setting) t)))
      (devtools-sql-parse-timeout (cdr setting) "--@@ timeout")
    (devtools-sql--default-timeout (devtools-sql-query-connection start end)
                                   devtools-sql-profile)))

(defun devtools-sql--read-timeout (default)
  "Ask for the timeout of a run, offering DEFAULT, in milliseconds or nil.
Return it in milliseconds, or 0 for no limit."
  (let ((answer (read-string (format-prompt "Timeout for this run"
                                            (devtools-sql-format-timeout default)))))
    (or (if (string-blank-p answer)
            default
          (devtools-sql-parse-timeout answer))
        0)))

;;; Running queries

(defvar devtools-sql--runs (make-hash-table :test #'equal)
  "Runs that have not ended, by run id, for cancelling them.
Each is a plist (:state STATE :source BUFFER).  STATE is `waiting'
until the run is sent to the server, then `sent'; `cancelled' if it
was cancelled while waiting, so it is not sent.  BUFFER is the query
buffer that started it, or nil.")

(defvar devtools-sql--run-count 0
  "Number of run ids made so far.")

(defconst devtools-sql--cancelled-error
  '(:message "Cancelled before it started")
  "The error of a run cancelled before it was sent to the server.")

(defun devtools-sql-new-run-id (&optional source)
  "Return the id of a new run, started from the query buffer SOURCE if any.
Given as the :runId of `devtools-sql-server-run', it lets
`devtools-sql-cancel-run' cancel the run."
  (let ((id (format "r%d" (cl-incf devtools-sql--run-count))))
    (puthash id (list :state 'waiting :source source) devtools-sql--runs)
    id))

(defun devtools-sql-cancel-run (id)
  "Cancel the run ID; return nil if it has ended.
A run the server has is cancelled there and ends with Postgres' error;
one not sent yet is not sent."
  (when-let* ((run (gethash id devtools-sql--runs)))
    (pcase (plist-get run :state)
      ('waiting (puthash id (plist-put run :state 'cancelled) devtools-sql--runs) t)
      ('cancelled t)
      ('sent (when (devtools-server-running-p)
               (devtools-server-request "query/cancel" (list :runId id) #'ignore)
               t)))))

(defun devtools-sql--source-runs (buffer)
  "Return the ids of the runs started from BUFFER that have not ended."
  (let (ids)
    (maphash (lambda (id run)
               (when (eq (plist-get run :source) buffer)
                 (push id ids)))
             devtools-sql--runs)
    ids))

(defun devtools-sql-cancel ()
  "Cancel the queries and exports this query file is running.
That is the run on its session and the runs on the pool it started.  A
cancelled query fails with Postgres' error, and a session in a
transaction is left with a failed one, to roll back."
  (interactive)
  (let ((ids (seq-filter #'devtools-sql-cancel-run
                         (devtools-sql--source-runs (current-buffer)))))
    (unless ids
      (user-error "No query of this file is running"))
    (message "Cancelling %s..."
             (if (cdr ids) (format "%d queries" (length ids)) "the query"))))

(defvar devtools-sql--write-confirmed nil
  "Non-nil while running a query whose write was confirmed already.
Commands that ask for more, such as an export's file, confirm before
that and bind this around the run, so it is not asked twice.")

(defun devtools-sql--writable-p (conn profile)
  "Return non-nil if a write on CONN in PROFILE would go through.
That is when it is not read-only, or when its server connection is
still open writable: settings changed since but it was not reopened."
  (or (not (devtools-sql--read-only-p conn profile))
      (eq (plist-get (devtools-server-opened-params (devtools-sql--server-id conn profile))
                     :readOnly)
          :json-false)))

(defun devtools-sql--query-summary (sql)
  "Return the first line of SQL that is not blank or a comment, for prompts.
It is cut to 60 characters; an ellipsis at its end means there is more."
  (let* ((sql (string-trim sql))
         (line (string-trim
                (or (seq-find (lambda (line)
                                (not (string-match-p "\\`[ \t]*\\(--.*\\)?\\'" line)))
                              (split-string sql "\n"))
                    sql)))
         (short (truncate-string-to-width line 60 nil nil "…")))
    (if (and (equal short line) (not (equal line sql)))
        (concat line " …")
      short)))

(defun devtools-sql--write-needs-confirmation-p (conn profile sql)
  "Return non-nil if SQL on CONN in PROFILE needs a confirmation to run.
See `devtools-sql-confirm-write'."
  (and devtools-sql-confirm-production-writes
       (not devtools-sql--write-confirmed)
       (not (devtools-sql-read-only-query-p sql))
       (devtools-production-p profile)
       (devtools-sql--writable-p (devtools-sql--current-connection conn profile)
                                 profile)))

(defun devtools-sql-confirm-write (conn profile sql)
  "Ask before running SQL on CONN in PROFILE if it may write on production.
It asks when `devtools-sql-confirm-production-writes' is on, PROFILE is
a production environment, CONN is not read-only and SQL is not a read
\(see `devtools-sql-read-only-query-p'), unless
`devtools-sql--write-confirmed' says it was asked already.  CONN is
taken as PROFILE defines it now.  Signal a `user-error' if the answer
is no; return non-nil if it was yes."
  (when (devtools-sql--write-needs-confirmation-p conn profile sql)
    (let ((id (devtools-sql--server-id conn profile)))
      (unless (y-or-n-p (format "Run this write on %s: %s? "
                                (propertize id 'face (devtools-profile-face profile))
                                (devtools-sql--query-summary sql)))
        (user-error "Nothing run on %s" id)))
    t))

(defun devtools-sql-server-execute (conn profile sql callback &optional session-buffer run-id
                                          max-rows skip-rows timeout limit)
  "Run SQL on CONN in PROFILE through devtools-server.
With SESSION-BUFFER, a query buffer, run on its session; else on the
pool.  RUN-ID, from `devtools-sql-new-run-id', lets the run be
cancelled.  The server sends at most MAX-ROWS rows of each result, by
default `devtools-sql-result-max-rows', after its first SKIP-ROWS.
TIMEOUT, in milliseconds, has the server cancel it once it has run
that long.  With LIMIT, a query of one SELECT stops once it has those
rows, see `devtools-sql-result-limit-query'.  CALLBACK is called with
the server's result and nil, or with nil and the error plist."
  (devtools-sql-server-run conn profile "query/execute"
                           (append (list :sql sql :maxRows (or max-rows devtools-sql-result-max-rows))
                                   (and skip-rows (> skip-rows 0) (list :skipRows skip-rows))
                                   (and run-id (list :runId run-id))
                                   (and timeout (list :timeoutMs timeout))
                                   (and limit (list :limit t)))
                           callback session-buffer))

(defun devtools-sql-server-run (conn profile method params callback &optional session-buffer)
  "Send METHOD with PARAMS, a query to run, about CONN in PROFILE.
With SESSION-BUFFER, a query buffer, it runs on its session (PARAMS
get its :session); else on the pool.  PARAMS get the :connection.  A
:runId in PARAMS, from `devtools-sql-new-run-id', lets
`devtools-sql-cancel-run' cancel it.  CALLBACK is called with the
server's result and nil, or with nil and the error plist."
  (let* ((id (devtools-sql--server-id conn profile))
         (run-id (plist-get params :runId))
         (done callback)
         (callback (lambda (result error)
                     (when run-id
                       (remhash run-id devtools-sql--runs))
                     (funcall done result error)))
         (send (lambda (params callback)
                 (let ((run (and run-id (gethash run-id devtools-sql--runs))))
                   (if (eq (plist-get run :state) 'cancelled)
                       (funcall callback nil devtools-sql--cancelled-error)
                     (when run-id
                       (puthash run-id (plist-put run :state 'sent) devtools-sql--runs))
                     (devtools-server-request method params callback))))))
    (when (and run-id (not (gethash run-id devtools-sql--runs)))
      (puthash run-id (list :state 'waiting) devtools-sql--runs))
    (devtools-server-ensure-open
     id (devtools-sql--server-params conn profile)
     (lambda (error)
       (cond
        (error (funcall callback nil error))
        ((buffer-live-p session-buffer)
         (devtools-sql--with-session
          session-buffer conn profile
          (lambda (session error)
            (if error
                (progn (devtools-sql--note-session-run session-buffer nil nil error)
                       (funcall callback nil error))
              (funcall send (append (list :connection id :session session) params)
                       (lambda (result error)
                         (devtools-sql--note-session-run session-buffer session result error)
                         (funcall callback result error)))))))
        (t
         (funcall send (append (list :connection id) params) callback)))))))

(defun devtools-sql-execute (conn profile query &optional source use-session location
                                   max-rows skip-rows timeout into)
  "Run QUERY on CONN in PROFILE and show the result in a result buffer.
SOURCE is the query buffer it comes from, if any: its result buffer
shows the result.  With USE-SESSION, run on SOURCE's session; else on
the pool, unless QUERY acts on the transaction SOURCE's session is in
\(COMMIT, ROLLBACK...): on the pool it would be left open, so it runs on
the session, see `devtools-sql--transaction-session-p'.  CONN may be
another datasource than SOURCE's (see
`devtools-sql-query-connection'): it runs on the pool then, SOURCE's
session being on its own datasource.  LOCATION, a plist (:file :line
:marker :text), is where QUERY is in its file, if it came from one;
:text is the query as written there when QUERY differs, its
parameters replaced.  Every
statement's result is shown, up to MAX-ROWS rows of each, by default
`devtools-sql-result-max-rows'.  TIMEOUT, in milliseconds, stops the
query once it has run that long; nil means no limit.  Running it again
from the result buffer keeps that limit and TIMEOUT, and runs QUERY as
it is, without reading the file's parameters and settings again.  A
write on a writable production connection is confirmed first, see
`devtools-sql-confirm-write'.

With SKIP-ROWS, the result buffer shows that many rows of each result
already (`devtools-sql-result-fetch-more'): only the rows after them
are fetched, and added to those.  Should the results no longer line up
with the ones shown, the query runs again for all MAX-ROWS rows.

INTO t shows the result in a new temporary result buffer instead of the
file's, see `devtools-sql-result-start'; running it again from there
\(INTO that buffer) runs it in that buffer, and the file's result buffer
is left as it is."
  (let* ((source (and (buffer-live-p source) source))
         (file-conn (devtools-sql--file-connection conn source))
         ;; COMMIT, ROLLBACK... go to the session holding the transaction.
         (redirect (and (not use-session) (not file-conn)
                        (devtools-sql--transaction-session-p source query)))
         (use-session (or use-session redirect))
         (session-buffer (and use-session (not file-conn) source))
         (name (and source (buffer-local-value 'devtools-sql-query-name source)))
         ;; The file's result buffer, whichever datasource runs it.
         (result-conn (or file-conn conn))
         (shown (and skip-rows
                     (when-let* ((buffer (devtools-sql-result-target result-conn profile name into)))
                       (plist-get (buffer-local-value 'devtools-sql-result--info buffer) :results))))
         (skip-rows (and shown skip-rows))
         (result nil))
    (when session-buffer
      (devtools-sql--check-session-free session-buffer))
    (setq conn (devtools-sql--current-connection conn profile))
    (devtools-sql-confirm-write conn profile query)
    ;; Fail before touching the result buffer if the server cannot start.
    (devtools-server)
    (when (and source (not file-conn))
      (with-current-buffer source
        (setq devtools-sql-connection conn)))
    (devtools-sql--refresh-connection conn profile)
    (when redirect
      (devtools-sql--note-transaction-session source))
    (let* (;; After its parameters and calls: the result buffer's
           ;; header line, its history entry and the time it took all
           ;; start here.
           (started (float-time))
           (target (if session-buffer 'session 'pool))
           (run (list 'run))
           (run-id (devtools-sql-new-run-id source)))
      (setq result (devtools-sql-result-start
                    conn profile
                    ;; Without a LIMIT, a re-run (`g') keeps this run's; a
                    ;; temporary buffer's runs again in it.
                    (lambda (&optional limit skip)
                      (devtools-sql-execute conn profile query source use-session location
                                            (or limit max-rows) skip timeout (and into result)))
                    query name location file-conn started into))
      (with-current-buffer result
        (setq devtools-sql-result--info
              (thread-first devtools-sql-result--info
                            (plist-put :run run)
                            (plist-put :target target)
                            (plist-put :source source)
                            (plist-put :max-rows (or max-rows devtools-sql-result-max-rows))
                            (plist-put :timeout timeout)
                            ;; Each statement shows above its result.
                            (plist-put :parts (devtools-sql--statement-parts query location)))
              devtools-sql-result--cancel-function
              (lambda () (devtools-sql-cancel-run run-id))))
      (when session-buffer
        (with-current-buffer session-buffer
          (setq devtools-sql--session-busy t)))
      (devtools-sql-server-execute
       conn profile query
       (lambda (response error)
         (when (buffer-live-p session-buffer)
           (with-current-buffer session-buffer
             (setq devtools-sql--session-busy nil)))
         ;; A query that was run again in the meantime is stale.
         (when (eq run (devtools-sql--result-run result))
           (when session-buffer
             (with-current-buffer result
               (setq devtools-sql-result--info
                     (plist-put devtools-sql-result--info :tx
                                (or (plist-get response :txStatus)
                                    (plist-get (plist-get error :data) :txStatus))))))
           (let ((joined (and skip-rows response
                              (devtools-sql-result-join-rows
                               shown (append (plist-get response :results) nil)))))
             (cond
              (error
               (devtools-sql-result-show-error
                result
                (if (devtools-sql--session-gone-p error)
                    (plist-put (copy-sequence error) :message
                               (concat (plist-get error :message)
                                       ".  Run again to start a new session."))
                  error)
                (- (float-time) started)))
              ((and skip-rows (not joined))
               ;; Not the results shown any more: all of them again.
               (devtools-sql-execute conn profile query source use-session location
                                     max-rows nil timeout (and into result)))
              (t
               ;; Each result set shown is kept, numbered, see devtools-saved.el.
               (devtools-sql-result-show
                result
                (devtools-saved-add-results
                 profile (plist-get conn :name) query
                 (if joined (plist-put (copy-sequence response) :results (vconcat joined)) response)
                 (plist-get location :description))
                (- (float-time) started))))))
         (let* ((results (append (plist-get response :results) nil))
                (commands (mapcar (lambda (set) (plist-get set :command)) results))
                (rows (seq-find (lambda (set) (plist-get set :columns)) (reverse results))))
           (run-hook-with-args 'devtools-sql-after-execute-functions conn profile
                               (and response commands))
           (run-hook-with-args 'devtools-sql-run-functions
                               (devtools-sql-run-entry
                                conn profile name location query target started
                                :rows (and (not (plist-get rows :more)) (plist-get rows :totalRows))
                                :commands commands
                                :error (plist-get error :message) :timeout timeout
                                :file-connection (plist-get file-conn :name)))))
       session-buffer run-id
       (if skip-rows (- (or max-rows devtools-sql-result-max-rows) skip-rows) max-rows)
       skip-rows timeout devtools-sql-result-limit-query))))

(defun devtools-sql-result-count-rows ()
  "Count all rows of the result at point, of which only the first show.
Its query stopped once it had the rows shown (see
`devtools-sql-result-limit-query'), so how many there are is not
known.  devtools-server counts them, running `select count(*)' over
the query, on the same session or pool and with the same timeout, if
\\<devtools-sql-result-mode-map>\\[devtools-sql-result-rerun] could run it (see `devtools-sql-result-allow-rerun').  The result
then says \"first 1000 of 1500 rows\", which fetching more rows keeps."
  (interactive)
  (unless devtools-sql-result-mode
    (user-error "No result to count the rows of"))
  (let* ((buffer (current-buffer))
         (number (devtools-sql-result--current-result))
         (set (and number (nth (1- number) (plist-get devtools-sql-result--info :results)))))
    (unless (plist-get set :more)
      (user-error (if (plist-get set :columns)
                      "All rows of this result are counted already"
                    "No result with rows to count here")))
    (let* ((run (devtools-sql-result-run-of number))
           (sql (plist-get run :sql))
           (profile (plist-get run :profile))
           (conn (devtools-sql--current-connection (plist-get run :connection) profile))
           (source (plist-get run :source))
           (session-buffer (and (eq (plist-get run :target) 'session) (buffer-live-p source) source))
           (timeout (plist-get run :timeout)))
      (devtools-sql-result--check-rerun nil (list sql))
      (when session-buffer
        (devtools-sql--check-session-free session-buffer))
      (devtools-server)
      (devtools-sql--refresh-connection conn profile)
      (when session-buffer
        (with-current-buffer session-buffer
          (setq devtools-sql--session-busy t)))
      (message "Counting the rows on %s..." (devtools-sql--server-id conn profile))
      (devtools-sql-server-run
       conn profile "query/execute"
       (append (list :sql sql :countRows t :maxRows 1
                     :runId (devtools-sql-new-run-id (and (buffer-live-p source) source)))
               (and timeout (list :timeoutMs timeout)))
       (lambda (response error)
         (when (buffer-live-p session-buffer)
           (with-current-buffer session-buffer
             (setq devtools-sql--session-busy nil)))
         (if error
             (message "Could not count the rows: %s" (plist-get error :message))
           (let ((count (string-to-number
                         (elt (elt (plist-get (elt (plist-get response :results) 0) :rows) 0) 0))))
             (if (not (and (buffer-live-p buffer)
                           ;; Not run again meanwhile.
                           (memq set (plist-get (buffer-local-value 'devtools-sql-result--info buffer)
                                                :results))))
                 (message "%d rows" count)
               (with-current-buffer buffer
                 ;; In place: the result is the same list in a run of
                 ;; several queries.
                 (plist-put set :totalRows count)
                 (plist-put set :more nil)
                 (plist-put set :counted t)
                 (when (eq set (car (last (plist-get devtools-sql-result--info :results))))
                   (setq devtools-sql-result--info
                         (plist-put devtools-sql-result--info :total-rows count)))
                 (devtools-sql-result--redraw)
                 (force-mode-line-update)
                 (message "%s" (devtools-sql-result--set-text set)))))))
       session-buffer))))

(defun devtools-sql--check-session-free (buffer)
  "Signal a `user-error' if the session of the query BUFFER runs a query."
  (when (buffer-local-value 'devtools-sql--session-busy buffer)
    (user-error "The session is still running a query; %s cancels it, %s runs on the pool instead"
                (substitute-command-keys "\\<devtools-sql-query-mode-map>\\[devtools-sql-cancel]")
                (substitute-command-keys "\\[universal-argument] \\[devtools-sql-run]"))))

(defun devtools-sql--result-run (buffer)
  "Return the token of the latest run in the result BUFFER, nil once killed.
A killed buffer shows no run: one made anew under its name is another."
  (when (buffer-live-p buffer)
    (plist-get (buffer-local-value 'devtools-sql-result--info buffer) :run)))

(defun devtools-sql--query-bounds ()
  "Return (START END) of the region if active, else of the query at point.
See `devtools-sql--query-bounds-at'."
  (if (use-region-p)
      (list (region-beginning) (region-end))
    (devtools-sql--query-bounds-at (point))))

(defconst devtools-sql--query-end-regexp "^[ \t]*--!"
  "A line ending the query a --# line starts.")

(defun devtools-sql--marked-query-at (pos)
  "Return (START END) of the query from a --# line to a --! line around POS.
START is the --# line's start, END the --! line's end.  Nil unless
POS is on those lines or between them."
  (save-excursion
    (goto-char pos)
    (forward-line 0)
    ;; On a --! line, the block is the one above it.
    (when (or (not (looking-at devtools-sql--query-end-regexp))
              (zerop (forward-line -1)))
      (end-of-line)
      (when (and (re-search-backward "^[ \t]*--[#!]" nil t)
                 (looking-at devtools-sql--query-marker-regexp))
        (let ((start (point)))
          (forward-line 1)
          (when (and (re-search-forward "^[ \t]*--[#!]" nil t)
                     (progn (forward-line 0) (looking-at devtools-sql--query-end-regexp))
                     (>= (line-end-position) pos))
            (list start (line-end-position))))))))

(defun devtools-sql--block-bounds-at (pos)
  "Return (START END) of the block of lines at POS, before splitting.
Between a --# line and the next --! line, the block is those lines,
blank lines and all.  Elsewhere it is the paragraph at POS, the text
between blank lines, which starts at a --# line above POS or after a
--! line, and ends before a --# or --! line below it.  See
`devtools-sql--query-bounds-at' for the query at POS in it."
  (or (devtools-sql--marked-query-at pos)
      (save-excursion
        (goto-char pos)
        (let* ((start (progn (backward-paragraph) (point)))
               (end (progn (forward-paragraph) (point)))
               (line (progn (goto-char pos) (line-beginning-position))))
          ;; The nearest marker above: a --# starts the query, a --! ends
          ;; the one before it.
          (goto-char line)
          (unless (looking-at devtools-sql--query-end-regexp)
            (end-of-line))
          (when (re-search-backward "^[ \t]*--[#!]" start t)
            (setq start (if (looking-at devtools-sql--query-end-regexp)
                            (line-beginning-position 2)
                          (point))))
          (goto-char line)
          (forward-line 1)
          (when (and (< (point) end) (re-search-forward "^[ \t]*--[#!]" end t))
            (setq end (line-beginning-position)))
          (list start (max start end))))))

(defconst devtools-sql--parameter-command-regexp "[ \t]*@\\(?:un\\)?set\\_>"
  "The start of an @set or @unset line, which is not SQL.")

(defun devtools-sql--statement-ends (start end)
  "Return the positions just after the ;s ending statements from START to END.
A ; in a string literal, a quoted name, a comment or a dollar-quoted
string does not count, nor one on an @set or @unset line."
  (save-excursion
    (save-restriction
      (narrow-to-region start end)
      (goto-char (point-min))
      (let ((case-fold-search t)
            ends)
        (while (not (eobp))
          (cond ((and (bolp) (looking-at devtools-sql--parameter-command-regexp))
                 (forward-line 1))
                ((devtools-sql--skip-literal))
                ((eq (char-after) ?\;)
                 (forward-char 1)
                 (push (point) ends))
                (t
                 (forward-char 1)
                 ;; A new line may start with @set.
                 (unless (bolp)
                   (skip-chars-forward "^-/$'\";\n")))))
        (nreverse ends)))))

(defun devtools-sql--statements (start end)
  "Return the statements from START to END, each (START END), in order.
A statement ends with its ; and the next one starts after it: on the
next line if only blanks or a -- comment follow the ; on its line, so
that they belong to the statement that line ends, else at the first
non-blank after it.  The comment lines right above a statement are
part of it; what follows the last ; is a statement too, unless blank."
  (save-excursion
    (let ((from start)
          statements)
      (dolist (stop (devtools-sql--statement-ends start end))
        (push (list from stop) statements)
        (goto-char stop)
        (skip-chars-forward " \t" end)
        (when (looking-at "--\\|$")
          (forward-line 1))
        (setq from (min (point) end)))
      (goto-char from)
      (skip-chars-forward " \t\n" end)
      (when (or (< (point) end) (not statements))
        (push (list from end) statements))
      (nreverse statements))))

(defun devtools-sql--statement-bounds (start end pos)
  "Return (START END) of the statement at POS, of those from START to END.
See `devtools-sql--statements' for where they start and end.  With a
single statement, return (START END)."
  (let ((statements (devtools-sql--statements start end)))
    (if (cdr statements)
        (or (seq-find (lambda (statement) (<= (car statement) pos)) (reverse statements))
            (car statements))
      (list start end))))

(defun devtools-sql--has-sql-p (start end)
  "Return non-nil if there is SQL between START and END.
That is something else than blanks, comments (--@ parameter and --@@
setting lines being some), and @set and @unset lines, which are not
sent."
  (save-excursion
    (save-restriction
      (narrow-to-region start end)
      (goto-char (point-min))
      (let ((case-fold-search t)
            found)
        (while (and (not found)
                    (progn (forward-comment (buffer-size)) (not (eobp))))
          (if (and (looking-at "@\\(?:un\\)?set\\_>")
                   (save-excursion (skip-chars-backward " \t") (bolp)))
              (forward-line 1)
            (setq found t)))
        found))))

(defun devtools-sql--split-sql (sql)
  "Return the statements of the text SQL that hold SQL, in order.
Each is (TEXT . LINE): TEXT the statement, trimmed, without the
comments above it, LINE the number of lines of SQL before its first
line.  They split as the query at point does, see
`devtools-sql--statements'; Postgres leaves out those without SQL too
\(comments, an empty statement between two ;)."
  (with-temp-buffer
    (set-syntax-table sql-mode-syntax-table)
    (insert sql)
    (delq nil
          (mapcar (pcase-lambda (`(,start ,end))
                    (when (devtools-sql--has-sql-p start end)
                      (goto-char start)
                      (save-restriction
                        (narrow-to-region start end)
                        (forward-comment (buffer-size)))
                      (setq start (point))
                      (cons (string-trim (buffer-substring-no-properties start end))
                            (1- (line-number-at-pos)))))
                  (devtools-sql--statements (point-min) (point-max))))))

(defun devtools-sql--statement-parts (sql location)
  "Return the statements of SQL, a query, with where each is in its file.
Each is a plist (:sql TEXT :location WHERE): WHERE comes from LOCATION,
where the query is (see `devtools-sql-execute'), with the statement's
:line and its :offset, its lines after the query's first.  The lines
are counted in the query as written, LOCATION's :text, when it splits
into as many statements, else in SQL.  Nil for a query of one
statement.  The result buffer shows each above its result, see
`devtools-sql-result--parts-shown'."
  (let ((parts (devtools-sql--split-sql sql)))
    (when (cdr parts)
      (let* ((written (and (plist-get location :text)
                           (devtools-sql--split-sql (plist-get location :text))))
             (lines (mapcar #'cdr (if (length= written (length parts)) written parts))))
        (cl-mapcar (lambda (part line)
                     (list :sql (car part)
                           :location (and location
                                          (list :file (plist-get location :file)
                                                :line (+ (plist-get location :line) line)
                                                :marker (plist-get location :marker)
                                                :offset line))))
                   parts lines)))))

(defun devtools-sql--query-bounds-at (pos)
  "Return (START END) of the query at POS.
That is the statement at POS (see `devtools-sql--statement-bounds') in
its block of lines, the paragraph or the lines from a --# line to a
--! line (see `devtools-sql--block-bounds-at').  A block starting with
a --# line is one query, never split."
  (pcase-let ((`(,start ,end) (devtools-sql--block-bounds-at pos)))
    (if (save-excursion
          (goto-char start)
          (skip-chars-forward " \t\n" end)
          (forward-line 0)
          (looking-at devtools-sql--query-marker-regexp))
        (list start end)
      (devtools-sql--statement-bounds start end pos))))

(defun devtools-sql--parameter-line-p ()
  "Return non-nil if the line at point is a parameter or setting line.
That is an @set, --@ or --@@ NAME = VALUE line, an @set that is not
one, or an @unset NAME line: none of them is SQL."
  (save-excursion
    (forward-line 0)
    (let ((case-fold-search t))
      (or (looking-at devtools-sql--setting-line-regexp)
          (looking-at devtools-sql--unset-line-regexp)
          (looking-at devtools-sql--set-command-regexp)))))

(defun devtools-sql--statement-in-query (start end pos)
  "Return (START END) of the statement at POS in the --# query START to END.
The query's statements are split at their ;, as those outside such
queries are (see `devtools-sql--statement-bounds'), in its lines
between the --# line and the --! line, if it has one.  The parameter
and setting lines, and the blank lines, at either end of the statement
are left out of it: they are the query's, whichever statement runs.
POS may be on none of the statement's lines, on the --# line say: then
it is the first statement."
  (save-excursion
    (goto-char start)
    (skip-chars-forward " \t\n" end)
    (let ((from (min (line-beginning-position 2) end))
          (to (if (devtools-sql--marked-query-at pos)
                  (progn (goto-char end) (line-beginning-position))
                end)))
      (pcase-let ((`(,start ,end) (devtools-sql--statement-bounds from (max from to) pos)))
        (goto-char start)
        (while (and (< (point) end)
                    (or (looking-at "[ \t]*$") (devtools-sql--parameter-line-p)))
          (forward-line 1))
        (setq start (min (point) end))
        (goto-char end)
        (skip-chars-backward " \t\n" start)
        (while (and (> (point) start) (devtools-sql--parameter-line-p))
          (forward-line 0)
          (skip-chars-backward " \t\n" start))
        (list start (max (point) start))))))

(defun devtools-sql--statement-bounds-at (pos)
  "Return (START END) of the SQL statement at POS, even in a --# query.
In a query starting with a --# line, which `devtools-sql--query-bounds-at'
never splits, the statement at POS in it, see
`devtools-sql--statement-in-query'.  Elsewhere the query at POS, as
`devtools-sql--query-bounds-at' says, statements next to each other
being split already.

Signal a `user-error' if POS is on a parameter line, which
\\<devtools-sql-query-mode-map>\\[devtools-sql-run] binds instead, or not on the lines of a statement
holding SQL: on blank lines, the --# or --! line, comments only."
  (save-excursion
    (goto-char pos)
    (when (devtools-sql--set-lines (line-beginning-position) (line-end-position))
      (user-error "No statement at point: %s on this parameter line binds it"
                  (substitute-command-keys "\\<devtools-sql-query-mode-map>\\[devtools-sql-run]")))
    (pcase-let* ((`(,start ,end) (devtools-sql--block-bounds-at pos))
                 (`(,start ,end)
                  (if (progn (goto-char start)
                             (skip-chars-forward " \t\n" end)
                             (forward-line 0)
                             (looking-at devtools-sql--query-marker-regexp))
                      (devtools-sql--statement-in-query start end pos)
                    (devtools-sql--query-bounds-at pos))))
      (unless (and
               ;; On its lines, not on blank ones around it.
               (<= (progn (goto-char start)
                          (skip-chars-forward " \t\n" end)
                          (line-beginning-position))
                   pos
                   (progn (goto-char end)
                          (skip-chars-backward " \t\n" start)
                          (line-end-position)))
               ;; Some SQL, not comments only.
               (progn (goto-char start)
                      (forward-comment (buffer-size))
                      (< (point) end)))
        (user-error "No statement at point"))
      (list start end))))

;;; Moving between queries

(defun devtools-sql--section-start (section-function pos forward)
  "Return the start of the first section after POS, or before it unless FORWARD.
SECTION-FUNCTION returns the section at a position: (START END . STOP),
START being its first non-blank character, END its end, and STOP
non-nil if moving stops there; or nil, on blank lines.  Nil if there is
no section that way.  Backward, the section at POS is the one before it
when it starts before POS."
  (save-excursion
    (goto-char pos)
    (let (found done)
      (while (not (or found done))
        (pcase-let ((`(,start ,end . ,stop) (funcall section-function (point))))
          (cond ((and stop (if forward (> start pos) (< start pos)))
                 (setq found start))
                (forward
                 (goto-char (max (1+ (point)) (or end 0)))
                 (skip-chars-forward " \t\n")
                 (setq done (eobp)))
                ((bobp) (setq done t))
                (t
                 (goto-char (1- (min (point) (or start (point)))))
                 (skip-chars-backward " \t\n")))))
      found)))

(defun devtools-sql--move-by-sections (section-function count thing)
  "Move to the start of the COUNTth section after point, before it if negative.
SECTION-FUNCTION says what a section is, see
`devtools-sql--section-start'.  With fewer than COUNT sections that
way, stay and say there is no next or previous THING."
  (let ((pos (point)))
    (dotimes (_ (abs count))
      (setq pos (or (devtools-sql--section-start section-function pos (> count 0))
                    (user-error "No %s %s" (if (> count 0) "next" "previous") thing))))
    (goto-char pos)))

(defun devtools-sql--query-section (pos)
  "Return the query at POS as a section, see `devtools-sql--section-start'.
That is what `devtools-sql--query-bounds-at' returns.  Moving stops at
the queries that do something when run: those holding SQL, or a
parameter line to bind.  Those of comments or --@@ lines only are
skipped."
  (pcase-let ((`(,start ,end) (devtools-sql--query-bounds-at pos)))
    (save-excursion
      (goto-char start)
      (skip-chars-forward " \t\n" end)
      (when (< (point) end)
        (let ((start (point))
              (stop (progn (forward-comment (buffer-size)) (< (point) end))))
          (goto-char start)
          (while (and (not stop) (< (point) end))
            (setq stop (and (devtools-sql--set-lines (point) (line-end-position)) t))
            (forward-line 1))
          (cons start (cons end stop)))))))

(defun devtools-sql-next-query (&optional count)
  "Move to the start of the next query, or COUNT queries on.
A query is what \\<devtools-sql-query-mode-map>\\[devtools-sql-run] runs there, see
`devtools-sql--query-bounds-at'.  Point goes to its first line, its
--# line if it has one, at its first non-blank character.  Queries of
comments only are skipped, not those of parameter lines.  With a
negative COUNT, move back.  With fewer queries that way, point stays."
  (interactive "^p")
  (devtools-sql--move-by-sections #'devtools-sql--query-section (or count 1) "query"))

(defun devtools-sql-previous-query (&optional count)
  "Move to the start of the query at point, or COUNT queries back.
With point at its start or before it, to the start of the query above.
See `devtools-sql-next-query'."
  (interactive "^p")
  (devtools-sql-next-query (- (or count 1))))

(defun devtools-sql-run (start end &optional other timeout query temporary)
  "Run the query between START and END and show its rows.
Interactively, the region if active, else the query at point: from a
--# line to a --! line, or the statement at point in the paragraph,
see `devtools-sql--query-bounds-at'.  It runs on the buffer's session, or
on the pool with a prefix argument OTHER (\\[universal-argument]);
`devtools-sql-query-files-use-session' swaps the two.  With TEMPORARY
\(\\[universal-argument] \\[universal-argument]), it runs as without prefix but shows the rows in a new
result buffer of its own, which later runs from this file leave
alone, see `devtools-sql-result-start'.  Parameters are
replaced first, see `devtools-sql-resolve-query'; if one has no value,
nothing runs.  The query pulses, and the lines that gave its parameters
their values are highlighted, see `devtools-sql-highlight-used-parameters'.
It stops after the timeout that applies, see
`devtools-sql-query-timeout', or after TIMEOUT if given, in
milliseconds, 0 meaning no limit.  A --@@ datasource line runs it on
another datasource, on its pool, see `devtools-sql-query-connection'.
QUERY, if given, is that query resolved already, its calls made: it is
sent as is.

A region holding a whole --# ... --! block and another query runs its
queries one after the other instead, each as \[devtools-sql-run] on it would,
with its own parameters, datasource and timeout, its parameters' calls
made when its turn comes; see `devtools-sql--region-units' for what
the queries are.  The result buffer shows each, with its results under
it, as it ends; once one fails, the rest do not run.  The writes on
production are confirmed once, before any runs.

Interactively, on a parameter line (@set or --@ NAME = VALUE, or
@unset NAME), or with a region holding only such lines, it binds (or
unbinds) those parameters for this file instead, see
`devtools-sql-parameters-bound'; nothing is sent."
  (interactive (append (devtools-sql--query-bounds)
                       (list (devtools-sql--prefix-other-p current-prefix-arg) nil nil
                             (devtools-sql--prefix-temporary-p current-prefix-arg))))
  (unless devtools-sql-connection
    (user-error "Buffer is not linked to a connection; open it with `devtools-sql-query'"))
  (prog1 (unless (and (called-interactively-p 'any)
                      (if (use-region-p)
                          (devtools-sql-parameters-run-set start end)
                        (devtools-sql-parameters-run-set (line-beginning-position)
                                                         (line-end-position))))
           (devtools-sql--run-query start end other timeout query temporary))
    ;; Run, or bound: the region has done its job.
    (deactivate-mark)))

(defun devtools-sql-run-statement (start end &optional other temporary)
  "Run the SQL statement between START and END and show its rows.
Interactively, the statement at point, even in a query from a --# line
to a --! line, which \\<devtools-sql-query-mode-map>\\[devtools-sql-run] runs whole: its statements are split at
their ;, as those outside such queries are, see
`devtools-sql--statement-bounds-at'.  Outside them, the statement
\\[devtools-sql-run] runs.  The query's parameter lines and --@@ settings apply to
the statement as they do when the query runs whole.  On a parameter
line, or with no statement at point, nothing runs: \\[devtools-sql-run] binds a
parameter.  With an active region, it runs the region, or binds its
parameter lines, as \\[devtools-sql-run] does.  OTHER (\\[universal-argument]) runs it on the pool,
TEMPORARY (\\[universal-argument] \\[universal-argument]) shows its rows in a new result buffer, see
`devtools-sql-run'."
  (interactive (append (if (use-region-p)
                           (list (region-beginning) (region-end))
                         (devtools-sql--statement-bounds-at (point)))
                       (list (devtools-sql--prefix-other-p current-prefix-arg)
                             (devtools-sql--prefix-temporary-p current-prefix-arg))))
  (unless devtools-sql-connection
    (user-error "Buffer is not linked to a connection; open it with `devtools-sql-query'"))
  (prog1 (unless (and (called-interactively-p 'any)
                      (use-region-p)
                      (devtools-sql-parameters-run-set start end))
           (devtools-sql--run-query start end other nil nil temporary))
    (deactivate-mark)))

(defun devtools-sql--run-query (start end other &optional timeout query temporary)
  "Run the query between START and END, as `devtools-sql-run' does.
OTHER and TEMPORARY are what its prefix argument asks for, TIMEOUT its
timeout, QUERY the query resolved already, if given."
  (if-let* (((not query))
            (units (devtools-sql--region-units start end)))
      (devtools-sql--run-queries units other timeout temporary)
    (devtools-sql--run-one-query start end other timeout query temporary)))

(defun devtools-sql--run-one-query (start end other &optional timeout query temporary)
  "Run the query between START and END, as one text.
See `devtools-sql--run-query'."
  (let ((query (or query (devtools-sql-resolve-query start end)))
        (timeout (if timeout
                     (and (> timeout 0) timeout)
                   (devtools-sql-query-timeout start end))))
    (when (string-empty-p query)
      (user-error "No query at point"))
    (pulse-momentary-highlight-region start end)
    (devtools-sql-highlight-used-parameters start end)
    (devtools-sql-execute (devtools-sql-query-connection start end) devtools-sql-profile query
                          (current-buffer) (devtools-sql--use-session-p other)
                          (devtools-sql--query-location start end query)
                          nil nil timeout (and temporary t))))

(defun devtools-sql-run-with-timeout (start end timeout &optional other query temporary)
  "Run the query between START and END once, stopping it after TIMEOUT.
TIMEOUT is in milliseconds; nil or 0 means no limit.  Otherwise like
`devtools-sql-run', OTHER and TEMPORARY being what its prefix argument
asks for (the pool, a temporary result buffer) and QUERY the query
resolved already.  Interactively, it asks for the timeout, offering the
one that would apply (see `devtools-sql-query-timeout'); 0 or none
means no limit for this run.  A region of several queries (see
`devtools-sql-run') runs each with TIMEOUT, or with its own when
TIMEOUT is nil, the answer left empty."
  (interactive
   (progn
     (unless devtools-sql-connection
       (user-error "Buffer is not linked to a connection; open it with `devtools-sql-query'"))
     (pcase-let ((`(,start ,end) (devtools-sql--query-bounds))
                 (other (devtools-sql--prefix-other-p current-prefix-arg))
                 (temporary (devtools-sql--prefix-temporary-p current-prefix-arg)))
       (if (devtools-sql--region-units start end)
           ;; Several queries: each is read when its turn comes.
           (let ((answer (read-string "Timeout for each query of this run (default: each one's own): ")))
             (list start end (and (not (string-blank-p answer))
                                  (or (devtools-sql-parse-timeout answer) 0))
                   other nil temporary))
         (let ((query (devtools-sql-resolve-query start end)))
           ;; Whatever stops the run anyway does so before the question.
           ;; What is resolved here is what runs: its calls are made once.
           (when (string-empty-p query)
             (user-error "No query at point"))
           (list start end (devtools-sql--read-timeout (devtools-sql-query-timeout start end))
                 other query temporary))))))
  (prog1 (if-let* (((not query))
                   (units (devtools-sql--region-units start end)))
             (devtools-sql--run-queries units other timeout temporary)
           (devtools-sql-run start end other (or timeout 0) query temporary))
    (deactivate-mark)))

(defun devtools-sql--query-location (start &optional end query)
  "Return where the query from START is in this buffer's file, or nil.
That is a plist (:file :line :marker), its first line skipping blanks.
Given END and QUERY, the text that runs, it has :text too, the text
between START and END, when that differs from QUERY.  When that first
line is a --# DESCRIPTION line, it has :description, DESCRIPTION."
  (when buffer-file-name
    (let* ((query-start (save-excursion (goto-char start)
                                        (skip-chars-forward " \t\n")
                                        (point)))
           (text (and end (string-trim (buffer-substring-no-properties start end))))
           (description (save-excursion
                          (goto-char query-start)
                          (and (looking-at devtools-sql--query-marker-regexp)
                               (not (string-empty-p (match-string 1)))
                               (match-string-no-properties 1)))))
      (append (list :file buffer-file-name
                    :line (line-number-at-pos query-start)
                    :marker (copy-marker query-start))
              (and text (not (equal text query)) (list :text text))
              (and description (list :description description))))))

(defun devtools-sql-run-string (query &optional other)
  "Run QUERY and show its rows.
In a query file, like `devtools-sql-run' (OTHER is the prefix
argument); elsewhere, on the pool of a connection of the environment
of `devtools-sql-command-profile'.  The connection's or environment's
:statement-timeout applies, not the file's --@@ timeout lines."
  (interactive (list (read-string "Query: ") current-prefix-arg))
  (if devtools-sql-connection
      (devtools-sql-execute devtools-sql-connection devtools-sql-profile query
                            (current-buffer) (devtools-sql--use-session-p other) nil nil nil
                            (devtools-sql--default-timeout devtools-sql-connection
                                                           devtools-sql-profile))
    (let* ((profile (devtools-sql-command-profile))
           (conn (devtools-sql--read-connection profile)))
      (devtools-sql-execute conn profile query nil nil nil nil nil
                            (devtools-sql--default-timeout conn profile)))))

;;; Running several queries one after the other

(defun devtools-sql--region-units (start end)
  "Return the queries between START and END to run one by one, or nil.
That is when they hold a whole --# block and another query: each block
is a query then, and the text between blocks splits into statements as
the query at point does (see `devtools-sql--query-bounds-at'), each a
query of its own.  Text without SQL (comments, --@@ settings, @set and
--@ parameter lines) is no query.  A block the region cuts is the part
of it inside.  Each query is (START END), in order.  Nil for any other
region, which runs as one text, see `devtools-sql-run'."
  (save-excursion
    (let ((last start)
          units whole)
      (goto-char start)
      (while (progn (skip-chars-forward " \t\n" end) (< (point) end))
        (pcase-let* ((pos (point))
                     (`(,block-start ,block-end) (devtools-sql--block-bounds-at pos))
                     (from (max block-start last))
                     (to (min block-end end)))
          (if (<= block-end pos)
              ;; No query here (a stray --! line): on to the next line.
              (goto-char (line-beginning-position 2))
            (when (< from to)
              (if (save-excursion
                    (goto-char block-start)
                    (skip-chars-forward " \t\n" block-end)
                    (forward-line 0)
                    (looking-at devtools-sql--query-marker-regexp))
                  (when (devtools-sql--has-sql-p from to)
                    (push (list from to) units)
                    (when (and (<= start (point))
                               (<= (save-excursion (goto-char block-end)
                                                   (skip-chars-backward " \t\n" block-start)
                                                   (point))
                                   end))
                      (setq whole t)))
                (dolist (statement (devtools-sql--statements from to))
                  (when (apply #'devtools-sql--has-sql-p statement)
                    (push statement units)))))
            (setq last (max last to))
            (goto-char (max to (1+ pos))))))
      (and whole (cdr units) (nreverse units)))))

(defun devtools-sql--plist-update (plist &rest props)
  "Return PLIST with PROPS, KEY VALUE..., put in it; PLIST changes."
  (cl-loop for (key value) on props by #'cddr
           do (setq plist (plist-put plist key value)))
  plist)

(defun devtools-sql--prepare-unit (start end other timeout)
  "Return the query between START and END, of a run of several, ready to run.
It is a plist, see `devtools-sql-result--info' (:units): what it runs
on, its timeout and where it is are read from the file now, and its
parameters checked (see `devtools-sql-prepare-query'); their calls are
made when its turn comes.  OTHER is the prefix argument of
`devtools-sql-run', TIMEOUT the one typed for the run, if any, 0 for no
limit.  Signal a `user-error' saying where the query is if it cannot
run."
  (let ((line (line-number-at-pos (save-excursion (goto-char start)
                                                  (skip-chars-forward " \t\n" end)
                                                  (point)))))
    (condition-case err
        (let* ((conn (devtools-sql-query-connection start end))
               (file-conn (devtools-sql--file-connection conn (current-buffer)))
               (prepared (devtools-sql-prepare-query start end)))
          (list :state 'waiting :prepared prepared
                :preview (string-trim (plist-get prepared :sql))
                :sql nil :connection conn :file-connection file-conn
                :use-session (and (devtools-sql--use-session-p other) (not file-conn))
                :target nil
                :timeout (if timeout
                             (and (> timeout 0) timeout)
                           (devtools-sql-query-timeout start end))
                :location (devtools-sql--query-location start)
                :results nil :error nil :elapsed nil :tx nil :parts nil
                :max-rows nil :confirmed nil))
      (user-error (user-error "Query at line %d: %s" line (error-message-string err))))))

(defun devtools-sql--run-queries (bounds other &optional timeout temporary)
  "Run the queries BOUNDS of this buffer one after the other.
BOUNDS are (START END) lists, see `devtools-sql--region-units'; OTHER
and TIMEOUT are as for `devtools-sql-run', nil TIMEOUT meaning each
query's own; TEMPORARY shows them in a new result buffer, see
`devtools-sql-result-start'.  Each is read and checked first: if one
cannot run, none does.  The parameter lines giving them their values
are highlighted, see `devtools-sql-highlight-used-parameters'."
  (let ((units (mapcar (pcase-lambda (`(,start ,end))
                         (devtools-sql--prepare-unit start end other timeout))
                       bounds)))
    (pulse-momentary-highlight-region (caar bounds) (cadr (car (last bounds))))
    ;; The lines giving each its values, as for a query run alone.
    (devtools-parameters-highlight-lines
     (mapcan (pcase-lambda (`(,start ,end)) (devtools-sql--used-parameter-lines start end))
             bounds))
    (devtools-sql--start-queries units (current-buffer) devtools-sql-profile
                                 devtools-sql-connection devtools-sql-query-name
                                 (and temporary t))))

(defun devtools-sql--confirm-units (units profile)
  "Ask once before UNITS, queries of PROFILE, run, if some may write on production.
See `devtools-sql-confirm-write'; each is taken as written, the values
of its parameters as written too, before it ran.  Signal a `user-error'
if the answer is no; else those UNITS get :confirmed, not to be asked
again when they run."
  (when-let* ((writes (seq-filter (lambda (unit)
                                    (devtools-sql--write-needs-confirmation-p
                                     (plist-get unit :connection) profile
                                     (devtools-sql-result--unit-sql unit)))
                                  units)))
    (let ((ids (delete-dups (mapcar (lambda (unit)
                                      (devtools-sql--server-id (plist-get unit :connection) profile))
                                    writes))))
      (unless (y-or-n-p (format "Run %s on %s: %s? "
                                (if (cdr writes) (format "%d writes" (length writes)) "this write")
                                (mapconcat (lambda (id) (propertize id 'face (devtools-profile-face profile)))
                                           ids ", ")
                                (mapconcat (lambda (unit)
                                             (devtools-sql--query-summary
                                              (devtools-sql-result--unit-sql unit)))
                                           writes "; ")))
        (user-error "Nothing run on %s" (string-join ids ", "))))
    (dolist (unit writes)
      (plist-put unit :confirmed t))))

(defun devtools-sql--start-queries (units source profile conn name &optional into)
  "Run UNITS, queries of a run of several, one after the other.
SOURCE is the query file's buffer, PROFILE its environment, CONN its
datasource and NAME its name, nil for the default file: its result
buffer shows them, each followed by its results as soon as it ends;
INTO, as for `devtools-sql-execute', a temporary one instead.
Before any runs, the writes on production are confirmed (once for all,
see `devtools-sql--confirm-units'), and their connections brought up
to date, see `devtools-sql--refresh-connection'."
  (dolist (unit units)
    (plist-put unit :connection (devtools-sql--current-connection (plist-get unit :connection)
                                                                   profile)))
  (devtools-sql--confirm-units units profile)
  (when (and (buffer-live-p source) (seq-some (lambda (unit) (plist-get unit :use-session)) units))
    (devtools-sql--check-session-free source))
  ;; Fail before touching the result buffer if the server cannot start.
  (devtools-server)
  (let ((conn (devtools-sql--current-connection conn profile))
        refreshed)
    (when (buffer-live-p source)
      (with-current-buffer source
        (setq devtools-sql-connection conn)))
    (dolist (unit units)
      (let ((unit-conn (plist-get unit :connection)))
        (unless (member (plist-get unit-conn :name) refreshed)
          (push (plist-get unit-conn :name) refreshed)
          (devtools-sql--refresh-connection unit-conn profile))))
    (let* ((run (list 'run))
           (buffer (devtools-sql-result-start-queries conn profile #'devtools-sql--rerun-queries
                                                      units name source into)))
      (with-current-buffer buffer
        (setq devtools-sql-result--info (plist-put devtools-sql-result--info :run run)))
      (devtools-sql--run-unit buffer run 0))))

(defun devtools-sql--queries-current-p (buffer run)
  "Return non-nil if the run of several queries RUN is BUFFER's latest run."
  (and (buffer-live-p buffer)
       (eq run (plist-get (buffer-local-value 'devtools-sql-result--info buffer) :run))))

(defun devtools-sql--unit-location (unit sql)
  "Return where UNIT is in its file, with :text when it differs from SQL.
See `devtools-sql--query-location'."
  (let ((location (plist-get unit :location))
        (text (string-trim (or (plist-get (plist-get unit :prepared) :text) ""))))
    (if (and location (not (plist-get location :text)) (not (equal text sql)))
        (append location (list :text text))
      location)))

(defun devtools-sql--run-unit (buffer run index &optional limit skip only)
  "Run the query INDEX (from 0) of the run of several queries RUN of BUFFER.
BUFFER is the result buffer showing them.  Its parameters' calls are
made now, see `devtools-sql-resolve-prepared', unless it ran before
\(\\<devtools-sql-result-mode-map>\\[devtools-sql-result-rerun]): its SQL is run as it ran.  When it ends well, the next
one runs, unless ONLY; when it fails, the rest do not.  It runs on the
file's session or on the pool as its :use-session says, COMMIT and
ROLLBACK on the session holding the transaction, as for
`devtools-sql-execute'.  LIMIT and SKIP are as for
`devtools-sql-execute', to fetch more rows of it, which ONLY does."
  (when (and (devtools-sql--queries-current-p buffer run)
             (if (plist-get (buffer-local-value 'devtools-sql-result--info buffer) :stopped)
                 ;; Cancelled between two queries.
                 (progn (devtools-sql--queries-ended buffer run) nil)
               t))
    (let* ((info (buffer-local-value 'devtools-sql-result--info buffer))
           (cell (nthcdr index (plist-get info :units)))
           (unit (car cell))
           (source (plist-get info :source))
           (profile (plist-get info :profile))
           (started (float-time)))
      (cl-flet ((update (&rest props)
                  (setcar cell (apply #'devtools-sql--plist-update (car cell) props))
                  (setq unit (car cell))))
        (condition-case err
            (let* ((sql (or (plist-get unit :sql)
                            (devtools-sql-resolve-prepared (plist-get unit :prepared) source)))
                   (conn (plist-get unit :connection))
                   ;; COMMIT, ROLLBACK... go to the session holding the
                   ;; transaction, as for one query.
                   (redirect (and (not (plist-get unit :use-session))
                                  (not (plist-get unit :file-connection))
                                  (devtools-sql--transaction-session-p source sql)))
                   (session-buffer (and (or (plist-get unit :use-session) redirect)
                                        (buffer-live-p source) source))
                   (max-rows (or limit (plist-get unit :max-rows) devtools-sql-result-max-rows))
                   (run-id (devtools-sql-new-run-id (and (buffer-live-p source) source))))
              ;; After its parameters and calls, as for one query (see
              ;; `devtools-sql-execute'): the header line, the history
              ;; and the time it took start here.
              (setq started (float-time))
              (update :sql sql :location (devtools-sql--unit-location unit sql)
                      :target (if session-buffer 'session 'pool) :max-rows max-rows
                      :started started)
              (when redirect
                ;; Run again where it ran.
                (update :use-session t)
                (devtools-sql--note-transaction-session source))
              (let ((devtools-sql--write-confirmed (plist-get unit :confirmed)))
                (devtools-sql-confirm-write conn profile sql))
              (when session-buffer
                (devtools-sql--check-session-free session-buffer))
              (update :state 'running)
              (devtools-sql-result-update-queries buffer)
              (with-current-buffer buffer
                (setq devtools-sql-result--cancel-function
                      (lambda () (devtools-sql--stop-queries buffer run run-id))))
              (when session-buffer
                (with-current-buffer session-buffer
                  (setq devtools-sql--session-busy t)))
              (devtools-sql-server-execute
               conn profile sql
               (lambda (response error)
                 (devtools-sql--unit-ended buffer run index response error started
                                           session-buffer skip only))
               session-buffer run-id
               (if skip (- max-rows skip) max-rows) skip (plist-get unit :timeout)
               devtools-sql-result-limit-query))
          (error
           ;; A call of a parameter failed, or the write was refused:
           ;; nothing was sent.
           (update :state 'failed :error (list :message (error-message-string err))
                   :elapsed (- (float-time) started))
           (devtools-sql--queries-ended buffer run)))))))

(defun devtools-sql--unit-ended (buffer run index response error started session-buffer
                                        skip only)
  "Record how the query INDEX of the run of several queries RUN ended.
RESPONSE or ERROR is the server's reply; STARTED when it was sent, on
SESSION-BUFFER's session if non-nil.  The run is recorded, see
`devtools-sql-run-functions', even when BUFFER shows another one by
now.  Otherwise the query shows its results, or its error; then the
next one runs, unless ONLY or it failed.  SKIP is as for
`devtools-sql--run-unit'."
  (when (buffer-live-p session-buffer)
    (with-current-buffer session-buffer
      (setq devtools-sql--session-busy nil)))
  (let* ((current (devtools-sql--queries-current-p buffer run))
         (info (and (buffer-live-p buffer) (buffer-local-value 'devtools-sql-result--info buffer)))
         (cell (nthcdr index (plist-get info :units)))
         (unit (car cell))
         (profile (plist-get info :profile))
         (conn (plist-get unit :connection))
         (sql (plist-get unit :sql))
         (location (plist-get unit :location))
         (results (append (plist-get response :results) nil))
         (commands (mapcar (lambda (set) (plist-get set :command)) results))
         (joined (and skip response
                      (devtools-sql-result-join-rows (plist-get unit :results) results))))
    (run-hook-with-args 'devtools-sql-after-execute-functions conn profile (and response commands))
    (run-hook-with-args 'devtools-sql-run-functions
                        (devtools-sql-run-entry
                         conn profile (plist-get info :name) location sql
                         (plist-get unit :target) started
                         :rows (let ((set (seq-find (lambda (set) (plist-get set :columns))
                                                    (reverse results))))
                                 (and (not (plist-get set :more)) (plist-get set :totalRows)))
                         :commands commands :error (plist-get error :message)
                         :timeout (plist-get unit :timeout)
                         :file-connection (plist-get (plist-get unit :file-connection) :name)))
    (when current
      (cl-flet ((update (&rest props)
                  (setcar cell (apply #'devtools-sql--plist-update (car cell) props))))
        (when session-buffer
          (update :tx (or (plist-get response :txStatus)
                          (plist-get (plist-get error :data) :txStatus))))
        (cond
         (error
          (update :state 'failed :elapsed (- (float-time) started)
                  :error (if (devtools-sql--session-gone-p error)
                             (plist-put (copy-sequence error) :message
                                        (concat (plist-get error :message)
                                                ".  Run again to start a new session."))
                           error))
          (devtools-sql--queries-ended buffer run))
         ((and skip (not joined))
          ;; Not the results shown any more: all of them again.
          (devtools-sql--run-unit buffer run index (plist-get unit :max-rows) nil only))
         (t
          (let* ((saved (devtools-saved-add-results
                         profile (plist-get conn :name) sql
                         (if joined
                             (plist-put (copy-sequence response) :results (vconcat joined))
                           response)
                         (plist-get location :description)))
                 (statement 0)
                 (sets (mapcar (lambda (set)
                                 (append (list :unit (1+ index) :statement (cl-incf statement))
                                         set))
                               (plist-get saved :results))))
            (update :state 'done :results sets :elapsed (- (float-time) started)
                    :parts (devtools-sql--statement-parts sql location)))
          (if (or only (null (cdr cell)))
              (devtools-sql--queries-ended buffer run)
            (devtools-sql-result-update-queries buffer)
            ;; Out of the server's process filter: its calls may wait for
            ;; replies from the server.
            (run-at-time 0 nil #'devtools-sql--run-unit buffer run (1+ index)))))))))

(defun devtools-sql--stop-queries (buffer run run-id)
  "Cancel the run of several queries RUN of BUFFER: the query running, RUN-ID.
The rest do not run.  Return non-nil if the run had not ended."
  (when (devtools-sql--queries-current-p buffer run)
    (with-current-buffer buffer
      (setq devtools-sql-result--info (plist-put devtools-sql-result--info :stopped t)))
    (devtools-sql-cancel-run run-id)
    t))

(defun devtools-sql--queries-ended (buffer run)
  "End the run of several queries RUN of BUFFER: those left do not run.
They show as not run when one failed."
  (when (devtools-sql--queries-current-p buffer run)
    (let* ((units (plist-get (buffer-local-value 'devtools-sql-result--info buffer) :units))
           (failed (seq-some (lambda (unit) (eq (plist-get unit :state) 'failed)) units)))
      (cl-loop for cell on units
               when (memq (plist-get (car cell) :state) '(waiting running))
               do (setcar cell (devtools-sql--plist-update (car cell) :state 'skipped)))
      (devtools-sql-result-end-queries buffer (if failed 'failed 'done)))))

(defun devtools-sql--rerun-queries (&optional limit skip unit)
  "Run again the queries of a run of several, of the current result buffer.
Each that ran runs its SQL again, values in place, on what it ran on,
with its timeout and row limit; one that did not run is read when its
turn comes, as it would have been.  With UNIT, the number of one of
them, only that one runs, showing up to LIMIT rows of each result,
those after SKIP added to the ones shown, see
`devtools-sql-result-fetch-more'.  The `devtools-sql-result--rerun-function'
of such a buffer."
  (let* ((buffer (current-buffer))
         (info devtools-sql-result--info)
         (units (plist-get info :units))
         (source (plist-get info :source))
         (profile (plist-get info :profile)))
    (if unit
        (let* ((cell (nthcdr (1- unit) units))
               (conn (devtools-sql--current-connection (plist-get (car cell) :connection) profile)))
          (devtools-sql-confirm-write conn profile (plist-get (car cell) :sql))
          (when (and (plist-get (car cell) :use-session) (buffer-live-p source))
            (devtools-sql--check-session-free source))
          (devtools-server)
          (devtools-sql--refresh-connection conn profile)
          (setcar cell (devtools-sql--plist-update (copy-sequence (car cell))
                                                   :connection conn :confirmed t))
          (let ((run (list 'run)))
            (devtools-sql-result-restart-queries buffer run)
            (devtools-sql--run-unit buffer run (1- unit) limit skip t)))
      (devtools-sql--start-queries
       (mapcar (lambda (unit)
                 (devtools-sql--plist-update
                  (copy-sequence unit)
                  :state 'waiting :results nil :error nil :elapsed nil :tx nil :parts nil
                  :started nil :target nil :confirmed nil
                  ;; What ran runs again as it ran.
                  :sql (and (memq (plist-get unit :state) '(done failed)) (plist-get unit :sql))))
               units)
       source profile (plist-get info :connection) (plist-get info :name)
       ;; A temporary buffer's run again in it.
       (and devtools-sql-result--temporary buffer)))))

(defun devtools-sql-begin ()
  "Begin a transaction on the session of this query file.
It sends BEGIN, so what runs on the session next is in the transaction,
until you run COMMIT or ROLLBACK; the header line, the mode line and
the bar show it meanwhile.  It goes to the history like other runs, but
leaves the result buffer as it is.  Nothing is sent if the session is
in a transaction already, or with `devtools-sql-query-files-use-session'
off: a run on the pool starts clean, so a transaction would end with
it.  On a read-only connection, the transaction is read-only too."
  (interactive)
  (unless devtools-sql-connection
    (user-error "Buffer is not linked to a connection; open it with `devtools-sql-query'"))
  (let* ((profile devtools-sql-profile)
         (conn (devtools-sql--current-connection devtools-sql-connection profile))
         (id (devtools-sql--server-id conn profile))
         (name devtools-sql-query-name)
         (buffer (current-buffer)))
    (unless devtools-sql-query-files-use-session
      (user-error "Query files run on the pool (`devtools-sql-query-files-use-session' is nil), where a transaction ends with its run: put BEGIN; ...; COMMIT; in one run"))
    (pcase devtools-sql--tx-status
      ("transaction" (user-error "Already in a transaction on %s; COMMIT or ROLLBACK to end it" id))
      ("failed" (user-error "The transaction on %s failed; ROLLBACK to end it" id)))
    (devtools-sql--check-session-free buffer)
    (devtools-server)
    (setq devtools-sql-connection conn)
    (devtools-sql--refresh-connection conn profile)
    (setq devtools-sql--session-busy t)
    (let ((started (float-time)))
      (devtools-sql-server-execute
       conn profile "BEGIN"
       (lambda (response error)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (setq devtools-sql--session-busy nil)))
         (run-hook-with-args 'devtools-sql-run-functions
                             (devtools-sql-run-entry
                              conn profile name nil "BEGIN" 'session started
                              :rows nil
                              :commands (mapcar (lambda (set) (plist-get set :command))
                                                (plist-get response :results))
                              :error (plist-get error :message)))
         (if error
             (message "Could not begin a transaction on %s: %s" id (plist-get error :message))
           (message "Transaction started on %s; COMMIT or ROLLBACK to end it" id)))
       buffer (devtools-sql-new-run-id buffer)))))

(defun devtools-sql-repl-for-buffer ()
  "Open the psql REPL for the connection of the current buffer."
  (interactive)
  (unless devtools-sql-connection
    (user-error "Buffer is not linked to a connection"))
  (pop-to-buffer (devtools-sql--start devtools-sql-connection devtools-sql-profile)))

(defun devtools-sql-switch-to-result (&optional full)
  "Go to the result buffer of this query file.
That is the one \\<devtools-sql-query-mode-map>\\[devtools-sql-run] shows its rows in, whichever datasource ran
the query (see `devtools-sql-execute').  Its window is selected if it
shows in this frame, else the window is split for it, the result
below, or on the right, as `devtools-switch-split' says.  With FULL,
interactively the prefix argument, it fills the frame instead: the
other windows close.
\\<devtools-sql-result-mode-map>\\[devtools-sql-result-switch-to-file] there comes back."
  (interactive "P")
  (unless devtools-sql-connection
    (user-error "Buffer is not linked to a connection; open it with `devtools-sql-query'"))
  (devtools-switch-to-buffer
   (or (get-buffer (devtools-sql-result-buffer-name
                    devtools-sql-connection devtools-sql-profile devtools-sql-query-name))
       (user-error "No result buffer for this file yet; run a query with %s"
                   (substitute-command-keys
                    "\\<devtools-sql-query-mode-map>\\[devtools-sql-run]")))
   'result
   full))

;;; Queries from Elisp

(defun devtools-sql--fetch-profile ()
  "Return the environment `devtools-sql-fetch' runs in by default.
That is the one of the request or query file whose {{(...)}} calls are
being made (see `devtools-http-context'), else
`devtools-sql-command-profile'."
  (or (plist-get devtools-http-context :profile)
      (devtools-sql-command-profile)))

(defun devtools-sql--datasource (name profile)
  "Return the datasource NAME of PROFILE, as PROFILE defines it now.
NAME is a string or a symbol.  Signal a `user-error' if there is none."
  (let ((name (format "%s" name))
        (conns (devtools-sql--connections profile)))
    (or (seq-find (lambda (conn) (equal (plist-get conn :name) name)) conns)
        (user-error "No datasource `%s' in %s; there are %s" name profile
                    (mapconcat (lambda (conn) (plist-get conn :name)) conns ", ")))))

(defun devtools-sql--fetch-result (response)
  "Return the server's RESPONSE to query/execute as `devtools-sql-fetch' does."
  (let* ((results (append (plist-get response :results) nil))
         (set (or (seq-find (lambda (set) (plist-get set :columns)) (reverse results))
                  (car (last results))))
         (columns (append (plist-get set :columns) nil)))
    (list :columns (mapcar (lambda (column) (plist-get column :name)) columns)
          :types (mapcar (lambda (column) (plist-get column :type)) columns)
          :rows (mapcar (lambda (row) (append row nil)) (plist-get set :rows))
          :total-rows (or (plist-get set :totalRows) 0)
          :command (plist-get set :command))))

(cl-defun devtools-sql-fetch (datasource sql &key profile params (timeout nil timeout-p) max-rows)
  "Run SQL on DATASOURCE through devtools-server, wait for it, return its result.
For Elisp, such as functions called by {{(...)}} in a request.
DATASOURCE is the name of a connection under PROFILE's :postgres.
PROFILE defaults to the request's environment for a function called by
a request (see `devtools-http-context'), else to
`devtools-sql-command-profile'.  PARAMS is a list of values for $1,
$2... in SQL, each a string, a number or nil for NULL, sent apart from
it; SQL is then one statement.  TIMEOUT is in seconds, or a duration
such as \"10s\" or \"none\"; it defaults to the connection's or
environment's :statement-timeout.  At most MAX-ROWS rows are returned,
by default `devtools-sql-result-max-rows'.

It runs on the connection's pool, never on a query file's session.  A
read-only connection stays read-only, and a write on a writable
production connection is confirmed first, see
`devtools-sql-confirm-write'.  It is not recorded in the history.

Return the result of the last statement that returns rows, else of the
last statement, as a plist:
  :columns     the column names, a list of strings
  :types       their types, as Postgres names them (\"int4\", \"text\")
  :rows        the rows, lists of values: text as Postgres writes it
               (\"42\", \"t\", \"2024-01-31\"), nil for NULL
  :total-rows  how many rows there are, maybe more than :rows has
  :command     the command tag, such as \"SELECT 3\".
Emacs waits: \\[keyboard-quit] cancels the query.  Signal an error if
it fails."
  (let* ((profile (or profile (devtools-sql--fetch-profile)))
         (conn (devtools-sql--datasource datasource profile))
         (timeout (if timeout-p
                      (devtools-sql-parse-timeout timeout "devtools-sql-fetch :timeout")
                    (devtools-sql--default-timeout conn profile))))
    (devtools-sql-confirm-write conn profile sql)
    ;; Fail before making a run if the server cannot start.
    (devtools-server)
    (devtools-sql--refresh-connection conn profile)
    (let ((run-id (devtools-sql-new-run-id))
          reply)
      (devtools-sql-server-run
       conn profile "query/execute"
       (append (list :sql sql :maxRows (or max-rows devtools-sql-result-max-rows) :runId run-id)
               (and params (list :params (vconcat (mapcar (lambda (value)
                                                            (and value (format "%s" value)))
                                                          params))))
               (and timeout (list :timeoutMs timeout)))
       (lambda (result error) (setq reply (list result error))))
      (condition-case nil
          (while (not reply)
            (accept-process-output nil 0.05))
        (quit
         (devtools-sql-cancel-run run-id)
         (signal 'quit nil)))
      (when-let* ((error (cadr reply)))
        (error "%s: %s" (devtools-sql--server-id conn profile) (plist-get error :message)))
      (devtools-sql--fetch-result (car reply)))))

(defun devtools-sql-fetch-value (datasource sql &rest keys)
  "Return the first column of the first row of SQL on DATASOURCE.
That is text as Postgres writes it; nil if there is no row, or for
NULL.  KEYS are those of `devtools-sql-fetch', and :mapper: with it,
the value goes through that mapper, converted by its column's type (a
NULL is :null), see `devtools-mapper-apply-cell'; still nil if there
is no row:

  (devtools-sql-fetch-value \"app\" \"select total from orders\" :mapper \\='json)"
  (let* ((mapper (plist-get keys :mapper))
         (keys (cl-loop for (key value) on keys by #'cddr
                        unless (eq key :mapper) append (list key value)))
         (result (apply #'devtools-sql-fetch datasource sql (append keys '(:max-rows 1))))
         (row (car (plist-get result :rows))))
    (cond ((null row) nil)
          (mapper (devtools-mapper-apply-cell mapper (car row) (car (plist-get result :types))))
          (t (car row)))))

(defconst devtools-sql--json-number-types
  '("int2" "int4" "int8" "oid" "float4" "float8" "numeric")
  "Types whose values `devtools-sql-fetch-json' writes as JSON numbers.")

(defun devtools-sql--json-string (text)
  "Return TEXT as a JSON string."
  (let ((json (json-serialize text)))
    (if (multibyte-string-p json) json (decode-coding-string json 'utf-8))))

(defun devtools-sql--json-value (value type)
  "Return VALUE, of the Postgres TYPE, as JSON text.
Numbers stay numbers (but NaN and Infinity, strings), booleans
booleans, json and jsonb as they are; NULL is null, anything else a
string."
  (cond ((null value) "null")
        ((and (member type devtools-sql--json-number-types)
              (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\(?:[eE][-+]?[0-9]+\\)?\\'" value))
         value)
        ((equal type "bool") (if (equal value "t") "true" "false"))
        ((member type '("json" "jsonb")) value)
        (t (devtools-sql--json-string value))))

(defun devtools-sql-fetch-json (datasource sql &rest keys)
  "Return the rows of SQL on DATASOURCE as JSON text, an array of objects.
Each row is an object, column name to value: numbers, booleans, json
and jsonb as such, NULL as null, other types as strings.  KEYS are
those of `devtools-sql-fetch'.  Signal a `user-error' if no statement
returns rows, or if there are more rows than it returns: `[]' is no
rows."
  (let* ((result (apply #'devtools-sql-fetch datasource sql keys))
         (id (format "%s/%s" (or (plist-get keys :profile) (devtools-sql--fetch-profile)) datasource))
         (columns (plist-get result :columns))
         (rows (plist-get result :rows))
         (names (mapcar #'devtools-sql--json-string columns)))
    (unless columns
      (user-error "No rows from %s, only %s: %s" id (plist-get result :command)
                  (devtools-sql--query-summary sql)))
    (when (> (plist-get result :total-rows) (length rows))
      (user-error "%d rows from %s, more than the %d fetched: add a LIMIT to %s"
                  (plist-get result :total-rows) id (length rows)
                  (devtools-sql--query-summary sql)))
    (concat "["
            (mapconcat (lambda (row)
                         (concat "{"
                                 (string-join (cl-mapcar (lambda (name value type)
                                                           (concat name ":" (devtools-sql--json-value value type)))
                                                         names row (plist-get result :types))
                                              ",")
                                 "}"))
                       rows ",")
            "]")))

(defun devtools-sql--sql-function (datasource sql &rest args)
  "Return the first value SQL returns on DATASOURCE.
{{(sql DATASOURCE SQL [VALUE ...] [MAPPER])}}: it runs in the
environment of the request or query file, the VALUEs going to $1,
$2..., see `devtools-sql-fetch'.  The value is text as Postgres writes
it.  MAPPER, a last bare word (a VALUE is a string or a number), makes
it JSON, SQL or URL text by its column's type, NULL too: see
`devtools-mapper-apply-cell'.  Signal a `user-error' if it returns no
row, or NULL without MAPPER, or if MAPPER is unknown, before running."
  (pcase-let ((`(,values . ,mapper) (devtools-saved--mapper args)))
    (when mapper
      (devtools-mapper--function mapper))
    (let* ((result (devtools-sql-fetch datasource sql :params values :max-rows 1))
           (row (car (plist-get result :rows)))
           (id (format "%s/%s" (devtools-sql--fetch-profile) datasource)))
      (cond ((null row)
             (user-error "No row from %s: %s" id (devtools-sql--query-summary sql)))
            (mapper
             (devtools-mapper-apply-cell mapper (car row) (car (plist-get result :types))))
            ((null (car row))
             (user-error "NULL from %s: %s" id (devtools-sql--query-summary sql)))
            (t (car row))))))

(defun devtools-sql--sql-json-function (datasource sql &rest values)
  "Return the rows of SQL on DATASOURCE as JSON: {{(sql-json DATASOURCE SQL ...)}}.
It runs in the environment of the request or query file, VALUES going
to $1, $2..., see `devtools-sql-fetch-json'.  It takes no mapper, its
rows being JSON already: signal a `user-error' if the last of VALUES is
a bare word, as a mapper is."
  (when-let* ((mapper (cdr (devtools-saved--mapper values))))
    (user-error "sql-json takes no mapper, `%s': its rows are JSON already; use sql for one value"
                mapper))
  (devtools-sql-fetch-json datasource sql :params values))

;;; Copying a query to another query file

(defun devtools-sql--buffer-label (buffer)
  "Return \"PROFILE/CONNECTION[/NAME]\" for the query BUFFER."
  (with-current-buffer buffer
    (format "%s/%s%s" devtools-sql-profile (plist-get devtools-sql-connection :name)
            (if devtools-sql-query-name (concat "/" devtools-sql-query-name) ""))))

(defun devtools-sql--visible-query-buffers ()
  "Return the query buffers shown in the other windows of this frame."
  (delete-dups
   (seq-filter (lambda (buffer)
                 (and (not (eq buffer (current-buffer)))
                      (buffer-local-value 'devtools-sql-query-mode buffer)
                      (buffer-local-value 'devtools-sql-connection buffer)))
               (mapcar #'window-buffer (window-list nil 'never)))))

(defun devtools-sql--read-visible-query-buffer (buffers)
  "Ask which of the query BUFFERS to copy to."
  (let ((labels (mapcar (lambda (buffer) (cons (devtools-sql--buffer-label buffer) buffer))
                        buffers)))
    (cdr (assoc (completing-read "Copy to: " labels nil t) labels))))

(defun devtools-sql--read-copy-environment ()
  "Ask for an environment; return the same query file there, as a buffer.
The file of the datasource with the current one's name, else one picked
in that environment, is opened if needed.  Return (BUFFER OPEN), OPEN
being non-nil if a buffer visited the file already."
  (let* ((others (seq-remove (lambda (profile) (eq profile devtools-sql-profile))
                             (mapcar #'car devtools-profiles)))
         (profile (intern (let ((completion-extra-properties
                                 '(:annotation-function devtools--annotate-profile)))
                            (completing-read "Copy to environment: "
                                             (or (mapcar #'devtools-profile-candidate others)
                                                 (user-error "No other environment"))
                                             nil t))))
         (name devtools-sql-query-name)
         (conn (or (seq-find (lambda (c) (equal (plist-get c :name)
                                                (plist-get devtools-sql-connection :name)))
                             (devtools-env :postgres profile))
                   (devtools-sql--read-connection profile)))
         (file (devtools-sql--query-file conn profile name))
         (open (find-buffer-visiting file)))
    (make-directory (file-name-directory file) t)
    (let ((buffer (or open (find-file-noselect file))))
      (with-current-buffer buffer
        (unless devtools-sql-connection
          (devtools-sql--link-query-buffer conn profile name)))
      (list buffer (and open t)))))

(defun devtools-sql--insert-query (text &optional at-end)
  "Insert the query TEXT, with blank lines around it; return (START . END).
It goes after the paragraph or --# ... --! block at point (see
`devtools-sql--block-bounds-at'), so never between statements, or at
the end with AT-END."
  (goto-char (cond (at-end (point-max))
                   ;; Between queries: after the one above.
                   ((save-excursion (forward-line 0) (looking-at "[ \t]*$"))
                    (line-beginning-position))
                   (t (cadr (devtools-sql--block-bounds-at (point))))))
  (skip-chars-backward " \t\n")
  (unless (bobp)
    (insert "\n\n"))
  (let ((start (point)))
    (insert text)
    (prog1 (cons start (point))
      (cond ((eobp) (insert "\n"))
            ;; Only blanks after it: the end of the file.
            ((looking-at "[ \t\n]*\\'"))
            ((looking-at "[ \t]*\n[ \t]*\n"))
            ((looking-at "[ \t]*\n") (insert "\n"))
            (t (insert "\n\n"))))))

(defun devtools-sql-copy-query (start end &optional ask)
  "Copy the query between START and END into another query file.
Interactively, the region if active, else the query at point.  The text
is copied as written: parameters are not replaced, and only the
parameter lines between START and END go with it.  It goes
to the query file shown in another window, after the paragraph at point
there; with several shown, you pick one.  With none, or with a prefix
argument ASK, you pick an environment and it goes to the same query
file there: after the paragraph at point if the file was open, else at
its end.  You are left on the copy, in its file."
  (interactive (append (devtools-sql--query-bounds) (list current-prefix-arg)))
  (unless devtools-sql-connection
    (user-error "Buffer is not linked to a connection; open it with `devtools-sql-query'"))
  (let ((text (string-trim (buffer-substring-no-properties start end))))
    (when (string-empty-p text)
      (user-error "No query at point"))
    (pcase-let* ((visible (unless ask (devtools-sql--visible-query-buffers)))
                 (`(,target ,open)
                  (cond ((length= visible 1) (list (car visible) t))
                        (visible (list (devtools-sql--read-visible-query-buffer visible) t))
                        (t (devtools-sql--read-copy-environment)))))
      (deactivate-mark)
      (pulse-momentary-highlight-region start end)
      (if-let* ((window (get-buffer-window target)))
          (select-window window)
        (pop-to-buffer target))
      (pcase-let ((`(,copy-start . ,copy-end) (devtools-sql--insert-query text (not open))))
        (goto-char copy-start)
        (pulse-momentary-highlight-region copy-start copy-end)
        (message "Copied the query to %s" (devtools-sql--buffer-label target))))))

;;; Word motion: a run of * is a word

(defun devtools-sql--star-p (pos)
  "Return non-nil if the character at POS is a * of the SQL code.
Not one in a string or comment, nor one of a /* or */ delimiter."
  (and (eq (char-after pos) ?*)
       (save-excursion
         (not (or (nth 8 (syntax-ppss pos))
                  ;; After the * of /*, a comment.
                  (nth 8 (syntax-ppss (1+ pos))))))))

(defun devtools-sql--word-1 (backward)
  "Move over one word forward, or BACKWARD; a run of code * is a word.
The word is the one `forward-word' moves over, unless a * comes first.
Return nil if there was no word to move over."
  (let* ((start (point))
         (moved (forward-word (if backward -1 1)))
         (word (point))
         (star (save-excursion
                 (goto-char start)
                 (cl-loop while (if backward
                                    (search-backward "*" word t)
                                  (search-forward "*" word t))
                          for pos = (if backward (point) (1- (point)))
                          when (devtools-sql--star-p pos) return pos))))
    (cond ((not star) moved)
          (backward
           (goto-char (1+ star))
           (while (devtools-sql--star-p (1- (point)))
             (backward-char))
           t)
          (t
           (goto-char star)
           (while (devtools-sql--star-p (point))
             (forward-char))
           t))))

(defun devtools-sql-forward-word (&optional arg)
  "Move point forward ARG words (backward if ARG is negative).
Like `forward-word', which still moves over the other words, so
`subword-mode' and `superword-mode' apply, but a run of * in the
SQL is a word too: `select| * from' goes to `select *| from'.  That is
any * of the code (`count(*)', `t.*', `a*b'), not one in a string or
comment, nor one of a /* */ delimiter.  Return t if every word was
moved over, else nil."
  (interactive "^p")
  (setq arg (or arg 1))
  (cl-loop repeat (abs arg)
           always (devtools-sql--word-1 (< arg 0))))

(defun devtools-sql-backward-word (&optional arg)
  "Move point backward ARG words (forward if ARG is negative).
Words are those of `devtools-sql-forward-word'."
  (interactive "^p")
  (devtools-sql-forward-word (- (or arg 1))))

(defun devtools-sql-kill-word (arg)
  "Kill characters forward until the end of a word, ARG times.
Words are those of `devtools-sql-forward-word'."
  (interactive "p")
  (kill-region (point) (progn (devtools-sql-forward-word arg) (point))))

(defun devtools-sql-backward-kill-word (arg)
  "Kill characters backward until the start of a word, ARG times.
Words are those of `devtools-sql-forward-word'."
  (interactive "p")
  (devtools-sql-kill-word (- arg)))

;;; Going to a query of this file

(declare-function consult-imenu "ext:consult-imenu" ())

(defun devtools-imenu ()
  "Go to a query or request of this file, picked by its description.
Only those with a --# or ## description are listed.  It is
`consult-imenu' when consult is installed, else `imenu'; see
`devtools-sql-imenu-create-index' and `devtools-http-imenu-create-index'."
  (interactive)
  (call-interactively (if (fboundp 'consult-imenu) #'consult-imenu #'imenu)))

(defvar-local devtools-imenu--saved nil
  "The imenu settings this buffer had before a devtools mode set its own.
Each is (VARIABLE LOCAL VALUE), LOCAL non-nil if it was buffer-local.")

(defun devtools-imenu--setup (function enable)
  "Make FUNCTION this buffer's imenu index if ENABLE, else restore the old.
The index is made again each time it is used (`imenu-auto-rescan'), so
it has what was added since, saved or not."
  (if enable
      (unless devtools-imenu--saved
        (setq devtools-imenu--saved
              (mapcar (lambda (variable)
                        (list variable (local-variable-p variable) (symbol-value variable)))
                      '(imenu-create-index-function imenu-auto-rescan)))
        (setq-local imenu-create-index-function function
                    imenu-auto-rescan t))
    (pcase-dolist (`(,variable ,local ,value) devtools-imenu--saved)
      (if local
          (set (make-local-variable variable) value)
        (kill-local-variable variable)))
    (setq devtools-imenu--saved nil))
  (setq imenu--index-alist nil))

(defun devtools-imenu--index (entries)
  "Return ENTRIES, each (LABEL . POSITION), as an imenu index.
imenu keeps only one of the entries with the same label, so each of
those gets its line number: LABEL (line N).  Positions are markers when
`imenu-use-markers' says so."
  (let ((counts (make-hash-table :test #'equal)))
    (dolist (entry entries)
      (cl-incf (gethash (car entry) counts 0)))
    (mapcar (pcase-lambda (`(,label . ,position))
              (cons (if (> (gethash label counts) 1)
                        (format "%s (line %d)" label (line-number-at-pos position t))
                      label)
                    (if imenu-use-markers (copy-marker position) position)))
            entries)))

(defun devtools-sql-imenu-create-index ()
  "Return the imenu index of this query file: its --# descriptions, in order.
Each is at its --# line, whether SQL follows it or not; queries without
one are not listed."
  (save-excursion
    (goto-char (point-min))
    (let (entries)
      (while (re-search-forward devtools-sql--query-marker-regexp nil t)
        (unless (string-empty-p (match-string 1))
          (push (cons (match-string-no-properties 1) (match-beginning 0)) entries)))
      (devtools-imenu--index (nreverse entries)))))

(autoload 'devtools-sql-export-query "devtools-sql-export" nil t)
(autoload 'devtools-sql-describe-table "devtools-sql-table" nil t)
(autoload 'devtools-find-open-environment "devtools-find-open" nil t)
(autoload 'devtools-show-value "devtools-show-value" nil t)
(autoload 'devtools-sql-comment-statement "devtools-sql-comment" nil t)
(autoload 'devtools-move-line-down "devtools-move-line" nil t)
(autoload 'devtools-move-line-up "devtools-move-line" nil t)

(defvar-keymap devtools-sql-query-mode-map
  "C-c C-c" #'devtools-sql-run
  "C-c C-s" #'devtools-sql-run-statement
  "C-c C-e" #'devtools-sql-export-query
  "C-c C-k" #'devtools-sql-cancel
  "C-c C-d" #'devtools-sql-describe-table
  "C-c C-u" #'devtools-sql-parameters-unbind
  "C-c C-t" #'devtools-sql-run-with-timeout
  "C-c C-z" #'devtools-sql-repl-for-buffer
  "C-c C-r" #'devtools-sql-switch-to-result
  "C-c C-w" #'devtools-sql-copy-query
  "C-c C-v" #'devtools-show-value
  "C-c C-y" #'devtools-saved-insert-number
  "C-c C-S-c" #'devtools-sql-comment-statement
  "<remap> <forward-word>" #'devtools-sql-forward-word
  "<remap> <backward-word>" #'devtools-sql-backward-word
  "<remap> <kill-word>" #'devtools-sql-kill-word
  "<remap> <backward-kill-word>" #'devtools-sql-backward-kill-word
  "M-n" #'devtools-sql-next-query
  "M-p" #'devtools-sql-previous-query
  "M-N" #'devtools-move-line-down
  "M-P" #'devtools-move-line-up
  "C-S-o" #'devtools-imenu
  "C-c C-o" #'devtools-find-open-environment
  "C-c C-b" #'devtools-sql-begin)

(defun devtools-sql--lighter ()
  "Return the mode-line lighter of `devtools-sql-query-mode'.
It says when the file's session is in a transaction, or a failed one."
  (pcase devtools-sql--tx-status
    ("transaction" (propertize " DevSQL[TX]" 'face 'warning
                               'help-echo "In a transaction: COMMIT or ROLLBACK to end it"))
    ("failed" (propertize " DevSQL[TX!]" 'face 'error
                          'help-echo "Transaction failed: ROLLBACK to end it"))
    (_ " DevSQL")))

(define-minor-mode devtools-sql-query-mode
  "Run the queries of a devtools query file into a result buffer.
The lighter says when the file's session is in a transaction.
\\{devtools-sql-query-mode-map}"
  :lighter (:eval (devtools-sql--lighter))
  :keymap devtools-sql-query-mode-map
  (devtools-imenu--setup #'devtools-sql-imenu-create-index devtools-sql-query-mode)
  ;; The header line shows the parameters of the block at point.
  (devtools-sql-block-parameters-setup (and devtools-sql-query-mode #'devtools-sql-block-parameters)))

(provide 'devtools-sql)
;;; devtools-sql.el ends here
