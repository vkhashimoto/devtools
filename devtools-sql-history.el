;;; devtools-sql-history.el --- History of queries and exports  -*- lexical-binding: t; -*-

;;; Commentary:

;; With `devtools-mode' on, every query run (C-c C-c, g, run-string) and
;; every export is recorded in `devtools-sql-history-file', which keeps
;; the newest `devtools-sql-history-size' entries.  It holds the queries'
;; text, so it is readable by you only.
;;
;; M-x devtools-sql-history (C-c d p h) lists them, newest first:
;;
;;   n/p  next/previous entry, shown if v shows one
;;   RET  go to the query in its file     v  show the whole entry
;;   r    run the query again             w  copy the query
;;   o    open the exported file          e  export again to that file
;;   s    filter by text   E  by environment   x  exports only
;;   c    clear the filters                    k  delete the entry
;;   g    refresh          ?  menu with all of the above
;;
;; r and e run only what `g' in a result buffer would run again, see
;; `devtools-sql-result-allow-rerun'.  They run the query as it ran, its
;; parameters replaced (see `devtools-sql-resolve-query') and with the
;; timeout it had; the entry also keeps the query as written in its
;; file, for RET to find it.  A write on a writable production
;; connection still asks first, see `devtools-sql-confirm-write'.
;;
;; In the buffer v opens, RET goes to the query in its file, and n/p (or M-n/M-p)
;; show the next/previous entry of the list, moving the list along.
;;
;; devtools-history.el lists queries and HTTP requests together.

;;; Code:

(require 'tabulated-list)
(require 'transient)
(require 'devtools-sql)
(require 'devtools-sql-export)

(defcustom devtools-sql-history-file (locate-user-emacs-file "devtools/history.eld")
  "File the history of queries and exports is saved in."
  :type 'file
  :group 'devtools)

(defcustom devtools-sql-history-size 1000
  "Number of entries the history keeps; 0 records nothing."
  :type 'natnum
  :group 'devtools)

(defvar devtools-sql-history--entries nil
  "The history, newest first, once loaded.")

(defvar devtools-sql-history--loaded nil
  "Non-nil once the history file has been read.")

(defvar devtools-sql-history--file-count 0
  "Number of entries in the history file, as this Emacs wrote them.")

(defconst devtools-sql-history--state-version 1
  "Version of the shape of the entries of `devtools-sql-history--entries'.
Increase it when they change shape: `devtools-reload' then says to
restart Emacs rather than keep entries of the old shape.")

;;; The file

(defun devtools-sql-history--read-file ()
  "Return the entries of the history file, newest first.
Each entry is a line; one that cannot be read, such as a line cut off
by a crash, is skipped."
  (when (file-exists-p devtools-sql-history-file)
    (with-temp-buffer
      (insert-file-contents devtools-sql-history-file)
      (let (entries)
        (dolist (line (split-string (buffer-string) "\n" t "[ \t]+"))
          (let ((entry (condition-case nil
                           (let ((read (read-from-string line)))
                             ;; Something after it means the line is damaged.
                             (and (string-blank-p (substring line (cdr read))) (car read)))
                         (error nil))))
            (when (and (consp entry) (stringp (plist-get entry :sql)))
              (push entry entries))))
        entries))))

(defun devtools-sql-history--file-ends-line-p ()
  "Return non-nil if the history file is empty or ends with a newline."
  (or (not (file-exists-p devtools-sql-history-file))
      (let ((size (file-attribute-size (file-attributes devtools-sql-history-file))))
        (or (zerop size)
            (with-temp-buffer
              (set-buffer-multibyte nil)
              (insert-file-contents-literally devtools-sql-history-file nil (1- size) size)
              (eq (char-after (point-min)) ?\n))))))

(defun devtools-sql-history--line (entry)
  "Return ENTRY printed on one line."
  (let ((print-escape-newlines t)
        (print-length nil)
        (print-level nil))
    (concat (prin1-to-string entry) "\n")))

(defun devtools-sql-history--write-file (entries)
  "Replace the history file with ENTRIES, given newest first."
  (make-directory (file-name-directory devtools-sql-history-file) t)
  (with-file-modes #o600
    (let ((coding-system-for-write 'utf-8-unix))
      (with-temp-file devtools-sql-history-file
        (dolist (entry (reverse entries))
          (insert (devtools-sql-history--line entry))))))
  (setq devtools-sql-history--file-count (length entries)))

(defun devtools-sql-history--load ()
  "Read the history file, once."
  (unless devtools-sql-history--loaded
    (let ((entries (devtools-sql-history--read-file)))
      (setq devtools-sql-history--entries (seq-take entries devtools-sql-history-size)
            devtools-sql-history--file-count (length entries)
            devtools-sql-history--loaded t))))

(defun devtools-sql-history--rewrite (&optional change)
  "Rewrite the history file with its newest entries, after CHANGE.
The file is read again first, for what another Emacs added; CHANGE is
called with its entries and returns them changed."
  (let ((entries (devtools-sql-history--read-file)))
    (setq devtools-sql-history--entries
          (seq-take (if change (funcall change entries) entries) devtools-sql-history-size))
    (devtools-sql-history--write-file devtools-sql-history--entries)))

(defun devtools-sql-history-add (entry)
  "Add ENTRY, a plist from `devtools-sql-run-entry', to the history.
