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
;; RET goes to the request's block in its file.  w copies the body (the
;; region, if active), W the whole response: status line, headers, a
;; blank line and the body.  A binary body is never copied.  ? shows
;; these commands in a menu, those that would not work now faded.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'pulse)
(require 'transient)
(require 'devtools-profiles)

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

(defcustom devtools-http-response-time-format "%T"
  "How the header line of response buffers shows when a request was sent.
A `format-time-string' format; for a request sent before today, the
date comes first, as \"%F \"."
  :type 'string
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
  :rerun     function sending it again, its function calls made anew
  :resent    the status it was sent again after, its cached values dropped
  :dropped   how many cached values the response dropped, if any
  :run       token of the latest send; a reply for another one is stale
  :started   when it was sent, a float time, after its function calls
  :state     `running', `done' or `error'
  :response  the server's reply, once `done'
  :error     the error plist, once `error'
  :elapsed   seconds the request took, as Emacs saw it.")

(defvar-local devtools-http-response--cancel-function nil
  "Function cancelling the request running, or nil.")

(defvar-local devtools-http-response--show-headers nil
  "Non-nil when this buffer shows the response headers.")

(defvar-local devtools-http-response--timer nil
  "Timer refreshing the header line each second while the request runs, or nil.")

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

(defun devtools-http-response--running-text (started now)
  "Return how long a request sent at STARTED has run at NOW: 3s, 2min 05s.
Nil before a second has passed.  Both are float times."
  (let ((seconds (floor (- now started))))
    (cond ((< seconds 1) nil)
          ((< seconds 60) (format "%ds" seconds))
          (t (format "%dmin %02ds" (/ seconds 60) (% seconds 60))))))

(defun devtools-http-response--sent-text (started now)
  "Return when a request was sent, STARTED, as of NOW, both float times.
See `devtools-http-response-time-format'."
  (format-time-string (if (equal (format-time-string "%F" started) (format-time-string "%F" now))
                          devtools-http-response-time-format
                        (concat "%F " devtools-http-response-time-format))
                      started))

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
            "  " (propertize (plist-get request :method) 'face 'font-lock-keyword-face)
            " " (plist-get request :url)
            (pcase (plist-get info :state)
              ('running
               (propertize (concat "  sending…"
                                   (when-let* ((running (devtools-http-response--running-text started now)))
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
            (propertize (concat "  sent " (devtools-http-response--sent-text started now)) 'face 'shadow)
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

(defun devtools-http-response--format-body (body content-type)
  "Return BODY as shown for CONTENT-TYPE: JSON indented and highlighted.
Other bodies, and JSON over `devtools-http-response-format-max-size',
show as they came."
  (if (and content-type
           (string-match-p "[/+]json\\b" content-type)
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
  (when devtools-http-response--timer
    (cancel-timer devtools-http-response--timer)
    (setq devtools-http-response--timer nil)))

(defun devtools-http-response--tick (buffer timer)
  "Refresh the header line of the response BUFFER, if shown, while it waits.
Once BUFFER is gone or no longer waits, cancel TIMER, the one calling
this."
  (if (and (buffer-live-p buffer)
           (eq (plist-get (buffer-local-value 'devtools-http-response--info buffer) :state) 'running))
      ;; Hidden, its header line is made anew when it shows.
      (when (get-buffer-window buffer 'visible)
        (with-current-buffer buffer (force-mode-line-update)))
    (cancel-timer timer)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (eq devtools-http-response--timer timer)
          (setq devtools-http-response--timer nil))))))

(defun devtools-http-response--start-timer ()
  "Refresh the header line of this buffer each second while its request runs."
  (devtools-http-response--stop-timer)
  (let ((buffer (current-buffer))
        (timer nil))
    (setq timer (run-at-time 1 1 (lambda () (devtools-http-response--tick buffer timer)))
          devtools-http-response--timer timer)))

(defun devtools-http-response-start (api profile request name rerun &optional location started)
  "Show REQUEST to API in PROFILE as being sent; return its response buffer.
NAME is the request file's name, nil for the default file.  RERUN is
called with no argument to send it again.  LOCATION, a plist (:file
:line :marker :text), is where the request's block is in its file, if
it came from one; :marker is optional, see `devtools-http-execute'.
STARTED, a float time (default now), is when it was sent: the header
line shows it, and the seconds since while it runs."
  (with-current-buffer (get-buffer-create (devtools-http-response-buffer-name api profile name))
    (unless (derived-mode-p 'devtools-http-response-mode)
      (devtools-http-response-mode))
    (setq devtools-http-response--info
          (list :profile profile :api api :name name :request request :rerun rerun
                :location location :started (or started (float-time)) :state 'running)
          devtools-http-response--cancel-function nil)
    (devtools-http-response--start-timer)
    (devtools-http-response--render)
    (display-buffer (current-buffer))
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

(defun devtools-http-response-toggle-headers ()
  "Show or hide the response headers."
  (interactive)
  (setq devtools-http-response--show-headers (not devtools-http-response--show-headers))
  (devtools-http-response--render))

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

;;; Copying

(defun devtools-http-response--binary-p ()
  "Return non-nil if the response's body is binary, so not shown."
  (eq (plist-get (plist-get devtools-http-response--info :response) :binary) t))

(defun devtools-http-response--body-text ()
  "Return the body as this buffer shows it, without properties, or nil."
  (when-let* ((start (text-property-any (point-min) (point-max) 'devtools-http-response-body t)))
    (buffer-substring-no-properties
     start (next-single-property-change start 'devtools-http-response-body nil (point-max)))))

(defun devtools-http-response--truncated-text ()
  "Return \" (truncated)\" if the response's body was cut, else \"\"."
  (if (eq (plist-get (plist-get devtools-http-response--info :response) :truncated) t)
      " (truncated)"
    ""))

(defun devtools-http-response-copy ()
  "Copy the body of the response, as shown, or the region if active.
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

(defun devtools-http-response--no-rerun-p ()
  "Return non-nil if there is no request to send again."
  (not (plist-get devtools-http-response--info :rerun)))

(defun devtools-http-response--not-running-p ()
  "Return non-nil if this response's request is not running, so nothing to cancel."
  (not (eq (plist-get devtools-http-response--info :state) 'running)))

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
    ("g" "Send again" devtools-http-response-rerun
     :inapt-if devtools-http-response--no-rerun-p)
    ("k" "Cancel the running request" devtools-http-response-cancel
     :inapt-if devtools-http-response--not-running-p)]
   ["Response"
    ("h" "Show or hide the headers" devtools-http-response-toggle-headers
     :inapt-if devtools-http-response--no-response-p)
    ("w" "Copy the body, the region or the error" devtools-http-response-copy
     :inapt-if devtools-http-response--nothing-to-copy-p)
    ("W" "Copy the whole response" devtools-http-response-copy-all
     :inapt-if devtools-http-response--no-response-p)
    ("q" "Close window" quit-window)]])

;;; Mode

(defvar-keymap devtools-http-response-mode-map
  "?" #'devtools-http-response-dispatch
  "RET" #'devtools-http-response-visit-request
  "g" #'devtools-http-response-rerun
  "h" #'devtools-http-response-toggle-headers
  "k" #'devtools-http-response-cancel
  "w" #'devtools-http-response-copy
  "W" #'devtools-http-response-copy-all)

(define-derived-mode devtools-http-response-mode special-mode "HTTP-Response"
  "The response to an HTTP request of a devtools request file.
\\{devtools-http-response-mode-map}"
  (setq header-line-format '(:eval (devtools-http-response--header-line))
        devtools-http-response--show-headers devtools-http-response-show-headers)
  (add-hook 'kill-buffer-hook #'devtools-http-response--stop-timer nil t))

(provide 'devtools-http-response)
;;; devtools-http-response.el ends here
