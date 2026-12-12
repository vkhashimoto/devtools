;;; devtools-show-value.el --- See a value as it would be used  -*- lexical-binding: t; -*-

;;; Commentary:

;; C-c C-v in a query or request file shows what point is on as it
;; would be used, without running or sending anything:
;;
;; - on a {{(...)}} call, what it returns, its mapper applied;
;; - on a parameter line (--@ or @set, #@ or @), or a setting line of a
;;   request file (#@@), its value, its calls made;
;; - elsewhere in a query, the SQL as it would run, its parameters
;;   replaced and their calls made;
;; - elsewhere in a request block, the request as it would be sent:
;;   method, URL, headers (the API's and Authorization too) and body,
;;   its calls made.
;;
;; A short value of one line shows in the echo area, anything else in
;; the *devtools value* buffer: JSON indented and highlighted, SQL as in
;; sql-mode, a request as an HTTP message.  Showing a value makes its
;; calls, in the file's environment: a function fetching a token runs,
;; unless its value is cached.

;;; Code:

(require 'subr-x)
(require 'devtools-calls)
(require 'devtools-sql)
(require 'devtools-http)
(require 'devtools-http-response)

(declare-function js-json-mode "js")

(defconst devtools-show-value-buffer-name "*devtools value*"
  "The buffer showing a value too long for the echo area.")

;;; Showing

(define-derived-mode devtools-show-value-mode special-mode "Devtools-Value"
  "A value shown by `devtools-show-value', as it would be used.
\\{devtools-show-value-mode-map}")

(defun devtools-show-value--json-p (text)
  "Return non-nil if TEXT is a JSON object or array, to indent."
  (and (string-match-p "\\`[ \t\n\r]*[[{]" text)
       (<= (string-bytes text) devtools-http-response-format-max-size)
       (devtools-http-response--json-p text)))

(defun devtools-show-value--format (text kind)
  "Return TEXT as the buffer shows it for KIND, `value', `sql' or `request'.
JSON is indented and highlighted, SQL highlighted; a request comes
formatted, see `devtools-show-value--request'."
  (pcase kind
    ('sql (devtools-http-response--fontify text #'sql-mode))
    ('request text)
    (_ (if (devtools-show-value--json-p text)
           (devtools-http-response--fontify (devtools-http-response--indent-json text) #'js-json-mode)
         text))))

(defun devtools-show-value--show (text kind title &optional prefix)
  "Show TEXT, of KIND, in the echo area if short, else in a buffer.
KIND is `value', `sql' or `request', always shown in the buffer.  TITLE
says what TEXT is, in the buffer's header line; PREFIX goes before it
in the echo area."
  (let ((line (concat prefix (if (string-empty-p text) "(empty)" text))))
    (if (and (not (eq kind 'request))
             (not (string-search "\n" line))
             (< (string-width line) (frame-width)))
        (message "%s" line)
      (let ((buffer (get-buffer-create devtools-show-value-buffer-name)))
        (with-current-buffer buffer
          (devtools-show-value-mode)
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert (devtools-show-value--format text kind))
            (unless (bolp) (insert "\n"))
            (goto-char (point-min)))
          (setq header-line-format (string-replace "%" "%%" title)))
        (pop-to-buffer buffer)))))

;;; Query files

(defun devtools-show-value--sql-line ()
  "Return (NAME START END) of the parameter line at point, or nil.
That is an --@ or @set line, START and END the bounds of its value;
--@@ lines are settings, not parameters."
  (save-excursion
    (forward-line 0)
    (let ((case-fold-search t))
      (and (looking-at devtools-sql--setting-line-regexp)
           (not (equal (match-string 1) "--@@"))
           (list (match-string-no-properties 2) (match-beginning 3) (match-end 3))))))

(defun devtools-show-value--sql ()
  "Show the value at point in a query file, see `devtools-show-value'."
  (if-let* ((line (devtools-show-value--sql-line)))
      (pcase-let* ((`(,name ,start ,end) line)
                   (values (devtools-sql-query-settings (line-beginning-position) (line-end-position)))
                   (text (buffer-substring-no-properties start end))
                   (call (and (>= (point) start) (devtools-calls-at text (- (point) start)))))
        (if call
            (let ((written (substring text (car call) (cdr call))))
              (devtools-show-value--show (devtools-sql-parameter-value name written values)
                                         'value written))
          (devtools-show-value--show (devtools-sql-parameter-value name text values)
                                     'value (format "Parameter %s" name) (format "%s = " name))))
    (let ((query (apply #'devtools-sql-resolve-query (devtools-sql--query-bounds))))
      (when (string-empty-p query)
        (user-error "No query at point"))
      (devtools-show-value--show query 'sql "The query as it would run; nothing ran"))))

;;; Request files

(defun devtools-show-value--request-line (start)
  "Return the start of the request line of the block from START, its ## line.
That is the first line after the parameter, setting, comment and
blank lines following the ## line."
  (save-excursion
    (goto-char start)
    (forward-line 1)
    (while (and (not (eobp))
                (or (looking-at "[ \t]*\\(?:#\\|$\\)") (devtools-http--variable-line)))
      (forward-line 1))
    (point)))

(defun devtools-show-value--http-template (block)
  "Return the template whose context the calls at point are made in.
BLOCK is (START END) of the request block at point, its template then,
see `devtools-http-request-template'; or nil, outside blocks: the
parameters bound and the settings outside blocks down to point."
  (if block
      (apply #'devtools-http-request-template block)
    (let* ((values devtools-http-parameters-bound)
           (devtools-calls-missing nil)
           (settings (mapcar (pcase-lambda (`(,name . ,value))
                               (cons name (devtools-http--template-text
                                           value values (format "#@@ %s" name)
                                           (string-equal-ignore-case name "invalidate-on"))))
                             (devtools-http--settings-in-force nil (line-end-position)))))
      (when devtools-calls-missing
        (devtools-http--missing-parameters (reverse devtools-calls-missing)))
      (list :settings settings :parameters values))))

(defun devtools-show-value--http-text (text where block url)
  "Return TEXT, written in WHERE, with its parameters replaced and calls made.
BLOCK is (START END) of the request block TEXT is in, or nil; the calls
are made in its context, see `devtools-show-value--http-template'.
With URL, its settings and URL are made first, as for a header or the
body, for `devtools-http-context'."
  (let ((template (devtools-show-value--http-template block)))
    (devtools-http--call-with-state
     template devtools-http-api devtools-http-profile
     (lambda ()
       (when url
         (devtools-http--make-settings)
         (devtools-http--make-url))
       (let* ((devtools-calls-missing nil)
              (text (devtools-http--template-text text (plist-get template :parameters) where)))
         (when devtools-calls-missing
           (devtools-http--missing-parameters (reverse devtools-calls-missing)))
         (devtools-http--evaluate-text text where))))))

(defun devtools-show-value--request (request)
  "Return REQUEST, made by `devtools-http-evaluate-request', as an HTTP message.
Its body is indented and highlighted if JSON, as a response's is."
  (let ((headers (plist-get request :headers))
        (body (plist-get request :body)))
    (concat (propertize (plist-get request :method) 'font-lock-face 'font-lock-keyword-face)
            " " (propertize (plist-get request :url) 'font-lock-face 'font-lock-string-face) "\n"
            (mapconcat (pcase-lambda (`(,name . ,value))
                         (concat (propertize name 'font-lock-face 'font-lock-type-face) ": " value "\n"))
                       headers "")
            (and body
                 (concat "\n" (devtools-http-response--format-body
                               body (cdr (assoc-string "Content-Type" headers t))))))))

(defun devtools-show-value--http ()
  "Show the value at point in a request file, see `devtools-show-value'."
  (devtools-http--check-linked)
  (let* ((block (and (devtools-http--block-at (point)) (devtools-http--block-bounds)))
         (request-line (and block (devtools-show-value--request-line (car block))))
         (bol (line-beginning-position))
         (variable (and (or (null block) (< bol request-line))
                        (save-excursion
                          (forward-line 0)
                          (let ((case-fold-search t))
                            (and (looking-at devtools-http--variable-line-regexp)
                                 (list (if (equal (match-string 1) "#@@") "Setting" "Parameter")
                                       (match-string-no-properties 2)
                                       (match-string-no-properties 3)))))))
         (line (buffer-substring-no-properties bol (line-end-position)))
         (call (devtools-calls-at line (- (point) bol))))
    (cond
     (call
      (let ((written (substring line (car call) (cdr call))))
        (devtools-show-value--show
         (devtools-show-value--http-text written written block
                                         (and block (not variable) (> bol request-line)))
         'value written)))
     (variable
      (pcase-let ((`(,kind ,name ,value) variable))
        (devtools-show-value--show
         (devtools-show-value--http-text value (format "%s %s" (downcase kind) name) block nil)
         'value (format "%s %s" kind name) (format "%s = " name))))
     (block
      (devtools-show-value--show
       (devtools-show-value--request (apply #'devtools-http-resolve-request block))
       'request "The request as it would be sent; nothing was sent"))
     (t (user-error "Nothing to show here: put point on a {{(...)}} call, a parameter line or in a request block")))))

;;; The command

(defun devtools-show-value ()
  "Show the value at point as it would be used, running and sending nothing.
In a query or request file:

- on a {{(...)}} call, what it returns, its mapper applied;
- on a parameter line, --@ or @set, #@ or @, or a #@@ setting line,
  its value, its calls made;
- elsewhere in a query, the SQL as it would run, its parameters
  replaced and their calls made, see `devtools-sql-resolve-query';
- elsewhere in a request block, the request as it would be sent,
  method, URL, headers and body, its calls made, see
  `devtools-http-resolve-request'.

A short value of one line shows in the echo area, anything else in
the buffer `devtools-show-value-buffer-name'.  The calls are made, in
the file's environment: a function fetching a token runs, unless its
value is cached (see `devtools-http-cached').  A call failing, or a
parameter without a value, says why."
  (interactive)
  (cond (devtools-sql-connection (devtools-show-value--sql))
        (devtools-http-api (devtools-show-value--http))
        (t (user-error "Not a query or request file"))))

(provide 'devtools-show-value)
;;; devtools-show-value.el ends here
