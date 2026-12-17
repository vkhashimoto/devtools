;;; devtools-http.el --- HTTP requests per environment  -*- lexical-binding: t; -*-

;;; Commentary:

;; Each profile lists its HTTP APIs under :http:
;;
;;   (:name "api" :base-url "https://api.staging.internal"
;;    :headers (("Accept" . "application/json")) :auth bearer)
;;
;; :auth takes its secret from auth-source, by the URL's host, or from
;; a sops file with :auth-secret (sops KEY), see devtools-sops.el.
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
;; `devtools-http-response-mode' (C-u C-u C-c C-c: in a new, temporary
;; one of its own); C-c C-k cancels it.  M-n and M-p move
;; to the next and previous request, and M-S-n and M-S-p move the line
;; at point (or the region's) down and up, see devtools-move-line.el;
;; C-S-o goes to a request of the file,
;; by its ## description, see `devtools-imenu'.  C-c C-o goes to another
;; open file of the environment, see devtools-find-open.el.  C-c C-v
;; shows the request as it would be sent, or a value, see
;; devtools-show-value.el.
;;
;; Parameters, {{name}}, work as in query files (see
;; devtools-sql-parameters.el): #@ name = value or @name = value lines
;; give them values, inside a block for that request, outside blocks once
;; run on their own (C-c C-c on them), which binds them for the file.
;; The header line shows the bound ones, and those of the block at
;; point, which win over them there.  #@@ lines are settings, overriding the API's keys (parameters never
;; do): base-url, timeout, auth (bearer, basic or none), auth-login (the
;; login of the auth-source entry to use), insecure (true or false),
;; invalidate-on and resend; inside a block for it,
;; outside blocks for the requests below them.  Their values may hold
;; {{name}} too.  See `devtools-http-request-template'.
;;
;; {{(FN ARG ...)}}, in a request or a setting's value, calls an Elisp
;; function each time the request is sent, see
;; `devtools-http-execute': the request is kept as a template, its
;; parameters replaced and its calls not made yet (see devtools-calls.el,
;; which query files use too).  Functions live in
;; functions.el, shared by every environment and loaded when it changed
;; (`devtools-http-functions-file').  They read the request with
;; `devtools-http-parameter', `devtools-http-setting' and
;; `devtools-http-context', what differs per environment from the APIs'
;; :values with `devtools-http-value', send requests of their own with
;; `devtools-http-fetch', run queries with `devtools-sql-fetch'
;; ({{(sql ...)}} and {{(sql-json ...)}} in a request), and keep their
;; values with `devtools-http-cached'; a request whose response matches
;; its #@@ invalidate-on drops the cached values it used, and with #@@
;; resend = true is sent once more.
;;
;; With `devtools-mode' on, each request sent is recorded in the HTTP
;; history, its template as it was, see devtools-http-history.el.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'auth-source)
(require 'pulse)
(require 'url-parse)
(require 'url-util)
(require 'devtools-profiles)
(require 'devtools-server)
(require 'devtools-sops)
(require 'devtools-sql)
(require 'devtools-http-response)
(require 'devtools-saved)
(require 'devtools-calls)

(defcustom devtools-http-request-directory (locate-user-emacs-file "devtools/http/")
  "Directory for request files, one per environment and API."
  :type 'directory
  :group 'devtools)

(defcustom devtools-http-max-body-size (* 10 1024 1024)
  "Largest response body read, in bytes; the rest is dropped."
  :type 'natnum
  :group 'devtools)

(defcustom devtools-http-user-agent (if devtools-version
                                        (concat "devtools/" devtools-version)
                                      "devtools")
  "User-Agent of HTTP requests that have none, nor their API's :headers.
Also of `devtools-http-fetch' requests whose headers have none.  nil
sends no User-Agent at all."
  :type '(choice (string :tag "User-Agent") (const :tag "None" nil))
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
@unset, the end of the buffer or \\[devtools-http-parameters-unbind].  The header
line shows them, except those the block at point sets too.")
(put 'devtools-http-parameters-bound 'permanent-local t)

(defvar-local devtools-http--parameters-bound-lines nil
  "Where the parameters of `devtools-http-parameters-bound' were bound.
An alist of (NAME . MARKER), MARKER at the start of the line that bound
NAME, for `devtools-http--highlight-used-parameters'.")
(put 'devtools-http--parameters-bound-lines 'permanent-local t)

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
              ;; The parameters that apply at point, bound ones and the
              ;; block's, so their values are never a surprise.
              (devtools-sql-parameters-format
               devtools-http-parameters-bound
               (devtools-http--block-parameters (devtools-sql--header-point)))))))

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

(defun devtools-http--request-section (pos)
  "Return the block at POS as a section, see `devtools-sql--section-start'.
Moving stops at its ## line, even without its #! line; outside blocks,
the line at POS is a section it does not stop at."
  (save-excursion
    (goto-char pos)
    (let ((line-end (line-end-position)))
      (pcase (devtools-http--block-at pos)
        (`(,start . ,rest)
         (goto-char start)
         (skip-chars-forward " \t")
         (cons (point) (cons (or (car rest) line-end) t)))
        (_ (forward-line 0)
           (skip-chars-forward " \t")
           (cons (point) (cons line-end nil)))))))

(defun devtools-http-next-request (&optional count)
  "Move to the ## line of the next request, or COUNT requests on.
A request is a ## ... #! block, see `devtools-http--block-at'; one
whose #! is missing counts too.  The lines outside blocks are skipped.
With a negative COUNT, move back.  With fewer requests that way, point
stays."
  (interactive "^p")
  (devtools-sql--move-by-sections #'devtools-http--request-section (or count 1) "request"))

(defun devtools-http-previous-request (&optional count)
  "Move to the ## line of the request at point, or COUNT requests back.
With point at the start of that ## or before it, of the request above.
See `devtools-http-next-request'."
  (interactive "^p")
  (devtools-http-next-request (- (or count 1))))

;;; Parameters and settings

(defconst devtools-http--variable-line-regexp
  (concat "[ \t]*\\(#@@\\|#@\\|@\\)[ \t]*"
          "\\([[:alpha:]_][[:alnum:]_-]*\\)[ \t]*=[ \t]*\\(.*?\\)[ \t]*$")
  "A parameter line (#@ or @ NAME = VALUE) or a setting line (#@@).")

(defconst devtools-http--unset-line-regexp
  "[ \t]*@unset[ \t]+\\([[:alpha:]_][[:alnum:]_-]*\\)[ \t]*$"
  "An @unset NAME line, unbinding a parameter.")

(defconst devtools-http--reference-regexp devtools-calls-reference-regexp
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
\(NAME VALUE POSITION), VALUE nil for @unset, POSITION where the line
starts.  Nil if there is any other line there than those and blank
ones."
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
                 (push (list (nth 1 line) (nth 2 line) (point)) lines))
                ((looking-at devtools-http--unset-line-regexp)
                 (push (list (match-string-no-properties 1) nil (point)) lines))
                (t (setq ok nil))))
        (forward-line 1))
      (and ok (nreverse lines)))))

(defun devtools-http-parameters-run-set (start end)
  "Bind the parameters of the #@ and @ lines between START and END.
@unset NAME lines unbind theirs.  Do it only if those are the only lines
there, blank ones aside, and return non-nil; else return nil.  Where
each was bound is kept, see `devtools-http--parameters-bound-lines'."
  (when-let* ((lines (devtools-http--set-lines start end)))
    (pcase-dolist (`(,name ,value ,position) lines)
      (setq devtools-http-parameters-bound
            (devtools-parameters--unbind name devtools-http-parameters-bound)
            devtools-http--parameters-bound-lines
            (devtools-parameters--unbind name devtools-http--parameters-bound-lines))
      (when value
        (push (cons name value) devtools-http-parameters-bound)
        (push (cons name (devtools-parameters--line-marker position))
              devtools-http--parameters-bound-lines)))
    (force-mode-line-update)
    (message "%s" (mapconcat (pcase-lambda (`(,name ,value))
                               (if value (format "Bound %s = %s" name value) (format "Unbound %s" name)))
                             lines "; "))
    t))

(defun devtools-http--preamble-parameters (start end)
  "Return the parameters the block from START, its ## line, to END gives.
That is the values of its #@ and @ lines, as written, calls not made:
\(NAME . VALUE), the latest line of a name winning, latest first.  They
come before its request line, among blank and # comment lines; the
first other line ends them, as in `devtools-http--parse-block', which,
unlike this, also stops at what is not valid."
  (save-excursion
    (goto-char start)
    (forward-line 1)
    (let ((limit (save-excursion (goto-char end) (line-beginning-position)))
          lines done)
      (while (and (not done) (< (point) limit))
        (let ((line (devtools-http--variable-line)))
          (cond (line (push line lines))
                ((looking-at "[ \t]*\\(?:#.*\\)?$"))
                (t (setq done t))))
        (forward-line 1))
      (devtools-http--latest (nreverse lines) 'parameter))))

(defun devtools-http--block-parameters (pos)
  "Return the parameters the ## ... #! block at POS gives, or nil.
See `devtools-http--preamble-parameters'; nil outside blocks and in a
## block without its #!, which is not sent.  These win over the bound
ones when the request is sent, see `devtools-http-request-template'.
Read once per change of the buffer, see
`devtools-sql-block-parameters-cached'."
  (devtools-sql-block-parameters-cached
   pos
   (lambda (pos)
     (pcase (devtools-http--block-at pos)
       (`(,start ,end) (list start end))))
   #'devtools-http--preamble-parameters))

(defun devtools-http-parameters-clear ()
  "Unbind every parameter bound in this request file."
  (interactive)
  (devtools-parameters--forget-lines devtools-http--parameters-bound-lines)
  (setq devtools-http-parameters-bound nil
        devtools-http--parameters-bound-lines nil)
  (force-mode-line-update)
  (message "No parameters bound"))

(defun devtools-http-parameters-unbind (&optional pick)
  "Unbind parameters bound in this request file.
On an #@, @ or @unset line, or with a region holding only such lines,
unbind the parameters they name; elsewhere unbind them all, see
`devtools-http-parameters-clear'.  With PICK, interactively
\\[universal-argument], ask which bound parameter to unbind, each
offered with its value."
  (interactive "P")
  (devtools-parameters--unbind-command pick 'devtools-http-parameters-bound
                                       'devtools-http--parameters-bound-lines
                                       #'devtools-http--set-lines
                                       #'devtools-http-parameters-clear))

;;; Reading a request

(defconst devtools-http--url-regexp "\\(?:{{(.*?)[ \t]*}}\\|[^ \t]\\)+"
  "A URL in a request line: no spaces, but in its {{(FN ARG ...)}} calls.")

(defun devtools-http--parse-block (start end)
  "Read the request of the block from START, its ## line, to END, its #!.
Return a plist:
  :lines    its parameter and setting lines, (KIND NAME VALUE)
  :positions  where each of :lines starts, in the same order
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
          lines positions method url headers body-start)
      (while (and (< (point) limit) (not body-start))
        (let ((text (buffer-substring-no-properties (point) (line-end-position))))
          (pcase state
            ('preamble
             (cond
              ((string-match-p "\\`[ \t]*\\'" text))
              ((devtools-http--variable-line)
               (push (devtools-http--variable-line) lines)
               (push (point) positions))
              ((let ((case-fold-search t)) (looking-at devtools-http--unset-line-regexp))
               (user-error "@unset works outside blocks only, run on its own: %s" (string-trim text)))
              ((string-match-p "\\`[ \t]*#" text))
              ((string-match (concat "\\`[ \t]*\\([A-Z]+\\)[ \t]+\\(" devtools-http--url-regexp "\\)"
                                     "\\(?:[ \t]+HTTP/[0-9.]+\\)?[ \t]*\\'")
                             text)
               (setq method (match-string 1 text) url (match-string 2 text) state 'headers))
              ((and (string-match (concat "\\`[ \t]*\\(" devtools-http--url-regexp "\\)[ \t]*\\'") text)
                    (string-match-p "\\`\\(?:https?://\\|/\\|{{\\)" (match-string 1 text)))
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
        (list :lines (nreverse lines) :positions (nreverse positions) :method method :url url :headers (nreverse headers)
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

(defun devtools-http--authorization (auth url &optional login secret where)
  "Return the Authorization header AUTH asks for, for URL, or nil.
AUTH is `bearer' (the secret as a bearer token), `basic' (login and
secret), both found in auth-source by URL's host and port, or nil.
With LOGIN, only an entry with that login is used; without, the first
for the host and port, whatever its login.  With SECRET, an API's
:auth-secret, (sops KEY) or (sops KEY FILE), the secret is the one it
stands for instead, and LOGIN basic's login; WHERE names that API, as
PROFILE/API."
  (when auth
    (let* ((parsed (url-generic-parse-url url))
           (host (url-host parsed))
           (port (url-portspec parsed))
           (found (if secret
                      (list :user login
                            :secret (devtools-sops-value secret (format ":auth-secret of %s" where)))
                    (car (apply #'auth-source-search :host host :max 1 :require '(:secret)
                                (append (and port (list :port (number-to-string port)))
                                        (and login (list :user login)))))))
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

(defvar devtools-http--parameters-used nil
  "Nil, or a list of one element, the parameters the request being made used.
That is their names, newest first, each maybe more than once: those
of its {{name}} references, in calls too, and those its functions
read with `devtools-http-parameter', cached values included.
`devtools-http--send-block' binds it, to highlight their lines.")

(defun devtools-http--note-used (name)
  "Note that the request being made used the parameter NAME.
See `devtools-http--parameters-used'."
  (when devtools-http--parameters-used
    (push (format "%s" name) (car devtools-http--parameters-used))))

(defun devtools-http--expand (text values)
  "Return TEXT with its {{name}} references replaced by their values.
VALUES is an alist of (NAME . VALUE), names compared ignoring case.  A
reference without a value is left as written, as {{$guid}} is, and
its name noted in `devtools-calls-missing'.  Those with one are noted
used, see `devtools-http--note-used'."
  (replace-regexp-in-string
   devtools-http--reference-regexp
   (lambda (reference)
     (if-let* ((cell (assoc-string (match-string 1 reference) values t)))
         (progn
           (devtools-http--note-used (car cell))
           (cdr cell))
       (push (match-string 1 reference) devtools-calls-missing)
       reference))
   text t t))

(defun devtools-http--missing-parameters (missing)
  "Signal a `user-error' naming the parameters MISSING, without a value."
  (let ((missing (seq-uniq missing #'string-equal-ignore-case)))
    (user-error "No value for the parameter%s %s; set %s with #@ %s = value in the block, or bind %s with %s on such a line outside blocks"
                (if (cdr missing) "s" "") (string-join missing ", ")
                (if (cdr missing) "them" "it") (car missing)
                (if (cdr missing) "them" "it")
                (substitute-command-keys "\\<devtools-http-request-mode-map>\\[devtools-http-send]"))))

(defun devtools-http--template-text (text values where &optional bare-calls)
  "Return TEXT with parameters replaced and function calls kept for later.
Its {{name}} references are replaced by their values in VALUES, see
`devtools-http--expand'.  Its {{(FN ARG ...)}} calls are read, see
`devtools-calls-read', and written back with their arguments as
values, {{name}} ones as strings: {{(FN \"value\" ...)}}; they are made
when the request is sent, see `devtools-http--evaluate-text'.  With
BARE-CALLS, a (FN ARG ...) where a word starts is read and written back
the same way, without braces: invalidate-on lists such calls.  WHERE
names where TEXT is written, for errors."
  (let ((regexp (if bare-calls "{{(\\|\\(?:\\`\\|[ \t,]\\)\\((\\)" "{{("))
        (pos 0)
        parts)
    (while (string-match regexp text pos)
      (let* ((bare (match-beginning 1))
             (start (or bare (match-beginning 0))))
        (push (devtools-http--expand (substring text pos start) values) parts)
        (pcase-let ((`(,call . ,end) (devtools-calls-read text (or bare (+ start 2)) values where)))
          (when devtools-http--parameters-used
            ;; Its {{name}} arguments, read again without values: all
            ;; of them are then missing.
            (let ((devtools-calls-missing nil))
              (devtools-calls-read text (or bare (+ start 2)) nil where)
              (mapc #'devtools-http--note-used devtools-calls-missing)))
          (if bare
              (setq parts (cons (devtools-calls-print call) parts)
                    pos end)
            (setq parts (cons (concat "{{" (devtools-calls-print call) "}}") parts)
                  pos (devtools-calls-end text start end where))))))
    (push (devtools-http--expand (substring text pos) values) parts)
    (apply #'concat (nreverse parts))))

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

(defun devtools-http--invalidate-on-setting (value)
  "Return what the #@@ invalidate-on VALUE lists.
VALUE holds statuses (401), status classes (5xx) and function calls
\((token-expired-p)), mixed, separated by spaces or commas; empty or
none, nothing.  The result is a list of those: statuses as numbers,
classes as symbols such as 5xx, calls as lists, see
`devtools-calls-read'.  Signal a `user-error' for anything else,
or for a call of an unknown function."
  (unless (string-equal-ignore-case value "none")
    (let ((pos 0) items)
      (cl-flet ((words (to)
                  (dolist (word (split-string (substring value pos to) "[ \t,]+" t))
                    (push (cond ((string-match-p "\\`[1-5][0-9][0-9]\\'" word) (string-to-number word))
                                ((string-match-p "\\`[1-5][xX][xX]\\'" word) (intern (downcase word)))
                                (t (user-error "Invalid #@@ invalidate-on `%s': use statuses (401), classes (5xx) or function calls ((fn ...))"
                                               word)))
                          items))))
        ;; A call starts where a word would.
        (while (string-match "\\(?:\\`\\|[ \t,]\\)\\((\\)" value pos)
          (let ((open (match-beginning 1)))
            (pcase-let ((`(,call . ,end) (devtools-calls-read value open nil "#@@ invalidate-on")))
              (devtools-calls-function (car call) "#@@ invalidate-on")
              (words open)
              (push call items)
              (setq pos end))))
        (words (length value))
        (nreverse items)))))

(defun devtools-http--parse-setting (name written api profile)
  "Return the value of the setting NAME of a request to API in PROFILE.
WRITTEN is its #@@ line's value, its calls made, or nil if there is
none: it overrides API's key (parameters never do).  NAME is one of:
  base-url       base-url, else API's :base-url
  timeout        timeout, else API's :request-timeout, else PROFILE's,
                 in milliseconds; nil for no limit
  auth           auth, else API's :auth: `bearer', `basic' or nil
  auth-login     auth-login, else API's :auth-login: the login of the
                 auth-source entry auth uses, or nil for the first
  insecure       insecure, else API's :insecure: t or nil
  invalidate-on  see `devtools-http--invalidate-on-setting'
  resend         resend, t or nil (the default).
Signal a `user-error' if a value is invalid."
  (pcase name
    ("base-url"
     (cond ((null written) (plist-get api :base-url))
           ((string-match-p "\\`https?://" written) written)
           (t (user-error "Invalid #@@ base-url `%s': use an http:// or https:// URL" written))))
    ("timeout"
     (if written
         (devtools-sql-parse-timeout written "#@@ timeout")
       (devtools-http--default-timeout api profile)))
    ("auth"
     (if written
         (pcase (downcase written)
           ("bearer" 'bearer)
           ("basic" 'basic)
           ("none" nil)
           (_ (user-error "Invalid #@@ auth `%s': use bearer, basic or none" written)))
       (let ((auth (plist-get api :auth)))
         (unless (memq auth '(nil bearer basic))
           (user-error ":auth of %s must be bearer or basic, not %s" (plist-get api :name) auth))
         auth)))
    ("auth-login"
     (cond ((null written)
            (let ((login (plist-get api :auth-login)))
              (unless (or (null login) (stringp login))
                (user-error ":auth-login of %s must be a string, not %S" (plist-get api :name) login))
              login))
           ((string-blank-p written)
            (user-error "Invalid #@@ auth-login: give the login of the auth-source entry"))
           (t written)))
    ("insecure"
     (if written
         (devtools-http--boolean-setting "insecure" written)
       (and (plist-get api :insecure) t)))
    ("invalidate-on" (and written (devtools-http--invalidate-on-setting written)))
    ("resend" (and written (devtools-http--boolean-setting "resend" written)))))

;;; Templates

(defun devtools-http-request-template (start end)
  "Return the template of the request of the block from START to END.
START is the block's ## line, END its #! line.  The template is the
request with its parameters replaced and its function calls not made
yet, a plist:
  :method      the method
  :url         the URL, relative or not
  :headers     the request's own headers, (NAME . VALUE)
  :body        the body, or nil
  :settings    the #@@ settings in force, (NAME . VALUE)
  :parameters  the parameters, (NAME . VALUE)
  :description the text of its ## line, or nil if empty.
`devtools-http-evaluate-request' makes it a request ready to send,
each time it is sent, see `devtools-http-execute'; nothing in it comes
from a function or from auth-source, so it can be kept.

Its {{name}} references, in the URL, headers and body, and in the
values of its settings, are replaced by their values: from the block's
#@ and @ lines, then from those bound by running such a line on its
own (`devtools-http-parameters-bound').  A value is the rest of its
line, used as is.  {{(FN ARG ...)}} calls stay, written
{{(FN \"value\" ...)}}, see `devtools-http--template-text'.

#@@ lines set base-url, timeout, auth, insecure, invalidate-on and
resend: the block's, then those outside blocks above it.  Signal a
`user-error', so that nothing is sent, if a parameter has no value, a
setting is unknown or a call is not one."
  (let* ((block (devtools-http--parse-block start end))
         (lines (plist-get block :lines))
         (settings (devtools-http--settings-in-force lines start))
         (values (seq-uniq (append (devtools-http--latest lines 'parameter)
                                   devtools-http-parameters-bound)
                           (lambda (a b) (string-equal-ignore-case (car a) (car b)))))
         (devtools-calls-missing nil)
         (settings (mapcar (pcase-lambda (`(,name . ,value))
                             (cons name (devtools-http--template-text
                                         value values (format "#@@ %s" name)
                                         (string-equal-ignore-case name "invalidate-on"))))
                           settings))
         (template
          (list :method (plist-get block :method)
                :url (devtools-http--template-text (plist-get block :url) values "the URL")
                :headers (mapcar (pcase-lambda (`(,name . ,value))
                                   (cons name (devtools-http--template-text
                                               value values (format "the header %s" name))))
                                 (plist-get block :headers))
                :body (and (plist-get block :body)
                           (devtools-http--template-text (plist-get block :body) values "the body"))
                :settings settings
                :parameters values
                :description (save-excursion
                               (goto-char start)
                               (and (looking-at devtools-http--block-start-regexp)
                                    (not (string-empty-p (match-string 1)))
                                    (match-string-no-properties 1))))))
    (when devtools-calls-missing
      (devtools-http--missing-parameters (reverse devtools-calls-missing)))
    template))

;;; Functions

(cl-defstruct (devtools-http--state (:constructor devtools-http--make-state)
                                    (:copier nil))
  "A request whose function calls are being made."
  template api profile
  (settings nil :documentation "Settings made so far, (NAME VALUE WRITTEN).")
  (busy nil :documentation "Names of the settings being made.")
  (cached nil :documentation "Cache entries used, see `devtools-http--cache'."))

(defvar devtools-http--state nil
  "The `devtools-http--state' of the request whose calls are being made.")

(defun devtools-http--parameter-value (name)
  "Return the value of the parameter NAME of the request being made, or nil."
  (cdr (assoc-string (format "%s" name)
                     (plist-get (devtools-http--state-template devtools-http--state) :parameters)
                     t)))

(defun devtools-http--setting-entry (name)
  "Return (NAME VALUE WRITTEN) of the setting NAME of the request being made.
VALUE is as `devtools-http--parse-setting' returns it, WRITTEN the
value of its #@@ line, calls made, or nil.  Settings are made when
first needed, a function in one possibly needing another; signal a
`user-error' if NAME is unknown or needs its own value."
  (let* ((state devtools-http--state)
         (name (downcase (format "%s" name))))
    (unless (member name devtools-http--settings)
      (user-error "Unknown setting %s; the settings are %s"
                  name (string-join devtools-http--settings ", ")))
    (or (assoc name (devtools-http--state-settings state))
        (progn
          (when (member name (devtools-http--state-busy state))
            (user-error "#@@ %s needs its own value" name))
          (push name (devtools-http--state-busy state))
          (unwind-protect
              (let* ((cell (assoc-string name (plist-get (devtools-http--state-template state) :settings) t))
                     (written (and cell (devtools-http--evaluate-text (cdr cell) (format "#@@ %s" name))))
                     (entry (list name
                                  (devtools-http--parse-setting name written (devtools-http--state-api state)
                                                                (devtools-http--state-profile state))
                                  written)))
                (push entry (devtools-http--state-settings state))
                entry)
            (pop (devtools-http--state-busy state)))))))

(defun devtools-http--setting-text (name)
  "Return the setting NAME of the request being made as text, or nil.
That is how a #@@ line would write it: a URL, a duration or none,
bearer, basic or none, true or false; nil without a base URL, or for
an empty invalidate-on."
  (pcase-let ((`(,name ,value ,written) (devtools-http--setting-entry name)))
    (pcase name
      ("base-url" value)
      ("timeout" (devtools-sql-format-timeout value))
      ("auth" (if value (symbol-name value) "none"))
      ("auth-login" value)
      ("invalidate-on" (and value (string-trim written)))
      (_ (if value "true" "false")))))

(defun devtools-http-parameter (name)
  "Return the value of the parameter NAME of the request being made, or nil.
For functions called by {{(...)}}: the block's value, else the bound
one.  A value cached by `devtools-http-cached' is reused only while the
parameters it read so are unchanged.  Nil outside a request."
  (when devtools-http--state
    (let ((value (devtools-http--parameter-value name)))
      (devtools-http--note-read 'parameter name value)
      (devtools-http--note-used name)
      value)))

(defun devtools-http-setting (name)
  "Return the setting NAME of the request being made, as text, or nil.
For functions called by {{(...)}}: the value in force after overrides,
the block's #@@ line, else the one outside blocks above it, else the
API's key, written as a #@@ line would: \"https://api.test/v1\",
\"30s\" or \"none\", \"bearer\", \"true\"...  Nil for no base URL, or
outside a request.  A value cached by `devtools-http-cached' is reused
only while the settings it read so are unchanged."
  (when devtools-http--state
    (let ((value (devtools-http--setting-text name)))
      (devtools-http--note-read 'setting name value)
      value)))

(defun devtools-http--check-request (function)
  "Signal a `user-error' unless a request's calls are being made.
FUNCTION, the short name of the function called, reads the request."
  (unless devtools-http--state
    (user-error "{{(%s ...)}} reads the request being sent: it works in request files only"
                function)))

(defun devtools-http--setting-function (name)
  "Return the setting NAME of the request being made: {{(setting NAME)}}.
Signal a `user-error' if it has no value."
  (devtools-http--check-request "setting")
  (or (devtools-http-setting name)
      (user-error "The setting %s has no value for this request" name)))

(defun devtools-http--value-key (name)
  "Return NAME, a keyword, symbol or string, as a keyword of :values."
  (let ((text (format "%s" name)))
    (intern (if (string-prefix-p ":" text) text (concat ":" text)))))

(defun devtools-http--value-api (api-name)
  "Return the API named API-NAME of the request being made's environment.
Without API-NAME, the request's own API.  Both as the profiles define
them now; signal a `user-error' if there is no such API."
  (let ((profile (devtools-http--state-profile devtools-http--state)))
    (if (null api-name)
        (devtools-http--state-api devtools-http--state)
      (or (seq-find (lambda (api) (equal (plist-get api :name) (format "%s" api-name)))
                    (plist-get (cdr (assq profile devtools-profiles)) :http))
          (user-error "No API `%s' in %s" api-name profile)))))

(defun devtools-http--value (key api)
  "Return the value of KEY, a keyword, in the :values of API, or nil."
  (plist-get (plist-get api :values) key))

(defun devtools-http-value (name &optional api)
  "Return the value NAME in the :values of an API, for the request being made.
For functions called by {{(...)}}, to read what differs per
environment:

  (:name \"api\" :base-url \"https://api.staging.internal\"
   :values (:token-url \"https://auth.staging.internal/token\"
            :client-id \"devtools-staging\"))

  (devtools-http-value :token-url)

NAME is a keyword, a symbol or a string (:token-url, token-url,
\"token-url\").  API is the name of the API, of the request's
environment, whose :values to read; without it, the request's own API.
Nil if it has no such value, or outside a request.  A value cached by
`devtools-http-cached' is reused only while the values it read so are
unchanged."
  (when devtools-http--state
    (let* ((key (devtools-http--value-key name))
           (api (devtools-http--value-api api))
           (value (devtools-http--value key api)))
      (devtools-http--note-read 'value (cons (plist-get api :name) key) value)
      value)))

(defun devtools-http--value-function (name &optional api)
  "Return the value NAME of API's :values: {{(value NAME [API])}}.
See `devtools-http-value'; signal a `user-error' if it has none."
  (devtools-http--check-request "value")
  (or (devtools-http-value name api)
      (user-error "No %s in the :values of %s/%s"
                  (devtools-http--value-key name) (devtools-http--state-profile devtools-http--state)
                  (plist-get (devtools-http--value-api api) :name))))

(defun devtools-http--secret (host &optional port login)
  "Return the auth-source credentials for HOST, PORT and LOGIN, or nil.
PORT and LOGIN narrow the search when given.  The result is a plist
\(:user USER :secret SECRET), SECRET a string."
  (let* ((found (car (apply #'auth-source-search :host host :max 1 :require '(:secret)
                            (append (and port (list :port (format "%s" port)))
                                    (and login (list :user login))))))
         (secret (plist-get found :secret))
         (secret (if (functionp secret) (funcall secret) secret)))
    (and secret (list :user (plist-get found :user) :secret secret))))

(defun devtools-http-authinfo (&optional host login)
  "Return the auth-source secret for HOST, and LOGIN if given.
Without HOST, for the host and port the request being made goes to, as
the API's :auth does: {{(authinfo)}} in a header or the body.  Signal a
`user-error' if there is none, with the line to add to auth-source."
  (let* ((host (and host (format "%s" host)))
         (login (and login (format "%s" login)))
         (url (and (not host)
                   (or (plist-get devtools-http-context :url)
                       (user-error "(authinfo) takes the host the request goes to, not known yet in its URL and settings; give it: (authinfo \"HOST\")"))))
         (parsed (and url (url-generic-parse-url url)))
         (host (or host (url-host parsed)))
         (port (and parsed (url-portspec parsed))))
    (or (plist-get (devtools-http--secret host port login) :secret)
        (user-error "No credentials for %s%s in auth-source; add: machine %s%s login %s password ..."
                    host (if login (concat " " login) "")
                    host (if port (format " port %d" port) "") (or login "USER")))))

(defun devtools-http--evaluate-text (text where)
  "Return the template TEXT with its {{(FN ARG ...)}} calls made.
Each call is replaced by what it returns, see `devtools-calls-make';
WHERE names where TEXT is written, for errors."
  (devtools-calls-evaluate text nil where #'devtools-http--missing-parameters))

(defun devtools-http--call-with-state (template api profile function)
  "Call FUNCTION with TEMPLATE as the request being made to API in PROFILE.
API is as PROFILE defines it now; see `devtools-http-context'."
  (let* ((api (devtools-http--current-api api profile))
         (devtools-http--state (devtools-http--make-state :template template :api api :profile profile))
         (devtools-http-context (list :profile profile :api api :method (plist-get template :method)
                                      :url nil :parameters (plist-get template :parameters)
                                      :settings nil :template template)))
    (funcall function)))

;;; Fetching

(defvar devtools-http--run-count 0
  "Number of run ids made so far, by requests and `devtools-http-fetch'.")

(defun devtools-http--response-plist (reply)
  "Return the server's REPLY to http/send as functions get it.
That is a plist: :status, :headers ((NAME . VALUE)), :body (bytes, if
it is binary) and :json, the body parsed by `json-parse-string' (hash
tables for objects) when it is JSON, else nil."
  (let* ((binary (eq (plist-get reply :binary) t))
         (body (if binary (base64-decode-string (plist-get reply :body)) (plist-get reply :body))))
    (list :status (plist-get reply :status)
          :headers (mapcar (lambda (header) (cons (aref header 0) (aref header 1)))
                           (plist-get reply :headers))
          :body body
          :json (and (not binary)
                     (string-match-p "\\`[ \t\r\n]*[[{]" body)
                     (condition-case nil
                         (json-parse-string body)
                       (json-error nil))))))

(defun devtools-http--add-user-agent (headers)
  "Return HEADERS, (NAME . VALUE) pairs, with a User-Agent if they have none.
That is `devtools-http-user-agent', if not nil."
  (if (and devtools-http-user-agent (not (assoc-string "User-Agent" headers t)))
      (append headers `(("User-Agent" . ,devtools-http-user-agent)))
    headers))

(cl-defun devtools-http-fetch (&key method url headers body form json-body (timeout 30) insecure)
  "Send an HTTP request through devtools-server, wait for it, return its response.
For functions called by {{(...)}}, to get a token for instance.
METHOD defaults to POST with a body, else GET.  URL, if relative, is
joined to the base URL of the request being made, after overrides,
which counts as reading its base-url setting, see
`devtools-http-setting'.  HEADERS is an alist (NAME . VALUE); BODY a
string, or FORM an alist (NAME . VALUE) sent URL-encoded, or JSON-BODY
an object sent as JSON (as `json-serialize' takes it), each with its
Content-Type unless HEADERS has one; the User-Agent is
`devtools-http-user-agent' unless HEADERS has one.  TIMEOUT is in
seconds, or a duration such as \"500ms\" or \"none\" (default 30s).
INSECURE skips TLS checks.

Return a plist (:status :headers :body :json), see
`devtools-http--response-plist'; any status is returned.  Emacs waits:
\\[keyboard-quit] stops it.  Signal an error if the request fails."
  (let* ((url (cond ((string-match-p "\\`https?://" url) url)
                    (devtools-http--state
                     (let ((api (devtools-http--state-api devtools-http--state)))
                       (devtools-http--url url (devtools-http-setting "base-url")
                                           (format "%s/%s" (devtools-http--state-profile devtools-http--state)
                                                   (plist-get api :name)))))
                    (t (error "devtools-http-fetch: %s is relative, and no request is being made" url))))
         (type (cond (form "application/x-www-form-urlencoded")
                     (json-body "application/json")))
         (body (cond (form (mapconcat (pcase-lambda (`(,name . ,value))
                                        (concat (url-hexify-string (format "%s" name)) "="
                                                (url-hexify-string (format "%s" (or value "")))))
                                      form "&"))
                     (json-body (let ((json (json-serialize json-body)))
                                  (if (multibyte-string-p json) json (decode-coding-string json 'utf-8))))
                     (t body)))
         (headers (devtools-http--add-user-agent
                   (append headers
                           (and type (not (assoc-string "Content-Type" headers t))
                                `(("Content-Type" . ,type))))))
         (method (or method (if body "POST" "GET")))
         (run-id (format "h%d" (cl-incf devtools-http--run-count)))
         reply)
    (devtools-server-request
     "http/send"
     (list :runId run-id
           :method method
           :url url
           :headers (vconcat (mapcar (pcase-lambda (`(,name . ,value)) (vector name value)) headers))
           :body (or body "")
           :timeoutMs (or (devtools-sql-parse-timeout timeout "devtools-http-fetch :timeout") 0)
           :insecure (if insecure t :json-false)
           :maxBodyBytes devtools-http-max-body-size
           ;; The headers have the User-Agent to send, if any.
           :userAgent "")
     (lambda (result error) (setq reply (list result error))))
    (condition-case nil
        (while (not reply)
          (accept-process-output nil 0.05))
      (quit
       (devtools-server-request "query/cancel" (list :runId run-id) #'ignore)
       (signal 'quit nil)))
    (when-let* ((error (cadr reply)))
      (error "%s %s failed: %s" method url (plist-get error :message)))
    (devtools-http--response-plist (car reply))))

;;; Caching

(defvar devtools-http--cache (make-hash-table :test #'equal)
  "Values kept by `devtools-http-cached', by (KEY PROFILE ARGS).
Each is a list of entries, newest first, plists:
  :key      their key
  :value    the value
  :reads    what computing it read, (KIND NAME VALUE): KIND
            `parameter', `setting' or `value', see `devtools-http-parameter'
  :entries  the entries it used, of nested cached functions
  :expires  when it expires, as `float-time', or nil.")

(cl-defstruct (devtools-http--recording (:constructor devtools-http--make-recording)
                                        (:copier nil))
  "What a cached value read and used while being computed."
  reads entries)

(defvar devtools-http--recordings nil
  "The `devtools-http--recording's of the values being computed, innermost first.")

(defun devtools-http--note-read (kind name value)
  "Note that the values being computed read VALUE of the KIND NAME.
For KIND `value', NAME is (API-NAME . KEY)."
  (let ((read (list kind (if (eq kind 'value) name (downcase (format "%s" name))) value)))
    (dolist (recording devtools-http--recordings)
      (cl-pushnew read (devtools-http--recording-reads recording) :test #'equal))))

(defun devtools-http--entry-valid-p (entry)
  "Return non-nil if what the cache ENTRY read still has the same values."
  (let ((devtools-http--recordings nil))
    (seq-every-p (pcase-lambda (`(,kind ,name ,value))
                   (equal (pcase kind
                            ('parameter (devtools-http--parameter-value name))
                            ('setting (devtools-http--setting-text name))
                            ;; The API it was read from, which may be gone.
                            ('value (when-let* ((api (ignore-errors (devtools-http--value-api (car name)))))
                                      (devtools-http--value (cdr name) api))))
                          value))
                 (plist-get entry :reads))))

(defun devtools-http--use-entry (entry)
  "Mark the request being made as using the cache ENTRY, and its nested ones.
The values being computed then depend on it, and on what it read."
  (let ((entries (cons entry (plist-get entry :entries))))
    (dolist (used entries)
      (cl-pushnew used (devtools-http--state-cached devtools-http--state) :test #'eq))
    (dolist (recording devtools-http--recordings)
      (dolist (used entries)
        (cl-pushnew used (devtools-http--recording-entries recording) :test #'eq))
      (dolist (read (plist-get entry :reads))
        (cl-pushnew read (devtools-http--recording-reads recording) :test #'equal)))
    ;; The parameters it read count as used, though not read this time.
    (pcase-dolist (`(,kind ,name) (plist-get entry :reads))
      (when (eq kind 'parameter)
        (devtools-http--note-used name)))))

(defun devtools-http--caller-arguments (function)
  "Return the arguments of the innermost call of FUNCTION under way, or nil."
  (and (symbolp function)
       (fboundp function)
       (catch 'found
         (mapbacktrace (lambda (evald called arguments _flags)
                         (when (and evald (eq called function))
                           (throw 'found arguments))))
         nil)))

(defun devtools-http--cached (key ttl function)
  "Return the value FUNCTION computes, cached under KEY for TTL seconds.
See `devtools-http-cached'."
  (if (null devtools-http--state)
      (funcall function)
    (let* ((cache-key (list key (devtools-http--state-profile devtools-http--state)
                            (devtools-http--caller-arguments key)))
           (now (float-time))
           (entries (seq-remove (lambda (entry)
                                  (when-let* ((expires (plist-get entry :expires)))
                                    (<= expires now)))
                                (gethash cache-key devtools-http--cache)))
           (entry (seq-find #'devtools-http--entry-valid-p entries)))
      (unless entry
        (let* ((recording (devtools-http--make-recording))
               (value (let ((devtools-http--recordings (cons recording devtools-http--recordings)))
                        (funcall function)))
               (reads (devtools-http--recording-reads recording)))
          (when value
            (setq entry (list :key cache-key :value value :reads reads
                              :entries (devtools-http--recording-entries recording)
                              :expires (and ttl (+ now ttl)))
                  entries (cons entry (seq-remove (lambda (old) (equal (plist-get old :reads) reads))
                                                  entries))))))
      (if entries
          (puthash cache-key entries devtools-http--cache)
        (remhash cache-key devtools-http--cache))
      (when entry
        (devtools-http--use-entry entry)
        (plist-get entry :value)))))

(defmacro devtools-http-cached (key &rest body)
  "Return the value of BODY, cached under KEY, the environment and arguments.
For functions called by {{(...)}}, such as one fetching a token:

  (defun my-token ()
    (devtools-http-cached \\='my-token :ttl 3500
      (gethash \"access_token\"
               (plist-get (devtools-http-fetch ...) :json))))

The arguments are those of the call of the function KEY under way, if
KEY names one; a value is kept per KEY, environment and arguments, for
SECONDS (nil: until dropped), and reused only while the parameters,
settings and values BODY read (see `devtools-http-parameter',
`devtools-http-setting' and `devtools-http-value') still have the same
values; else BODY is run
again, and that value kept too.  A nil value is not kept, nor is
anything outside a request.

A request that used cached values drops them when its response matches
its #@@ invalidate-on; `devtools-http-clear-cache' drops every value.

\(fn KEY [:ttl SECONDS] BODY...)"
  (declare (indent 1) (debug (form [&rest keywordp form] body)))
  (let (ttl)
    (while (keywordp (car body))
      (pcase (pop body)
        (:ttl (setq ttl (pop body)))
        (keyword (error "Unknown keyword %s in devtools-http-cached" keyword))))
    `(devtools-http--cached ,key ,ttl (lambda () ,@body))))

(defun devtools-http-clear-cache ()
  "Drop every value kept by `devtools-http-cached'."
  (interactive)
  (let ((count 0))
    (maphash (lambda (_key entries) (cl-incf count (length entries))) devtools-http--cache)
    (clrhash devtools-http--cache)
    (message "Dropped %d cached value%s" count (if (= count 1) "" "s"))))

(defun devtools-http--drop-cached (entries)
  "Drop the cache ENTRIES; return how many of them were still kept."
  (let ((count 0))
    (dolist (entry entries)
      (let* ((key (plist-get entry :key))
             (kept (gethash key devtools-http--cache)))
        (when (memq entry kept)
          (cl-incf count)
          (if-let* ((rest (remq entry kept)))
              (puthash key rest devtools-http--cache)
            (remhash key devtools-http--cache)))))
    count))

(defun devtools-http--invalidate-match (items response request)
  "Return the first of the invalidate-on ITEMS RESPONSE matches, or nil.
ITEMS are statuses, classes and calls, see
`devtools-http--invalidate-on-setting'; RESPONSE is a plist (:status
:headers :body :json).  A call (FN ARG ...) matches if FN returns
non-nil given RESPONSE, REQUEST and ARGs; one failing does not match,
and says so."
  (let ((status (plist-get response :status)))
    (seq-find (lambda (item)
                (pcase item
                  ((pred numberp) (= item status))
                  ((pred symbolp) (= (/ status 100) (- (aref (symbol-name item) 0) ?0)))
                  (`(,name . ,args)
                   (condition-case err
                       (apply (devtools-calls-function name "#@@ invalidate-on") response request args)
                     (error (message "#@@ invalidate-on %s failed: %s"
                                     (devtools-calls-print item) (error-message-string err))
                            nil)))))
              items)))

(defun devtools-http--invalidate (request reply)
  "Drop the cached values REQUEST used if its invalidate-on matches REPLY.
REPLY is the server's reply to http/send.  Return how many were
dropped, nil if REPLY does not match or REQUEST used none."
  (when-let* ((entries (plist-get request :cached))
              (items (plist-get request :invalidate-on))
              ((devtools-http--invalidate-match items (devtools-http--response-plist reply) request)))
    (devtools-http--drop-cached entries)))

;;; Requests

(defun devtools-http--make-settings ()
  "Make the settings of the request being made, and put them in its context.
Return them, a plist (:base-url :timeout ...), see `devtools-http-context'."
  (let ((settings (mapcan (lambda (name)
                            (list (intern (concat ":" name))
                                  (cadr (devtools-http--setting-entry name))))
                          devtools-http--settings)))
    (setq devtools-http-context (plist-put devtools-http-context :settings settings))
    settings))

(defun devtools-http--make-url ()
  "Make the URL of the request being made, and put it in its context.
Call it once its settings are made, see `devtools-http--make-settings'.
Return the URL, joined to the base URL if relative."
  (let* ((state devtools-http--state)
         (url (devtools-http--url (devtools-http--evaluate-text
                                   (plist-get (devtools-http--state-template state) :url) "the URL")
                                  (plist-get (plist-get devtools-http-context :settings) :base-url)
                                  (format "%s/%s" (devtools-http--state-profile state)
                                          (plist-get (devtools-http--state-api state) :name)))))
    (setq devtools-http-context (plist-put devtools-http-context :url url))
    url))

(defun devtools-http-evaluate-request (template api profile)
  "Return the request TEMPLATE to API in PROFILE, ready to send.
TEMPLATE is made by `devtools-http-request-template'.  The request is
a plist (:method :url :headers :body :timeout :insecure :invalidate-on
:resend :template :cached): :headers (NAME . VALUE) pairs, :timeout in
milliseconds or nil, :template TEMPLATE, :cached the cache entries its
calls used (see `devtools-http-cached'); for the others, see
`devtools-http--parse-setting'.

Its {{(FN ARG ...)}} calls are made, in its settings first, then its
URL, headers and body, see `devtools-http-context'.  Its settings
override API's keys, as PROFILE defines them now: its :base-url,
:request-timeout (else PROFILE's), :auth, :auth-login and :insecure; a
relative URL is joined to the base URL.  A :typed-timeout in TEMPLATE, in
milliseconds (0 for none), replaces the timeout.

API's :headers come first, a header of the same name in the request
replacing it, then the User-Agent of `devtools-http-user-agent' unless
there is one, then the Authorization its :auth (or the auth setting)
asks for, with the secret of its :auth-secret if it has one, unless
the request has one.  Signal a `user-error', so that
nothing is sent, if a call fails or a setting is invalid."
  (devtools-http--call-with-state
   template api profile
   (lambda ()
     (let* ((api (devtools-http--state-api devtools-http--state))
            (settings (devtools-http--make-settings))
            (url (devtools-http--make-url))
            (headers (mapcar (pcase-lambda (`(,name . ,value))
                               (cons name (devtools-http--evaluate-text value (format "the header %s" name))))
                             (plist-get template :headers)))
            (headers (devtools-http--add-user-agent
                      (append (seq-remove (pcase-lambda (`(,name . ,_))
                                            (assoc-string name headers t))
                                          (plist-get api :headers))
                              headers)))
            (authorization (and (not (assoc-string "Authorization" headers t))
                                (devtools-http--authorization (plist-get settings :auth) url
                                                              (plist-get settings :auth-login)
                                                              (plist-get api :auth-secret)
                                                              (format "%s/%s" profile (plist-get api :name)))))
            (body (and (plist-get template :body)
                       (devtools-http--evaluate-text (plist-get template :body) "the body")))
            (typed (plist-get template :typed-timeout)))
       (list :method (plist-get template :method)
             :url url
             :headers (append headers (and authorization `(("Authorization" . ,authorization))))
             :body body
             :timeout (if typed (and (> typed 0) typed) (plist-get settings :timeout))
             :insecure (plist-get settings :insecure)
             :invalidate-on (plist-get settings :invalidate-on)
             :resend (plist-get settings :resend)
             :template template
             :cached (devtools-http--state-cached devtools-http--state))))))

(defun devtools-http-resolve-request (start end)
  "Return the request of the block from START to END, ready to send.
START is the block's ## line, END its #! line.  That is its template,
see `devtools-http-request-template', with its calls made, see
`devtools-http-evaluate-request'."
  (devtools-http-evaluate-request (devtools-http-request-template start end)
                                  devtools-http-api devtools-http-profile))

;;; Sending

(defvar devtools-http--runs (make-hash-table :test #'equal)
  "Requests not answered yet, by run id: the request buffer that sent them.")

(defun devtools-http--cancel-run (id)
  "Cancel the request ID; return nil if it was answered already."
  (when (and (gethash id devtools-http--runs) (devtools-server-running-p))
    (devtools-server-request "query/cancel" (list :runId id) #'ignore)
    t))

(defvar devtools-http-send-functions nil
  "Functions called when a request sent ends, answered or failed.
Each is called with a plist describing it, made by
`devtools-http-send-entry'.  A request sent once more after its
response dropped cached values (#@@ resend) ends on its own, so each
send is described.  A request whose calls fail is not sent, so not
described.")

(defun devtools-http--template-url (template api)
  "Return the URL of TEMPLATE to API, its function calls as written.
A relative URL is joined to the base URL as written: TEMPLATE's
base-url setting, else API's :base-url.  A URL starting with a call, or
without a base URL, is returned as written."
  (let ((url (plist-get template :url))
        (base (or (cdr (assoc-string "base-url" (plist-get template :settings) t))
                  (plist-get api :base-url))))
    (if (or (string-match-p "\\`\\(?:https?://\\|{{\\)" url) (null base) (string-empty-p base))
        url
      (concat (string-remove-suffix "/" base) (if (string-prefix-p "/" url) "" "/") url))))

(defun devtools-http-send-entry (api profile name location request started &rest props)
  "Return the plist describing a request sent, for `devtools-http-send-functions'.
It has :time (STARTED, a float time) :profile (PROFILE) :api (API's
name) :name (NAME, the request file's name, nil for the default file)
:file :line and :text (the request file, the line of the block's ##
line and the block as written, from LOCATION, see
`devtools-http--request-location'; :file is nil without a file, and
LOCATION's marker is left out) :method :url (see
`devtools-http--template-url') :timeout (REQUEST's, in milliseconds,
left out when nil) :elapsed (seconds since STARTED) :template
\(REQUEST's template, see `devtools-http-request-template'), then
PROPS, those that are not nil: :status and :size (the response's
status and body size in bytes), :error (its message, on failure) and
:resent (the status it was sent again after), and :description (the
text of the block's ## line, if any).  No value made by a function
call or found in auth-source is in it: the template keeps its calls as
written, and only the request's own headers."
  (let ((template (plist-get request :template)))
    (append (list :time started :profile profile :api (plist-get api :name) :name name
                  :file (plist-get location :file) :line (plist-get location :line)
                  :text (plist-get location :text)
                  :method (plist-get template :method)
                  :url (devtools-http--template-url template api))
            (when-let* ((timeout (plist-get request :timeout)))
              (list :timeout timeout))
            (list :elapsed (- (float-time) started)
                  :template template)
            (cl-loop for (key value) on props by #'cddr
                     when value append (list key value))
            (when-let* ((description (plist-get template :description)))
              (list :description description)))))

(defun devtools-http-execute (api profile template &optional source location into)
  "Send the request TEMPLATE to API in PROFILE and show the response.
TEMPLATE is made by `devtools-http-request-template'; its function
calls are made now, see `devtools-http-evaluate-request', so a failing
one is a `user-error' and nothing is sent.  SOURCE is the request file
it comes from, if any: its response buffer shows the response, and
\\<devtools-http-request-mode-map>\\[devtools-http-cancel] there cancels it.  LOCATION, a plist (:file :line
:marker :text), is where the request's block is in its file, nil if it
came from none, see `devtools-http--request-location': \\<devtools-http-response-mode-map>\\[devtools-http-response-visit-request] in the
response buffer goes there, and `devtools-http-send-functions' get its
:file, :line and :text.  Its :marker is optional; it is never
recorded.  Sending it again from the response buffer sends TEMPLATE
again, its calls made anew, with the same LOCATION.

If the response matches the request's #@@ invalidate-on, the cached
values its calls used are dropped (see `devtools-http-cached'); with
#@@ resend = true, TEMPLATE is then sent once more.

INTO t shows the response in a new temporary response buffer instead
of the file's, see `devtools-http-response-start'; sending it again
from there (INTO that buffer) sends it into that buffer, and the
file's response buffer is left as it is."
  ;; Fail before making calls if the server cannot start.
  (devtools-server)
  (let ((api (devtools-http--current-api api profile)))
    (devtools-http--send api profile (devtools-http-evaluate-request template api profile)
                         (and (buffer-live-p source) source) location nil into)))

(defun devtools-http--resend (api profile template source location buffer reply elapsed)
  "Send TEMPLATE to API in PROFILE again, after REPLY dropped its cached values.
Its calls are made anew.  SOURCE is its request file, or nil, LOCATION
where it is there; BUFFER its response buffer, showing why it could not
be sent, ELAPSED seconds after the first send.  The response goes to
BUFFER again, a temporary one too."
  (let ((status (plist-get reply :status)))
    (condition-case err
        (devtools-http--send api profile (devtools-http-evaluate-request template api profile)
                             (and (buffer-live-p source) source) location status
                             (and (buffer-local-value 'devtools-http-response--temporary buffer)
                                  buffer))
      (error
       (with-current-buffer buffer
         (setq devtools-http-response--info (plist-put devtools-http-response--info :resent status)))
       (devtools-http-response-show-error
        buffer (list :message (format "could not send again after %d: %s" status (error-message-string err)))
        elapsed)))))

(defun devtools-http--save-response (api profile request buffer reply)
  "Keep REPLY to REQUEST, to API in PROFILE, for {{(response ...)}}.
Its number goes in the response BUFFER's header line; see
`devtools-saved-add-response'."
  (let ((template (plist-get request :template)))
    (with-current-buffer buffer
      (setq devtools-http-response--info
            (plist-put devtools-http-response--info :saved
                       (devtools-saved-add-response
                        profile reply :api (plist-get api :name) :method (plist-get template :method)
                        :url (devtools-http--template-url template api)
                        :description (plist-get template :description)))))))

(defun devtools-http--send (api profile request source location &optional resent into)
  "Send REQUEST to API in PROFILE and show the response; return its buffer.
REQUEST is made by `devtools-http-evaluate-request'.  SOURCE is the
request file it comes from, or nil, LOCATION where it is there.  RESENT
is the status of the response it is sent again after, see
`devtools-http-execute'.  INTO is the response buffer it goes to, see
`devtools-http-response-start'."
  (let* ((name (and source (buffer-local-value 'devtools-http-request-name source)))
         (template (plist-get request :template))
         ;; After its calls: the response buffer, its history entry and
         ;; the time it took all start here.
         (started (float-time))
         (buffer nil))
    (setq buffer (devtools-http-response-start
                  api profile request name
                  ;; A temporary buffer's `g' sends again into it.
                  (lambda () (devtools-http-execute api profile template source location
                                                    (and into buffer)))
                  location started into))
    (let ((run (list 'run))
          (run-id (format "h%d" (cl-incf devtools-http--run-count))))
      (with-current-buffer buffer
        (setq devtools-http-response--info (thread-first devtools-http-response--info
                                                         (plist-put :run run)
                                                         (plist-put :source source)
                                                         (plist-put :resent resent))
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
             :maxBodyBytes devtools-http-max-body-size
             ;; The headers have the User-Agent to send, if any.
             :userAgent "")
       (lambda (response error)
         (remhash run-id devtools-http--runs)
         (let ((dropped (and response (devtools-http--invalidate request response)))
               (elapsed (- (float-time) started)))
           ;; A request sent again in the meantime is stale.
           (when (and (buffer-live-p buffer)
                      (eq run (plist-get (buffer-local-value 'devtools-http-response--info buffer) :run)))
             (cond
              (error (devtools-http-response-show-error buffer error elapsed))
              ((and dropped (> dropped 0) (plist-get request :resend) (not resent))
               (devtools-http--resend api profile template source location buffer response elapsed))
              (t
               (when (and dropped (> dropped 0))
                 (with-current-buffer buffer
                   (setq devtools-http-response--info
                         (plist-put devtools-http-response--info :dropped dropped))))
               (devtools-http--save-response api profile request buffer response)
               (devtools-http-response-show buffer response elapsed))))
           (run-hook-with-args 'devtools-http-send-functions
                               (devtools-http-send-entry
                                api profile name location request started
                                :status (plist-get response :status) :size (plist-get response :size)
                                :error (plist-get error :message) :resent resent)))))
      buffer)))

(defun devtools-http--request-location (start end)
  "Return where the block from START to END is in this buffer's file, or nil.
That is a plist (:file :line :marker :text), :line and :marker at its
## line, :text the block as written."
  (when buffer-file-name
    (list :file buffer-file-name
          :line (line-number-at-pos start)
          ;; Text inserted where the block starts, a block typed above it
          ;; say, goes before it: the marker moves on with the block.
          :marker (copy-marker start t)
          :text (buffer-substring-no-properties start end))))

(defun devtools-http--parameter-line ()
  "Return (NAME VALUE) of the #@ or @ line at point, or nil."
  (pcase (devtools-http--variable-line)
    (`(parameter ,name ,value) (list name value))))

(defun devtools-http--used-parameter-lines (start end names)
  "Return where the lines giving the parameters NAMES their values start.
NAMES are parameters the request of the block from START to END used.
For each, the latest #@ or @ line for it in the block, the one that
wins; else the line that bound it (see
`devtools-http-parameters-run-set'), if it still binds it to that
value.  Parameters without such a line have none."
  (let* ((block (devtools-http--parse-block start end))
         (lines (reverse (cl-mapcar #'cons (plist-get block :positions) (plist-get block :lines)))))
    (delq nil
          (mapcar (lambda (name)
                    (or (car (seq-find (pcase-lambda (`(,_ ,kind ,line-name))
                                         (and (eq kind 'parameter)
                                              (string-equal-ignore-case line-name name)))
                                       lines))
                        (devtools-parameters--bound-line
                         name (cdr (assoc-string name devtools-http-parameters-bound t))
                         devtools-http--parameters-bound-lines #'devtools-http--parameter-line)))
                  (seq-uniq names #'string-equal-ignore-case)))))

(defun devtools-http--send-block (start end &optional timeout temporary)
  "Send the request of the block from START to END.
TIMEOUT, in milliseconds, replaces the one that applies; 0 means none.
TEMPORARY non-nil shows the response in a new temporary response
buffer, see `devtools-http-response-start'.  The block pulses, and the
parameter lines whose values it used are highlighted, wherever they
are, see `devtools-http--used-parameter-lines'."
  (let* ((devtools-http--parameters-used (list nil))
         (buffer (current-buffer))
         (template (devtools-http-request-template start end)))
    (when timeout
      (setq template (plist-put template :typed-timeout timeout)))
    (prog1 (devtools-http-execute devtools-http-api devtools-http-profile template buffer
                                  (devtools-http--request-location start end)
                                  (and temporary t))
      (with-current-buffer buffer
        (pulse-momentary-highlight-region start end)
        (devtools-parameters-highlight-lines
         (devtools-http--used-parameter-lines start end (car devtools-http--parameters-used)))))))

(defun devtools-http--check-linked ()
  "Signal a `user-error' unless the current buffer is a request file."
  (unless devtools-http-api
    (user-error "Buffer is not linked to an API; open it with `devtools-http-request'")))

(defun devtools-http-switch-to-response (&optional full)
  "Go to the response buffer of this request file.
That is the one \\<devtools-http-request-mode-map>\\[devtools-http-send] shows its responses in.  Its window is
selected if it shows in this frame, else the window is split for it,
the response below, or on the right, as `devtools-switch-split' says.
With FULL, interactively the prefix argument, it fills the frame
instead: the other windows close.
\\<devtools-http-response-mode-map>\\[devtools-http-response-switch-to-file] there comes back."
  (interactive "P")
  (devtools-http--check-linked)
  (devtools-switch-to-buffer
   (or (get-buffer (devtools-http-response-buffer-name
                    devtools-http-api devtools-http-profile devtools-http-request-name))
       (user-error "No response buffer for this file yet; send a request with %s"
                   (substitute-command-keys
                    "\\<devtools-http-request-mode-map>\\[devtools-http-send]")))
   'result
   full))

(defun devtools-http--prefix-temporary-p (arg)
  "Return non-nil if the prefix argument ARG asks for a temporary response buffer.
That is \\[universal-argument] \\[universal-argument], (16), as for queries; other prefixes change nothing."
  (equal arg '(16)))

(defun devtools-http-send (&optional temporary)
  "Send the request of the ## ... #! block at point and show the response.
Parameters are replaced first and function calls made, see
`devtools-http-request-template'; if a parameter has no value, or a
call fails, nothing is sent.  The block pulses, and the lines that gave
its parameters their values are highlighted, see
`devtools-http--used-parameter-lines'.  Outside blocks, on a parameter line
\(#@ or @ NAME = VALUE, or @unset NAME), or with a region holding only
such lines, it binds (or unbinds) those parameters for this file
instead, see `devtools-http-parameters-bound'.  There is no request
outside a block, nor in a ## block without its #! line.

With TEMPORARY, interactively \\[universal-argument] \\[universal-argument], the response shows in a new
response buffer of its own, which later sends from this file leave
alone, see `devtools-http-response-start'."
  (interactive (list (devtools-http--prefix-temporary-p current-prefix-arg)))
  (devtools-http--check-linked)
  (if (use-region-p)
      (unless (devtools-http-parameters-run-set (region-beginning) (region-end))
        (user-error "A region binds parameter lines only; a request is sent from its ## ... #! block"))
    (unless (and (null (devtools-http--block-at (point)))
                 (devtools-http-parameters-run-set (line-beginning-position) (line-end-position)))
      (apply #'devtools-http--send-block
             (append (devtools-http--block-bounds) (list nil temporary))))))

(defun devtools-http-send-with-timeout (timeout &optional temporary)
  "Send the request of the block at point once, stopping it after TIMEOUT.
TIMEOUT is in milliseconds; nil or 0 means no limit.  Interactively, it
asks for the timeout, offering the one that would apply; 0 or none
means no limit for this request.  TEMPORARY, interactively \\[universal-argument] \\[universal-argument],
shows the response in a new response buffer, as for `devtools-http-send'."
  (interactive
   (progn
     (devtools-http--check-linked)
     ;; Whatever stops the request anyway does so before the question;
     ;; of its calls, only those of the timeout setting are made.
     (let ((template (apply #'devtools-http-request-template (devtools-http--block-bounds))))
       (list (devtools-sql--read-timeout
              (devtools-http--call-with-state
               template devtools-http-api devtools-http-profile
               (lambda () (cadr (devtools-http--setting-entry "timeout")))))
             (devtools-http--prefix-temporary-p current-prefix-arg)))))
  (apply #'devtools-http--send-block
         (append (devtools-http--block-bounds) (list (or timeout 0) temporary))))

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

;;; Going to a request of this file

(defun devtools-http-imenu-create-index ()
  "Return the imenu index of this request file: its ## descriptions, in order.
Each is at its ## line; requests without one are not listed."
  (save-excursion
    (goto-char (point-min))
    (let (entries)
      (while (re-search-forward devtools-http--block-start-regexp nil t)
        (unless (string-empty-p (match-string 1))
          (push (cons (match-string-no-properties 1) (match-beginning 0)) entries)))
      (devtools-imenu--index (nreverse entries)))))

;;; Modes

(defconst devtools-http--methods-regexp
  (regexp-opt '("GET" "HEAD" "POST" "PUT" "PATCH" "DELETE" "OPTIONS" "TRACE" "CONNECT") 'words)
  "The usual HTTP methods.")

(defconst devtools-http-mode-font-lock-keywords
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
              font-lock-defaults '(devtools-http-mode-font-lock-keywords t)
              imenu-create-index-function #'devtools-http-imenu-create-index
              imenu-auto-rescan t))

(autoload 'devtools-find-open-environment "devtools-find-open" nil t)
(autoload 'devtools-show-value "devtools-show-value" nil t)

(autoload 'devtools-move-line-down "devtools-move-line" nil t)
(autoload 'devtools-move-line-up "devtools-move-line" nil t)

(defvar-keymap devtools-http-request-mode-map
  "C-c C-c" #'devtools-http-send
  "C-c C-k" #'devtools-http-cancel
  "C-c C-t" #'devtools-http-send-with-timeout
  "C-c C-u" #'devtools-http-parameters-unbind
  "C-c C-v" #'devtools-show-value
  "C-c C-y" #'devtools-saved-insert-number
  "C-c C-r" #'devtools-http-switch-to-response
  "M-n" #'devtools-http-next-request
  "M-p" #'devtools-http-previous-request
  "M-N" #'devtools-move-line-down
  "M-P" #'devtools-move-line-up
  "C-S-o" #'devtools-imenu
  "C-c C-o" #'devtools-find-open-environment)

(define-minor-mode devtools-http-request-mode
  "Send the requests of a devtools request file into a response buffer.
\\{devtools-http-request-mode-map}"
  :lighter " DevHTTP"
  :keymap devtools-http-request-mode-map
  (devtools-imenu--setup #'devtools-http-imenu-create-index devtools-http-request-mode)
  ;; The header line shows the parameters of the block at point.
  (devtools-sql-block-parameters-setup (and devtools-http-request-mode #'devtools-http--block-parameters)))

(provide 'devtools-http)
;;; devtools-http.el ends here
