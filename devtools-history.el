;;; devtools-history.el --- Queries and HTTP requests in one history  -*- lexical-binding: t; -*-

;;; Commentary:

;; M-x devtools-history (C-c d H) lists the history of queries and exports
;; (devtools-sql-history.el) and that of HTTP requests
;; (devtools-http-history.el) together, newest first, in
;; *Devtools History*.  Each history keeps its own file; this list reads
;; both and merges them by time, its Kind column saying which is which.
;;
;; The keys are those of the two lists, each acting on the entry at
;; point as that entry's own history does:
;;
;;   n/p  next/previous entry, shown if v shows one
;;   RET  go to the query or request in its file   v  show the whole entry
;;   r    run the query or send the request again  w  copy it
;;   o    open the exported file   e  export again (exports of queries only)
;;   s    filter by text   E  by environment   x  exports only
;;   c    clear the filters                    k  delete the entry
;;   D    delete both histories   g  refresh   ?  menu with all of the above
;;
;; In the buffer v opens, RET goes to the query or request in its file,
;; and n/p (or M-n/M-p) show the next/previous entry of this list,
;; whatever its kind, moving the list along.

;;; Code:

(require 'cl-lib)
(require 'tabulated-list)
(require 'transient)
(require 'devtools-sql-history)
(require 'devtools-http-history)

(defun devtools-history--kind (entry)
  "Return the kind of ENTRY: `sql' for a query or an export, `http' for a request."
  (if (stringp (plist-get entry :sql)) 'sql 'http))

(defun devtools-history--call (entry sql http)
  "Call SQL or HTTP with ENTRY, as ENTRY is of the SQL or HTTP history."
  (funcall (if (eq (devtools-history--kind entry) 'sql) sql http) entry))

(defun devtools-history--entries ()
  "Return the entries of both histories, newest first."
  (devtools-sql-history--load)
  (devtools-http-history--load)
  (sort (append devtools-sql-history--entries devtools-http-history--entries nil)
        (lambda (a b) (> (or (plist-get a :time) 0) (or (plist-get b :time) 0)))))

(defun devtools-history--row (entry)
  "Return the tabulated list row of ENTRY."
  (let ((sql (eq (devtools-history--kind entry) 'sql))
        (elapsed (plist-get entry :elapsed)))
    (list entry
          (vector (format-time-string "%Y-%m-%d %H:%M" (plist-get entry :time))
                  (if sql "SQL" "HTTP")
                  (propertize (if sql
                                  (devtools-sql-history--datasource entry)
                                (devtools-http-history--api-label entry))
                              'face (devtools-profile-face (plist-get entry :profile)))
                  (if elapsed (format "%.2f" elapsed) "")
                  (if sql (devtools-sql-history--result entry) (devtools-http-history--result entry))
                  (or (plist-get entry :description) "")
                  (if sql
                      (devtools-sql-history--query-line entry)
                    (devtools-http-history--request-line entry))))))

;;; The buffer

(defvar-local devtools-history--filters nil
  "Filters of the history buffer: plist (:text :profile :exports).")

(defun devtools-history--match-p (entry)
  "Return non-nil if ENTRY passes this buffer's filters."
  (let ((text (plist-get devtools-history--filters :text))
        (profile (plist-get devtools-history--filters :profile)))
    (and (or (null text)
             (if (eq (devtools-history--kind entry) 'sql)
                 (devtools-sql-history--has-text-p entry text)
               (devtools-http-history--has-text-p entry text)))
         (or (null profile) (eq profile (plist-get entry :profile)))
         (or (not (plist-get devtools-history--filters :exports))
             (plist-get entry :export)))))

(defun devtools-history--filters-text ()
  "Describe this buffer's filters, for the mode line."
  (let ((filters devtools-history--filters))
    (string-join
     (delq nil (list (when-let* ((text (plist-get filters :text))) (format "text \"%s\"" text))
                     (when-let* ((profile (plist-get filters :profile))) (format "%s" profile))
                     (when (plist-get filters :exports) "exports")))
     ", ")))

(defun devtools-history--refresh ()
  "Fill this history buffer's list from both histories and its filters."
  (setq tabulated-list-entries
        (mapcar #'devtools-history--row
                (seq-filter #'devtools-history--match-p (devtools-history--entries))))
  (let ((filters (devtools-history--filters-text)))
    (setq mode-line-process (unless (string-empty-p filters) (concat " [" filters "]")))))

(defun devtools-history--set-filter (key value)
  "Set the filter KEY to VALUE and show the entries that pass."
  (setq devtools-history--filters (plist-put devtools-history--filters key value))
  (devtools-history--refresh)
  (tabulated-list-print))

(defun devtools-history--entry ()
  "Return the entry at point."
  (or (tabulated-list-get-id) (user-error "No history entry here")))

;;;###autoload
(defun devtools-history ()
  "List the queries run, the exports made and the HTTP requests sent, newest first."
  (interactive)
  (let ((buffer (get-buffer-create "*Devtools History*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'devtools-history-mode)
        (devtools-history-mode))
      (devtools-history--refresh)
      (tabulated-list-print t))
    (pop-to-buffer-same-window buffer)))

;;; Commands on an entry

(defun devtools-history-visit (entry)
  "Go to the query or request of ENTRY in its file.
See `devtools-sql-history-visit' and `devtools-http-history-visit'."
  (interactive (list (devtools-history--entry)))
  (devtools-history--call entry #'devtools-sql-history-visit #'devtools-http-history-visit))

(defun devtools-history-run (entry)
  "Run the query of ENTRY again, or send its request again.
See `devtools-sql-history-run' and `devtools-http-history-send'."
  (interactive (list (devtools-history--entry)))
  (devtools-history--call entry #'devtools-sql-history-run #'devtools-http-history-send))

(defun devtools-history-copy (entry)
  "Copy the query or request of ENTRY.
See `devtools-sql-history-copy' and `devtools-http-history-copy'."
  (interactive (list (devtools-history--entry)))
  (devtools-history--call entry #'devtools-sql-history-copy #'devtools-http-history-copy))

(defun devtools-history-delete (entry)
  "Delete ENTRY from its history, once confirmed."
  (interactive (list (devtools-history--entry)))
  (devtools-history--call entry #'devtools-sql-history-delete #'devtools-http-history-delete))

(defun devtools-history--export (entry)
  "Return ENTRY if it is of the SQL history; signal a `user-error' if not."
  (unless (eq (devtools-history--kind entry) 'sql)
    (user-error "This entry is an HTTP request, not an export"))
  entry)

(defun devtools-history-open-export (entry)
  "Open the file ENTRY, an export of a query, exported to."
  (interactive (list (devtools-history--entry)))
  (devtools-sql-history-open-export (devtools-history--export entry)))

(defun devtools-history-export-again (entry)
  "Export ENTRY's query again, see `devtools-sql-history-export-again'."
  (interactive (list (devtools-history--entry)))
  (devtools-sql-history-export-again (devtools-history--export entry)))

(defun devtools-history-clear ()
  "Delete both histories, of queries and exports and of HTTP requests."
  (interactive)
  (when (yes-or-no-p "Delete the whole history of queries, exports and HTTP requests? ")
    (devtools-sql-history--delete-all)
    (devtools-http-history--delete-all)
    (message "History deleted")))

(defconst devtools-history--entry-buffer "*Devtools History Entry*"
  "Name of the buffer showing a whole entry of `devtools-history'.")

(defvar-local devtools-history--shown nil
  "The history entry this buffer shows.")

(defun devtools-history--show-entry (entry)
  "Show the whole of ENTRY in the entry buffer, and return the buffer."
  (with-current-buffer (get-buffer-create devtools-history--entry-buffer)
    (unless (derived-mode-p 'devtools-history-entry-mode)
      (devtools-history-entry-mode))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (devtools-history--call entry #'devtools-sql-history--insert-entry
                              #'devtools-http-history--insert-entry))
    (setq devtools-history--shown entry)
    (goto-char (point-min))
    (dolist (window (get-buffer-window-list nil nil t))
      (set-window-point window (point-min)))
    (current-buffer)))

(defun devtools-history-view (entry)
  "Show the whole of ENTRY, and its query or request.
In the buffer that shows it, \\<devtools-history-entry-mode-map>\\[devtools-history-entry-next] and \\[devtools-history-entry-previous] show the
next and previous entries, and \\[devtools-history-entry-visit] goes to the query or request."
  (interactive (list (devtools-history--entry)))
  (pop-to-buffer (devtools-history--show-entry entry)))

;;; Moving between entries

(defun devtools-history--list-buffer ()
  "Return the history list buffer, made if needed."
  (or (get-buffer "*Devtools History*")
      (with-current-buffer (get-buffer-create "*Devtools History*")
        (devtools-history-mode)
        (devtools-history--refresh)
        (tabulated-list-print)
        (current-buffer))))

(defun devtools-history--goto-entry (entry)
  "Move to the line of ENTRY in this history list; nil if it is not listed."
  (goto-char (point-min))
  (while (and (not (eobp)) (not (equal (tabulated-list-get-id) entry)))
    (forward-line 1))
  (not (eobp)))

(defun devtools-history-entry-next (&optional count)
  "Show the entry COUNT lines below this one in the history list.
The list moves there too; its filters apply."
  (interactive "p")
  (let ((entry devtools-history--shown)
        next)
    (with-current-buffer (devtools-history--list-buffer)
      (unless (devtools-history--goto-entry entry)
        (user-error "This entry is no longer listed"))
      (setq next (and (zerop (forward-line (or count 1))) (tabulated-list-get-id)))
      (unless next
        (devtools-history--goto-entry entry)
        (user-error "No %s entries" (if (< (or count 1) 0) "newer" "older")))
      (dolist (window (get-buffer-window-list nil nil t))
        (set-window-point window (point))))
    (devtools-history--show-entry next)))

(defun devtools-history-entry-previous (&optional count)
  "Show the entry COUNT lines above this one in the history list."
  (interactive "p")
  (devtools-history-entry-next (- (or count 1))))

(defun devtools-history-entry-visit ()
  "Go to the query or request of the entry shown, in its file."
  (interactive)
  (devtools-history-visit devtools-history--shown))

(defun devtools-history-next-line (&optional count)
  "Move down COUNT entries; if an entry is shown, show the one there.
That is when the buffer of `devtools-history-view' is visible."
  (interactive "p")
  (let ((start (point)))
    (unless (and (zerop (forward-line (or count 1))) (tabulated-list-get-id))
      (goto-char start)
      (user-error "No %s entries" (if (< (or count 1) 0) "newer" "older"))))
  (when-let* ((buffer (get-buffer devtools-history--entry-buffer))
              ((get-buffer-window buffer 'visible)))
    (devtools-history--show-entry (tabulated-list-get-id))))

(defun devtools-history-previous-line (&optional count)
  "Move up COUNT entries; if an entry is shown, show the one there."
  (interactive "p")
  (devtools-history-next-line (- (or count 1))))

(defvar-keymap devtools-history-entry-mode-map
  :parent special-mode-map
  "RET" #'devtools-history-entry-visit
  "n" #'devtools-history-entry-next
  "p" #'devtools-history-entry-previous
  "M-n" #'devtools-history-entry-next
  "M-p" #'devtools-history-entry-previous)

(define-derived-mode devtools-history-entry-mode special-mode "Devtools History Entry"
  "A whole entry of the history of queries and HTTP requests.
\\{devtools-history-entry-mode-map}"
  (setq header-line-format
        (substitute-command-keys
         "\\<devtools-history-entry-mode-map>\\[devtools-history-entry-visit]: go to it in its file   \\[devtools-history-entry-next]/\\[devtools-history-entry-previous]: older/newer entry   \\[quit-window]: close")))

;;; Filters

(defun devtools-history-filter-text (text)
  "Show the entries with TEXT, in their query or request, file or source.
See `devtools-sql-history-filter-text' and
`devtools-http-history-filter-text'.  Empty TEXT removes this filter."
  (interactive (list (read-string "Entries with text (empty for all): "
                                  (plist-get devtools-history--filters :text))))
  (devtools-history--set-filter :text (unless (string-blank-p text) text)))

(defun devtools-history-filter-environment (environment)
  "Show the entries of ENVIRONMENT, a profile name, or all if empty."
  (interactive
   (list (completing-read "Environment (empty for all): "
                          (mapcar #'devtools-profile-candidate
                                  (delete-dups (mapcar (lambda (entry) (plist-get entry :profile))
                                                       (devtools-history--entries))))
                          nil t)))
  (devtools-history--set-filter :profile (unless (string-empty-p environment)
                                           (intern environment))))

(defun devtools-history-filter-exports ()
  "Show only exports of queries, or every entry again."
  (interactive)
  (devtools-history--set-filter :exports (not (plist-get devtools-history--filters :exports))))

(defun devtools-history-clear-filters ()
  "Show every entry."
  (interactive)
  (setq devtools-history--filters nil)
  (devtools-history--refresh)
  (tabulated-list-print))

;;; Menu and mode

(defun devtools-history--no-entry-p ()
  "Return non-nil if there is no entry at point to act on."
  (null (tabulated-list-get-id)))

(defun devtools-history--no-file-p ()
  "Return non-nil if the entry at point did not come from a file, or there is none."
  (null (plist-get (tabulated-list-get-id) :file)))

(defun devtools-history--not-export-p ()
  "Return non-nil unless the entry at point is an export of a query."
  (null (plist-get (tabulated-list-get-id) :export)))

(defun devtools-history--no-filters-p ()
  "Return non-nil if this history buffer has no filters to clear."
  (null (delq nil (cl-loop for (_ value) on devtools-history--filters by #'cddr
                           collect value))))

(defun devtools-history--empty-p ()
  "Return non-nil if both histories have no entries."
  (null (devtools-history--entries)))

(transient-define-prefix devtools-history-dispatch ()
  "Show the commands of the history of queries and HTTP requests.
Those that would not work now are faded and do nothing."
  [["Entry"
    ("n" "Next (older)" devtools-history-next-line :transient t)
    ("p" "Previous (newer)" devtools-history-previous-line :transient t)
    ("RET" "Go to it in its file" devtools-history-visit
     :inapt-if devtools-history--no-file-p)
    ("v" "Show the whole entry" devtools-history-view
     :inapt-if devtools-history--no-entry-p)
    ("r" "Run or send again" devtools-history-run
     :inapt-if devtools-history--no-entry-p)
    ("w" "Copy the query or request" devtools-history-copy
     :inapt-if devtools-history--no-entry-p)
    ("k" "Delete" devtools-history-delete
     :inapt-if devtools-history--no-entry-p)]
   ["Export (queries)"
    ("o" "Open the file" devtools-history-open-export
     :inapt-if devtools-history--not-export-p)
    ("e" "Export again" devtools-history-export-again
     :inapt-if devtools-history--not-export-p)]
   ["Filter"
    ("s" "Text" devtools-history-filter-text)
    ("E" "Environment" devtools-history-filter-environment)
    ("x" "Exports only" devtools-history-filter-exports)
    ("c" "Clear" devtools-history-clear-filters
     :inapt-if devtools-history--no-filters-p)]
   ["History"
    ("g" "Refresh" revert-buffer)
    ("D" "Delete all" devtools-history-clear
     :inapt-if devtools-history--empty-p)
    ("q" "Close window" quit-window)]])

(defvar-keymap devtools-history-mode-map
  :parent tabulated-list-mode-map
  "n" #'devtools-history-next-line
  "p" #'devtools-history-previous-line
  "RET" #'devtools-history-visit
  "v" #'devtools-history-view
  "r" #'devtools-history-run
  "w" #'devtools-history-copy
  "k" #'devtools-history-delete
  "o" #'devtools-history-open-export
  "e" #'devtools-history-export-again
  "s" #'devtools-history-filter-text
  "E" #'devtools-history-filter-environment
  "x" #'devtools-history-filter-exports
  "c" #'devtools-history-clear-filters
  "D" #'devtools-history-clear
  "?" #'devtools-history-dispatch)

(define-derived-mode devtools-history-mode tabulated-list-mode "Devtools History"
  "List of the queries run, exports made and HTTP requests sent, newest first.
\\{devtools-history-mode-map}"
  (setq tabulated-list-format [("Time" 16 t)
                               ("Kind" 4 t)
                               ("Source" 22 t)
                               ("Secs" 6 nil :right-align t)
                               ("Result" 12 t)
                               ("Description" 28 t)
                               ("Query or request" 0 nil)]
        tabulated-list-padding 1
        truncate-lines t)
  (add-hook 'tabulated-list-revert-hook #'devtools-history--refresh nil t)
  (tabulated-list-init-header))

(provide 'devtools-history)
;;; devtools-history.el ends here
