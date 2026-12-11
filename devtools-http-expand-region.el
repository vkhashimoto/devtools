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

;;; Reading JSON

;; A node is (KIND START END INSIDE CHILDREN): KIND `string', `atom'
;; (a number, a literal or a template), `object', `array' or `pair';
;; INSIDE the (START . END) of what is between a string's quotes or a
;; container's braces or brackets, blanks left out, nil for the others;
;; CHILDREN a container's members, a pair's key and value, a string's
;; templates.

(defun devtools-http-er--template-end (limit)
  "Return the end of the {{name}} or {{(fn ...)}} at point, or nil.
It is looked for up to LIMIT, on this line."
  (when (looking-at "{{")
    (save-excursion
      (let ((bound (min limit (line-end-position))))
        (if (looking-at "{{[ \t]*(")
            (re-search-forward ")[ \t]*}}" bound t)
          (search-forward "}}" bound t))))))

(defun devtools-http-er--blanks (limit)
  "Skip blanks forward, up to LIMIT."
  (skip-chars-forward " \t\n\r" limit))

(defun devtools-http-er--inside (open end)
  "Return (START . END) of what is after OPEN up to END, blanks left out."
  (save-excursion
    (goto-char end)
    (skip-chars-backward " \t\n\r" (1+ open))
    (let ((end (point)))
      (goto-char (1+ open))
      (skip-chars-forward " \t\n\r" end)
      (cons (point) end))))

(defun devtools-http-er--string (limit)
  "Read the string at point, up to LIMIT, and return its node.
One not closed ends at its line's end."
  (let ((start (point))
        templates closed)
    (forward-char 1)
    (while (and (< (point) limit) (not closed) (not (eq (char-after) ?\n)))
      (let ((template (devtools-http-er--template-end limit)))
        (cond (template
               (push (list 'atom (point) template nil nil) templates)
               (goto-char template))
              ((and (eq (char-after) ?\\) (< (1+ (point)) limit)
                    (not (eq (char-after (1+ (point))) ?\n)))
               (forward-char 2))
              ((eq (char-after) ?\") (forward-char 1) (setq closed t))
              (t (forward-char 1)))))
    (list 'string start (point)
          (cons (1+ start) (if closed (1- (point)) (point)))
          (nreverse templates))))

(defun devtools-http-er--atom (limit)
  "Read the number, literal or template at point, up to LIMIT.
Return its node, or nil if there is none at point."
  (let ((start (point)))
    (while (and (< (point) limit)
                (let ((template (devtools-http-er--template-end limit)))
                  (cond (template (goto-char template))
                        ((memq (char-after) '(?\s ?\t ?\n ?\r ?, ?: ?\[ ?\] ?{ ?} ?\")) nil)
                        (t (forward-char 1) t)))))
    (and (> (point) start) (list 'atom start (point) nil nil))))

(defun devtools-http-er--container (limit)
  "Read the object or array at point, up to LIMIT, and return its node.
One not closed ends before the closer of another kind, or at LIMIT,
after its last member."
  (let* ((start (point))
         (object (eq (char-after) ?{))
         (close (if object ?} ?\]))
         (end nil)
         (closed nil)
         (last (1+ start))
         members)
    (forward-char 1)
    (while (not end)
      (devtools-http-er--blanks limit)
      (cond
       ((>= (point) limit) (setq end last))
       ((eq (char-after) close) (forward-char 1) (setq end (point) closed t))
       ((memq (char-after) '(?\] ?})) (setq end last))
       ((eq (char-after) ?,) (forward-char 1))
       (t
        (let ((value (devtools-http-er--value limit)))
          (if (not value)
              (forward-char 1)            ; A stray :.
            (when object
              (let ((after (point)))
                (devtools-http-er--blanks limit)
                (if (not (eq (char-after) ?:))
                    (goto-char after)
                  (forward-char 1)
                  (let ((colon-end (point))
                        (pair-value (progn (devtools-http-er--blanks limit)
                                           (devtools-http-er--value limit))))
                    (setq value (list 'pair (nth 1 value)
                                      (if pair-value (nth 2 pair-value) colon-end)
                                      nil (delq nil (list value pair-value))))))))
            (push value members)
            (setq last (nth 2 value)))))))
    (list (if object 'object 'array) start end
          (devtools-http-er--inside start (if closed (1- end) end))
          (nreverse members))))

(defun devtools-http-er--value (limit)
  "Read the JSON value at point, up to LIMIT, and return its node.
Nil, point unmoved, if there is none at point: at a , : ] or }."
  (cond ((>= (point) limit) nil)
        ((devtools-http-er--template-end limit) (devtools-http-er--atom limit))
        ((memq (char-after) '(?{ ?\[)) (devtools-http-er--container limit))
        ((eq (char-after) ?\") (devtools-http-er--string limit))
        (t (devtools-http-er--atom limit))))

(defun devtools-http-er--parse (start end)
  "Return the nodes of the JSON values between START and END."
  (save-excursion
    (goto-char start)
    (let (nodes)
      (while (progn (devtools-http-er--blanks end) (< (point) end))
        (if-let* ((node (devtools-http-er--value end)))
            (push node nodes)
          (forward-char 1)))
      (nreverse nodes))))

(defun devtools-http-er--holding (nodes start end)
  "Return the first of NODES holding START to END, their ends included."
  (seq-find (pcase-lambda (`(,_ ,node-start ,node-end . ,_))
              (and (<= node-start start) (<= end node-end)))
            nodes))

(defun devtools-http-er--json-steps (body start end)
  "Return the JSON steps around START to END in BODY, innermost first.
BODY is the (START . END) of the body.  Each is (START . END)."
  (let ((nodes (devtools-http-er--parse (car body) (cdr body)))
        node steps)
    (while (setq node (devtools-http-er--holding nodes start end))
      (pcase-let ((`(,kind ,node-start ,node-end ,inside ,children) node))
        (push (cons node-start node-end) steps)
        (when inside (push inside steps))
        ;; The word at point, in a string and not in its templates.
        (when (and (eq kind 'string)
                   (<= (car inside) start) (<= end (cdr inside))
                   (not (devtools-http-er--holding children start end)))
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
