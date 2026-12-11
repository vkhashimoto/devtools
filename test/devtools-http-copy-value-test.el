;;; devtools-http-copy-value-test.el --- Tests for copying the JSON value at point  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first.
;; w in a response buffer, with point in a JSON body.  Loaded before
;; test/devtools-http-test.el, so its helpers are not used here.

;;; Code:

(require 'ert)
(require 'devtools)

(defconst devtools-http-copy-value-test--body
  (concat "{\"data\":{\"items\":["
          "{\"id\":1,\"name\":\"Widget \\\"A\\\"\\n\",\"price\":1.10,\"tags\":[\"x\",\"y\"],"
          "\"ok\":true,\"gone\":null},"
          "{\"id\":2,\"name\":\"Gadget\",\"dims\":{}}],"
          "\"a.b\":{\"\":\"empty\"},\"count\":2},"
          "\"note\":\"caf\\u00e9 \\ud83d\\ude00\"}")
  "A JSON body, compact, as the server sends it.")

(defun devtools-http-copy-value-test--response (body &optional content-type &rest more)
  "Return a response with BODY, of CONTENT-TYPE (JSON's by default).
MORE is put in front of it: :truncated t, say."
  (append more
          (list :status 200 :statusText "OK" :proto "HTTP/1.1"
                :headers (vector (vector "Content-Type" (or content-type "application/json")))
                :body body :size (string-bytes body) :elapsedMs 5)))

(defmacro devtools-http-copy-value-test--with (response &rest body)
  "Run BODY in a response buffer of local/api showing RESPONSE."
  (declare (indent 1))
  `(let ((buffer (save-window-excursion
                   (devtools-http-response-start
                    '(:name "api") 'local '(:method "GET" :url "http://api.test/x") nil #'ignore))))
     (unwind-protect
         (with-current-buffer buffer
           (let ((kill-ring nil))
             (devtools-http-response-show buffer ,response 0.1)
             ,@body))
       (kill-buffer buffer))))

(defun devtools-http-copy-value-test--copy (&optional needle offset)
  "Press w with point OFFSET chars after the start of NEEDLE in the body.
With no NEEDLE, where point is.  Return (COPIED MESSAGE)."
  (when needle
    (goto-char (or (text-property-any (point-min) (point-max) 'devtools-http-response-body t)
                   (point-min)))
    (search-forward needle)
    (goto-char (+ (match-beginning 0) (or offset 0))))
  (let (messages)
    (cl-letf (((symbol-function 'message)
               (lambda (format &rest args)
                 (when format (push (apply #'format-message format args) messages)))))
      (devtools-http-response-copy))
    (list (car kill-ring) (car messages))))

(defmacro devtools-http-copy-value-test--in-body (&rest body)
  "Run BODY in a response buffer showing `devtools-http-copy-value-test--body'."
  `(devtools-http-copy-value-test--with
       (devtools-http-copy-value-test--response devtools-http-copy-value-test--body)
     ,@body))

(ert-deftest devtools-http-copy-value-test-strings ()
  (devtools-http-copy-value-test--in-body
    ;; Unquoted, its escapes undone; from either quote too.
    (dolist (offset '(0 1 5 15))
      (should (equal (devtools-http-copy-value-test--copy "\"Widget" offset)
                     '("Widget \"A\"\n" "Copied data.items.0.name (string, 11 chars)"))))
    (should (equal (devtools-http-copy-value-test--copy "\"caf" 3)
                   '("café 😀" "Copied note (string, 6 chars)")))
    ;; In an array, by its index.
    (should (equal (devtools-http-copy-value-test--copy "\"y\"")
                   '("y" "Copied data.items.0.tags.1 (string, 1 char)")))))

(ert-deftest devtools-http-copy-value-test-numbers-and-literals ()
  (devtools-http-copy-value-test--in-body
    ;; As written: 1.10 stays 1.10.
    (should (equal (devtools-http-copy-value-test--copy "1.10" 2)
                   '("1.10" "Copied data.items.0.price (number)")))
    (should (equal (devtools-http-copy-value-test--copy "true")
                   '("true" "Copied data.items.0.ok (boolean)")))
    (should (equal (devtools-http-copy-value-test--copy "null" 3)
                   '("null" "Copied data.items.0.gone (null)")))
    (should (equal (devtools-http-copy-value-test--copy "\"count\": 2" 9)
                   '("2" "Copied data.count (number)")))))

(ert-deftest devtools-http-copy-value-test-containers ()
  (devtools-http-copy-value-test--in-body
    (let ((tags "[\n  \"x\",\n  \"y\"\n]")
          (item (concat "{\n  \"id\": 1,\n  \"name\": \"Widget \\\"A\\\"\\n\",\n  \"price\": 1.10,\n"
                        "  \"tags\": [\n    \"x\",\n    \"y\"\n  ],\n  \"ok\": true,\n  \"gone\": null\n}")))
      ;; As shown, as if at the left margin.
      (should (equal (devtools-http-copy-value-test--copy "[\n          \"x\"")
                     (list tags "Copied data.items.0.tags (array, 2 items)")))
      ;; On its closing bracket, and the comma after.
      (should (equal (devtools-http-copy-value-test--copy "],\n        \"ok\"")
                     (list tags "Copied data.items.0.tags (array, 2 items)")))
      (should (equal (devtools-http-copy-value-test--copy "],\n        \"ok\"" 1)
                     (list tags "Copied data.items.0.tags (array, 2 items)")))
      (should (equal (devtools-http-copy-value-test--copy "{\n        \"id\": 1")
                     (list item "Copied data.items.0 (object, 6 keys)")))
      (should (equal (devtools-http-copy-value-test--copy "},\n      {")
                     (list item "Copied data.items.0 (object, 6 keys)"))))
    (should (equal (devtools-http-copy-value-test--copy "{}")
                   '("{}" "Copied data.items.1.dims (object, 0 keys)")))
    (should (equal (devtools-http-copy-value-test--copy "{\n      \"\"")
                   '("{\n  \"\": \"empty\"\n}" "Copied \"data\" \"a.b\" (object, 1 key)")))))

(ert-deftest devtools-http-copy-value-test-keys ()
  (devtools-http-copy-value-test--in-body
    ;; On a key, its colon or the blank after it: the pair's value.
    (dolist (offset '(0 3 6 7))
      (should (equal (devtools-http-copy-value-test--copy "\"name\": \"Gadget\"" offset)
                     '("Gadget" "Copied data.items.1.name (string, 6 chars)"))))
    (should (equal (car (devtools-http-copy-value-test--copy "\"tags\"" 2))
                   "[\n  \"x\",\n  \"y\"\n]"))
    ;; A key holding a dot, or empty: each segment quoted.
    (should (equal (devtools-http-copy-value-test--copy "\"empty\"")
                   '("empty" "Copied \"data\" \"a.b\" \"\" (string, 5 chars)")))
    (should (equal (cadr (devtools-http-copy-value-test--copy "\"a.b\""))
                   "Copied \"data\" \"a.b\" (object, 1 key)"))))

(ert-deftest devtools-http-copy-value-test-separators ()
  (devtools-http-copy-value-test--in-body
    ;; On the comma, at the end of the line or in its indentation: the
    ;; member on that line.
    (dolist (offset '(7 8))
      (should (equal (devtools-http-copy-value-test--copy "\"id\": 1," offset)
                     '("1" "Copied data.items.0.id (number)"))))
    (should (equal (devtools-http-copy-value-test--copy "  \"price\"")
                   '("1.10" "Copied data.items.0.price (number)")))
    (should (equal (devtools-http-copy-value-test--copy "\"gone\": null\n" 12)
                   '("null" "Copied data.items.0.gone (null)")))
    ;; None on the line: the object or array around.
    (should (equal (cadr (devtools-http-copy-value-test--copy "\"items\": [\n" 10))
                   "Copied data.items (array, 2 items)"))
    (should (equal (cadr (devtools-http-copy-value-test--copy "\"data\": {\n" 9))
                   "Copied data (object, 3 keys)"))))

(ert-deftest devtools-http-copy-value-test-body ()
  (devtools-http-copy-value-test--in-body
    (let ((body (devtools-http-response--body-text)))
      (should (string-prefix-p "{\n  \"data\": {\n" body))
      ;; The outermost braces, the line of the first, or before the body.
      (dolist (copy (list (lambda () (devtools-http-copy-value-test--copy "{\n  \"data\""))
                          (lambda () (devtools-http-copy-value-test--copy "{\n  \"data\"" 1))
                          (lambda () (devtools-http-copy-value-test--copy "\n}" 1))
                          (lambda () (goto-char (point-min)) (devtools-http-copy-value-test--copy))
                          (lambda () (goto-char (point-max)) (devtools-http-copy-value-test--copy))))
        (should (equal (funcall copy) (list body "Copied the body")))))))

(ert-deftest devtools-http-copy-value-test-not-json ()
  ;; Not JSON's Content-Type, or not JSON: the body, as before.
  (dolist (response (list (devtools-http-copy-value-test--response "{\"a\": 1}" "text/plain")
                          (devtools-http-copy-value-test--response "{\"a\": 1,,}")))
    (devtools-http-copy-value-test--with response
      (should (equal (devtools-http-copy-value-test--copy "1")
                     (list (plist-get response :body) "Copied the body"))))))

(ert-deftest devtools-http-copy-value-test-region-and-error ()
  (devtools-http-copy-value-test--in-body
    (transient-mark-mode 1)
    (devtools-http-copy-value-test--copy "Gadget")
    (set-mark (point))
    (forward-char 3)
    (activate-mark)
    (should (equal (devtools-http-copy-value-test--copy) '("Gad" "Copied the region")))
    (deactivate-mark)
    (devtools-http-response-show-error (current-buffer) '(:code -32001 :message "connection refused") 0.1)
    (should (equal (devtools-http-copy-value-test--copy) '("connection refused" "Copied the error message")))))

(ert-deftest devtools-http-copy-value-test-truncated ()
  ;; A cut body shows as sent; what parses is copied, a value running
  ;; into the cut saying so.
  (devtools-http-copy-value-test--with
      (devtools-http-copy-value-test--response
       "{\"items\":[{\"id\":1,\"name\":\"abc\"},{\"id\":2,\"note\":\"hello wor" nil :truncated t)
    (should (equal (devtools-http-copy-value-test--copy "1,")
                   '("1" "Copied items.0.id (number)")))
    (should (equal (devtools-http-copy-value-test--copy "{\"id\":1")
                   '("{\"id\":1,\"name\":\"abc\"}" "Copied items.0 (object, 2 keys)")))
    (should (equal (devtools-http-copy-value-test--copy "hello")
                   '("hello wor" "Copied items.1.note (string, 9 chars) (truncated body)")))
    (should (equal (devtools-http-copy-value-test--copy "{\"id\":2")
                   '("{\"id\":2,\"note\":\"hello wor" "Copied items.1 (object, 2 keys) (truncated body)")))
    (goto-char (point-min))
    (should (equal (cadr (devtools-http-copy-value-test--copy)) "Copied the body (truncated)"))))

(ert-deftest devtools-http-copy-value-test-unformatted ()
  ;; JSON over `devtools-http-response-format-max-size' shows as sent.
  (let ((devtools-http-response-format-max-size 4))
    (devtools-http-copy-value-test--with
        (devtools-http-copy-value-test--response "{\"a\":{\"b\":[1,2]},\"t\":\"x {{y\",\"u\":\"z}} w\"}")
      (should (equal (devtools-http-copy-value-test--copy "2")
                     '("2" "Copied a.b.1 (number)")))
      (should (equal (devtools-http-copy-value-test--copy ",2")
                     '("1" "Copied a.b.0 (number)")))
      (should (equal (devtools-http-copy-value-test--copy "[1")
                     '("[1,2]" "Copied a.b (array, 2 items)")))
      ;; {{…}} is text in a response, not a template.
      (should (equal (devtools-http-copy-value-test--copy "z}}")
                     '("z}} w" "Copied u (string, 5 chars)"))))))

(ert-deftest devtools-http-copy-value-test-read-once ()
  ;; The body is read on the first w, again only once re-rendered.
  (let* ((reads 0)
         (parse (symbol-function 'devtools-http-json--parse)))
    (cl-letf (((symbol-function 'devtools-http-json--parse)
               (lambda (&rest args) (cl-incf reads) (apply parse args))))
      (devtools-http-copy-value-test--in-body
        (should (equal (car (devtools-http-copy-value-test--copy "Gadget")) "Gadget"))
        (should (equal (car (devtools-http-copy-value-test--copy "1.10")) "1.10"))
        (should (= reads 1))
        ;; h shows the headers, so the body moves.
        (devtools-http-response-toggle-headers)
        (should (equal (car (devtools-http-copy-value-test--copy "Gadget")) "Gadget"))
        (should (= reads 2))
        ;; Another response, as after g.
        (devtools-http-response-show
         (current-buffer) (devtools-http-copy-value-test--response "{\"a\":[\"Gadget 2\"]}") 0.1)
        (should (equal (devtools-http-copy-value-test--copy "Gadget")
                       '("Gadget 2" "Copied a.0 (string, 8 chars)")))
        (devtools-http-copy-value-test--copy "Gadget")
        (should (= reads 3))))))

(provide 'devtools-http-copy-value-test)
;;; devtools-http-copy-value-test.el ends here
