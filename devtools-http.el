;;; devtools-http.el --- HTTP requests per environment  -*- lexical-binding: t; -*-

;;; Commentary:

;; Each profile lists its HTTP APIs under :http:
;;
;;   (:name "api" :base-url "https://api.staging.internal"
;;    :headers (("Accept" . "application/json")) :auth bearer)
;;
;; `devtools-http-request' opens a request file per environment and API,
;; ENV/API.http, or ENV/API/NAME.http, under
;; `devtools-http-request-directory'.  A request goes in a block, from a
;; ## DESCRIPTION line to a #! line, as a query does from --# to --! in
;; a query file; blank lines separate its headers from its body, so there
;; is no request outside a block:
;;
;;   ## Create an order
;;   #@ customer = acme
;;   POST /orders
;;   Content-Type: application/json
;;
;;   {"customer": "{{customer}}"}
;;   #!
;;
;; C-c C-c sends the request of the block at point through devtools-server
;; and shows the response in a response buffer, see
;; `devtools-http-response-mode'; C-c C-k cancels it.
;;
;; Parameters, {{name}}, work as in query files (see
;; devtools-sql-parameters.el): #@ name = value or @name = value lines
;; give them values, inside a block for that request, outside blocks once
;; run on their own (C-c C-c on them), which binds them for the file.
;; #@@ lines are settings, overriding the API's keys (parameters never
;; do): base-url, timeout, auth (bearer, basic or none), auth-login (the
;; login of the auth-source entry to use) and insecure (true or false);
;; inside a block for it, outside blocks for the
;; requests below them.  Their values may hold {{name}} too.
;; invalidate-on and resend are read and checked, and kept in the
;; request, for functions' cached values.  See
;; `devtools-http-resolve-request'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'auth-source)
(require 'pulse)
(require 'url-parse)
(require 'devtools-profiles)
(require 'devtools-server)
(require 'devtools-sql)
(require 'devtools-http-response)

(defcustom devtools-http-request-directory (locate-user-emacs-file "devtools/http/")
  "Directory for request files, one per environment and API."
  :type 'directory
  :group 'devtools)

(defcustom devtools-http-max-body-size (* 10 1024 1024)
  "Largest response body read, in bytes; the rest is dropped."
  :type 'natnum
  :group 'devtools)

(defvar-local devtools-http-api nil
  "API plist of the current request file.")
(put 'devtools-http-api 'permanent-local t)

(defvar-local devtools-http-profile nil
  "Profile name of the current request file.")
(put 'devtools-http-profile 'permanent-local t)

(defvar-local devtools-http-request-name nil
  "Name of this request file, or nil for its API's default file.")
(put 'devtools-http-request-name 'permanent-local t)

(defvar-local devtools-http-parameters-bound nil
  "Parameters bound in this request file, an alist of (NAME . VALUE).
Running a #@ or @ NAME = VALUE line outside blocks on its own
\(\\[devtools-http-send] on it, or on a region of such lines) binds it until
@unset, the end of the buffer or \\[devtools-http-parameters-clear].")
(put 'devtools-http-parameters-bound 'permanent-local t)

;;; APIs and environments

(defun devtools-http--apis (&optional profile)
  "Return the HTTP APIs of PROFILE."
  (or (devtools-env :http profile)
      (user-error "Environment `%s' has no :http APIs"
                  (or profile (devtools-current-profile)))))

(defun devtools-http--buffer-context ()
  "Return (PROFILE . API) of the current request or response buffer.
Return nil elsewhere, or if PROFILE is no longer in the profiles."
  (let ((context (cond (devtools-http-api
                        (cons devtools-http-profile devtools-http-api))
                       (devtools-http-response--info
                        (cons (plist-get devtools-http-response--info :profile)
                              (plist-get devtools-http-response--info :api))))))
    (and (car context) (assq (car context) devtools-profiles) context)))

(defun devtools-http-command-profile ()
  "Return the environment for an HTTP command run now.
That is the one chosen for this command in the menu, if any, else the
current buffer's environment in a request or response buffer, else
that of `devtools-sql-command-profile'."
  (or (and devtools-sql-command-profile-function
           (funcall devtools-sql-command-profile-function))
      (car (devtools-http--buffer-context))
      (devtools-sql-command-profile)))

(defun devtools-http--read-api (&optional profile)
  "Pick an HTTP API of PROFILE, by default `devtools-http-command-profile'.
The current buffer's API, when of PROFILE, is the default choice."
  (let* ((profile (or profile (devtools-http-command-profile)))
         (apis (devtools-http--apis profile))
         (context (devtools-http--buffer-context))
         (default (and (eq (car context) profile) (plist-get (cdr context) :name))))
    (if (length= apis 1)
        (car apis)
      (let* ((find (lambda (name)
                     (seq-find (lambda (api) (equal (plist-get api :name) name)) apis)))
             (completion-extra-properties
              `(:annotation-function
                ,(lambda (name)
                   (propertize (concat "  " (or (plist-get (funcall find name) :base-url) ""))
                               'face 'completions-annotations)))))
        (funcall find (completing-read
                       (format-prompt "API [%s]" default profile)
                       (mapcar (lambda (api) (plist-get api :name)) apis)
                       nil t nil nil default))))))

(defun devtools-http--current-api (api profile)
  "Return API as PROFILE currently defines it, found by name.
Request files keep the API they were linked with; the profile may have
been edited since.  Return API if it is no longer there."
  (or (seq-find (lambda (a) (equal (plist-get a :name) (plist-get api :name)))
                (plist-get (cdr (assq profile devtools-profiles)) :http))
      api))

;;; Request files

(defun devtools-http--request-file (api profile &optional name)
  "Return the request file of API in PROFILE.
That is PROFILE/API.http, or PROFILE/API/NAME.http given NAME."
  (expand-file-name (if name
                        (format "%s/%s/%s.http" profile (plist-get api :name) name)
                      (format "%s/%s.http" profile (plist-get api :name)))
                    devtools-http-request-directory))

(defun devtools-http--request-names (api profile)
  "Return the names of the request files of API in PROFILE.
The default file is not among them."
  (let ((dir (file-name-sans-extension (devtools-http--request-file api profile))))
    (and (file-directory-p dir)
         (mapcar #'file-name-base (directory-files dir nil "\\.http\\'")))))

(defun devtools-http--read-request-name (api profile)
  "Ask for the name of a request file of API in PROFILE, new or existing.
A \".http\" typed at the end is dropped: the file gets it anyway."
  (let ((name (string-remove-suffix
               ".http"
               (string-trim
                (completing-read (format "Request file of %s/%s: " profile (plist-get api :name))
                                 (devtools-http--request-names api profile))))))
    (when (or (string-empty-p name) (string-search "/" name))
      (user-error "A request file name cannot be empty or contain a slash"))
    name))

;;;###autoload
(defun devtools-http-request (api &optional name description profile)
  "Open a request file of API in PROFILE.
Without NAME, the API's default file; with NAME, its file NAME, created
if new, with DESCRIPTION as its first line.  PROFILE defaults to the
current environment; interactively, to `devtools-http-command-profile'.
Interactively, a prefix argument asks for NAME, and for DESCRIPTION if
the file is new.  \\<devtools-http-request-mode-map>\\[devtools-http-send] sends the request of the ## ... #! block at point."
  (interactive
   (let* ((profile (devtools-http-command-profile))
          (api (devtools-http--read-api profile))
          (name (and current-prefix-arg (devtools-http--read-request-name api profile))))
     (list api name
           (and name (not (file-exists-p (devtools-http--request-file api profile name)))
                (read-string "Description (first line of the file): "))
           profile)))
  (let* ((profile (or profile (devtools-current-profile)))
         (file (devtools-http--request-file api profile name))
         (created (and name description (not (string-blank-p description))
                       (not (file-exists-p file)))))
    (make-directory (file-name-directory file) t)
    (when created
      (write-region (format "# %s\n\n" (string-trim description)) nil file nil 'silent))
    (prog1 (find-file file)
      (devtools-http--link-request-buffer api profile name)
      (when created
        (goto-char (point-max))))))

;;;###autoload
(defun devtools-http-request-named ()
  "Open a named request file of an API, new or existing.
Like `devtools-http-request' with a prefix argument."
  (interactive)
  (let ((current-prefix-arg '(4)))
    (call-interactively #'devtools-http-request)))

(defun devtools-http--header-line ()
  "Header line showing which environment and API a request file targets."
  (when devtools-http-api
    (let ((api (devtools-http--current-api devtools-http-api devtools-http-profile)))
      (concat (devtools-profile-label devtools-http-profile)
              " " (plist-get api :name)
              (when devtools-http-request-name (concat "/" devtools-http-request-name))
              (when-let* ((base (plist-get api :base-url)))
                (concat "  " (propertize base 'face 'shadow)))
              ;; Bound parameters, so their values are never a surprise.
              (when devtools-http-parameters-bound
                (propertize (concat "  " (mapconcat (pcase-lambda (`(,name . ,value))
                                                      (format "%s=%s" name value))
                                                    (reverse devtools-http-parameters-bound) " "))
                            'face 'font-lock-constant-face))))))

(defun devtools-http--link-request-buffer (api profile &optional name)
  "Make the current buffer send its requests to API in PROFILE.
NAME is the request file's name, nil for the default file."
  (unless (derived-mode-p 'devtools-http-mode)
    (devtools-http-mode))
  (setq devtools-http-api api
        devtools-http-profile profile
        devtools-http-request-name name
        header-line-format '(:eval (devtools-http--header-line)))
  (devtools-http-request-mode 1))

(defun devtools-http-link-request-file ()
  "Link a file under `devtools-http-request-directory' to its API.
Files are PROFILE/API.http or PROFILE/API/NAME.http; for `find-file-hook'."
  (when-let* ((file buffer-file-name)
              ((string-suffix-p ".http" file))
              (dir (file-name-as-directory (expand-file-name devtools-http-request-directory)))
              ((string-prefix-p dir (expand-file-name file)))
              (parts (split-string (file-relative-name file dir) "/"))
              ((memq (length parts) '(2 3)))
              (profile (intern (car parts)))
              ((assq profile devtools-profiles))
              (api-name (if (length= parts 2) (file-name-base (cadr parts)) (cadr parts)))
              (api (seq-find (lambda (a) (equal (plist-get a :name) api-name))
                             (devtools-env :http profile))))
    (devtools-http--link-request-buffer api profile
                                        (and (length= parts 3) (file-name-base (nth 2 parts))))))

;;; Blocks

(defconst devtools-http--block-start-regexp "^[ \t]*##+[ \t]*\\(.*?\\)[ \t]*$"
  "A line starting a request block: ## DESCRIPTION.")

(defconst devtools-http--block-end-regexp "^[ \t]*#!"
  "A line ending a request block.")

(defconst devtools-http--block-marker-regexp "^[ \t]*\\(?:##\\|#!\\)"
  "A line starting or ending a request block.")

(defun devtools-http--block-at (pos)
  "Return the block from a ## line to a #! line around POS.
That is (START END), START being the ## line's start and END the #!
line's end; (START) if the block has no #! line, the next ## line or
the end of the buffer coming first; nil if POS is in no block."
  (save-excursion
    (goto-char pos)
    (forward-line 0)
    ;; On a #! line, the block is the one above it.
    (when (or (not (looking-at devtools-http--block-end-regexp))
              (zerop (forward-line -1)))
      (end-of-line)
      (when (and (re-search-backward devtools-http--block-marker-regexp nil t)
                 (looking-at devtools-http--block-start-regexp))
        (let ((start (point)))
          (forward-line 1)
          (if (and (re-search-forward devtools-http--block-marker-regexp nil t)
                   (progn (forward-line 0) (looking-at devtools-http--block-end-regexp)))
              (list start (line-end-position))
            (list start)))))))

(defun devtools-http--block-bounds ()
  "Return (START END) of the block at point.
Signal a `user-error' if point is in no block, or in one without #!."
  (pcase (devtools-http--block-at (point))
    (`(,start ,end) (list start end))
    (`(,_) (user-error "This ## block has no #! line ending it"))
    (_ (user-error "Not in a request block: a request goes between a ## line and a #! line"))))

;;; Parameters and settings

(defconst devtools-http--variable-line-regexp
  (concat "[ \t]*\\(#@@\\|#@\\|@\\)[ \t]*"
          "\\([[:alpha:]_][[:alnum:]_-]*\\)[ \t]*=[ \t]*\\(.*?\\)[ \t]*$")
  "A parameter line (#@ or @ NAME = VALUE) or a setting line (#@@).")

(defconst devtools-http--unset-line-regexp
  "[ \t]*@unset[ \t]+\\([[:alpha:]_][[:alnum:]_-]*\\)[ \t]*$"
  "An @unset NAME line, unbinding a parameter.")

(defconst devtools-http--reference-regexp
  "{{[ \t]*\\([[:alpha:]_][[:alnum:]_-]*\\)[ \t]*}}"
  "A {{NAME}} reference to a parameter.")

(defconst devtools-http--settings
  '("base-url" "timeout" "auth" "auth-login" "insecure" "invalidate-on" "resend")
  "Names of the #@@ settings.")

(defun devtools-http--variable-line ()
  "Return (KIND NAME VALUE) of the variable line at point, or nil.
KIND is `parameter' (#@ or @) or `setting' (#@@)."
  (let ((case-fold-search t))
    (when (looking-at devtools-http--variable-line-regexp)
      (list (if (equal (match-string 1) "#@@") 'setting 'parameter)
            (match-string-no-properties 2)
            (match-string-no-properties 3)))))

(defun devtools-http--latest (lines kind)
  "Return the (NAME . VALUE) of LINES of KIND, latest first, one per name.
LINES are (KIND NAME VALUE), in the order of the file."
  (let (values)
    (pcase-dolist (`(,line-kind ,name ,value) lines)
      (when (eq line-kind kind)
        (push (cons name value) values)))
    (seq-uniq values (lambda (a b) (string-equal-ignore-case (car a) (car b))))))

(defun devtools-http--file-settings (limit)
  "Return the #@@ lines outside blocks before LIMIT, as (KIND NAME VALUE)."
  (save-excursion
    (goto-char (point-min))
    (let (in-block lines)
      (while (< (point) limit)
        (cond ((looking-at devtools-http--block-start-regexp) (setq in-block t))
              ((looking-at devtools-http--block-end-regexp) (setq in-block nil))
              ((not in-block)
               (when-let* ((line (devtools-http--variable-line))
                           ((eq (car line) 'setting)))
                 (push line lines))))
        (forward-line 1))
      (nreverse lines))))

(defun devtools-http--set-lines (start end)
  "Return the parameter lines between START and END, in order.
That is #@ and @ NAME = VALUE lines, and @unset NAME ones.  Each is
\(NAME . VALUE), VALUE nil for @unset.  Nil if there is any other line
there than those and blank ones."
  (save-excursion
    (goto-char start)
    (forward-line 0)
    (let ((case-fold-search t)
          (ok t)
          lines)
      (while (and ok (< (point) end))
        (let ((line (devtools-http--variable-line)))
          (cond ((looking-at "[ \t]*$"))
                ((eq (car line) 'parameter)
                 (push (cons (nth 1 line) (nth 2 line)) lines))
                ((looking-at devtools-http--unset-line-regexp)
                 (push (cons (match-string-no-properties 1) nil) lines))
                (t (setq ok nil))))
        (forward-line 1))
      (and ok (nreverse lines)))))

(defun devtools-http-parameters-run-set (start end)
  "Bind the parameters of the #@ and @ lines between START and END.
@unset NAME lines unbind theirs.  Do it only if those are the only lines
there, blank ones aside, and return non-nil; else return nil."
  (when-let* ((lines (devtools-http--set-lines start end)))
    (pcase-dolist (`(,name . ,value) lines)
      (setq devtools-http-parameters-bound
            (seq-remove (lambda (bound) (string-equal-ignore-case (car bound) name))
                        devtools-http-parameters-bound))
      (when value
        (push (cons name value) devtools-http-parameters-bound)))
    (force-mode-line-update)
    (message "%s" (mapconcat (pcase-lambda (`(,name . ,value))
                               (if value (format "Bound %s = %s" name value) (format "Unbound %s" name)))
                             lines "; "))
    t))

(defun devtools-http-parameters-clear ()
  "Unbind every parameter bound in this request file."
  (interactive)
  (setq devtools-http-parameters-bound nil)
  (force-mode-line-update)
  (message "No parameters bound"))

;;; Reading a request

(defun devtools-http--parse-block (start end)
  "Read the request of the block from START, its ## line, to END, its #!.
Return a plist:
  :lines    its parameter and setting lines, (KIND NAME VALUE)
  :method   the method, GET if the request line has none
  :url      the URL as written
  :headers  the headers, (NAME . VALUE)
  :body     the body as written, nil if none.
Parameter, setting and # comment lines come before the request line;
comment lines may come among the headers too.  The body, after the
blank line ending the headers, is everything up to the #! line.
Signal a `user-error' if there is no request line, or a line among the
headers is not NAME: VALUE."
  (save-excursion
    (goto-char start)
    (forward-line 1)
    (let ((case-fold-search nil)
          (limit (save-excursion (goto-char end) (line-beginning-position)))
          (state 'preamble)
          lines method url headers body-start)
      (while (and (< (point) limit) (not body-start))
        (let ((text (buffer-substring-no-properties (point) (line-end-position))))
          (pcase state
            ('preamble
             (cond
              ((string-match-p "\\`[ \t]*\\'" text))
              ((devtools-http--variable-line) (push (devtools-http--variable-line) lines))
              ((let ((case-fold-search t)) (looking-at devtools-http--unset-line-regexp))
               (user-error "@unset works outside blocks only, run on its own: %s" (string-trim text)))
              ((string-match-p "\\`[ \t]*#" text))
              ((string-match "\\`[ \t]*\\([A-Z]+\\)[ \t]+\\([^ \t]+\\)\\(?:[ \t]+HTTP/[0-9.]+\\)?[ \t]*\\'" text)
               (setq method (match-string 1 text) url (match-string 2 text) state 'headers))
              ((string-match "\\`[ \t]*\\(\\(?:https?://\\|/\\|{{\\)[^ \t]*\\)[ \t]*\\'" text)
               (setq method "GET" url (match-string 1 text) state 'headers))
              (t (user-error "Not a request line (METHOD URL): %s" (string-trim text)))))
            ('headers
             (cond
              ((string-match-p "\\`[ \t]*\\'" text) (setq body-start (line-beginning-position 2)))
              ((string-match-p "\\`[ \t]*#" text))
              ((string-match "\\`[ \t]*\\([!#$%&'*+.^_`|~[:alnum:]-]+\\)[ \t]*:[ \t]*\\(.*?\\)[ \t]*\\'" text)
               (push (cons (match-string 1 text) (match-string 2 text)) headers))
              (t (user-error "Not a header (Name: value): %s; a blank line goes before the body"
                             (string-trim text)))))))
        (forward-line 1))
      (unless method
        (user-error "No request in this block: a METHOD URL line goes after the ## line"))
      (let ((body (and body-start
                       (< body-start limit)
                       (string-trim-right (buffer-substring-no-properties body-start limit)))))
        (list :lines (nreverse lines) :method method :url url :headers (nreverse headers)
              :body (and body (not (string-empty-p body)) body))))))

(defun devtools-http--default-timeout (api profile)
  "Return the timeout of requests to API in PROFILE, in milliseconds, or nil.
That is the :request-timeout of API, as PROFILE defines it now, else
PROFILE's; 0, \"none\" or nil in API means no limit, whatever PROFILE
says."
  (let ((plist (cdr (assq profile devtools-profiles)))
        (api (devtools-http--current-api api profile)))
    (if (plist-member api :request-timeout)
        (devtools-sql-parse-timeout (plist-get api :request-timeout)
                                    (format ":request-timeout of %s/%s" profile (plist-get api :name)))
      (devtools-sql-parse-timeout (plist-get plist :request-timeout)
                                  (format ":request-timeout of %s" profile)))))

(defun devtools-http--url (url base api-label)
  "Return URL, joined to BASE unless it is absolute.
API-LABEL names the API in the error if a relative URL has no BASE."
  (cond ((string-match-p "\\`https?://" url) url)
        ((or (null base) (string-empty-p base))
         (user-error "%s is relative, and %s has no :base-url; give one, or #@@ base-url = https://..."
                     url api-label))
        (t (concat (string-remove-suffix "/" base) (if (string-prefix-p "/" url) "" "/") url))))

(defun devtools-http--authorization (auth url &optional login)
  "Return the Authorization header AUTH asks for, for URL, or nil.
AUTH is `bearer' (the secret as a bearer token), `basic' (login and
secret), both found in auth-source by URL's host and port, or nil.
With LOGIN, only an entry with that login is used; without, the first
for the host and port, whatever its login."
  (when auth
    (let* ((parsed (url-generic-parse-url url))
           (host (url-host parsed))
           (port (url-portspec parsed))
           (found (car (apply #'auth-source-search :host host :max 1 :require '(:secret)
                              (append (and port (list :port (number-to-string port)))
                                      (and login (list :user login))))))
           (secret (plist-get found :secret))
           (secret (if (functionp secret) (funcall secret) secret)))
      (unless secret
        (user-error "No %s credentials for %s%s in auth-source; add: machine %s%s login %s password ..."
                    auth host (if login (format " with login %s" login) "")
                    host (if port (format " port %d" port) "")
                    (or login (if (eq auth 'basic) "USER" "token"))))
      (if (eq auth 'bearer)
          (concat "Bearer " secret)
        (concat "Basic " (base64-encode-string
                          (encode-coding-string (concat (or (plist-get found :user) "") ":" secret)
                                                'utf-8)
                          t))))))

(defun devtools-http--expand (text values)
  "Return TEXT with its {{name}} references replaced by their values.
VALUES is an alist of (NAME . VALUE), names compared ignoring case.  A
reference without a value is left as written, as {{$guid}} is: see
`devtools-http--check-parameters'.  The URL, headers and body of a
request, and the values of its settings, are all expanded here."
  (replace-regexp-in-string
   devtools-http--reference-regexp
   (lambda (reference)
     (if-let* ((cell (assoc-string (match-string 1 reference) values t)))
         (cdr cell)
       reference))
   text t t))

(defun devtools-http--check-parameters (texts values)
  "Signal a `user-error' if a {{name}} in TEXTS has no value in VALUES.
TEXTS are strings, or nil; the message names every such parameter."
  (let (missing)
    (dolist (text texts)
      (let ((pos 0))
        (while (and text (string-match devtools-http--reference-regexp text pos))
          (unless (assoc-string (match-string 1 text) values t)
            (push (match-string 1 text) missing))
          (setq pos (match-end 0)))))
    (when missing
      (let ((missing (seq-uniq (nreverse missing) #'string-equal-ignore-case)))
        (user-error "No value for the parameter%s %s; set %s with #@ %s = value in the block, or bind %s with %s on such a line outside blocks"
                    (if (cdr missing) "s" "") (string-join missing ", ")
                    (if (cdr missing) "them" "it") (car missing)
                    (if (cdr missing) "them" "it")
                    (substitute-command-keys "\\<devtools-http-request-mode-map>\\[devtools-http-send]"))))))

;;; Settings

(defun devtools-http--settings-in-force (lines start)
  "Return the #@@ settings in force for the block from START.
LINES are the block's parameter and setting lines, (KIND NAME VALUE).
Each setting is (NAME . VALUE), VALUE as written: the block's own,
else the latest outside blocks above START.  Signal a `user-error' if
one is unknown."
  (let ((settings (seq-uniq (append (devtools-http--latest lines 'setting)
                                    (devtools-http--latest (devtools-http--file-settings start)
                                                           'setting))
                            (lambda (a b) (string-equal-ignore-case (car a) (car b))))))
    (pcase-dolist (`(,name . ,_) settings)
      (unless (member-ignore-case name devtools-http--settings)
        (user-error "Unknown setting #@@ %s; the settings are %s"
                    name (string-join devtools-http--settings ", "))))
    settings))

(defun devtools-http--boolean-setting (name value)
  "Return the boolean VALUE of the setting NAME, t or nil.
true and yes are t, false and no nil, case aside; signal a `user-error'
for anything else."
  (cond ((member-ignore-case value '("true" "yes")) t)
        ((member-ignore-case value '("false" "no")) nil)
        (t (user-error "Invalid #@@ %s `%s': use true or false (or yes or no)" name value))))

(defun devtools-http--read-call (text pos values where)
  "Read the function call (FN ARG ...) starting at POS in TEXT.
Return (CALL . END), END being where it ends in TEXT.  An argument is
a string, a number, a symbol, or a {{name}} reference, replaced by its
value in VALUES as one string, spaces and all.  The call is only read,
not made.  WHERE names where it is written, for errors: signal a
`user-error' if the call is unbalanced, or an argument is anything else."
  (pcase-let* ((`(,call . ,end)
                (condition-case nil
                    (read-from-string text pos)
                  ((end-of-file invalid-read-syntax)
                   (user-error "Unbalanced or invalid call in %s: %s" where (substring text pos)))))
               (written (substring text pos end)))
    (unless (and (proper-list-p call) (car call) (symbolp (car call)))
      (user-error "Not a function call, (FN ARG ...), in %s: %s" where written))
    (cons (cons (car call)
                (mapcar (lambda (arg)
                          (let ((name (and (symbolp arg) (symbol-name arg))))
                            (cond ((and name (string-match (concat "\\`" devtools-http--reference-regexp "\\'")
                                                           name))
                                   (cdr (assoc-string (match-string 1 name) values t)))
                                  ((and name (string-match-p "{{\\|}}" name))
                                   (user-error "Write {{name}} without spaces in a call, in %s: %s"
                                               where written))
                                  ((or (stringp arg) (numberp arg) (symbolp arg)) arg)
                                  (t (user-error "Arguments are strings, numbers, symbols or {{name}}, in %s: %s"
                                                 where written)))))
                        (cdr call)))
          end)))

(defun devtools-http--invalidate-on-setting (value values)
  "Return what the #@@ invalidate-on VALUE lists.
VALUE holds statuses (401), status classes (5xx) and function calls
\((token-expired-p)), mixed, separated by spaces or commas; empty or
none, nothing.  The result is a list of those: statuses as numbers,
classes as symbols such as 5xx, calls as lists, see
`devtools-http--read-call'.  Outside calls, the text goes through
`devtools-http--expand' with VALUES first.  Signal a `user-error' for
anything else."
  (unless (string-equal-ignore-case value "none")
    (let ((pos 0) (from 0) items)
      (cl-flet ((words (to)
                  (dolist (word (split-string (devtools-http--expand (substring value from to) values)
                                              "[ \t,]+" t))
                    (push (cond ((string-match-p "\\`[1-5][0-9][0-9]\\'" word) (string-to-number word))
                                ((string-match-p "\\`[1-5][xX][xX]\\'" word) (intern (downcase word)))
                                (t (user-error "Invalid #@@ invalidate-on `%s': use statuses (401), classes (5xx) or function calls ((fn ...))"
                                               word)))
                          items))))
        ;; A call starts where a word would; a {{(...)}} belongs to the
        ;; text around it, whatever is in it.
        (while (string-match "{{(\\|\\(?:\\`\\|[ \t,]\\)\\((\\)" value pos)
          (if-let* ((open (match-beginning 1)))
              (pcase-let ((`(,call . ,end) (devtools-http--read-call value open values
                                                                     "#@@ invalidate-on")))
                (words open)
                (push call items)
                (setq pos end from end))
            (setq pos (condition-case nil
                          (cdr (read-from-string value (1- (match-end 0))))
                        ((end-of-file invalid-read-syntax) (match-end 0))))))
        (words (length value))
        (nreverse items)))))

(defun devtools-http--resolve-settings (settings values api profile)
  "Return the settings of a request to API in PROFILE, after overrides.
SETTINGS are the #@@ settings in force, see
`devtools-http--settings-in-force'; their values go through
`devtools-http--expand' with VALUES, the request's parameters, then
override API's keys (parameters never do).  The result is a plist:
  :base-url       base-url, else API's :base-url
  :timeout        timeout, else API's :request-timeout, else PROFILE's,
                  in milliseconds; nil for no limit
  :auth           auth, else API's :auth: `bearer', `basic' or nil
  :auth-login     auth-login, else API's :auth-login: the login of the
                  auth-source entry :auth uses, or nil for the first
  :insecure       insecure, else API's :insecure: t or nil
  :invalidate-on  invalidate-on, see `devtools-http--invalidate-on-setting'
  :resend         resend, t or nil (the default).
Signal a `user-error' if a value is invalid."
  (let ((setting (lambda (name)
                   (when-let* ((cell (assoc-string name settings t)))
                     (devtools-http--expand (cdr cell) values)))))
    (list
     :base-url (if-let* ((base (funcall setting "base-url")))
                   (if (string-match-p "\\`https?://" base)
                       base
                     (user-error "Invalid #@@ base-url `%s': use an http:// or https:// URL" base))
                 (plist-get api :base-url))
     :timeout (if-let* ((timeout (funcall setting "timeout")))
                  (devtools-sql-parse-timeout timeout "#@@ timeout")
                (devtools-http--default-timeout api profile))
     :auth (if-let* ((auth (funcall setting "auth")))
               (pcase (downcase auth)
                 ("bearer" 'bearer)
                 ("basic" 'basic)
                 ("none" nil)
                 (_ (user-error "Invalid #@@ auth `%s': use bearer, basic or none" auth)))
             (let ((auth (plist-get api :auth)))
               (unless (memq auth '(nil bearer basic))
                 (user-error ":auth of %s must be bearer or basic, not %s" (plist-get api :name) auth))
               auth))
     :auth-login (if-let* ((login (funcall setting "auth-login")))
                     (if (string-blank-p login)
                         (user-error "Invalid #@@ auth-login: give the login of the auth-source entry")
                       login)
                   (let ((login (plist-get api :auth-login)))
                     (unless (or (null login) (stringp login))
                       (user-error ":auth-login of %s must be a string, not %S" (plist-get api :name) login))
                     login))
     :insecure (if-let* ((insecure (funcall setting "insecure")))
                   (devtools-http--boolean-setting "insecure" insecure)
                 (and (plist-get api :insecure) t))
     :invalidate-on (when-let* ((cell (assoc-string "invalidate-on" settings t)))
                      (devtools-http--invalidate-on-setting (cdr cell) values))
     :resend (when-let* ((resend (funcall setting "resend")))
               (devtools-http--boolean-setting "resend" resend)))))

(defun devtools-http-resolve-request (start end)
  "Return the request of the block from START to END, ready to send.
START is the block's ## line, END its #! line.  The request is a plist
\(:method :url :headers :body :timeout :insecure :invalidate-on
:resend), :headers being (NAME . VALUE) pairs, :timeout in
milliseconds or nil; for the last four, see
`devtools-http--resolve-settings'.

Its {{name}} references, in the URL, headers and body, and in the
values of its settings, are replaced by their values: from the block's
#@ and @ lines, then from those bound by running such a line on its
own (`devtools-http-parameters-bound').  A value is the rest of its
line, used as is.

#@@ lines set base-url, timeout, auth, auth-login, insecure,
invalidate-on and resend: the block's, then those outside blocks above
it, override the API's :base-url, :request-timeout (else its
environment's), :auth, :auth-login and :insecure.  A parameter never
does: {{base-url}} is the parameter base-url.  A relative URL is
joined to the base URL.

The API's :headers come first, a header of the same name in the
request replacing it, then the Authorization its :auth (or the auth
setting) asks for, unless the request has one.  Signal a `user-error',
so that nothing is sent, if a parameter has no value or a setting is
unknown or invalid."
  (let* ((block (devtools-http--parse-block start end))
         (lines (plist-get block :lines))
         (api (devtools-http--current-api devtools-http-api devtools-http-profile))
         (api-label (format "%s/%s" devtools-http-profile (plist-get api :name)))
         (settings (devtools-http--settings-in-force lines start))
         (values (seq-uniq (append (devtools-http--latest lines 'parameter)
                                   devtools-http-parameters-bound)
                           (lambda (a b) (string-equal-ignore-case (car a) (car b))))))
    (devtools-http--check-parameters
     (append (mapcar #'cdr settings)
             (list (plist-get block :url))
             (mapcar #'cdr (plist-get block :headers))
             (list (plist-get block :body)))
     values)
    (let* ((settings (devtools-http--resolve-settings settings values api devtools-http-profile))
           (url (devtools-http--url (devtools-http--expand (plist-get block :url) values)
                                    (plist-get settings :base-url) api-label))
           (headers (mapcar (pcase-lambda (`(,name . ,value))
                              (cons name (devtools-http--expand value values)))
                            (plist-get block :headers)))
           (headers (append (seq-remove (pcase-lambda (`(,name . ,_))
                                          (assoc-string name headers t))
                                        (plist-get api :headers))
                            headers))
           (authorization (and (not (assoc-string "Authorization" headers t))
                               (devtools-http--authorization (plist-get settings :auth) url
                                                             (plist-get settings :auth-login)))))
      (list :method (plist-get block :method)
            :url url
            :headers (append headers (and authorization `(("Authorization" . ,authorization))))
            :body (and (plist-get block :body) (devtools-http--expand (plist-get block :body) values))
            :timeout (plist-get settings :timeout)
            :insecure (plist-get settings :insecure)
            :invalidate-on (plist-get settings :invalidate-on)
            :resend (plist-get settings :resend)))))

;;; Sending

(defvar devtools-http--runs (make-hash-table :test #'equal)
  "Requests not answered yet, by run id: the request buffer that sent them.")

(defvar devtools-http--run-count 0
  "Number of run ids made so far.")

(defun devtools-http--cancel-run (id)
  "Cancel the request ID; return nil if it was answered already."
  (when (and (gethash id devtools-http--runs) (devtools-server-running-p))
    (devtools-server-request "query/cancel" (list :runId id) #'ignore)
    t))

(defun devtools-http-execute (api profile request &optional source location)
  "Send REQUEST to API in PROFILE and show the response in a response buffer.
REQUEST is a plist made by `devtools-http-resolve-request'.  SOURCE is
the request file it comes from, if any: its response buffer shows the
response, and \\<devtools-http-request-mode-map>\\[devtools-http-cancel] there cancels it.  LOCATION, a plist
\(:file :line :marker :text), is where the request's block is in its
file, see `devtools-http--request-location'.  Sending it again from the
response buffer sends REQUEST as it is."
  (let* ((source (and (buffer-live-p source) source))
         (name (and source (buffer-local-value 'devtools-http-request-name source))))
    ;; Fail before touching the response buffer if the server cannot start.
    (devtools-server)
    (let* ((buffer (devtools-http-response-start
                    api profile request name
                    (lambda () (devtools-http-execute api profile request source location))
                    location))
           (run (list 'run))
           (run-id (format "h%d" (cl-incf devtools-http--run-count)))
           (started (float-time)))
      (with-current-buffer buffer
        (setq devtools-http-response--info (plist-put devtools-http-response--info :run run)
              devtools-http-response--cancel-function (lambda () (devtools-http--cancel-run run-id))))
      (puthash run-id (or source t) devtools-http--runs)
      (devtools-server-request
       "http/send"
       (list :runId run-id
             :method (plist-get request :method)
             :url (plist-get request :url)
             :headers (vconcat (mapcar (pcase-lambda (`(,name . ,value)) (vector name value))
                                       (plist-get request :headers)))
             :body (or (plist-get request :body) "")
             :timeoutMs (or (plist-get request :timeout) 0)
             :insecure (if (plist-get request :insecure) t :json-false)
             :maxBodyBytes devtools-http-max-body-size)
       (lambda (response error)
         (remhash run-id devtools-http--runs)
         ;; A request sent again in the meantime is stale.
         (when (and (buffer-live-p buffer)
                    (eq run (plist-get (buffer-local-value 'devtools-http-response--info buffer) :run)))
           (if error
               (devtools-http-response-show-error buffer error (- (float-time) started))
             (devtools-http-response-show buffer response (- (float-time) started))))))
      buffer)))

(defun devtools-http--request-location (start end)
  "Return where the block from START to END is in this buffer's file, or nil.
That is a plist (:file :line :marker :text), :line and :marker at its
## line, :text the block as written."
  (when buffer-file-name
    (list :file buffer-file-name
          :line (line-number-at-pos start)
          :marker (copy-marker start)
          :text (buffer-substring-no-properties start end))))

(defun devtools-http--send-block (start end &optional timeout)
  "Send the request of the block from START to END.
TIMEOUT, in milliseconds, replaces the one that applies; 0 means none."
  (let ((request (devtools-http-resolve-request start end)))
    (when timeout
      (setq request (plist-put request :timeout (and (> timeout 0) timeout))))
    (pulse-momentary-highlight-region start end)
    (devtools-http-execute (devtools-http--current-api devtools-http-api devtools-http-profile)
                           devtools-http-profile request (current-buffer)
                           (devtools-http--request-location start end))))

(defun devtools-http--check-linked ()
  "Signal a `user-error' unless the current buffer is a request file."
  (unless devtools-http-api
    (user-error "Buffer is not linked to an API; open it with `devtools-http-request'")))

(defun devtools-http-send ()
  "Send the request of the ## ... #! block at point and show the response.
Parameters are replaced first, see `devtools-http-resolve-request'; if
one has no value, nothing is sent.  Outside blocks, on a parameter line
\(#@ or @ NAME = VALUE, or @unset NAME), or with a region holding only
such lines, it binds (or unbinds) those parameters for this file
instead, see `devtools-http-parameters-bound'.  There is no request
outside a block, nor in a ## block without its #! line."
  (interactive)
  (devtools-http--check-linked)
  (if (use-region-p)
      (unless (devtools-http-parameters-run-set (region-beginning) (region-end))
        (user-error "A region binds parameter lines only; a request is sent from its ## ... #! block"))
    (unless (and (null (devtools-http--block-at (point)))
                 (devtools-http-parameters-run-set (line-beginning-position) (line-end-position)))
      (apply #'devtools-http--send-block (devtools-http--block-bounds)))))

(defun devtools-http-send-with-timeout (timeout)
  "Send the request of the block at point once, stopping it after TIMEOUT.
TIMEOUT is in milliseconds; nil or 0 means no limit.  Interactively, it
asks for the timeout, offering the one that would apply; 0 or none
means no limit for this request."
  (interactive
   (progn
     (devtools-http--check-linked)
     ;; Whatever stops the request anyway does so before the question.
     (let ((request (apply #'devtools-http-resolve-request (devtools-http--block-bounds))))
       (list (devtools-sql--read-timeout (plist-get request :timeout))))))
  (apply #'devtools-http--send-block (append (devtools-http--block-bounds) (list (or timeout 0)))))

(defun devtools-http-cancel ()
  "Cancel the requests this request file is waiting for."
  (interactive)
  (let ((ids (seq-filter #'devtools-http--cancel-run
                         (let (ids)
                           (maphash (lambda (id source)
                                      (when (eq source (current-buffer)) (push id ids)))
                                    devtools-http--runs)
                           ids))))
    (unless ids
      (user-error "No request of this file is running"))
    (message "Cancelling %s..." (if (cdr ids) (format "%d requests" (length ids)) "the request"))))

;;; Modes

(defconst devtools-http--methods-regexp
  (regexp-opt '("GET" "HEAD" "POST" "PUT" "PATCH" "DELETE" "OPTIONS" "TRACE" "CONNECT") 'words)
  "The usual HTTP methods.")

(defvar devtools-http-mode-font-lock-keywords
  `((,devtools-http--block-start-regexp . 'font-lock-function-name-face)
    (,devtools-http--block-end-regexp . 'font-lock-keyword-face)
    (,(concat "^" devtools-http--variable-line-regexp)
     (1 'font-lock-preprocessor-face) (2 'font-lock-variable-name-face))
    (,(concat "^" devtools-http--unset-line-regexp) . 'font-lock-preprocessor-face)
    ("^[ \t]*#.*$" . 'font-lock-comment-face)
    (,(concat "^[ \t]*" devtools-http--methods-regexp "[ \t]+\\([^ \t\n]+\\)")
     (1 'font-lock-keyword-face) (2 'font-lock-string-face))
    ("^[ \t]*\\([!#$%&'*+.^_`|~[:alnum:]-]+\\):" 1 'font-lock-type-face)
    (,devtools-http--reference-regexp 0 'font-lock-constant-face t))
  "Highlighting of request files.")

(defvar devtools-http-mode-syntax-table
  (let ((table (make-syntax-table)))
    ;; Bodies are JSON, XML or anything: no strings or comments span lines.
    (modify-syntax-entry ?\" "." table)
    (modify-syntax-entry ?' "." table)
    table)
  "Syntax table of `devtools-http-mode'.")

(define-derived-mode devtools-http-mode prog-mode "HTTP"
  "Major mode of devtools request files.
A request goes from a ## DESCRIPTION line to a #! line: an optional
METHOD (GET by default), the URL, headers, a blank line and the body.
#@ and @ NAME = VALUE lines give {{NAME}} values, #@@ lines settings."
  (setq-local comment-start "# "
              comment-start-skip "#+[ \t]*"
              font-lock-defaults '(devtools-http-mode-font-lock-keywords t)))

(defvar-keymap devtools-http-request-mode-map
  "C-c C-c" #'devtools-http-send
  "C-c C-k" #'devtools-http-cancel
  "C-c C-t" #'devtools-http-send-with-timeout
  "C-c C-u" #'devtools-http-parameters-clear)

(define-minor-mode devtools-http-request-mode
  "Send the requests of a devtools request file into a response buffer.
\\{devtools-http-request-mode-map}"
  :lighter " DevHTTP"
  :keymap devtools-http-request-mode-map)

(provide 'devtools-http)
;;; devtools-http.el ends here
