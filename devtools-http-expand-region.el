;;; devtools-http-expand-region.el --- Request steps for expand-region  -*- lexical-binding: t; -*-

;;; Commentary:

;; Teaches expand-region (https://github.com/magnars/expand-region.el)
;; the structure of request files, in every `devtools-http-mode'
;; buffer.  In a JSON body, its steps are these alone:
;;
;;   word       the word at point in a string
;;   string     its contents, then the string with its quotes
;;   value      a string, number, literal, {{name}} or {{(fn ...)}},
;;              object or array
;;   pair       "key": value, without its comma, from the key too
;;   container  the inside of the object or array around, then the
;;              object or array with its braces or brackets
;;
;; then the pair and container around that, and on, the body, and the
;; block (from its ## line to its #!).  Templates are one value,
;; wherever they are, strings included, quotes in their calls too.
;; Malformed JSON is read as well as it goes: a container not closed
;; ends with the body or at the wrong closer, a string at its line's
;; end.  A body is JSON when the block's Content-Type says so, or, with
;; none, when it starts with { or [.
;;
;; Elsewhere, expand-region's own steps apply, with the header value
;; and line, the body and the block added.  The steps are added once
;; expand-region is loaded; nothing here loads it.

;;; Code:

(require 'seq)
(require 'devtools-http)
(require 'devtools-http-json)
(require 'devtools-sql-expand-region)

(defvar er/try-expand-list)
(declare-function er/enable-mode-expansions "expand-region-core" (mode add-fn))

;;; The parts of a request

(defun devtools-http-er--request (pos)
  "Return the parts of the request whose block holds POS, or nil.
A plist:
  :block    (START . END) of its block, from its ## line to its #!;
            for a ## line without its #!, up to the next ## line or
            the end of the buffer, blank lines left out
  :headers  its headers, each (NAME (START . END) VALUE-START . VALUE-END),
            START to END being the header without the blanks around
  :body     (START . END) of its body, blanks left out, nil if none
  :json     non-nil if the body is JSON: the Content-Type says so, or,
            with none, the body starts with { or [.
Unlike `devtools-http--parse-block', never signal: what is not a
request line or a header is skipped."
  (save-excursion
    (pcase (devtools-http--block-at pos)
      (`(,start . ,rest)
       (goto-char start)
       (forward-line 1)
       (let* ((limit (if rest
                         (save-excursion (goto-char (car rest)) (line-beginning-position))
                       (save-excursion
                         (if (re-search-forward devtools-http--block-start-regexp nil t)
                             (match-beginning 0)
                           (point-max)))))
              (block (cons start (or (car rest)
                                     (save-excursion
                                       (goto-char limit)
                                       (skip-chars-backward " \t\n" start)
                                       (point)))))
              (state 'preamble)
              headers body-start)
         (while (and (< (point) limit) (not body-start))
           (cond
            ((looking-at "[ \t]*$")
             (when (eq state 'headers) (setq body-start (line-beginning-position 2))))
            ((looking-at "[ \t]*[#@]"))
            ((eq state 'preamble) (setq state 'headers))
            ((looking-at "[ \t]*\\([!#$%&'*+.^_`|~[:alnum:]-]+\\)[ \t]*:[ \t]*\\(.*?\\)[ \t]*$")
             (push (cons (match-string-no-properties 1)
                         (cons (cons (match-beginning 1) (match-end 2))
                               (cons (match-beginning 2) (match-end 2))))
                   headers)))
           (forward-line 1))
         (let ((body (when (and body-start (< body-start limit))
                       (goto-char limit)
                       (skip-chars-backward " \t\n" body-start)
                       (let ((end (point)))
                         (goto-char body-start)
                         (skip-chars-forward " \t\n" end)
                         (and (< (point) end) (cons (point) end)))))
               (type (when-let* ((header (assoc-string "content-type" headers t)))
                       (downcase (devtools-http-er--text (cddr header))))))
           (list :block block :headers (nreverse headers) :body body
                 :json (and body
                            ;; A {{type}} says nothing yet.
                            (if (and type (not (string-search "{{" type)))
                                (string-search "json" type)
                              (memq (char-after (car body)) '(?{ ?\[)))))))))))

(defun devtools-http-er--text (bounds)
  "Return the text from (START . END), BOUNDS, without properties."
  (buffer-substring-no-properties (car bounds) (cdr bounds)))

;;; JSON

(defun devtools-http-er--json-steps (body start end)
  "Return the JSON steps around START to END in BODY, innermost first.
BODY is the (START . END) of the body.  Each is (START . END)."
  (let ((nodes (devtools-http-json--parse (car body) (cdr body) t))
        node steps)
    (while (setq node (devtools-http-json--holding nodes start end))
      (pcase-let ((`(,kind ,node-start ,node-end ,inside ,children) node))
        (push (cons node-start node-end) steps)
        (when inside (push inside steps))
        ;; The word at point, in a string and not in its templates.
        (when (and (eq kind 'string)
                   (<= (car inside) start) (<= end (cdr inside))
                   (not (devtools-http-json--holding children start end)))
          (save-excursion
            (goto-char start)
            (when (= (skip-syntax-forward "w" end) (- end start))
              (let ((word-end (progn (skip-syntax-forward "w" (cdr inside)) (point)))
                    (word-start (progn (goto-char start)
                                       (skip-syntax-backward "w" (car inside))
                                       (point))))
                (push (cons word-start word-end) steps)))))
        (setq nodes children)))
    steps))

;;; Steps

(defun devtools-http-er--json-body ()
  "Return the (START . END) of the JSON body holding the region, or nil."
  (pcase-let* ((`(,start . ,end) (devtools-sql-er--region))
               (request (devtools-http-er--request start))
               (body (plist-get request :body)))
    (and body (plist-get request :json) (<= (car body) start) (<= end (cdr body))
         body)))

(defun devtools-http-er-mark-json ()
  "Select the next JSON unit around the region, in a JSON body.
That is the word at point in a string, the string's contents, the
value (string, number, literal, template, object or array), the
\"key\": value pair, then the inside of the object or array around
it, the object or array itself, and on outwards."
  (interactive)
  (when-let* ((body (devtools-http-er--json-body)))
    (pcase-let ((`(,start . ,end) (devtools-sql-er--region)))
      (devtools-sql-er--select
       (seq-find (lambda (bounds) (devtools-sql-er--bigger-p bounds start end))
                 (devtools-http-er--json-steps body start end))))))

(defun devtools-http-er--header (start end)
  "Return the header of the request holding START to END, or nil.
That is (NAME (START . END) VALUE-START . VALUE-END), as
`devtools-http-er--request' gives it."
  (seq-find (pcase-lambda (`(,_ (,line-start . ,line-end) . ,_))
              (and (<= line-start start) (<= end line-end)))
            (plist-get (devtools-http-er--request start) :headers)))

(defun devtools-http-er-mark-header-value ()
  "Select the value of the request header around the region."
  (interactive)
  (pcase-let ((`(,start . ,end) (devtools-sql-er--region)))
    (devtools-sql-er--select (cddr (devtools-http-er--header start end)))))

(defun devtools-http-er-mark-header ()
  "Select the request header around the region, Name: value."
  (interactive)
  (pcase-let ((`(,start . ,end) (devtools-sql-er--region)))
    (devtools-sql-er--select (cadr (devtools-http-er--header start end)))))

(defun devtools-http-er-mark-body ()
  "Select the body of the request around the region."
  (interactive)
  (devtools-sql-er--select
   (plist-get (devtools-http-er--request (car (devtools-sql-er--region))) :body)))

(defun devtools-http-er-mark-block ()
  "Select the block of the request around the region, from ## to #!."
  (interactive)
  (devtools-sql-er--select
   (plist-get (devtools-http-er--request (car (devtools-sql-er--region))) :block)))

;;; expand-region

(defun devtools-http-er--outside-json (step)
  "Return a step calling STEP, unless the region is in a JSON body."
  (lambda ()
    (unless (devtools-http-er--json-body)
      (funcall step))))

(defun devtools-http-er-add-expansions ()
  "Add the request steps to expand-region in this buffer.
In a JSON body, expand-region's own steps don't apply: they don't
know JSON strings and templates.  `er/mark-defun' goes everywhere:
a request file has no defuns."
  (setq-local er/try-expand-list
              (append (mapcar #'devtools-http-er--outside-json
                              (remove 'er/mark-defun (default-value 'er/try-expand-list)))
                      '(devtools-http-er-mark-json devtools-http-er-mark-header-value
                        devtools-http-er-mark-header devtools-http-er-mark-body
                        devtools-http-er-mark-block))))

(with-eval-after-load 'expand-region
  (er/enable-mode-expansions 'devtools-http-mode #'devtools-http-er-add-expansions))

(provide 'devtools-http-expand-region)
;;; devtools-http-expand-region.el ends here