It is appended to the file, which is trimmed to the newest
`devtools-sql-history-size' entries now and then."
  (when (> devtools-sql-history-size 0)
    (devtools-sql-history--load)
    (push entry devtools-sql-history--entries)
    (make-directory (file-name-directory devtools-sql-history-file) t)
    (with-file-modes #o600
      (let ((coding-system-for-write 'utf-8-unix))
        (write-region (concat (unless (devtools-sql-history--file-ends-line-p) "\n")
                              (devtools-sql-history--line entry))
                      nil devtools-sql-history-file 'append 'silent)))
    (setq devtools-sql-history--file-count (1+ devtools-sql-history--file-count))
    ;; Some slack, so not every run rewrites the file.
    (if (> devtools-sql-history--file-count
           (+ devtools-sql-history-size (max 10 (/ devtools-sql-history-size 10))))
        (devtools-sql-history--rewrite)
      (when (length> devtools-sql-history--entries devtools-sql-history-size)
        (setq devtools-sql-history--entries
              (seq-take devtools-sql-history--entries devtools-sql-history-size))))
    (devtools-sql-history--refresh-buffers)))

(defun devtools-sql-history--delete-all ()
  "Delete the whole history, and its file."
  (when (file-exists-p devtools-sql-history-file)
    (delete-file devtools-sql-history-file))
  (setq devtools-sql-history--entries nil
        devtools-sql-history--file-count 0
        devtools-sql-history--loaded t)
  (devtools-sql-history--refresh-buffers))

(defun devtools-sql-history-clear ()
  "Delete the whole history, and its file."
  (interactive)
  (when (yes-or-no-p "Delete the whole history of queries and exports? ")
    (devtools-sql-history--delete-all)
    (message "History deleted")))

;;; Entries

(defun devtools-sql-history--datasource (entry)
  "Return \"PROFILE/CONNECTION[/NAME]\" for ENTRY.
For a query run on another datasource than its file's, that is
\"PROFILE/FILE-CONNECTION[/NAME] → CONNECTION\"."
  (let ((file-connection (plist-get entry :file-connection)))
    (format "%s/%s%s%s" (plist-get entry :profile)
            (or file-connection (plist-get entry :connection))
            (if-let* ((name (plist-get entry :name))) (concat "/" name) "")
            (if file-connection (concat " → " (plist-get entry :connection)) ""))))

(defun devtools-sql-history--one-line (sql)
  "Return SQL on one line."
  (replace-regexp-in-string "[ \t\n]+" " " (string-trim sql)))

(defun devtools-sql-history--query-line (entry)
  "Return ENTRY's query on one line, for the list.
Its --# and --! lines are left out: the description has its own column."
  (devtools-sql-history--one-line
   (replace-regexp-in-string "^[ \t]*--[#!].*\n?" "" (plist-get entry :sql))))

(defun devtools-sql-history--result (entry)
  "Return the outcome of ENTRY, short, for the list."
  (let ((export (plist-get entry :export)))
    (cond ((plist-get entry :error) (propertize "error" 'face 'error))
          ((and export (null (plist-get entry :rows)))
           (propertize "no rows" 'face 'warning))
          (export (propertize (concat "→ " (plist-get export :format)) 'face 'success))
          (t (or (car (last (plist-get entry :commands))) "")))))

(defun devtools-sql-history--row (entry)
  "Return the tabulated list row of ENTRY."
  (let ((rows (plist-get entry :rows))
        (elapsed (plist-get entry :elapsed)))
    (list entry
          (vector (format-time-string "%Y-%m-%d %H:%M" (plist-get entry :time))
                  (propertize (devtools-sql-history--datasource entry)
                              'face (devtools-profile-face (plist-get entry :profile)))
                  (if rows (number-to-string rows) "")
                  (if elapsed (format "%.2f" elapsed) "")
                  (devtools-sql-history--result entry)
                  (or (plist-get entry :description) "")
                  (devtools-sql-history--query-line entry)))))

;;; The buffer

(defvar-local devtools-sql-history--filters nil
  "Filters of the history buffer: plist (:text :profile :exports).")

(defun devtools-sql-history--has-text-p (entry text)
  "Return non-nil if ENTRY's query, description, datasource or export has TEXT.
Case does not matter."
  (or (string-search (downcase text) (downcase (plist-get entry :sql)))
      (when-let* ((description (plist-get entry :description)))
        (string-search (downcase text) (downcase description)))
      (when-let* ((written (plist-get entry :file-sql)))
        (string-search (downcase text) (downcase written)))
      (string-search (downcase text)
                     (downcase (devtools-sql-history--datasource entry)))
      (when-let* ((file (plist-get (plist-get entry :export) :file)))
        (string-search (downcase text) (downcase file)))))

(defun devtools-sql-history--match-p (entry)
  "Return non-nil if ENTRY passes this buffer's filters."
  (let ((text (plist-get devtools-sql-history--filters :text))
        (profile (plist-get devtools-sql-history--filters :profile)))
    (and (or (null text) (devtools-sql-history--has-text-p entry text))
         (or (null profile) (eq profile (plist-get entry :profile)))
         (or (not (plist-get devtools-sql-history--filters :exports))
             (plist-get entry :export)))))

(defun devtools-sql-history--filters-text ()
  "Describe this buffer's filters, for the mode line."
  (let ((filters devtools-sql-history--filters))
    (string-join
     (delq nil (list (when-let* ((text (plist-get filters :text))) (format "text \"%s\"" text))
                     (when-let* ((profile (plist-get filters :profile))) (format "%s" profile))
                     (when (plist-get filters :exports) "exports")))
     ", ")))

(defun devtools-sql-history--refresh ()
  "Fill this history buffer's list from the history and its filters."
  (devtools-sql-history--load)
  (setq tabulated-list-entries
        (mapcar #'devtools-sql-history--row
                (seq-filter #'devtools-sql-history--match-p devtools-sql-history--entries)))
  (let ((filters (devtools-sql-history--filters-text)))
    (setq mode-line-process (unless (string-empty-p filters) (concat " [" filters "]")))))

(defun devtools-sql-history--refresh-buffers ()
  "Refresh the history buffers that are open, those listing queries.
That is those of `devtools-sql-history' and `devtools-history'."
  (dolist (buffer (buffer-list))
    (when (memq (buffer-local-value 'major-mode buffer)
                '(devtools-sql-history-mode devtools-history-mode))
      (with-current-buffer buffer
        (tabulated-list-revert)))))

(defun devtools-sql-history--set-filter (key value)
  "Set the filter KEY to VALUE and show the entries that pass."
  (setq devtools-sql-history--filters (plist-put devtools-sql-history--filters key value))
  (devtools-sql-history--refresh)
  (tabulated-list-print))

(defun devtools-sql-history--entry ()
  "Return the entry at point."
  (or (tabulated-list-get-id) (user-error "No history entry here")))

;;;###autoload
(defun devtools-sql-history ()
  "List the queries run and the exports made, newest first."
  (interactive)
  (let ((buffer (get-buffer-create "*SQL History*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'devtools-sql-history-mode)
        (devtools-sql-history-mode))
      (devtools-sql-history--refresh)
      (tabulated-list-print t))
    (pop-to-buffer-same-window buffer)))

;;; Commands on an entry

(defun devtools-sql-history--check-rerun (entry)
  "Signal an error if ENTRY's query may not run again from the history.
It runs if `g' in a result buffer would run it."
  (cond
   ((null devtools-sql-result-allow-rerun)
    (user-error "Running again is off (see `devtools-sql-result-allow-rerun'); RET goes to the query in its file"))
   ((and (eq devtools-sql-result-allow-rerun 'reads)
         (not (devtools-sql-read-only-query-p (plist-get entry :sql))))
    (user-error "Not running again: the query may change data; RET goes to it in its file"))))

(defun devtools-sql-history--connection (entry)
  "Return the connection of ENTRY, as the profiles define it now."
  (or (seq-find (lambda (conn) (equal (plist-get conn :name) (plist-get entry :connection)))
                (and (assq (plist-get entry :profile) devtools-profiles)
                     (devtools-env :postgres (plist-get entry :profile))))
      (user-error "%s/%s is no longer in the profiles"
                  (plist-get entry :profile) (plist-get entry :connection))))

(defun devtools-sql-history--file-buffer (entry)
  "Return a buffer visiting the file of ENTRY's query, or nil.
The buffer already visiting it if there is one, saved or not."
  (when-let* ((file (plist-get entry :file)))
    (or (find-buffer-visiting file)
        (and (file-exists-p file) (find-file-noselect file)))))

(defun devtools-sql-history--source (entry conn)
  "Return the query buffer ENTRY's query came from, linked to CONN.
When the query ran on another datasource than its file's, CONN is the
one it ran on, and the buffer is linked to the file's own.  Nil if it
came from no file, the file is gone, or so is its own datasource."
  (when-let* ((own (if-let* ((name (plist-get entry :file-connection)))
                       (seq-find (lambda (c) (equal (plist-get c :name) name))
                                 (devtools-env :postgres (plist-get entry :profile)))
                     conn))
              (buffer (devtools-sql-history--file-buffer entry)))
    (with-current-buffer buffer
      (unless devtools-sql-connection
        (devtools-sql--link-query-buffer own (plist-get entry :profile) (plist-get entry :name)))
      (current-buffer))))

(defun devtools-sql-history--location (entry)
  "Return ENTRY's location in its file, as `devtools-sql-execute' takes it."
  (when (plist-get entry :file)
    (append (list :file (plist-get entry :file) :line (plist-get entry :line))
            (when-let* ((written (plist-get entry :file-sql)))
              (list :text written))
            (when-let* ((description (plist-get entry :description)))
              (list :description description)))))

(defun devtools-sql-history-visit (entry)
  "Go to the query of ENTRY in its file.
It is looked for by its text as written there (before its parameters
were replaced); if it changed since, the line it was on."
  (interactive (list (devtools-sql-history--entry)))
  (let ((file (plist-get entry :file)))
    (unless file
      (user-error "This query was not run from a file"))
    (pop-to-buffer (or (devtools-sql-history--file-buffer entry)
                       (user-error "%s no longer exists" file)))
    (goto-char (point-min))
    (if (search-forward (or (plist-get entry :file-sql) (plist-get entry :sql)) nil t)
        (goto-char (match-beginning 0))
      (forward-line (1- (or (plist-get entry :line) 1)))
      (message "The query changed since; this is the line it was on"))
    (pulse-momentary-highlight-one-line (point))))

(defun devtools-sql-history-run (entry)
  "Run the query of ENTRY again, from its file if it came from one.
It runs on that file's session if it ran on a session, else on the pool,
of the datasource it ran on.
The query runs as it ran, with the parameter values and the timeout it
had then."
  (interactive (list (devtools-sql-history--entry)))
  (devtools-sql-history--check-rerun entry)
  (let* ((conn (devtools-sql-history--connection entry))
         (source (devtools-sql-history--source entry conn)))
    (devtools-sql-execute conn (plist-get entry :profile) (plist-get entry :sql)
                          source (and source (eq (plist-get entry :target) 'session))
                          (devtools-sql-history--location entry)
                          nil nil (plist-get entry :timeout))))

(defun devtools-sql-history-export-again (entry)
  "Export ENTRY's query again, to the same file, format and table.
The query runs again for all its rows, as `devtools-sql-export-query',
with the timeout it had."
  (interactive (list (devtools-sql-history--entry)))
  (let ((export (or (plist-get entry :export) (user-error "This entry is not an export"))))
    (devtools-sql-history--check-rerun entry)
    (let* ((conn (devtools-sql-history--connection entry))
           (file (plist-get export :file))
           ;; The write matters more than the file: asked first.
           (devtools-sql--write-confirmed
            (devtools-sql-confirm-write conn (plist-get entry :profile) (plist-get entry :sql)))
           (source (devtools-sql-history--source entry conn)))
      (when (and (file-exists-p file)
                 (not (y-or-n-p (format "Overwrite %s? " (abbreviate-file-name file)))))
        (user-error "Export cancelled"))
      (devtools-sql-export--run conn (plist-get entry :profile) (plist-get entry :sql)
                                (list (plist-get export :format) file (plist-get export :table))
                                source (and source (eq (plist-get entry :target) 'session))
                                (plist-get entry :name) (devtools-sql-history--location entry)
                                ;; The same result of several, if one was picked.
                                (plist-get export :result)
                                (plist-get entry :timeout)))))

(defun devtools-sql-history-open-export (entry)
  "Open the file ENTRY exported to."
  (interactive (list (devtools-sql-history--entry)))
  (let ((file (or (plist-get (plist-get entry :export) :file)
                  (user-error "This entry is not an export"))))
    (unless (file-exists-p file)
      (user-error "%s no longer exists" file))
    (find-file file)))

(defun devtools-sql-history-copy (entry)
  "Copy the query of ENTRY."
  (interactive (list (devtools-sql-history--entry)))
  (kill-new (plist-get entry :sql))
  (message "Copied the query"))

(defun devtools-sql-history-delete (entry)
  "Delete ENTRY from the history, once confirmed."
  (interactive (list (devtools-sql-history--entry)))
  (unless (y-or-n-p (format "Delete the entry of %s, %s? "
                            (devtools-sql-history--datasource entry)
                            (truncate-string-to-width
                             (devtools-sql-history--one-line (plist-get entry :sql)) 50 nil nil "…")))
    (user-error "Not deleted"))
  (devtools-sql-history--rewrite (lambda (entries) (delete entry entries)))
  (devtools-sql-history--refresh-buffers)
  (message "Entry deleted"))

(defconst devtools-sql-history--entry-buffer "*SQL History Entry*"
  "Name of the buffer showing a whole history entry.")

(defvar-local devtools-sql-history--shown nil
  "The history entry this buffer shows.")

(defun devtools-sql-history--insert-entry (entry)
  "Insert the whole of ENTRY: where and how it ran, and its query."
  (let ((export (plist-get entry :export))
        (field (lambda (label value)
                 (when value
                   (insert (propertize (format "%-12s" label) 'font-lock-face 'bold)
                           value "\n")))))
    (funcall field "Time" (format-time-string "%Y-%m-%d %H:%M:%S" (plist-get entry :time)))
    (funcall field "Datasource" (devtools-sql-history--datasource entry))
    (funcall field "Description" (plist-get entry :description))
    (funcall field "File" (when-let* ((file (plist-get entry :file)))
                            (format "%s:%s" (abbreviate-file-name file) (plist-get entry :line))))
    (funcall field "Ran on" (pcase (plist-get entry :target)
                              ('session "the file's session")
                              ('pool "the pool")
                              (_ "nothing ran: rows of the result buffer")))
    (funcall field "Elapsed" (when-let* ((elapsed (plist-get entry :elapsed)))
                               (format "%.2fs" elapsed)))
    (funcall field "Timeout" (when-let* ((timeout (plist-get entry :timeout)))
                               (devtools-sql-format-timeout timeout)))
    (funcall field "Rows" (when-let* ((rows (plist-get entry :rows))) (number-to-string rows)))
    (funcall field "Statements" (when-let* ((commands (plist-get entry :commands)))
                                  (string-join commands ", ")))
    (funcall field "Error" (when-let* ((error (plist-get entry :error)))
                             (propertize error 'font-lock-face 'error)))
    (funcall field "Export" (when export
                              (format "%s to %s%s" (plist-get export :format)
                                      (abbreviate-file-name (plist-get export :file))
                                      (if-let* ((table (plist-get export :table)))
                                          (format " (INSERT INTO %s)" table)
                                        ""))))
    (insert "\n" (devtools-sql-result--fontify-sql (plist-get entry :sql)) "\n")))

(defun devtools-sql-history--show-entry (entry)
  "Show the whole of ENTRY in the entry buffer, and return the buffer."
  (with-current-buffer (get-buffer-create devtools-sql-history--entry-buffer)
    (unless (derived-mode-p 'devtools-sql-history-entry-mode)
      (devtools-sql-history-entry-mode))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (devtools-sql-history--insert-entry entry))
    (setq devtools-sql-history--shown entry)
    (goto-char (point-min))
    (dolist (window (get-buffer-window-list nil nil t))
      (set-window-point window (point-min)))
    (current-buffer)))

(defun devtools-sql-history-view (entry)
  "Show the whole of ENTRY: where and how it ran, and its query.
In the buffer that shows it, \\<devtools-sql-history-entry-mode-map>\\[devtools-sql-history-entry-next] and \\[devtools-sql-history-entry-previous] show the
next and previous entries, and \\[devtools-sql-history-entry-visit] goes to the query."
  (interactive (list (devtools-sql-history--entry)))
  (pop-to-buffer (devtools-sql-history--show-entry entry)))

;;; Moving between entries

(defun devtools-sql-history--list-buffer ()
  "Return the history list buffer, made if needed."
  (or (get-buffer "*SQL History*")
      (with-current-buffer (get-buffer-create "*SQL History*")
        (devtools-sql-history-mode)
        (devtools-sql-history--refresh)
        (tabulated-list-print)
        (current-buffer))))

(defun devtools-sql-history--goto-entry (entry)
  "Move to the line of ENTRY in this history list; nil if it is not listed."
  (goto-char (point-min))
  (while (and (not (eobp)) (not (equal (tabulated-list-get-id) entry)))
    (forward-line 1))
  (not (eobp)))

(defun devtools-sql-history-entry-next (&optional count)
  "Show the entry COUNT lines below this one in the history list.
The list moves there too; its filters apply."
  (interactive "p")
  (let ((entry devtools-sql-history--shown)
        next)
    (with-current-buffer (devtools-sql-history--list-buffer)
      (unless (devtools-sql-history--goto-entry entry)
        (user-error "This entry is no longer listed"))
      (setq next (and (zerop (forward-line (or count 1))) (tabulated-list-get-id)))
      (unless next
        (devtools-sql-history--goto-entry entry)
        (user-error "No %s entries" (if (< (or count 1) 0) "newer" "older")))
      (dolist (window (get-buffer-window-list nil nil t))
        (set-window-point window (point))))
    (devtools-sql-history--show-entry next)))

(defun devtools-sql-history-entry-previous (&optional count)
  "Show the entry COUNT lines above this one in the history list."
  (interactive "p")
  (devtools-sql-history-entry-next (- (or count 1))))

(defun devtools-sql-history-entry-visit ()
  "Go to the query of the entry shown, in its file."
  (interactive)
  (devtools-sql-history-visit devtools-sql-history--shown))

(defun devtools-sql-history-next-line (&optional count)
  "Move down COUNT entries; if an entry is shown, show the one there.
That is when the buffer of `devtools-sql-history-view' is visible."
  (interactive "p")
  (let ((start (point)))
    (unless (and (zerop (forward-line (or count 1))) (tabulated-list-get-id))
      (goto-char start)
      (user-error "No %s entries" (if (< (or count 1) 0) "newer" "older"))))
  (when-let* ((buffer (get-buffer devtools-sql-history--entry-buffer))
              ((get-buffer-window buffer 'visible)))
    (devtools-sql-history--show-entry (tabulated-list-get-id))))

(defun devtools-sql-history-previous-line (&optional count)
  "Move up COUNT entries; if an entry is shown, show the one there."
  (interactive "p")
  (devtools-sql-history-next-line (- (or count 1))))

(defvar-keymap devtools-sql-history-entry-mode-map
  :parent special-mode-map
  "RET" #'devtools-sql-history-entry-visit
  "n" #'devtools-sql-history-entry-next
  "p" #'devtools-sql-history-entry-previous
  "M-n" #'devtools-sql-history-entry-next
  "M-p" #'devtools-sql-history-entry-previous)

(define-derived-mode devtools-sql-history-entry-mode special-mode "SQL History Entry"
  "A whole entry of the SQL history.
\\{devtools-sql-history-entry-mode-map}"
  (setq header-line-format
        (substitute-command-keys
         "\\<devtools-sql-history-entry-mode-map>\\[devtools-sql-history-entry-visit]: go to the query   \\[devtools-sql-history-entry-next]/\\[devtools-sql-history-entry-previous]: older/newer entry   \\[quit-window]: close")))

;;; Filters

(defun devtools-sql-history-filter-text (text)
  "Show the entries whose query, datasource or exported file has TEXT.
Empty TEXT removes this filter."
  (interactive (list (read-string "Entries with text (empty for all): "
                                  (plist-get devtools-sql-history--filters :text))))
  (devtools-sql-history--set-filter :text (unless (string-blank-p text) text)))

(defun devtools-sql-history-filter-environment (environment)
  "Show the entries of ENVIRONMENT, a profile name, or all if empty."
  (interactive
   (list (completing-read "Environment (empty for all): "
                          (mapcar #'devtools-profile-candidate
                                  (delete-dups (mapcar (lambda (entry) (plist-get entry :profile))
                                                       devtools-sql-history--entries)))
                          nil t)))
  (devtools-sql-history--set-filter :profile (unless (string-empty-p environment)
                                               (intern environment))))

(defun devtools-sql-history-filter-exports ()
  "Show only exports, or every entry again."
  (interactive)
  (devtools-sql-history--set-filter :exports
                                    (not (plist-get devtools-sql-history--filters :exports))))

(defun devtools-sql-history-clear-filters ()
  "Show every entry."
  (interactive)
  (setq devtools-sql-history--filters nil)
  (devtools-sql-history--refresh)
  (tabulated-list-print))

;;; Menu and mode

(transient-define-prefix devtools-sql-history-dispatch ()
  "Show the commands of the SQL history."
  [["Entry"
    ("n" "Next (older)" devtools-sql-history-next-line :transient t)
    ("p" "Previous (newer)" devtools-sql-history-previous-line :transient t)
    ("RET" "Go to the query in its file" devtools-sql-history-visit)
    ("v" "Show the whole entry" devtools-sql-history-view)
    ("r" "Run again" devtools-sql-history-run)
    ("w" "Copy the query" devtools-sql-history-copy)
    ("k" "Delete" devtools-sql-history-delete)]
   ["Export"
    ("o" "Open the file" devtools-sql-history-open-export)
    ("e" "Export again" devtools-sql-history-export-again)]
   ["Filter"
    ("s" "Text" devtools-sql-history-filter-text)
    ("E" "Environment" devtools-sql-history-filter-environment)
    ("x" "Exports only" devtools-sql-history-filter-exports)
    ("c" "Clear" devtools-sql-history-clear-filters)]
   ["History"
    ("g" "Refresh" revert-buffer)
    ("D" "Delete all" devtools-sql-history-clear)
    ("q" "Close window" quit-window)]])

(defvar-keymap devtools-sql-history-mode-map
  :parent tabulated-list-mode-map
  "n" #'devtools-sql-history-next-line
  "p" #'devtools-sql-history-previous-line
  "RET" #'devtools-sql-history-visit
  "v" #'devtools-sql-history-view
  "r" #'devtools-sql-history-run
  "w" #'devtools-sql-history-copy
  "k" #'devtools-sql-history-delete
  "o" #'devtools-sql-history-open-export
  "e" #'devtools-sql-history-export-again
  "s" #'devtools-sql-history-filter-text
  "E" #'devtools-sql-history-filter-environment
  "x" #'devtools-sql-history-filter-exports
  "c" #'devtools-sql-history-clear-filters
  "D" #'devtools-sql-history-clear
  "?" #'devtools-sql-history-dispatch)

(define-derived-mode devtools-sql-history-mode tabulated-list-mode "SQL History"
  "List of the queries run and exports made, newest first.
\\{devtools-sql-history-mode-map}"
  (setq tabulated-list-format [("Time" 16 t)
                               ("Datasource" 22 t)
                               ("Rows" 7 nil :right-align t)
                               ("Secs" 6 nil :right-align t)
                               ("Result" 12 t)
                               ("Description" 28 t)
                               ("Query" 0 nil)]
        tabulated-list-padding 1
        truncate-lines t)
  (add-hook 'tabulated-list-revert-hook #'devtools-sql-history--refresh nil t)
  (tabulated-list-init-header))

(provide 'devtools-sql-history)
;;; devtools-sql-history.el ends here
