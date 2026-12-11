;;; devtools-sql-table.el --- Describe a table  -*- lexical-binding: t; -*-

;;; Commentary:

;; C-c C-d in a query file describes the table whose name is at point
;; (orders, sales.leads, "Mixed Case", or an alias such as o in
;; "from orders o"); with none there, it asks for one, offering the
;; tables of the connection.  The details come from devtools-server
;; (schema/table) and show in a buffer such as *SQL Table: prod/app/orders*:
;; columns with their type, nullability, default and comment, the primary
;; key, indexes, check constraints, and the foreign keys going out of the
;; table and pointing at it.  There, RET on a foreign key describes the
;; other table, g reloads and q quits.

;;; Code:

(require 'cl-lib)
(require 'devtools-sql-schema)

(defvar-local devtools-sql-table--target nil
  "What this table buffer describes, a plist (:connection :profile :schema :name).
:schema is nil when the name was to be found through the search_path.")

(defvar-local devtools-sql-table--return nil
  "Where `devtools-sql-table-quit' goes back to: (BUFFER WINDOW QUIT-RESTORE).
Set when this table was described from BUFFER, another table shown in
WINDOW, replacing it there; QUIT-RESTORE is the window's parameter then.")

(defvar-local devtools-sql-table--state nil
  "State of this table buffer: `loading', `done' or `failed'.")

(defvar-local devtools-sql-table--token nil
  "Token of the latest load of this table buffer; older replies are stale.")

;;; The name at point

(defconst devtools-sql-table--part-regexp
  "\\(?:\"\\(\\(?:[^\"]\\|\"\"\\)+\\)\"\\|\\([[:alpha:]_][[:alnum:]_$]*\\)\\)"
  "One part of a dotted name: a quoted identifier, or a plain one.")

(defun devtools-sql-table--split (text)
  "Split TEXT, a dotted name such as sales.\"Leads\", into its parts.
Return a list of (PART START END), START and END being where PART is
in TEXT.  Plain parts are downcased, as Postgres folds them; quoted
ones are kept as they are, without their quotes."
  (let ((pos 0)
        (more t)
        parts)
    (while (and more (eq (string-match devtools-sql-table--part-regexp text pos) pos))
      (push (list (if (match-beginning 1)
                      (string-replace "\"\"" "\"" (match-string 1 text))
                    (downcase (match-string 2 text)))
                  (match-beginning 0) (match-end 0))
            parts)
      (setq pos (match-end 0)
            more (and (< pos (length text)) (eq (aref text pos) ?.)))
      (when more (setq pos (1+ pos))))
    (nreverse parts)))

(defun devtools-sql-table--quote-start ()
  "Return where the quoted name point is in starts, or nil if it is in none.
A quoted name can hold spaces and dots; it is taken not to span lines."
  (save-excursion
    (let ((pos (point))
          open)
      (forward-line 0)
      ;; A doubled quote inside a name closes and reopens it: no change.
      (while (search-forward "\"" pos t)
        (setq open (unless open (1- (point)))))
      open)))

(defun devtools-sql-table--name-at-point ()
  "Return the dotted name at point as (PARTS . INDEX), or nil.
PARTS are its parts as strings, INDEX that of the part point is on."
  (let* ((quoted (devtools-sql-table--quote-start))
         (start (save-excursion
                  (when quoted (goto-char quoted))
                  (skip-chars-backward "[:alnum:]_$.\"")
                  (point)))
         (end (save-excursion
                (when (and quoted (goto-char quoted)
                           (looking-at "\"\\(?:[^\"\n]\\|\"\"\\)*\""))
                  (goto-char (match-end 0)))
                (skip-chars-forward "[:alnum:]_$.\"")
                (point)))
         (parts (devtools-sql-table--split (buffer-substring-no-properties start end)))
         (offset (- (point) start)))
    (when parts
      (cons (mapcar #'car parts)
            (or (seq-position parts offset (lambda (part offset) (<= offset (nth 2 part))))
                (1- (length parts)))))))

(defun devtools-sql-table--candidate-names (parts index)
  "Return the names PARTS could stand for, most likely first, as part lists.
Point is on the part numbered INDEX: the name up to it comes first
\(sales in sales.leads names a schema, o in o.id a table), then the
whole name, then shorter ones (the table of a column)."
  (seq-uniq (append (list (seq-take parts (1+ index)) parts)
                    (mapcar (lambda (n) (seq-take parts n))
                            (number-sequence index 1 -1)))))

(defun devtools-sql-table--resolve (parts index tables statement-tables)
  "Return the table the name PARTS stands for, as (SCHEMA . NAME), or nil.
Point is on the part numbered INDEX.  TABLES are the connection's, as
`devtools-sql-schema' returns them; STATEMENT-TABLES the (NAME . ALIAS)
pairs of the statement at point, so an alias stands for its table.
Without TABLES, the most likely name is returned as it is, SCHEMA
being nil when it is unqualified; with TABLES, only one of them."
  (let ((names (seq-keep
                (lambda (candidate)
                  (pcase candidate
                    (`(,name) (or (devtools-sql-schema--aliased-table statement-tables name)
                                  name))
                    (`(,schema ,name) (concat schema "." name))))
                (devtools-sql-table--candidate-names parts index))))
    (if tables
        (seq-some (lambda (name)
                    (when-let* ((table (devtools-sql-schema--find-table tables name)))
                      (cons (plist-get table :schema) (plist-get table :name))))
                  names)
      (when-let* ((name (car names)))
        ;; An alias's table is written as in the statement, quotes removed.
        (if (string-match "\\`\\([^.]+\\)\\.\\([^.]+\\)\\'" name)
            (cons (match-string 1 name) (match-string 2 name))
          (cons nil name))))))

(defun devtools-sql-table--at-point (tables)
  "Return the table named at point as (SCHEMA . NAME), or nil.
See `devtools-sql-table--resolve' for TABLES."
  (when-let* ((name (devtools-sql-table--name-at-point)))
    (let ((bounds (devtools-sql--query-bounds-at (point))))
      (devtools-sql-table--resolve
       (car name) (cdr name) tables
       (devtools-sql-schema--statement-tables (car bounds) (cadr bounds))))))

(defun devtools-sql-table--read (tables)
  "Ask for a table, offering TABLES; return it as (SCHEMA . NAME).
A name that is not among them is taken as typed."
  (let* ((candidates (mapcar (lambda (table)
                               (cons (devtools-sql-schema--table-candidate table) table))
                             tables))
         (completion-extra-properties
          `(:annotation-function
            ,(lambda (candidate)
               (propertize (or (get-text-property 0 'devtools-sql-annotation candidate) "")
                           'face 'completions-annotations))))
         (choice (string-trim (completing-read "Describe table: " candidates))))
    (when (string-empty-p choice)
      (user-error "No table given"))
    (if-let* ((table (cdr (assoc choice candidates))))
        (cons (plist-get table :schema) (plist-get table :name))
      (let ((parts (mapcar #'car (devtools-sql-table--split choice))))
        (or (devtools-sql-table--resolve parts (1- (length parts)) tables nil)
            (devtools-sql-table--resolve parts (1- (length parts)) nil nil)
            (user-error "Not a table name: %s" choice))))))

(defun devtools-sql-table--interactive-args ()
  "Return the arguments of `devtools-sql-describe-table' for this buffer."
  (pcase-let* ((`(,profile . ,conn)
                (cond (devtools-sql-connection
                       ;; The datasource the query at point runs on.
                       (cons devtools-sql-profile
                             (apply #'devtools-sql-query-connection
                                    (devtools-sql--query-bounds-at (point)))))
                      (devtools-sql-table--target
                       (cons (plist-get devtools-sql-table--target :profile)
                             (plist-get devtools-sql-table--target :connection)))
                      (t (let ((profile (devtools-sql-command-profile)))
                           (cons profile (devtools-sql--read-connection profile))))))
               (tables (with-demoted-errors "devtools: %S" (devtools-sql-schema conn profile)))
               (`(,schema . ,name) (or (and devtools-sql-connection
                                            (devtools-sql-table--at-point tables))
                                       (devtools-sql-table--read tables))))
    (list conn profile schema name)))

;;; The table buffer

(defun devtools-sql-table--label (schema name)
  "Return how the table NAME of SCHEMA is shown: bare in public, else qualified."
  (devtools-sql-schema--label (list :schema (or schema "public") :name name)))

(defun devtools-sql-table-buffer-name (conn profile schema name)
  "Return the name of the buffer describing the table NAME of SCHEMA.
CONN and PROFILE are its connection and environment."
  (format "*SQL Table: %s/%s/%s*" profile (plist-get conn :name)
          (devtools-sql-table--label schema name)))

;;;###autoload
(defun devtools-sql-describe-table (conn profile schema name)
  "Describe the table NAME of SCHEMA on CONN in PROFILE.
Show its columns, primary key, indexes, check constraints and foreign
keys in a buffer of its own.  SCHEMA nil finds NAME through the
search_path, as a query would.

Interactively, in a query file, the table whose name is at point:
orders, sales.leads, \"Mixed Case\", or the table of an alias (o in
\"from orders o\"), on the datasource that query runs on (see
`devtools-sql-query-connection').  Elsewhere, or with no table name at
point, ask for one, offering the connection's tables."
  (interactive (devtools-sql-table--interactive-args))
  (setq conn (devtools-sql--current-connection conn profile))
  ;; Fail before showing a buffer if the server cannot start.
  (devtools-server)
  (devtools-sql--refresh-connection conn profile)
  (let ((from-table (derived-mode-p 'devtools-sql-table-mode))
        (buffer (get-buffer-create (devtools-sql-table-buffer-name conn profile schema name))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'devtools-sql-table-mode)
        (devtools-sql-table-mode))
      (setq devtools-sql-table--target
            (list :connection conn :profile profile :schema schema :name name))
      (devtools-sql-table--load))
    ;; Following a foreign key replaces the table shown; q goes back.
    (if (not from-table)
        (pop-to-buffer buffer)
      (let ((previous (current-buffer))
            (window (selected-window))
            (quit-restore (window-parameter (selected-window) 'quit-restore)))
        (pop-to-buffer-same-window buffer)
        (unless (eq previous buffer)
          (with-current-buffer buffer
            (setq devtools-sql-table--return (list previous window quit-restore))))))
    buffer))

(defun devtools-sql-table-quit ()
  "Go back to the table described before this one, or quit the window.
After RET on a foreign key, the table it described replaced this one in
the window: going back shows the earlier table, and restores what
quitting that window does, so quitting the first table closes the
window it opened in, as `quit-window' would have."
  (interactive)
  (pcase-let ((`(,previous ,window ,quit-restore) devtools-sql-table--return)
              (current (current-buffer)))
    (if (not (and (buffer-live-p previous) (eq window (selected-window))))
        (quit-window)
      (setq devtools-sql-table--return nil)
      (switch-to-buffer previous nil t)
      (set-window-parameter window 'quit-restore quit-restore)
      ;; Forgotten by the window too, or quitting the earlier table
      ;; would show this one there rather than close the window.
      (set-window-prev-buffers window (seq-remove (lambda (entry) (eq (car entry) current))
                                                  (window-prev-buffers window)))
      (set-window-next-buffers window (remq current (window-next-buffers window)))
      (bury-buffer current))))

(defun devtools-sql-table--load ()
  "Load the details of this buffer's table and show them once they arrive."
  (let* ((buffer (current-buffer))
         (token (list 'load))
         (line (line-number-at-pos))
         (target devtools-sql-table--target)
         (conn (plist-get target :connection))
         (profile (plist-get target :profile)))
    (setq devtools-sql-table--token token)
    (devtools-sql-table--render nil nil)
    (devtools-sql-server-request
     conn profile "schema/table"
     (list :schema (or (plist-get target :schema) "") :name (plist-get target :name))
     (lambda (result error)
       (when (and (buffer-live-p buffer)
                  (eq token (buffer-local-value 'devtools-sql-table--token buffer)))
         (with-current-buffer buffer
           (when result
             ;; The table as the server found it, for the next refresh.
             (setq devtools-sql-table--target
                   (plist-put devtools-sql-table--target :schema (plist-get result :schema))))
           (devtools-sql-table--render result error)
           (goto-char (point-min))
           (forward-line (1- line))
           (dolist (window (get-buffer-window-list nil nil t))
             (set-window-point window (point)))))))))

(defun devtools-sql-table-refresh (&optional _ignore-auto _noconfirm)
  "Load the details of the table shown again.
For `revert-buffer-function'."
  (interactive)
  (let ((target devtools-sql-table--target))
    (unless target
      (user-error "Not a table buffer"))
    (let ((conn (devtools-sql--current-connection (plist-get target :connection)
                                                  (plist-get target :profile))))
      (devtools-server)
      (devtools-sql--refresh-connection conn (plist-get target :profile))
      (setq devtools-sql-table--target (plist-put target :connection conn))
      (devtools-sql-table--load))))

(defun devtools-sql-table-visit ()
  "Describe the table of the foreign key at point."
  (interactive)
  (pcase-let ((`(,schema . ,name) (or (get-text-property (point) 'devtools-sql-table-ref)
                                      (user-error "No foreign key here")))
              (target devtools-sql-table--target))
    (devtools-sql-describe-table (plist-get target :connection) (plist-get target :profile)
                                 schema name)))

;;; Rendering

(defun devtools-sql-table--align (rows)
  "Return ROWS, lists of strings, as lines with their columns aligned.
Each line is indented by two spaces and ends with a newline."
  (let ((widths (apply #'cl-mapcar
                       (lambda (&rest cells) (apply #'max (mapcar #'string-width cells)))
                       rows)))
    (mapconcat (lambda (row)
                 (concat "  "
                         (string-trim-right
                          (string-join (cl-mapcar (lambda (cell width)
                                                    (concat cell (make-string (- width (string-width cell)) ?\s)))
                                                  row widths)
                                       "  "))
                         "\n"))
               rows "")))

(defun devtools-sql-table--heading (text)
  "Insert the section heading TEXT, after a blank line."
  (insert "\n" (propertize text 'font-lock-face 'bold) "\n"))

(defun devtools-sql-table--shadow (text)
  "Return TEXT in the `shadow' face."
  (propertize text 'font-lock-face 'shadow))

(defun devtools-sql-table--key-columns (columns)
  "Return COLUMNS, a vector of names, as \"(a, b)\"."
  (format "(%s)" (string-join (append columns nil) ", ")))

(defun devtools-sql-table--key-options (definition)
  "Return what DEFINITION, a foreign key's, says after its columns.
That is its ON DELETE/ON UPDATE actions, MATCH and the like, or \"\"."
  (if (string-match "REFERENCES [^(]*([^)]*)\\(.*\\)\\'" definition)
      (string-trim (match-string 1 definition))
    ""))

(defun devtools-sql-table--insert-details (details)
  "Insert the DETAILS of a table, the server's reply to schema/table."
  (let ((schema (plist-get details :schema))
        (name (plist-get details :name)))
    (insert (propertize (concat schema "." name) 'font-lock-face 'bold)
            "  " (devtools-sql-table--shadow (plist-get details :kind)) "\n")
    (when-let* ((comment (plist-get details :comment)))
      (insert (propertize comment 'font-lock-face 'italic) "\n"))

    (devtools-sql-table--heading "Columns")
    (insert (devtools-sql-table--align
             (cons (mapcar #'devtools-sql-table--shadow
                           '("Column" "Type" "Nullable" "Default" "Comment"))
                   (mapcar (lambda (column)
                             (list (plist-get column :name)
                                   (plist-get column :type)
                                   (if (eq (plist-get column :nullable) t) "" "not null")
                                   (or (plist-get column :default) "")
                                   (devtools-sql-table--shadow
                                    (string-replace "\n" " " (or (plist-get column :comment) "")))))
                           (plist-get details :columns)))))

    (when-let* ((key (plist-get details :primaryKey)))
      (devtools-sql-table--heading "Primary key")
      (insert (devtools-sql-table--align
               (list (list (devtools-sql-table--key-columns (plist-get key :columns))
                           (devtools-sql-table--shadow (plist-get key :name)))))))

    (when-let* ((indexes (append (plist-get details :indexes) nil)))
      (devtools-sql-table--heading "Indexes")
      (dolist (index indexes)
        (insert "  " (devtools-sql-result--fontify-sql (plist-get index :definition)) "\n")))

    (when-let* ((checks (append (plist-get details :checks) nil)))
      (devtools-sql-table--heading "Check constraints")
      (insert (devtools-sql-table--align
               (mapcar (lambda (check)
                         (list (devtools-sql-table--shadow (plist-get check :name))
                               (devtools-sql-result--fontify-sql (plist-get check :definition))))
                       checks))))

    (when-let* ((keys (append (plist-get details :foreignKeys) nil)))
      (devtools-sql-table--heading "Foreign keys")
      (devtools-sql-table--insert-keys
       keys
       (lambda (key)
         (let ((ref (cons (plist-get key :refSchema) (plist-get key :refTable))))
           (list ref
                 (devtools-sql-table--key-columns (plist-get key :columns))
                 (concat (propertize (devtools-sql-table--label (car ref) (cdr ref))
                                     'font-lock-face 'link)
                         " " (devtools-sql-table--key-columns (plist-get key :refColumns))))))))

    (when-let* ((keys (append (plist-get details :referencedBy) nil)))
      (devtools-sql-table--heading "Referenced by")
      (devtools-sql-table--insert-keys
       keys
       (lambda (key)
         (let ((ref (cons (plist-get key :schema) (plist-get key :table))))
           (list ref
                 (concat (propertize (devtools-sql-table--label (car ref) (cdr ref))
                                     'font-lock-face 'link)
                         " " (devtools-sql-table--key-columns (plist-get key :columns)))
                 (devtools-sql-table--key-columns (plist-get key :refColumns)))))))

    (when-let* ((definition (plist-get details :definition)))
      (devtools-sql-table--heading "Definition")
      (insert (devtools-sql-result--fontify-sql (string-trim definition)) "\n"))))

(defun devtools-sql-table--insert-keys (keys describe)
  "Insert the foreign KEYS, one per line, aligned.
DESCRIBE returns (REF FROM TO) for a key: the other table, as (SCHEMA
. NAME), and the two sides of the arrow.  RET on a line describes REF."
  (let* ((described (mapcar describe keys))
         (lines (split-string
                 (devtools-sql-table--align
                  (cl-mapcar (lambda (key description)
                               (list (devtools-sql-table--shadow (plist-get key :name))
                                     (nth 1 description) "→" (nth 2 description)
                                     (devtools-sql-table--shadow
                                      (devtools-sql-table--key-options
                                       (plist-get key :definition)))))
                             keys described))
                 "\n" t)))
    (cl-mapc (lambda (line description)
               (insert (propertize (concat line "\n")
                                   'devtools-sql-table-ref (car description)
                                   'mouse-face 'highlight
                                   'help-echo "RET: describe this table")))
             lines described)))

(defun devtools-sql-table--render (details error)
  "Show DETAILS, the server's reply to schema/table, or its ERROR.
With neither, the table is loading."
  (let ((inhibit-read-only t)
        (target devtools-sql-table--target))
    (erase-buffer)
    (cond
     (details (devtools-sql-table--insert-details details))
     (error (insert (propertize (format "Could not describe %s: %s"
                                        (devtools-sql-table--label (plist-get target :schema)
                                                                   (plist-get target :name))
                                        (plist-get error :message))
                                'font-lock-face 'error)
                    "\n"))
     (t (insert (devtools-sql-table--shadow "Loading..."))))
    (setq devtools-sql-table--state (cond (details 'done) (error 'failed) (t 'loading)))
    (set-buffer-modified-p nil)
    (goto-char (point-min))))

(defun devtools-sql-table--header-line ()
  "Return the text of the table buffer's header line."
  (let ((target devtools-sql-table--target))
    (concat (devtools-profile-label (plist-get target :profile))
            " " (plist-get (plist-get target :connection) :name)
            "/" (devtools-sql-table--label (plist-get target :schema) (plist-get target :name))
            "   "
            (devtools-sql-table--shadow
             (substitute-command-keys
              "\\<devtools-sql-table-mode-map>\\[devtools-sql-table-visit]: describe the referenced table   \\[revert-buffer]: refresh   \\[devtools-sql-table-quit]: back or quit")))))

(defvar-keymap devtools-sql-table-mode-map
  :parent special-mode-map
  "RET" #'devtools-sql-table-visit
  "q" #'devtools-sql-table-quit)

(define-derived-mode devtools-sql-table-mode special-mode "SQL Table"
  "The columns, keys and indexes of a table, see `devtools-sql-describe-table'.
\\{devtools-sql-table-mode-map}"
  (setq header-line-format '(:eval (devtools-sql-table--header-line))
        truncate-lines t)
  (setq-local revert-buffer-function #'devtools-sql-table-refresh))

(provide 'devtools-sql-table)
;;; devtools-sql-table.el ends here
