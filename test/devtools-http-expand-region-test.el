;;; devtools-http-expand-region-test.el --- Tests for expand-region in request files  -*- lexical-binding: t; -*-

;;; Commentary:

;; Loaded after test/devtools-test.el.

;;; Code:

(require 'ert)
(require 'devtools)

(defconst devtools-http-er-test--block
  (concat "## Create an order\n"
          "#@ customer = acme\n"
          "POST /orders/{{id}}\n"
          "Content-Type: application/json\n"
          "X-Trace: abc def\n"
          "\n"
          "{\n"
          "  \"customer\": \"{{customer}} and co\",\n"
          "  \"id\": {{id}},\n"
          "  \"token\": \"Bearer {{(sops \"a b\")}}\",\n"
          "  \"lines\": [\n"
          "    {\"sku\": \"A-1\", \"qty\": 2, \"tags\": [\"x\", \"y\"]},\n"
          "    {\"sku\": \"B-2\", \"qty\": -1.5e3, \"gift\": true}\n"
          "  ],\n"
          "  \"why\": \"(y) z\",\n"
          "  \"note\": \"a {b} [c], d: e\"\n"
          "}\n"
          "#!")
  "A request with a JSON body.")

(defconst devtools-http-er-test--text
  (concat "# Orders\n@id = 42\n\n" devtools-http-er-test--block "\n\n## Next\nGET /x\n#!\n")
  "A request file holding `devtools-http-er-test--block'.")

(defconst devtools-http-er-test--body
  (substring devtools-http-er-test--block
             (1+ (string-search "\n{\n" devtools-http-er-test--block))
             (- (length devtools-http-er-test--block) (length "\n#!")))
  "The body of `devtools-http-er-test--block'.")

(defconst devtools-http-er-test--lines
  (concat "[\n"
          "    {\"sku\": \"A-1\", \"qty\": 2, \"tags\": [\"x\", \"y\"]},\n"
          "    {\"sku\": \"B-2\", \"qty\": -1.5e3, \"gift\": true}\n"
          "  ]")
  "The array of lines in `devtools-http-er-test--body'.")

(defmacro devtools-http-er-test--in (text needle &rest body)
  "Run BODY in a request file holding TEXT, point at NEEDLE's start."
  (declare (indent 2))
  `(with-temp-buffer
     (insert ,text)
     (devtools-http-mode)
     (transient-mark-mode 1)
     (goto-char (point-min))
     (search-forward ,needle)
     (goto-char (match-beginning 0))
     (deactivate-mark)
     ,@body))

(defun devtools-http-er-test--region ()
  "Return the text of the region, or nil if it is not active."
  (and (use-region-p) (buffer-substring-no-properties (region-beginning) (region-end))))

(defun devtools-http-er-test--mark (text needle mark &optional region-end)
  "In TEXT, select from NEEDLE to REGION-END and call MARK.
With no REGION-END, start from point at NEEDLE's start.  Return the
text selected after, or nil if nothing was."
  (devtools-http-er-test--in text needle
    (when region-end
      (set-mark (+ (point) (length region-end)))
      (activate-mark))
    (let ((before (and (use-region-p) (cons (region-beginning) (region-end)))))
      (funcall mark)
      (when (and (use-region-p)
                 (not (equal before (cons (region-beginning) (region-end)))))
        (devtools-http-er-test--region)))))

(defun devtools-http-er-test--json (needle &optional text)
  "Return what `devtools-http-er-mark-json' selects in turn from NEEDLE.
In TEXT, `devtools-http-er-test--text' by default, until it selects
nothing more."
  (devtools-http-er-test--in (or text devtools-http-er-test--text) needle
    (let (steps)
      (while (progn (devtools-http-er-mark-json)
                    (not (equal (devtools-http-er-test--region) (car steps))))
        (push (devtools-http-er-test--region) steps))
      (nreverse steps))))

(ert-deftest devtools-http-er-test-strings ()
  (let ((pair "\"customer\": \"{{customer}} and co\""))
    ;; A word, the contents, the string, its pair, the object.
    (should (equal (devtools-http-er-test--json "co\",")
                   (list "co" "{{customer}} and co" "\"{{customer}} and co\"" pair
                         (substring devtools-http-er-test--body 4 -2)
                         devtools-http-er-test--body)))
    ;; A template in a string is one value.
    (should (equal (seq-take (devtools-http-er-test--json "customer}} and") 4)
                   (list "{{customer}}" "{{customer}} and co" "\"{{customer}} and co\"" pair))))
  ;; Quotes in a call don't end the string.
  (should (equal (seq-take (devtools-http-er-test--json "b\")}}") 3)
                 '("{{(sops \"a b\")}}" "Bearer {{(sops \"a b\")}}"
                   "\"Bearer {{(sops \"a b\")}}\"")))
  ;; Nor do braces, brackets, commas and colons in a string count.
  (should (equal (seq-take (devtools-http-er-test--json "b} [c]") 4)
                 '("b" "a {b} [c], d: e" "\"a {b} [c], d: e\""
                   "\"note\": \"a {b} [c], d: e\"")))
  (should (equal (seq-take (devtools-http-er-test--json "y) z") 3)
                 '("y" "(y) z" "\"(y) z\""))))

(ert-deftest devtools-http-er-test-values ()
  ;; An unquoted template, then its pair, without the comma.
  (should (equal (seq-take (devtools-http-er-test--json "id}},") 2)
                 '("{{id}}" "\"id\": {{id}}")))
  ;; A number whole, then outwards through objects and arrays.
  (should (equal (devtools-http-er-test--json "1.5e3")
                 (list "-1.5e3" "\"qty\": -1.5e3"
                       "\"sku\": \"B-2\", \"qty\": -1.5e3, \"gift\": true"
                       "{\"sku\": \"B-2\", \"qty\": -1.5e3, \"gift\": true}"
                       (substring devtools-http-er-test--lines 6 -4)
                       devtools-http-er-test--lines
                       (concat "\"lines\": " devtools-http-er-test--lines)
                       (substring devtools-http-er-test--body 4 -2)
                       devtools-http-er-test--body)))
  (should (equal (seq-take (devtools-http-er-test--json "true") 2)
                 '("true" "\"gift\": true")))
  ;; From a key: the key, then its pair.
  (should (equal (seq-take (devtools-http-er-test--json "sku\": \"A") 3)
                 '("sku" "\"sku\"" "\"sku\": \"A-1\"")))
  ;; From between members: the inside of their container.
  (should (equal (seq-take (devtools-http-er-test--json " \"y\"]") 2)
                 '("\"x\", \"y\"" "[\"x\", \"y\"]")))
  ;; From between a key and its value.
  (should (equal (car (devtools-http-er-test--json " 2, \"tags")) "\"qty\": 2")))

(ert-deftest devtools-http-er-test-documented ()
  ;; The example of docs/http.md.
  (let ((body "{\"customer\": {\"name\": \"acme corp\", \"tags\": [\"a\"]}}"))
    (should (equal (devtools-http-er-test--json "acme" (concat "## R\nPOST /x\n\n" body "\n#!\n"))
                   (list "acme" "acme corp" "\"acme corp\"" "\"name\": \"acme corp\""
                         "\"name\": \"acme corp\", \"tags\": [\"a\"]"
                         "{\"name\": \"acme corp\", \"tags\": [\"a\"]}"
                         "\"customer\": {\"name\": \"acme corp\", \"tags\": [\"a\"]}"
                         body)))))

(ert-deftest devtools-http-er-test-malformed ()
  (let ((text (lambda (body)
                (concat "## Broken\nPOST /x\nContent-Type: application/json\n\n" body "\n#!\n"))))
    ;; Containers not closed end with the body, after their last member.
    (should (equal (devtools-http-er-test--json "2\n" (funcall text "{\"a\": {\"b\": 1}, \"c\": [1, 2\n"))
                   '("2" "1, 2" "[1, 2" "\"c\": [1, 2" "\"a\": {\"b\": 1}, \"c\": [1, 2"
                     "{\"a\": {\"b\": 1}, \"c\": [1, 2")))
    ;; Before the closer of another kind.
    (should (equal (devtools-http-er-test--json "1}" (funcall text "{\"a\": [1}"))
                   '("1" "[1" "\"a\": [1" "{\"a\": [1}")))
    ;; A string not closed ends with its line.
    (should (equal (seq-take (devtools-http-er-test--json "b\n" (funcall text "{\"a\": \"b\n, \"c\": 1}")) 3)
                   '("b" "\"b" "\"a\": \"b")))
    ;; A pair without its value.
    (should (equal (seq-take (devtools-http-er-test--json "a\"" (funcall text "{\"a\": , \"c\": 1}")) 3)
                   '("a" "\"a\"" "\"a\":")))
    ;; Never an error, wherever point is.
    (dolist (body '("{\"a\": [1, {\"b\": \"x}" "]}{[" "{\"a\" \"b\" : : , ]" "\"{{(f \"x\"" "{{a}"
                    "[{{(f \"a\")}}, {{b}}]" "{\"a\": \"\\"))
      (with-temp-buffer
        (insert (funcall text body))
        (devtools-http-mode)
        (transient-mark-mode 1)
        (dotimes (i (buffer-size))
          (goto-char (1+ i))
          (deactivate-mark)
          (dotimes (_ 6)
            (devtools-http-er-mark-json)))))))

(ert-deftest devtools-http-er-test-json-or-not ()
  (let ((text (lambda (headers body)
                (concat "## R\nPOST /x\n" headers "\n" body "\n#!\n"))))
    ;; Another Content-Type: not JSON.
    (should-not (devtools-http-er-test--mark (funcall text "Content-Type: text/plain\n" "{\"a\": 1}")
                                             "1}" #'devtools-http-er-mark-json))
    ;; JSON by its Content-Type, whatever the case, or a body starting
    ;; with { or [ without one, or with a template as the type.
    (dolist (headers '("content-type: Application/merge-patch+JSON\n" ""
                       "Content-Type: {{type}}\n"))
      (should (equal (devtools-http-er-test--mark (funcall text headers "[1, 2]")
                                                  "1," #'devtools-http-er-mark-json)
                     "1")))
    (should-not (devtools-http-er-test--mark (funcall text "" "a=1&b=[2]")
                                             "2]" #'devtools-http-er-mark-json))
    ;; Not outside the body.
    (should-not (devtools-http-er-test--mark devtools-http-er-test--text "orders"
                                             #'devtools-http-er-mark-json))))

(ert-deftest devtools-http-er-test-request-parts ()
  (let ((text devtools-http-er-test--text))
    (should (equal (devtools-http-er-test--mark text "def" #'devtools-http-er-mark-header-value)
                   "abc def"))
    (should (equal (devtools-http-er-test--mark text "def" #'devtools-http-er-mark-header)
                   "X-Trace: abc def"))
    (should (equal (devtools-http-er-test--mark text "X-Trace" #'devtools-http-er-mark-header)
                   "X-Trace: abc def"))
    ;; Not a header: the request line, a body line.
    (should-not (devtools-http-er-test--mark text "orders" #'devtools-http-er-mark-header))
    (should-not (devtools-http-er-test--mark text "qty" #'devtools-http-er-mark-header))
    (should (equal (devtools-http-er-test--mark text "qty" #'devtools-http-er-mark-body)
                   devtools-http-er-test--body))
    (should (equal (devtools-http-er-test--mark text "def" #'devtools-http-er-mark-block)
                   devtools-http-er-test--block))
    (should (equal (devtools-http-er-test--mark text "{\n  \"customer" #'devtools-http-er-mark-block
                                                devtools-http-er-test--body)
                   devtools-http-er-test--block))
    (should-not (devtools-http-er-test--mark text "Orders" #'devtools-http-er-mark-block)))
  ;; A ## without its #!: up to the next ## line, blank lines left out.
  (let ((text "## Broken\nPOST /x\n\n{\"a\": 1}\n\n## Next\nGET /y\n#!\n"))
    (should (equal (devtools-http-er-test--mark text "1}" #'devtools-http-er-mark-block)
                   "## Broken\nPOST /x\n\n{\"a\": 1}"))
    (should (equal (devtools-http-er-test--json "1}" text) '("1" "\"a\": 1" "{\"a\": 1}")))))

(defun devtools-http-er-test--expand (text needle count)
  "Return the regions `er/expand-region' selects COUNT times from NEEDLE in TEXT.
Each once, the same one twice in a row once."
  (devtools-http-er-test--in text needle
    (let ((last-command nil)
          (steps nil))
      (dotimes (_ count)
        (setq this-command 'er/expand-region)
        (let ((inhibit-message t)) (er/expand-region 1))
        (setq last-command 'er/expand-region)
        (let ((region (devtools-http-er-test--region)))
          (unless (equal region (car steps)) (push region steps))))
      (setq this-command 'er/contract-region)
      (er/contract-region 1)
      (push (devtools-http-er-test--region) steps)
      (nreverse steps))))

(ert-deftest devtools-http-er-test-expand-region ()
  (skip-unless (require 'expand-region nil t))
  (with-temp-buffer
    (devtools-http-mode)
    (should (memq 'devtools-http-er-mark-json er/try-expand-list))
    (should-not (memq 'er/mark-defun er/try-expand-list)))
  (let ((text devtools-http-er-test--text))
    ;; In the body, the JSON steps alone: not (y) of expand-region's pairs.
    (let ((steps (devtools-http-er-test--expand text "y) z" 6)))
      (should (equal (seq-take steps 4)
                     '("y" "(y) z" "\"(y) z\"" "\"why\": \"(y) z\""))))
    (let ((steps (devtools-http-er-test--expand text "co\"," 10)))
      (should (equal (seq-take steps 4)
                     '("co" "{{customer}} and co" "\"{{customer}} and co\""
                       "\"customer\": \"{{customer}} and co\"")))
      (should (equal (nth 5 steps) devtools-http-er-test--body))
      (should (equal (nth 6 steps) devtools-http-er-test--block))
      (should (equal (nth 7 steps) text))
      ;; Contracting goes back to the block.
      (should (equal (car (last steps)) devtools-http-er-test--block)))
    ;; In headers, expand-region's steps, then the value, the header and
    ;; the block.
    (should (equal (seq-take (devtools-http-er-test--expand text "def" 4) 4)
                   (list "def" "abc def" "X-Trace: abc def" devtools-http-er-test--block)))))

;;; devtools-http-expand-region-test.el ends here
