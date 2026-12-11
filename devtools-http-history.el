;;; devtools-http-history.el --- History of HTTP requests  -*- lexical-binding: t; -*-

;;; Commentary:

;; With `devtools-mode' on, every request sent (C-c C-c, C-c C-t, g in
;; a response buffer, r here) is recorded in `devtools-http-history-file'
;; when it ends, answered or failed, which keeps the newest
;; `devtools-http-history-size' entries.  A request sent once more by
;; #@@ resend is an entry of its own, saying so.  A request whose
;; function calls fail is not sent, so not recorded.
;;
;; An entry keeps the request's template (see
;; `devtools-http-request-template'): its parameters replaced, its
;; {{(FN ARG ...)}} calls as written, its own headers only.  So nothing
;; a function returned is kept, nor the Authorization the API's :auth
;; adds; its URL is the template's, joined to the base URL as written.
;; The file still holds the requests as written, so it is readable by
;; you only.
;;
;; M-x devtools-http-history (C-c d h h) lists them, newest first:
;;
;;   n/p  next/previous entry, shown if v shows one
;;   RET  go to the request in its file   v  show the whole entry
;;   r    send the request again          w  copy the request
;;   s    filter by text   E  by environment   c  clear the filters
;;   k    delete the entry                     D  delete them all
;;   g    refresh          ?  menu with all of the above
;;
;; r sends the template again to the API of that name, as the
;; environment defines it now: its calls are made anew, and :auth adds
;; its Authorization again.  w copies it as a block, ## to #!, with its
;; settings: in a request file of the API, it sends the same request.
;;
;; In the buffer v opens, RET goes to the request in its file, and n/p
;; (or M-n/M-p) show the next/previous entry of the list, moving the
;; list along.  devtools-history.el lists queries and requests together.

;;; Code:

