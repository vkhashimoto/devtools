;;; devtools-http-response.el --- Response buffer of HTTP requests  -*- lexical-binding: t; -*-

;;; Commentary:

;; Each request file has a response buffer, *HTTP Response: ENV/API*
;; (or ENV/API/NAME for a named file), showing the latest response: its
;; status line, headers (h shows or hides them) and body, JSON indented
;; and highlighted.  The header line has the request, the status, how
;; long it took and the body's size.  g sends the same request again, as
;; it was sent, k cancels it while it runs.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'devtools-profiles)

(declare-function js-json-mode "js")
(declare-function devtools-sql-format-timeout "devtools-sql" (ms))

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
  :request   the request as sent, see `devtools-http-resolve-request'
  :rerun     function sending it again
  :run       token of the latest send; a reply for another one is stale
  :state     `running', `done' or `error'
  :response  the server's reply, once `done'
  :error     the error plist, once `error'
  :elapsed   seconds the request took, as Emacs saw it.")

(defvar-local devtools-http-response--cancel-function nil
  "Function cancelling the request running, or nil.")

(defvar-local devtools-http-response--show-headers nil
  "Non-nil when this buffer shows the response headers.")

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
         (timeout (plist-get request :timeout)))
    (concat (devtools-profile-label (plist-get info :profile))
            " " (plist-get (plist-get info :api) :name)
            (when-let* ((name (plist-get info :name))) (concat "/" name))
            "  " (propertize (plist-get request :method) 'face 'font-lock-keyword-face)
            " " (plist-get request :url)
            (pcase (plist-get info :state)
              ('running (propertize "  sending…" 'face 'shadow))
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
          (t (insert (devtools-http-response--format-body
                      body (devtools-http-response--header headers "Content-Type")))))
         (when (eq (plist-get response :truncated) t)
           (insert (propertize (format "\n[truncated after %s, see `devtools-http-max-body-size']"
                                       (devtools-http-response--size-text (plist-get response :size)))
                               'font-lock-face 'warning)))
         (unless (bolp) (insert "\n")))))
    (goto-char (point-min))))

(defun devtools-http-response-start (api profile request name rerun)
  "Show REQUEST to API in PROFILE as being sent; return its response buffer.
NAME is the request file's name, nil for the default file.  RERUN is
called with no argument to send it again."
  (with-current-buffer (get-buffer-create (devtools-http-response-buffer-name api profile name))
    (unless (derived-mode-p 'devtools-http-response-mode)
      (devtools-http-response-mode))
    (setq devtools-http-response--info
          (list :profile profile :api api :name name :request request :rerun rerun
                :state 'running)
          devtools-http-response--cancel-function nil)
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
      (devtools-http-response--render))))

(defun devtools-http-response-rerun ()
  "Send the request of this buffer again, as it was sent."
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

(defvar-keymap devtools-http-response-mode-map
  "g" #'devtools-http-response-rerun
  "h" #'devtools-http-response-toggle-headers
  "k" #'devtools-http-response-cancel)

(define-derived-mode devtools-http-response-mode special-mode "HTTP-Response"
  "The response to an HTTP request of a devtools request file.
\\{devtools-http-response-mode-map}"
  (setq header-line-format '(:eval (devtools-http-response--header-line))
        devtools-http-response--show-headers devtools-http-response-show-headers))

(provide 'devtools-http-response)
;;; devtools-http-response.el ends here
