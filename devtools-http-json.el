;;; devtools-http-json.el --- A tolerant JSON reader  -*- lexical-binding: t; -*-

;;; Commentary:

;; Reads the JSON between two positions of the current buffer into
;; nodes, each with its bounds, for expand-region in request bodies and
;; for copying the value at point in response buffers.  Malformed JSON
;; is read as well as it goes: a container not closed ends with the
;; text or at the wrong closer, a string at its line's end.  In request
;; bodies, {{name}} and {{(fn ...)}} are values, in strings too.  Only
;; the text counts, not the buffer's mode or syntax table.

;;; Code:

(require 'seq)

;; A node is (KIND START END INSIDE CHILDREN): KIND `string', `atom'
;; (a number, a literal or a template), `object', `array' or `pair';
;; INSIDE the (START . END) of what is between a string's quotes or a
;; container's braces or brackets, blanks left out, nil for the others;
;; CHILDREN a container's members, a pair's key and value, a string's
;; templates.

(defvar devtools-http-json--templates nil
  "Non-nil if {{name}} and {{(fn ...)}} are values, as in request bodies.
`devtools-http-json--parse' binds it.")

(defun devtools-http-json--template-end (limit)
  "Return the end of the {{name}} or {{(fn ...)}} at point, or nil.
It is looked for up to LIMIT, on this line.  Always nil unless
`devtools-http-json--templates'."
  (when (and devtools-http-json--templates (looking-at "{{"))
    (save-excursion
      (let ((bound (min limit (line-end-position))))
        (if (looking-at "{{[ \t]*(")
            (re-search-forward ")[ \t]*}}" bound t)
          (search-forward "}}" bound t))))))

(defun devtools-http-json--blanks (limit)
  "Skip blanks forward, up to LIMIT."
  (skip-chars-forward " \t\n\r" limit))

(defun devtools-http-json--inside (open end)
  "Return (START . END) of what is after OPEN up to END, blanks left out."
  (save-excursion
    (goto-char end)
    (skip-chars-backward " \t\n\r" (1+ open))
    (let ((end (point)))
      (goto-char (1+ open))
      (skip-chars-forward " \t\n\r" end)
      (cons (point) end))))

(defun devtools-http-json--string (limit)
  "Read the string at point, up to LIMIT, and return its node.
One not closed ends at its line's end."
  (let ((start (point))
        ;; What can't end the string nor start an escape or a template.
        (plain (if devtools-http-json--templates "^\"\\\\\n{" "^\"\\\\\n"))
        templates closed)
    (forward-char 1)
    (while (and (not closed)
                (progn (skip-chars-forward plain limit) (< (point) limit))
                (not (eq (char-after) ?\n)))
      (let ((template (devtools-http-json--template-end limit)))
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

(defun devtools-http-json--atom (limit)
  "Read the number, literal or template at point, up to LIMIT.
Return its node, or nil if there is none at point."
  (let ((start (point)))
    (while (and (< (point) limit)
                (let ((template (devtools-http-json--template-end limit)))
                  (cond (template (goto-char template))
                        ((memq (char-after) '(?\s ?\t ?\n ?\r ?, ?: ?\[ ?\] ?{ ?} ?\")) nil)
                        (t (forward-char 1) t)))))
    (and (> (point) start) (list 'atom start (point) nil nil))))

(defun devtools-http-json--container (limit)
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
      (devtools-http-json--blanks limit)
      (cond
       ((>= (point) limit) (setq end last))
       ((eq (char-after) close) (forward-char 1) (setq end (point) closed t))
       ((memq (char-after) '(?\] ?})) (setq end last))
       ((eq (char-after) ?,) (forward-char 1))
       (t
        (let ((value (devtools-http-json--value limit)))
          (if (not value)
              (forward-char 1)            ; A stray :.
            (when object
              (let ((after (point)))
                (devtools-http-json--blanks limit)
                (if (not (eq (char-after) ?:))
                    (goto-char after)
                  (forward-char 1)
                  (let ((colon-end (point))
                        (pair-value (progn (devtools-http-json--blanks limit)
                                           (devtools-http-json--value limit))))
                    (setq value (list 'pair (nth 1 value)
                                      (if pair-value (nth 2 pair-value) colon-end)
                                      nil (delq nil (list value pair-value))))))))
            (push value members)
            (setq last (nth 2 value)))))))
    (list (if object 'object 'array) start end
          (devtools-http-json--inside start (if closed (1- end) end))
          (nreverse members))))

(defun devtools-http-json--value (limit)
  "Read the JSON value at point, up to LIMIT, and return its node.
Nil, point unmoved, if there is none at point: at a , : ] or }."
  (cond ((>= (point) limit) nil)
        ((devtools-http-json--template-end limit) (devtools-http-json--atom limit))
        ((memq (char-after) '(?{ ?\[)) (devtools-http-json--container limit))
        ((eq (char-after) ?\") (devtools-http-json--string limit))
        (t (devtools-http-json--atom limit))))

(defun devtools-http-json--parse (start end &optional templates)
  "Return the nodes of the JSON values between START and END.
With TEMPLATES, {{name}} and {{(fn ...)}} are values, as in request
bodies; else they are text like any other."
  (let ((devtools-http-json--templates templates))
    (save-excursion
      (goto-char start)
      (let (nodes)
        (while (progn (devtools-http-json--blanks end) (< (point) end))
          (if-let* ((node (devtools-http-json--value end)))
              (push node nodes)
            (forward-char 1)))
        (nreverse nodes)))))

(defun devtools-http-json--holding (nodes start end)
  "Return the first of NODES holding START to END, their ends included."
  (seq-find (pcase-lambda (`(,_ ,node-start ,node-end . ,_))
              (and (<= node-start start) (<= end node-end)))
            nodes))

(provide 'devtools-http-json)
;;; devtools-http-json.el ends here