(require 'cl-lib)
(require 'tabulated-list)
(require 'transient)
(require 'pulse)
(require 'devtools-http)

(defcustom devtools-http-history-file (locate-user-emacs-file "devtools/http-history.eld")
  "File the history of HTTP requests is saved in."
  :type 'file
  :group 'devtools)

(defcustom devtools-http-history-size 1000
  "Number of entries the HTTP history keeps; 0 records nothing."
  :type 'natnum
  :group 'devtools)

(defvar devtools-http-history--entries nil
  "The HTTP history, newest first, once loaded.")

(defvar devtools-http-history--loaded nil
  "Non-nil once the HTTP history file has been read.")

(defvar devtools-http-history--file-count 0
  "Number of entries in the HTTP history file, as this Emacs wrote them.")

(defconst devtools-http-history--state-version 1
  "Version of the shape of the entries of `devtools-http-history--entries'.
Increase it when they change shape: `devtools-reload' then says to
restart Emacs rather than keep entries of the old shape.")

;;; The file

(defun devtools-http-history--entry-p (entry)
  "Return non-nil if ENTRY, read from the file, is an HTTP history entry."
  (and (consp entry)
       (stringp (plist-get entry :method))
       (stringp (plist-get entry :url))
       (consp (plist-get entry :template))))

(defun devtools-http-history--read-file ()
  "Return the entries of the HTTP history file, newest first.
Each entry is a line; one that cannot be read, such as a line cut off
by a crash, is skipped."
  (when (file-exists-p devtools-http-history-file)
    (with-temp-buffer
      (insert-file-contents devtools-http-history-file)
      (let (entries)
        (dolist (line (split-string (buffer-string) "\n" t "[ \t]+"))
          (let ((entry (condition-case nil
                           (let ((read (read-from-string line)))
                             ;; Something after it means the line is damaged.
                             (and (string-blank-p (substring line (cdr read))) (car read)))
                         (error nil))))
            (when (devtools-http-history--entry-p entry)
              (push entry entries))))
        entries))))

(defun devtools-http-history--file-ends-line-p ()
  "Return non-nil if the HTTP history file is empty or ends with a newline."
  (or (not (file-exists-p devtools-http-history-file))
      (let ((size (file-attribute-size (file-attributes devtools-http-history-file))))
        (or (zerop size)
            (with-temp-buffer
              (set-buffer-multibyte nil)
              (insert-file-contents-literally devtools-http-history-file nil (1- size) size)
              (eq (char-after (point-min)) ?\n))))))

(defun devtools-http-history--line (entry)
  "Return ENTRY printed on one line."
  (let ((print-escape-newlines t)
        (print-length nil)
        (print-level nil))
    (concat (prin1-to-string entry) "\n")))

(defun devtools-http-history--write-file (entries)
  "Replace the HTTP history file with ENTRIES, given newest first."
  (make-directory (file-name-directory devtools-http-history-file) t)
  (with-file-modes #o600
    (let ((coding-system-for-write 'utf-8-unix))
      (with-temp-file devtools-http-history-file
        (dolist (entry (reverse entries))
          (insert (devtools-http-history--line entry))))))
  (setq devtools-http-history--file-count (length entries)))

(defun devtools-http-history--load ()
  "Read the HTTP history file, once."
  (unless devtools-http-history--loaded
    (let ((entries (devtools-http-history--read-file)))
      (setq devtools-http-history--entries (seq-take entries devtools-http-history-size)
            devtools-http-history--file-count (length entries)
            devtools-http-history--loaded t))))

(defun devtools-http-history--rewrite (&optional change)
  "Rewrite the HTTP history file with its newest entries, after CHANGE.
The file is read again first, for what another Emacs added; CHANGE is
called with its entries and returns them changed."
  (let ((entries (devtools-http-history--read-file)))
    (setq devtools-http-history--entries
          (seq-take (if change (funcall change entries) entries) devtools-http-history-size))
    (devtools-http-history--write-file devtools-http-history--entries)))

(defun devtools-http-history-add (entry)
  "Add ENTRY, a plist from `devtools-http-send-entry', to the HTTP history.
It is appended to the file, which is trimmed to the newest
`devtools-http-history-size' entries now and then."
  (when (> devtools-http-history-size 0)
    (devtools-http-history--load)
    (push entry devtools-http-history--entries)
    (make-directory (file-name-directory devtools-http-history-file) t)
    (with-file-modes #o600
      (let ((coding-system-for-write 'utf-8-unix))
        (write-region (concat (unless (devtools-http-history--file-ends-line-p) "\n")
                              (devtools-http-history--line entry))
                      nil devtools-http-history-file 'append 'silent)))
    (setq devtools-http-history--file-count (1+ devtools-http-history--file-count))
    ;; Some slack, so not every request rewrites the file.
    (if (> devtools-http-history--file-count
           (+ devtools-http-history-size (max 10 (/ devtools-http-history-size 10))))
        (devtools-http-history--rewrite)
      (when (length> devtools-http-history--entries devtools-http-history-size)
        (setq devtools-http-history--entries
              (seq-take devtools-http-history--entries devtools-http-history-size))))
    (devtools-http-history--refresh-buffers)))

(defun devtools-http-history--delete-all ()
  "Delete the whole HTTP history, and its file."
  (when (file-exists-p devtools-http-history-file)
    (delete-file devtools-http-history-file))
  (setq devtools-http-history--entries nil
        devtools-http-history--file-count 0
        devtools-http-history--loaded t)
  (devtools-http-history--refresh-buffers))

(defun devtools-http-history-clear ()
  "Delete the whole history of requests, and its file."
  (interactive)
  (when (yes-or-no-p "Delete the whole history of requests? ")
    (devtools-http-history--delete-all)
    (message "History deleted")))

;;; Entries

(defun devtools-http-history--api-label (entry)
  "Return \"PROFILE/API[/NAME]\" for ENTRY."
  (format "%s/%s%s" (plist-get entry :profile) (plist-get entry :api)
          (if-let* ((name (plist-get entry :name))) (concat "/" name) "")))

(defun devtools-http-history--request-line (entry)
  "Return ENTRY's method and URL, for the list."
  (concat (plist-get entry :method) " " (plist-get entry :url)))

(defun devtools-http-history--result (entry)
  "Return the outcome of ENTRY, short, for the list: its status or error."
  (if-let* ((status (plist-get entry :status)))
      (propertize (number-to-string status) 'face (devtools-http-response--status-face status))
    (propertize "error" 'face 'error)))

(defun devtools-http-history--row (entry)
  "Return the tabulated list row of ENTRY."
  (let ((size (plist-get entry :size))
        (elapsed (plist-get entry :elapsed)))
    (list entry
          (vector (format-time-string "%Y-%m-%d %H:%M" (plist-get entry :time))
                  (propertize (devtools-http-history--api-label entry)
                              'face (devtools-profile-face (plist-get entry :profile)))
                  (if size (devtools-http-response--size-text size) "")
                  (if elapsed (format "%.2f" elapsed) "")
                  (devtools-http-history--result entry)
                  (or (plist-get entry :description) "")
                  (devtools-http-history--request-line entry)))))

(defun devtools-http-history-request-text (entry)
  "Return ENTRY's request as a block, from a ## line to a #! line.
That is its template: its #@@ settings, a timeout typed for it as one,
its request line with the URL as written, its own headers and its body,
parameters replaced and function calls as written.  In a request file
of its API, it sends the same request."
  (let* ((template (plist-get entry :template))
         (typed (plist-get template :typed-timeout))
         (settings (append (seq-remove (pcase-lambda (`(,name . ,_))
                                         (and typed (string-equal-ignore-case name "timeout")))
                                       (plist-get template :settings))
                           (and typed `(("timeout" . ,(devtools-sql-format-timeout
                                                       (and (> typed 0) typed))))))))
    (concat "##" (if-let* ((description (plist-get entry :description)))
                     (concat " " description)
                   "")
            "\n"
            (mapconcat (pcase-lambda (`(,name . ,value)) (format "#@@ %s = %s\n" name value))
                       settings "")
            (plist-get template :method) " " (plist-get template :url) "\n"
            (mapconcat (pcase-lambda (`(,name . ,value)) (format "%s: %s\n" name value))
                       (plist-get template :headers) "")
            (if-let* ((body (plist-get template :body))) (concat "\n" body "\n") "")
            "#!\n")))

(defun devtools-http-history--has-text-p (entry text)
  "Return non-nil if ENTRY's request, description, block, URL or API has TEXT.
Case does not matter."
  (let ((text (downcase text)))
    (seq-some (lambda (haystack) (and haystack (string-search text (downcase haystack))))
              (list (devtools-http-history-request-text entry)
                    (plist-get entry :description)
                    (plist-get entry :text)
                    (plist-get entry :url)
                    (devtools-http-history--api-label entry)))))

;;; The buffer

(defvar-local devtools-http-history--filters nil
  "Filters of the HTTP history buffer: plist (:text :profile).")

(defun devtools-http-history--match-p (entry)
  "Return non-nil if ENTRY passes this buffer's filters."
  (let ((text (plist-get devtools-http-history--filters :text))
        (profile (plist-get devtools-http-history--filters :profile)))
    (and (or (null text) (devtools-http-history--has-text-p entry text))
         (or (null profile) (eq profile (plist-get entry :profile))))))

(defun devtools-http-history--filters-text ()
  "Describe this buffer's filters, for the mode line."
  (let ((filters devtools-http-history--filters))
    (string-join
     (delq nil (list (when-let* ((text (plist-get filters :text))) (format "text \"%s\"" text))
                     (when-let* ((profile (plist-get filters :profile))) (format "%s" profile))))
     ", ")))

(defun devtools-http-history--refresh ()
  "Fill this HTTP history buffer's list from the history and its filters."
  (devtools-http-history--load)
  (setq tabulated-list-entries
        (mapcar #'devtools-http-history--row
                (seq-filter #'devtools-http-history--match-p devtools-http-history--entries)))
  (let ((filters (devtools-http-history--filters-text)))
    (setq mode-line-process (unless (string-empty-p filters) (concat " [" filters "]")))))

(defun devtools-http-history--refresh-buffers ()
  "Refresh the history buffers that are open, those listing requests.
That is those of `devtools-http-history' and `devtools-history'."
  (dolist (buffer (buffer-list))
    (when (memq (buffer-local-value 'major-mode buffer)
                '(devtools-http-history-mode devtools-history-mode))
      (with-current-buffer buffer
        (tabulated-list-revert)))))

(defun devtools-http-history--set-filter (key value)
  "Set the filter KEY to VALUE and show the entries that pass."
  (setq devtools-http-history--filters (plist-put devtools-http-history--filters key value))
  (devtools-http-history--refresh)
  (tabulated-list-print))

(defun devtools-http-history--entry ()
  "Return the entry at point."
  (or (tabulated-list-get-id) (user-error "No history entry here")))

;;;###autoload
(defun devtools-http-history ()
  "List the HTTP requests sent, newest first."
  (interactive)
  (let ((buffer (get-buffer-create "*HTTP History*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'devtools-http-history-mode)
        (devtools-http-history-mode))
      (devtools-http-history--refresh)
      (tabulated-list-print t))
    (pop-to-buffer-same-window buffer)))

;;; Commands on an entry

(defun devtools-http-history--api (entry)
  "Return the API of ENTRY, as the profiles define it now."
  (or (seq-find (lambda (api) (equal (plist-get api :name) (plist-get entry :api)))
                (plist-get (cdr (assq (plist-get entry :profile) devtools-profiles)) :http))
      (user-error "%s/%s is no longer in the profiles"
                  (plist-get entry :profile) (plist-get entry :api))))

(defun devtools-http-history--file-buffer (entry)
  "Return a buffer visiting the file of ENTRY's request, or nil.
The buffer already visiting it if there is one, saved or not."
  (when-let* ((file (plist-get entry :file)))
    (or (find-buffer-visiting file)
        (and (file-exists-p file) (find-file-noselect file)))))

(defun devtools-http-history--source (entry api)
  "Return the request file ENTRY's request came from, linked to API.
Nil if it came from no file, or the file is gone."
  (when-let* ((buffer (devtools-http-history--file-buffer entry)))
    (with-current-buffer buffer
      (unless devtools-http-api
        (devtools-http--link-request-buffer api (plist-get entry :profile) (plist-get entry :name)))
      (current-buffer))))

(defun devtools-http-history--location (entry)
  "Return where ENTRY's request is written, to send it again, or nil.
A plist (:file :line :text), without a marker, see
`devtools-http-execute'; nil if it came from no file, or its file is
gone."
  (when-let* ((file (plist-get entry :file)))
    (when (or (find-buffer-visiting file) (file-exists-p file))
      (list :file file :line (plist-get entry :line) :text (plist-get entry :text)))))

(defun devtools-http-history-visit (entry)
  "Go to the request of ENTRY in its file.
Its block is looked for by its text as written; if it changed since,
the line it was on."
  (interactive (list (devtools-http-history--entry)))
  (let ((file (plist-get entry :file)))
    (unless file
      (user-error "This request was not sent from a file"))
    (pop-to-buffer (or (devtools-http-history--file-buffer entry)
                       (user-error "%s no longer exists" file)))
    (goto-char (point-min))
    (if (and (plist-get entry :text) (search-forward (plist-get entry :text) nil t))
        (goto-char (match-beginning 0))
      (forward-line (1- (or (plist-get entry :line) 1)))
      (message "The request changed since; this is the line it was on"))
    (pulse-momentary-highlight-one-line (point))))

(defun devtools-http-history-send (entry)
  "Send the request of ENTRY again, from its file if it came from one.
It is sent as it was, parameters and all, to the API of that name as
its environment defines it now: its function calls are made anew, and
the API's :auth adds its Authorization again.  RET in its response
buffer goes to its block, while its file exists."
  (interactive (list (devtools-http-history--entry)))
  (let* ((api (devtools-http-history--api entry))
         (source (devtools-http-history--source entry api)))
    (devtools-http-execute api (plist-get entry :profile) (plist-get entry :template)
                           source (devtools-http-history--location entry))))

(defun devtools-http-history-copy (entry)
  "Copy the request of ENTRY, as a block, see `devtools-http-history-request-text'."
  (interactive (list (devtools-http-history--entry)))
  (kill-new (devtools-http-history-request-text entry))
  (message "Copied the request"))

(defun devtools-http-history-delete (entry)
  "Delete ENTRY from the HTTP history, once confirmed."
  (interactive (list (devtools-http-history--entry)))
  (unless (y-or-n-p (format "Delete the entry of %s, %s? "
                            (devtools-http-history--api-label entry)
                            (truncate-string-to-width
                             (devtools-http-history--request-line entry) 50 nil nil "…")))
    (user-error "Not deleted"))
  (devtools-http-history--rewrite (lambda (entries) (delete entry entries)))
  (devtools-http-history--refresh-buffers)
  (message "Entry deleted"))

(defconst devtools-http-history--entry-buffer "*HTTP History Entry*"
  "Name of the buffer showing a whole HTTP history entry.")

(defvar-local devtools-http-history--shown nil
  "The HTTP history entry this buffer shows.")

(defun devtools-http-history--insert-entry (entry)
  "Insert the whole of ENTRY: where, when and how it was sent, and its request."
  (let ((field (lambda (label value)
                 (when value
                   (insert (propertize (format "%-12s" label) 'font-lock-face 'bold)
                           value "\n")))))
    (funcall field "Time" (format-time-string "%Y-%m-%d %H:%M:%S" (plist-get entry :time)))
    (funcall field "API" (devtools-http-history--api-label entry))
    (funcall field "Description" (plist-get entry :description))
    (funcall field "File" (when-let* ((file (plist-get entry :file)))
                            (format "%s:%s" (abbreviate-file-name file) (plist-get entry :line))))
    (funcall field "URL" (devtools-http-history--request-line entry))
    (funcall field "Status" (when-let* ((status (plist-get entry :status)))
                              (propertize (number-to-string status)
                                          'font-lock-face (devtools-http-response--status-face status))))
    (funcall field "Resent" (when-let* ((status (plist-get entry :resent)))
                              (format "after %d, its cached values dropped" status)))
    (funcall field "Elapsed" (when-let* ((elapsed (plist-get entry :elapsed)))
                               (format "%.2fs" elapsed)))
    (funcall field "Size" (when-let* ((size (plist-get entry :size)))
                            (devtools-http-response--size-text size)))
    (funcall field "Timeout" (when-let* ((timeout (plist-get entry :timeout)))
                               (devtools-sql-format-timeout timeout)))
    (funcall field "Error" (when-let* ((error (plist-get entry :error)))
                             (propertize error 'font-lock-face 'error)))
    (insert "\n" (devtools-http-response--fontify (devtools-http-history-request-text entry)
                                                  #'devtools-http-mode))))

(defun devtools-http-history--show-entry (entry)
  "Show the whole of ENTRY in the entry buffer, and return the buffer."
  (with-current-buffer (get-buffer-create devtools-http-history--entry-buffer)
    (unless (derived-mode-p 'devtools-http-history-entry-mode)
      (devtools-http-history-entry-mode))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (devtools-http-history--insert-entry entry))
    (setq devtools-http-history--shown entry)
    (goto-char (point-min))
    (dolist (window (get-buffer-window-list nil nil t))
      (set-window-point window (point-min)))
    (current-buffer)))

(defun devtools-http-history-view (entry)
  "Show the whole of ENTRY: where and how it was sent, and its request.
In the buffer that shows it, \\<devtools-http-history-entry-mode-map>\\[devtools-http-history-entry-next] and \\[devtools-http-history-entry-previous] show the
next and previous entries, and \\[devtools-http-history-entry-visit] goes to the request."
  (interactive (list (devtools-http-history--entry)))
  (pop-to-buffer (devtools-http-history--show-entry entry)))

;;; Moving between entries

(defun devtools-http-history--list-buffer ()
  "Return the HTTP history list buffer, made if needed."
  (or (get-buffer "*HTTP History*")
      (with-current-buffer (get-buffer-create "*HTTP History*")
        (devtools-http-history-mode)
        (devtools-http-history--refresh)
        (tabulated-list-print)
        (current-buffer))))

(defun devtools-http-history--goto-entry (entry)
  "Move to the line of ENTRY in this history list; nil if it is not listed."
  (goto-char (point-min))
  (while (and (not (eobp)) (not (equal (tabulated-list-get-id) entry)))
    (forward-line 1))
  (not (eobp)))

(defun devtools-http-history-entry-next (&optional count)
  "Show the entry COUNT lines below this one in the HTTP history list.
The list moves there too; its filters apply."
  (interactive "p")
  (let ((entry devtools-http-history--shown)
        next)
    (with-current-buffer (devtools-http-history--list-buffer)
      (unless (devtools-http-history--goto-entry entry)
        (user-error "This entry is no longer listed"))
      (setq next (and (zerop (forward-line (or count 1))) (tabulated-list-get-id)))
      (unless next
        (devtools-http-history--goto-entry entry)
        (user-error "No %s entries" (if (< (or count 1) 0) "newer" "older")))
      (dolist (window (get-buffer-window-list nil nil t))
        (set-window-point window (point))))
    (devtools-http-history--show-entry next)))

(defun devtools-http-history-entry-previous (&optional count)
  "Show the entry COUNT lines above this one in the HTTP history list."
  (interactive "p")
  (devtools-http-history-entry-next (- (or count 1))))

(defun devtools-http-history-entry-visit ()
  "Go to the request of the entry shown, in its file."
  (interactive)
  (devtools-http-history-visit devtools-http-history--shown))

(defun devtools-http-history-next-line (&optional count)
  "Move down COUNT entries; if an entry is shown, show the one there.
That is when the buffer of `devtools-http-history-view' is visible."
  (interactive "p")
  (let ((start (point)))
    (unless (and (zerop (forward-line (or count 1))) (tabulated-list-get-id))
      (goto-char start)
      (user-error "No %s entries" (if (< (or count 1) 0) "newer" "older"))))
  (when-let* ((buffer (get-buffer devtools-http-history--entry-buffer))
              ((get-buffer-window buffer 'visible)))
    (devtools-http-history--show-entry (tabulated-list-get-id))))

(defun devtools-http-history-previous-line (&optional count)
  "Move up COUNT entries; if an entry is shown, show the one there."
  (interactive "p")
  (devtools-http-history-next-line (- (or count 1))))

(defvar-keymap devtools-http-history-entry-mode-map
  :parent special-mode-map
  "RET" #'devtools-http-history-entry-visit
  "n" #'devtools-http-history-entry-next
  "p" #'devtools-http-history-entry-previous
  "M-n" #'devtools-http-history-entry-next
  "M-p" #'devtools-http-history-entry-previous)

(define-derived-mode devtools-http-history-entry-mode special-mode "HTTP History Entry"
  "A whole entry of the HTTP history.
\\{devtools-http-history-entry-mode-map}"
  (setq header-line-format
        (substitute-command-keys
         "\\<devtools-http-history-entry-mode-map>\\[devtools-http-history-entry-visit]: go to the request   \\[devtools-http-history-entry-next]/\\[devtools-http-history-entry-previous]: older/newer entry   \\[quit-window]: close")))

;;; Filters

(defun devtools-http-history-filter-text (text)
  "Show the entries whose request, block as written, URL or API has TEXT.
Empty TEXT removes this filter."
  (interactive (list (read-string "Entries with text (empty for all): "
                                  (plist-get devtools-http-history--filters :text))))
  (devtools-http-history--set-filter :text (unless (string-blank-p text) text)))

(defun devtools-http-history-filter-environment (environment)
  "Show the entries of ENVIRONMENT, a profile name, or all if empty."
  (interactive
   (list (completing-read "Environment (empty for all): "
                          (mapcar #'devtools-profile-candidate
                                  (delete-dups (mapcar (lambda (entry) (plist-get entry :profile))
                                                       devtools-http-history--entries)))
                          nil t)))
  (devtools-http-history--set-filter :profile (unless (string-empty-p environment)
                                                (intern environment))))

(defun devtools-http-history-clear-filters ()
  "Show every entry."
  (interactive)
  (setq devtools-http-history--filters nil)
  (devtools-http-history--refresh)
  (tabulated-list-print))

;;; Menu and mode

(defun devtools-http-history--no-entry-p ()
  "Return non-nil if there is no entry at point to act on."
  (null (tabulated-list-get-id)))

(defun devtools-http-history--no-file-p ()
  "Return non-nil if the entry at point was not sent from a file, or there is none."
  (null (plist-get (tabulated-list-get-id) :file)))

(defun devtools-http-history--no-filters-p ()
  "Return non-nil if this history buffer has no filters to clear."
  (null (delq nil (cl-loop for (_ value) on devtools-http-history--filters by #'cddr
                           collect value))))

(defun devtools-http-history--empty-p ()
  "Return non-nil if the HTTP history has no entries."
  (devtools-http-history--load)
  (null devtools-http-history--entries))

(transient-define-prefix devtools-http-history-dispatch ()
  "Show the commands of the HTTP history.
Those that would not work now are faded and do nothing."
  [["Entry"
    ("n" "Next (older)" devtools-http-history-next-line :transient t)
    ("p" "Previous (newer)" devtools-http-history-previous-line :transient t)
    ("RET" "Go to the request in its file" devtools-http-history-visit
     :inapt-if devtools-http-history--no-file-p)
    ("v" "Show the whole entry" devtools-http-history-view
     :inapt-if devtools-http-history--no-entry-p)
    ("r" "Send again" devtools-http-history-send
     :inapt-if devtools-http-history--no-entry-p)
    ("w" "Copy the request" devtools-http-history-copy
     :inapt-if devtools-http-history--no-entry-p)
    ("k" "Delete" devtools-http-history-delete
     :inapt-if devtools-http-history--no-entry-p)]
   ["Filter"
    ("s" "Text" devtools-http-history-filter-text)
    ("E" "Environment" devtools-http-history-filter-environment)
    ("c" "Clear" devtools-http-history-clear-filters
     :inapt-if devtools-http-history--no-filters-p)]
   ["History"
    ("g" "Refresh" revert-buffer)
    ("D" "Delete all" devtools-http-history-clear
     :inapt-if devtools-http-history--empty-p)
    ("q" "Close window" quit-window)]])

(defvar-keymap devtools-http-history-mode-map
  :parent tabulated-list-mode-map
  "n" #'devtools-http-history-next-line
  "p" #'devtools-http-history-previous-line
  "RET" #'devtools-http-history-visit
  "v" #'devtools-http-history-view
  "r" #'devtools-http-history-send
  "w" #'devtools-http-history-copy
  "k" #'devtools-http-history-delete
  "s" #'devtools-http-history-filter-text
  "E" #'devtools-http-history-filter-environment
  "c" #'devtools-http-history-clear-filters
  "D" #'devtools-http-history-clear
  "?" #'devtools-http-history-dispatch)

(define-derived-mode devtools-http-history-mode tabulated-list-mode "HTTP History"
  "List of the HTTP requests sent, newest first.
\\{devtools-http-history-mode-map}"
  (setq tabulated-list-format [("Time" 16 t)
                               ("API" 22 t)
                               ("Size" 8 nil :right-align t)
                               ("Secs" 6 nil :right-align t)
                               ("Status" 6 t)
                               ("Description" 28 t)
                               ("Request" 0 nil)]
        tabulated-list-padding 1
        truncate-lines t)
  (add-hook 'tabulated-list-revert-hook #'devtools-http-history--refresh nil t)
  (tabulated-list-init-header))

(provide 'devtools-http-history)
;;; devtools-http-history.el ends here
