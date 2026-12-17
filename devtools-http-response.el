;;; devtools-http-response.el --- Response buffer of HTTP requests  -*- lexical-binding: t; -*-

;;; Commentary:

;; Each request file has a response buffer, *HTTP Response: ENV/API*
;; (or ENV/API/NAME for a named file), showing the latest response: its
;; status line, headers (h shows or hides them) and body, JSON indented
;; and highlighted.  The header line has the request, the status, how
;; long it took, the body's size and when it was sent; while it runs,
;; the seconds since, counting.  g sends the same request again, its
;; function calls made anew, k cancels it while it runs.
;;
;; C-u C-u C-c C-c in a request file sends into a new, temporary
;; response buffer instead, *HTTP Response: ENV/API (temp 1)*, which
;; later sends from the file leave alone: g sends again into it, and q
;; kills it.  Its window is selected as the request is sent; q (or
;; killing it) closes the window and selects the one selected before.
;;
;; RET goes to the request's block in its file.  w copies the JSON
;; value at point, in a JSON body, else the body (the region, if
;; active), W the whole response: status line, headers, a blank line
;; and the body.  A binary body is never copied.  t pins the response,
;; see devtools-saved.el.  ? shows these commands in a menu, those that
;; would not work now faded.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'pulse)
(require 'transient)
(require 'devtools-profiles)
(require 'devtools-http-json)
(require 'devtools-saved)
(require 'devtools-header-time)

(declare-function js-json-mode "js")
(declare-function devtools-sql-format-timeout "devtools-sql" (ms))
(declare-function devtools-http--block-at "devtools-http" (pos))

(defcustom devtools-http-response-show-headers nil
  "When non-nil, response buffers show the response headers.
\\<devtools-http-response-mode-map>\\[devtools-http-response-toggle-headers] shows or hides them in one buffer."
  :type 'boolean
  :group 'devtools)

(defcustom devtools-http-response-format-max-size (* 1024 1024)
  "Largest JSON body, in bytes, indented and highlighted; larger ones show as sent."
  :type 'natnum
  :group 'devtools)

(defface devtools-http-status-success '((t :inherit success :weight bold))
  "Face of a 2xx status."
  :group 'devtools)

(defface devtools-http-status-redirect '((t :inherit warning :weight bold))
  "Face of a 1xx or 3xx status."
  :group 'devtools)

(defface devtools-http-status-error '((t :inherit error :weight bold))
  "Face of a 4xx or 5xx status, and of errors."
  :group 'devtools)

(defvar-local devtools-http-response--info nil
  "What the response buffer shows, a plist:
  :profile   the environment
  :api       the API plist
  :name      the request file's name, nil for the default file
  :request   the request as sent, see `devtools-http-evaluate-request'
  :location  where its block is in its file, nil if it came from none,
             see `devtools-http--request-location'
  :source    the request file's buffer it was sent from, nil if none
  :rerun     function sending it again, its function calls made anew
  :resent    the status it was sent again after, its cached values dropped
  :dropped   how many cached values the response dropped, if any
  :saved     its number among the responses kept, see devtools-saved.el
  :run       token of the latest send; a reply for another one is stale
  :started   when it was sent, a float time, after its function calls
  :state     `running', `done' or `error'
  :response  the server's reply, once `done'
  :error     the error plist, once `error'
  :elapsed   seconds the request took, as Emacs saw it.")

(defvar-local devtools-http-response--temporary nil
  "Non-nil in a temporary response buffer, one a send asked for.
Later sends from the request file never reuse it, see
`devtools-temporary-buffer-name'; its own \\<devtools-http-response-mode-map>\\[devtools-http-response-rerun] sends again into
it, and \\[devtools-http-response-quit] kills it.")
(put 'devtools-http-response--temporary 'permanent-local t)

(defvar-local devtools-http-response--cancel-function nil
  "Function cancelling the request running, or nil.")

(defvar-local devtools-http-response--show-headers nil
  "Non-nil when this buffer shows the response headers.")

(defvar-local devtools-http-response--timer nil
  "Timer refreshing the header line each second while the request runs, or nil.")

(defvar-local devtools-http-response--json-cache nil
  "The JSON body as read last, so a w after another reads it no more.
\(KEY . NODES): KEY the buffer's `buffer-chars-modified-tick' and the
body's START and END then, a list; NODES as `devtools-http-json--parse'
read them.  Each render changes the tick, dropping them.")

(defun devtools-http-response-buffer-name (api profile &optional name)
  "Return the name of the response buffer of API in PROFILE.
NAME is the request file's name, nil for the API's default file."
  (format "*HTTP Response: %s/%s%s*" profile (plist-get api :name)
          (if name (concat "/" name) "")))

(defun devtools-http-response--status-face (status)
  "Return the face of the HTTP STATUS code."
  (cond ((<= 200 status 299) 'devtools-http-status-success)
        ((>= status 400) 'devtools-http-status-error)
        (t 'devtools-http-status-redirect)))

(defun devtools-http-response--size-text (bytes)
  "Return BYTES as a size: 512 B, 1.2 kB."
  (file-size-human-readable bytes 'si " " "B"))

(defun devtools-http-response--header-line ()
  "Header line of a response buffer: environment, request and outcome."
  (let* ((info devtools-http-response--info)
         (request (plist-get info :request))
         (response (plist-get info :response))
         (timeout (plist-get request :timeout))
         (started (plist-get info :started))
         (now (float-time)))
    (concat (devtools-profile-label (plist-get info :profile))
            " " (plist-get (plist-get info :api) :name)
            (when-let* ((name (plist-get info :name))) (concat "/" name))
            ;; Not the file's response buffer: later sends go there.
            (when devtools-http-response--temporary
              (concat " " (devtools-temporary-label)))
            "  " (propertize (plist-get request :method) 'face 'font-lock-keyword-face)
            " " (plist-get request :url)
            (pcase (plist-get info :state)
              ('running
               (propertize (concat "  sending…"
                                   (when-let* ((running (devtools-header-time-running-text started now)))
                                     (concat " " running)))
                           'face 'shadow))
              ('error (propertize "  failed" 'face 'devtools-http-status-error))
              ('done
               (let ((status (plist-get response :status)))
                 (concat "  " (propertize (format "%d %s" status (plist-get response :statusText))
                                          'face (devtools-http-response--status-face status))
                         (propertize (format "  %d ms  %s%s"
                                             (plist-get response :elapsedMs)
                                             (devtools-http-response--size-text (plist-get response :size))
                                             (if (eq (plist-get response :truncated) t) " (truncated)" ""))
                                     'face 'shadow)))))
            (when-let* ((number (plist-get info :saved)))
              (concat "  " (devtools-saved-number-text 'response (plist-get info :profile) number)))
            (propertize (concat "  sent " (devtools-header-time-text started now)) 'face 'shadow)
            (when-let* ((status (plist-get info :resent)))
              (propertize (format "  resent after %d" status) 'face 'warning))
            (when-let* ((dropped (plist-get info :dropped)))
              (propertize (format "  %d cached value%s dropped" dropped (if (= dropped 1) "" "s"))
                          'face 'shadow))
            (when timeout
              (propertize (format "  timeout %s" (devtools-sql-format-timeout timeout)) 'face 'shadow)))))

(defun devtools-http-response--header (headers name)
  "Return the value of the header NAME in HEADERS, [NAME VALUE] vectors."
  (seq-some (lambda (header) (and (string-equal-ignore-case (aref header 0) name) (aref header 1)))
            headers))

(defun devtools-http-response--indent-json (text)
  "Return the JSON TEXT indented by two spaces, its tokens as they are.
Only whitespace between tokens changes, so numbers and strings show as
sent."
  (with-temp-buffer
    (let ((depth 0)
          (i 0)
          (length (length text)))
      (cl-flet ((newline () (insert "\n" (make-string (* 2 depth) ?\s))))
        (while (< i length)
          (let ((char (aref text i)))
            (cond
             ((memq char '(?\s ?\t ?\n ?\r)) (cl-incf i))
             ((eq char ?\")
              (let ((from i))
                (cl-incf i)
                (while (and (< i length) (not (eq (aref text i) ?\")))
                  (cl-incf i (if (eq (aref text i) ?\\) 2 1)))
                (cl-incf i)
                (insert (substring text from (min i length)))))
             ((memq char '(?{ ?\[))
              (let ((next (string-match "[^ \t\n\r]" text (1+ i))))
                (if (and next (eq (aref text next) (if (eq char ?{) ?} ?\])))
                    (progn (insert char (aref text next)) (setq i (1+ next)))
                  (insert char)
                  (cl-incf depth)
                  (newline)
                  (cl-incf i))))
             ((memq char '(?} ?\]))
              (setq depth (max 0 (1- depth)))
              (newline)
              (insert char)
              (cl-incf i))
             ((eq char ?,) (insert ",") (newline) (cl-incf i))
             ((eq char ?:) (insert ": ") (cl-incf i))
             (t
              (let ((to (or (string-match "[] \t\n\r,:{}[\"]" text i) length)))
                (insert (substring text i to))
                (setq i to))))))))
    (buffer-string)))

(defun devtools-http-response--json-p (text)
  "Return non-nil if TEXT is JSON, or nil if it cannot be checked."
  (and (fboundp 'json-parse-string)
       (condition-case nil
           (and (json-parse-string text) t)
         (error nil))))

(defun devtools-http-response--fontify (text mode)
  "Return TEXT highlighted as MODE would, with `font-lock-face' properties.
They survive in a buffer whose own font-lock knows nothing of TEXT."
  (with-temp-buffer
    (insert text)
    (delay-mode-hooks (funcall mode))
    (font-lock-ensure)
    (let ((pos (point-min)))
      (while (< pos (point-max))
        (let ((next (next-single-property-change pos 'face nil (point-max))))
          (when-let* ((face (get-text-property pos 'face)))
            (put-text-property pos next 'font-lock-face face))
          (setq pos next))))
    (buffer-string)))

(defun devtools-http-response--json-type-p (content-type)
  "Return non-nil if CONTENT-TYPE is JSON's: application/json, …+json."
  (and content-type (string-match-p "[/+]json\\b" content-type)))

(defun devtools-http-response--format-body (body content-type)
  "Return BODY as shown for CONTENT-TYPE: JSON indented and highlighted.
Other bodies, and JSON over `devtools-http-response-format-max-size',
show as they came."
  (if (and (devtools-http-response--json-type-p content-type)
           (<= (string-bytes body) devtools-http-response-format-max-size)
           (devtools-http-response--json-p body))
      (devtools-http-response--fontify (devtools-http-response--indent-json body) #'js-json-mode)
    body))

(defun devtools-http-response--render ()
  "Show `devtools-http-response--info' in the current buffer."
  (let* ((inhibit-read-only t)
         (info devtools-http-response--info)
         (request (plist-get info :request))
         (response (plist-get info :response)))
    (erase-buffer)
    (pcase (plist-get info :state)
      ('running
       (insert (propertize (format "Sending %s %s…\n" (plist-get request :method) (plist-get request :url))
                           'font-lock-face 'shadow)))
      ('error
       (insert (propertize (concat "Error: " (plist-get (plist-get info :error) :message))
                           'font-lock-face 'devtools-http-status-error)
               "\n"))
      ('done
       (let* ((status (plist-get response :status))
              (headers (plist-get response :headers))
              (body (plist-get response :body)))
         (insert (propertize (format "%s %d %s" (plist-get response :proto) status
                                     (plist-get response :statusText))
                             'font-lock-face (devtools-http-response--status-face status))
                 "\n")
         (if devtools-http-response--show-headers
             (seq-doseq (header headers)
               (insert (propertize (aref header 0) 'font-lock-face 'font-lock-type-face)
                       ": " (aref header 1) "\n"))
           (insert (propertize
                    (substitute-command-keys
                     (format "%d header%s, \\<devtools-http-response-mode-map>\\[devtools-http-response-toggle-headers] shows them\n"
                             (length headers) (if (length= headers 1) "" "s")))
                    'font-lock-face 'shadow)))
         (insert "\n")
         (cond
          ((eq (plist-get response :binary) t)
           (insert (propertize (format "[binary body, %s, not shown]"
                                       (devtools-http-response--size-text (plist-get response :size)))
                               'font-lock-face 'shadow)))
          (t (insert (propertize (devtools-http-response--format-body
                                  body (devtools-http-response--header headers "Content-Type"))
                                 'devtools-http-response-body t))))
         (when (eq (plist-get response :truncated) t)
           (insert (propertize (format "\n[truncated after %s, see `devtools-http-max-body-size']"
                                       (devtools-http-response--size-text (plist-get response :size)))
                               'font-lock-face 'warning)))
         (unless (bolp) (insert "\n")))))
    (goto-char (point-min))))

(defun devtools-http-response--stop-timer ()
  "Stop refreshing the header line of this buffer each second."
  (devtools-header-time-stop-timer 'devtools-http-response--timer))

(defun devtools-http-response--running-p ()
  "Return non-nil while the request of this response buffer runs."
  (eq (plist-get devtools-http-response--info :state) 'running))

(defun devtools-http-response--start-timer ()
  "Refresh the header line of this buffer each second while its request runs.
Return the timer."
  (devtools-header-time-start-timer 'devtools-http-response--timer
                                    #'devtools-http-response--running-p))

(defun devtools-http-response-start (api profile request name rerun &optional location started
                                          into)
  "Show REQUEST to API in PROFILE as being sent; return its response buffer.
NAME is the request file's name, nil for the default file.  RERUN is
called with no argument to send it again.  LOCATION, a plist (:file
:line :marker :text), is where the request's block is in its file, if
it came from one; :marker is optional, see `devtools-http-execute'.
STARTED, a float time (default now), is when it was sent: the header
line shows it, and the seconds since while it runs.

INTO nil means the file's response buffer, the one every send from the
file reuses, see `devtools-http-response-buffer-name'.  INTO t means a
new temporary response buffer (see `devtools-temporary-buffer-name'),
which no later send from the file reuses; a temporary buffer as INTO,
a send again in it.  A temporary buffer killed since counts as t.  A
new temporary buffer's window is selected, a send again in one only
shows it, see `devtools-temporary-show'."
  (with-current-buffer
      (let ((file-buffer (devtools-http-response-buffer-name api profile name)))
        (cond ((null into) (get-buffer-create file-buffer))
              ((buffer-live-p into) into)
              (t (get-buffer-create (devtools-temporary-buffer-name file-buffer)))))
    (unless (derived-mode-p 'devtools-http-response-mode)
      (devtools-http-response-mode)
      ;; After the mode, which clears the local variables.
      (setq devtools-http-response--temporary (and into t))
      (when into
        (add-hook 'kill-buffer-hook #'devtools-temporary-quit-windows nil t)))
    (setq devtools-http-response--info
          (list :profile profile :api api :name name :request request :rerun rerun
                :location location :started (or started (float-time)) :state 'running)
          devtools-http-response--cancel-function nil)
    (devtools-http-response--start-timer)
    (devtools-http-response--render)
    (if devtools-http-response--temporary
        ;; Selected if made just now, at a key in the file.
        (devtools-temporary-show (current-buffer) (not (buffer-live-p into)))
      (display-buffer (current-buffer)))
    (current-buffer)))

(defun devtools-http-response-show (buffer response elapsed)
  "Show RESPONSE, the server's reply, in the response BUFFER.
ELAPSED is how many seconds the request took."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq devtools-http-response--info
            (thread-first devtools-http-response--info
                          (plist-put :state 'done)
                          (plist-put :response response)
                          (plist-put :elapsed elapsed))
            devtools-http-response--cancel-function nil)
      (devtools-http-response--stop-timer)
      (devtools-http-response--render))))

(defun devtools-http-response-show-error (buffer error elapsed)
  "Show ERROR, a plist (:code :message :data), in the response BUFFER.
ELAPSED is how many seconds passed before it failed."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq devtools-http-response--info
            (thread-first devtools-http-response--info
                          (plist-put :state 'error)
                          (plist-put :error error)
                          (plist-put :elapsed elapsed))
            devtools-http-response--cancel-function nil)
      (devtools-http-response--stop-timer)
      (devtools-http-response--render))))

(defun devtools-http-response-rerun ()
  "Send the request of this buffer again, its function calls made anew."
  (interactive)
  (funcall (or (plist-get devtools-http-response--info :rerun)
               (user-error "No request to send again"))))

(defun devtools-http-response-cancel ()
  "Cancel the request this buffer waits for."
  (interactive)
  (unless (and devtools-http-response--cancel-function
               (eq (plist-get devtools-http-response--info :state) 'running)
               (funcall devtools-http-response--cancel-function))
    (user-error "No request running"))
  (message "Cancelling the request..."))

(defun devtools-http-response-quit ()
  "Close the window of this response buffer; kill a temporary one.
A temporary response buffer (see `devtools-http-response--temporary')
is killed with its window: no later send from the file would show in
it.  The window goes back as it was before it showed the buffer, gone
if it was made for it, and the window selected then, the request
file's say, is selected again (see `quit-restore-window'); killing a
temporary buffer otherwise does the same, see
`devtools-temporary-quit-windows'."
  (interactive)
  (quit-window devtools-http-response--temporary))

(defun devtools-http-response--quit-description ()
  "Menu label of \\<devtools-http-response-mode-map>\\[devtools-http-response-quit]: it kills a temporary buffer."
  (if devtools-http-response--temporary "Kill this temporary buffer" "Close window"))

(defun devtools-http-response-toggle-headers ()
  "Show or hide the response headers."
  (interactive)
  (setq devtools-http-response--show-headers (not devtools-http-response--show-headers))
  (devtools-http-response--render))

(defun devtools-http-response-toggle-pin ()
  "Pin this response, kept until deleted, or unpin it.
See `devtools-saved-toggle-pin'."
  (interactive)
  (devtools-saved-toggle-pin 'response (plist-get devtools-http-response--info :profile)
                             (or (plist-get devtools-http-response--info :saved)
                                 (user-error "This response is not kept"))))

;;; The request

(defun devtools-http-response--find-block (text from)
  "Return the start of TEXT, a block as written, nearest to FROM, or nil."
  (save-excursion
    (let ((after (progn (goto-char from)
                        (and (search-forward text nil t) (match-beginning 0))))
          (before (progn (goto-char from)
                         (and (search-backward text nil t) (match-beginning 0)))))
      (if (and after before)
          (if (< (- after from) (- from before)) after before)
        (or after before)))))

(defun devtools-http-response-visit-request ()
  "Go to the request of this response in its file, on its ## line.
While its file stays open, the block is followed through the edits
made since; else it is where it was, or found by its text as written
when sent.  If it changed since, or is elsewhere, say so."
  (interactive)
  (let* ((location (or (plist-get devtools-http-response--info :location)
                       (user-error "This request was not sent from a file")))
         (file (plist-get location :file))
         (text (plist-get location :text))
         (marker (plist-get location :marker))
         (live (and (markerp marker) (marker-buffer marker))))
    (pop-to-buffer (or live
                       (find-buffer-visiting file)
                       (and (file-exists-p file) (find-file-noselect file))
                       (user-error "%s no longer exists" file)))
    (goto-char (if live
                   marker
                 (save-excursion (goto-char (point-min))
                                 (forward-line (1- (or (plist-get location :line) 1)))
                                 (point))))
    (pcase-let ((`(,start ,end) (devtools-http--block-at (point))))
      (cond
       ((and end (equal (buffer-substring-no-properties start end) text))
        (goto-char start))
       ((when-let* ((found (and text (devtools-http-response--find-block text (point)))))
          (goto-char found))
        (message "The request moved since it was sent; this is where it is now"))
       (t
        (goto-char (or start (line-beginning-position)))
        ;; The marker followed the block through the edits; the line is
        ;; only where it was.
        (message "The request changed since it was sent; this is where it %s"
                 (if live "is now" "was")))))
    (pcase (devtools-http--block-at (point))
      (`(,start ,end) (pulse-momentary-highlight-region start end))
      (_ (pulse-momentary-highlight-one-line (point))))))

(defun devtools-http-response-switch-to-file (&optional full)
  "Go back to the request file this response came from, point where it was.
That is the buffer the request was sent from while it is live, else its
file, visited again if it was closed; its window is selected if it
shows in this frame, else the window is split for it, the file above,
or on the left, as `devtools-switch-split' says.  With FULL,
interactively the prefix argument, it fills the frame instead: the
other windows close.
\\<devtools-http-response-mode-map>\\[devtools-http-response-visit-request] goes to the request itself instead."
  (interactive "P")
  (devtools-switch-to-buffer
   (devtools-source-buffer (plist-get devtools-http-response--info :source)
                           (plist-get devtools-http-response--info :location)
                           "This request was not sent from a file")
   'file
   full))

;;; The JSON value at point

(defun devtools-http-response--json-body-p ()
  "Return non-nil if the response's body is JSON, to copy values of.
That is when its Content-Type says so and it parses, as to show it
indented, whatever its size; or, its Content-Type saying so, when it
was cut, so no longer parses."
  (let* ((response (plist-get devtools-http-response--info :response))
         (body (plist-get response :body)))
    (and (eq (plist-get devtools-http-response--info :state) 'done)
         (not (devtools-http-response--binary-p))
         (stringp body)
         (devtools-http-response--json-type-p
          (devtools-http-response--header (plist-get response :headers) "Content-Type"))
         (or (devtools-http-response--truncated-p)
             (devtools-http-response--json-p body)))))

(defun devtools-http-response--holds-p (node pos)
  "Return non-nil if NODE holds the character at POS.
NODE is as `devtools-http-json--parse' reads it."
  (and (<= (nth 1 node) pos) (< pos (nth 2 node))))

(defun devtools-http-response--member-on-line (members pos)
  "Return the member of MEMBERS on the line of POS, which is between them.
That is the last one ending before POS on its line, else the first one
starting after it; nil if none."
  (let ((bol (save-excursion (goto-char pos) (line-beginning-position)))
        (eol (save-excursion (goto-char pos) (line-end-position))))
    (or (car (last (seq-filter (lambda (member) (<= bol (nth 2 member) pos)) members)))
        (seq-find (lambda (member) (< pos (nth 1 member) (1+ eol))) members))))

(defun devtools-http-response--json-string (node)
  "Return the contents of the string NODE, its escapes undone.
One cut short is read as if closed; if it still doesn't read, its
contents are returned as they are."
  (pcase-let ((`(,_ ,start ,end (,from . ,to)) node))
    (or (ignore-errors
          (aref (json-parse-string
                 (concat "[" (buffer-substring-no-properties start end) (if (< to end) "" "\"") "]"))
                0))
        (buffer-substring-no-properties from to))))

(defun devtools-http-response--json-key (node)
  "Return the key NODE of a pair: a string's contents, escapes undone."
  (if (eq (car node) 'string)
      (devtools-http-response--json-string node)
    (buffer-substring-no-properties (nth 1 node) (nth 2 node))))

(defun devtools-http-response--json-nodes (start end)
  "Return the nodes of the JSON between START and END, read once.
They are read again only once the buffer changed, so shows something
else, see `devtools-http-response--json-cache'."
  (let ((key (list (buffer-chars-modified-tick) start end)))
    (if (equal (car devtools-http-response--json-cache) key)
        (cdr devtools-http-response--json-cache)
      (cdr (setq devtools-http-response--json-cache
                 (cons key (devtools-http-json--parse start end)))))))

(defun devtools-http-response--json-at (pos start end)
  "Return the JSON value at POS that \\[devtools-http-response-copy] copies.
The JSON is between START and END.  Return (NODE . PATH): NODE as
`devtools-http-json--parse' reads it, PATH the keys and indexes from the
outermost value down to it.  Return nil for the outermost value itself,
or if POS is in none: the body is copied then.

In a string, number or literal, that is it.  On a key, a colon or the
blanks around it, the pair's value.  On the braces or brackets of an
object or array, that object or array.  On a comma or blanks between
members, the member on that line, the one before POS first, a pair's
value for a pair; with none, the object or array around."
  (let* ((nodes (devtools-http-response--json-nodes start end))
         (node (seq-find (lambda (node) (devtools-http-response--holds-p node pos)) nodes))
         path)
    (catch 'found
      (while node
        (pcase-let* ((`(,kind ,node-start ,node-end ,_ ,members) node)
                     (on (and (memq kind '(object array))
                              (seq-find (lambda (member) (devtools-http-response--holds-p member pos))
                                        members)))
                     (member (cond (on)
                                   ((memq kind '(string atom)) nil)
                                   ((memq pos (list node-start (1- node-end))) nil)
                                   (t (devtools-http-response--member-on-line members pos))))
                     ;; A key without its colon has no value: its object goes.
                     (value (if (eq kind 'object)
                                (and (eq (car-safe member) 'pair) (nth 1 (nth 4 member)))
                              member)))
          (unless value
            (throw 'found (and path (cons node (reverse path)))))
          (push (if (eq kind 'object)
                    (devtools-http-response--json-key (car (nth 4 member)))
                  (seq-position members member #'eq))
                path)
          (setq node value)
          (unless (and on (devtools-http-response--holds-p value pos))
            (throw 'found (cons node (reverse path)))))))))

(defun devtools-http-response--json-text (node)
  "Return the text of NODE as shown, as if its line started at the margin.
Its lines after the first lose the indentation of the line it starts on."
  (let ((indent (save-excursion (goto-char (nth 1 node)) (current-indentation)))
        (text (buffer-substring-no-properties (nth 1 node) (nth 2 node))))
    (if (zerop indent)
        text
      (replace-regexp-in-string (format "\n \\{0,%d\\}" indent) "\n" text t t))))

(defun devtools-http-response--json-kind (node text)
  "Return what NODE is, for messages: \"string, 12 chars\", \"number\"…
TEXT is what is copied of it."
  (cl-flet ((counted (n noun) (format "%d %s%s" n noun (if (= n 1) "" "s"))))
    (pcase (car node)
      ('string (concat "string, " (counted (length text) "char")))
      ('object (concat "object, " (counted (length (nth 4 node)) "key")))
      ('array (concat "array, " (counted (length (nth 4 node)) "item")))
      (_ (pcase text
           ((or "true" "false") "boolean")
           ("null" "null")
           (_ "number"))))))

(defun devtools-http-response--json-path (path)
  "Return PATH, keys and indexes, as text: data.items.0.id.
With a key holding a dot, or empty, which a dotted path can't say,
each one quoted, separated by spaces: \"data\" \"a.b\" 0."
  (if (seq-some (lambda (segment)
                  (and (stringp segment) (or (string-empty-p segment) (string-search "." segment))))
                path)
      (mapconcat (lambda (segment) (format "%S" segment)) path " ")
    (mapconcat (lambda (segment) (format "%s" segment)) path ".")))

(defun devtools-http-response--cut-p (node end)
  "Return non-nil if the body was cut and NODE reaches its END, blanks aside."
  (and (devtools-http-response--truncated-p)
       (save-excursion
         (goto-char end)
         (skip-chars-backward " \t\n\r" (nth 2 node))
         (<= (point) (nth 2 node)))))

(defun devtools-http-response--copy-value ()
  "Copy the JSON value at point, saying what it is and where.
Return non-nil if done; nil, doing nothing, unless the body is JSON and
point in it, or for the outermost value, which is the body.  See
`devtools-http-response--json-at' for which value."
  (when-let* ((bounds (devtools-http-response--body-bounds))
              ((<= (car bounds) (point)))
              ((< (point) (cdr bounds)))
              ((devtools-http-response--json-body-p))
              (found (devtools-http-response--json-at (point) (car bounds) (cdr bounds))))
    (pcase-let* ((`(,node . ,path) found)
                 (text (if (eq (car node) 'string)
                           (devtools-http-response--json-string node)
                         (devtools-http-response--json-text node))))
      (kill-new text)
      (message "Copied %s (%s)%s" (devtools-http-response--json-path path)
               (devtools-http-response--json-kind node text)
               (if (devtools-http-response--cut-p node (cdr bounds)) " (truncated body)" ""))
      t)))

;;; Copying

(defun devtools-http-response--binary-p ()
  "Return non-nil if the response's body is binary, so not shown."
  (eq (plist-get (plist-get devtools-http-response--info :response) :binary) t))

(defun devtools-http-response--body-bounds ()
  "Return (START . END) of the body as this buffer shows it, or nil."
  (when-let* ((start (text-property-any (point-min) (point-max) 'devtools-http-response-body t)))
    (cons start (next-single-property-change start 'devtools-http-response-body nil (point-max)))))

(defun devtools-http-response--body-text ()
  "Return the body as this buffer shows it, without properties, or nil."
  (when-let* ((bounds (devtools-http-response--body-bounds)))
    (buffer-substring-no-properties (car bounds) (cdr bounds))))

(defun devtools-http-response--truncated-p ()
  "Return non-nil if the response's body was cut."
  (eq (plist-get (plist-get devtools-http-response--info :response) :truncated) t))

(defun devtools-http-response--truncated-text ()
  "Return \" (truncated)\" if the response's body was cut, else \"\"."
  (if (devtools-http-response--truncated-p) " (truncated)" ""))

(defun devtools-http-response-copy ()
  "Copy the JSON value at point, else the body, or the region if active.
In a JSON body: a string's contents, its escapes undone; a number or
literal as written; an object or array as shown, less the indentation
of its line.  On a key, its value; on a comma or blanks between
members, the member on that line, else the object or array around; see
`devtools-http-response--json-at'.  The message says the value's path,
data.items.0.id.  On the outermost braces, outside the body and in any
other body, copy the body, as shown.

After an error, copy the error message.  A binary body is not copied."
  (interactive)
  (let ((info devtools-http-response--info))
    (cond
     ((use-region-p)
      (kill-ring-save (region-beginning) (region-end))
      (message "Copied the region"))
     ((eq (plist-get info :state) 'error)
      (kill-new (plist-get (plist-get info :error) :message))
      (message "Copied the error message"))
     ((not (eq (plist-get info :state) 'done))
      (user-error "No response yet"))
     ((devtools-http-response--binary-p)
      (user-error "The body is binary (%s); nothing copied"
                  (devtools-http-response--size-text (plist-get (plist-get info :response) :size))))
     ((devtools-http-response--copy-value))
     (t
      (kill-new (or (devtools-http-response--body-text)
                    (user-error "The response has no body")))
      (message "Copied the body%s" (devtools-http-response--truncated-text))))))

(defun devtools-http-response-copy-all ()
  "Copy the whole response: status line, headers, a blank line and the body.
Every header, shown or not; the body as shown.  A binary body is left
out."
  (interactive)
  (let ((response (plist-get devtools-http-response--info :response)))
    (unless (eq (plist-get devtools-http-response--info :state) 'done)
      (user-error "No response yet"))
    (kill-new (concat (format "%s %d %s\n" (plist-get response :proto) (plist-get response :status)
                              (plist-get response :statusText))
                      (mapconcat (lambda (header) (format "%s: %s\n" (aref header 0) (aref header 1)))
                                 (plist-get response :headers) "")
                      "\n"
                      (and (not (devtools-http-response--binary-p))
                           (devtools-http-response--body-text))))
    (message "%s" (if (devtools-http-response--binary-p)
                      "Copied the response, without its binary body"
                    (concat "Copied the response" (devtools-http-response--truncated-text))))))

;;; Menu

(defun devtools-http-response--no-location-p ()
  "Return non-nil if this response's request came from no file."
  (not (plist-get devtools-http-response--info :location)))

(defun devtools-http-response--no-file-p ()
  "Return non-nil if this response came from no request file to go back to.
See `devtools-http-response-switch-to-file'."
  (not (or (buffer-live-p (plist-get devtools-http-response--info :source))
           (plist-get devtools-http-response--info :location))))

(defun devtools-http-response--no-rerun-p ()
  "Return non-nil if there is no request to send again."
  (not (plist-get devtools-http-response--info :rerun)))

(defun devtools-http-response--not-running-p ()
  "Return non-nil if this response's request is not running, so nothing to cancel."
  (not (eq (plist-get devtools-http-response--info :state) 'running)))

(defun devtools-http-response--saved-p ()
  "Return non-nil if this response is kept, so it can be pinned."
  (plist-get devtools-http-response--info :saved))

(defun devtools-http-response--no-response-p ()
  "Return non-nil if there is no response to show headers of or copy.
That is while the request runs, or after an error."
  (not (eq (plist-get devtools-http-response--info :state) 'done)))

(defun devtools-http-response--nothing-to-copy-p ()
  "Return non-nil if \\[devtools-http-response-copy] has nothing to copy.
It copies the region if active, the error message after an error, and
never a binary body."
  (and (not (use-region-p))
       (not (eq (plist-get devtools-http-response--info :state) 'error))
       (or (devtools-http-response--no-response-p)
           (devtools-http-response--binary-p)
           (not (devtools-http-response--body-text)))))

;;;###autoload (autoload 'devtools-http-response-dispatch "devtools-http-response" nil t)
(transient-define-prefix devtools-http-response-dispatch ()
  "Show the commands of an HTTP response buffer.
Those that would not work now are faded and do nothing."
  [["Request"
    ("RET" "Go to the request in its file" devtools-http-response-visit-request
     :inapt-if devtools-http-response--no-location-p)
    ("C-c C-r" "Go back to the request file" devtools-http-response-switch-to-file
     :inapt-if devtools-http-response--no-file-p)
    ("g" "Send again" devtools-http-response-rerun
     :inapt-if devtools-http-response--no-rerun-p)
    ("k" "Cancel the running request" devtools-http-response-cancel
     :inapt-if devtools-http-response--not-running-p)]
   ["Response"
    ("h" "Show or hide the headers" devtools-http-response-toggle-headers
     :inapt-if devtools-http-response--no-response-p)
    ("w" "Copy the value at point, the body, the region or the error" devtools-http-response-copy
     :inapt-if devtools-http-response--nothing-to-copy-p)
    ("W" "Copy the whole response" devtools-http-response-copy-all
     :inapt-if devtools-http-response--no-response-p)
    ("t" "Pin or unpin it, kept until deleted" devtools-http-response-toggle-pin
     :if devtools-http-response--saved-p)
    ("q" devtools-http-response-quit :description devtools-http-response--quit-description)]])

;;; Mode

(defvar-keymap devtools-http-response-mode-map
  "?" #'devtools-http-response-dispatch
  "RET" #'devtools-http-response-visit-request
  "g" #'devtools-http-response-rerun
  "h" #'devtools-http-response-toggle-headers
  "k" #'devtools-http-response-cancel
  "w" #'devtools-http-response-copy
  "W" #'devtools-http-response-copy-all
  "t" #'devtools-http-response-toggle-pin
  "C-c C-r" #'devtools-http-response-switch-to-file
  "q" #'devtools-http-response-quit)

(define-derived-mode devtools-http-response-mode special-mode "HTTP-Response"
  "The response to an HTTP request of a devtools request file.
\\{devtools-http-response-mode-map}"
  (setq header-line-format '(:eval (devtools-http-response--header-line))
        devtools-http-response--show-headers devtools-http-response-show-headers)
  (add-hook 'kill-buffer-hook #'devtools-http-response--stop-timer nil t))

(provide 'devtools-http-response)
;;; devtools-http-response.el ends here
