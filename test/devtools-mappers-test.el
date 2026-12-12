;;; devtools-mappers-test.el --- Tests for mappers of {{(...)}} calls  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers.  The built-in mappers, the trailing mapper of response,
;; response-header, response-status and result, and values typed by
;; their column; the integration test runs a query on the demo database
;; (DEVTOOLS_PG_PORT).

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-http-test
         (expand-file-name "devtools-http-test" (file-name-directory (or load-file-name buffer-file-name))))

(defmacro devtools-mappers-test--fresh (&rest body)
  "Run BODY with nothing kept yet, in a directory of its own."
  (declare (indent 0))
  `(let ((devtools-saved-directory (make-temp-file "devtools-saved" t))
         (devtools-saved--stores (make-hash-table :test #'equal))
         (devtools-saved--cache nil)
         (devtools-saved--warned nil)
         (devtools-saved-responses-max 10000)
         (devtools-saved-results-max 10000))
     (unwind-protect
         (progn ,@body)
       (delete-directory devtools-saved-directory t))))

(defun devtools-mappers-test--add (profile body &rest headers)
  "Keep a 200 reply with BODY and HEADERS, (NAME . VALUE), for PROFILE."
  (devtools-saved-add-response
   profile
   (list :status 200 :statusText "OK" :proto "HTTP/1.1"
         :headers (vconcat (mapcar (lambda (header) (vector (car header) (cdr header))) headers))
         :body body :size (string-bytes body) :elapsedMs 1)
   :api "api" :method "GET" :url "http://api.test/x"))

(defun devtools-mappers-test--add-result (profile columns rows)
  "Keep a result set of COLUMNS, (NAME . TYPE), and ROWS for PROFILE."
  (devtools-saved-add-results
   profile "app" "select ..."
   (devtools-test--response
    (list :columns (vconcat (mapcar (lambda (column) (list :name (car column) :type (cdr column)))
                                    columns))
          :rows (vconcat (mapcar #'vconcat rows))
          :totalRows (length rows) :command (format "SELECT %d" (length rows))))))

(defun devtools-mappers-test--error (thunk)
  "Return the message of the `user-error' THUNK signals."
  (cadr (should-error (funcall thunk) :type 'user-error)))

(defun devtools-mappers-test--object (&rest pairs)
  "Return a hash table of PAIRS, KEY VALUE ..., as `json-parse-string' does."
  (let ((table (make-hash-table :test #'equal)))
    (while pairs
      (puthash (pop pairs) (pop pairs) table))
    table))

(defun devtools-mappers-test-tags (value)
  "Return the tags VALUE, an array, joined by commas: a custom mapper."
  (mapconcat #'identity value ","))

(defun devtools-mappers-test-list (_value)
  "Return a list: a mapper returning what it may not."
  '(a b))

(defun devtools-mappers-test-text (value)
  "Return VALUE and `devtools-mapper-text', as text: a custom mapper."
  (format "%S %S" value devtools-mapper-text))

;;; Built-in mappers

(defconst devtools-mappers-test--string "it's \"q\" \\ é\n\t\1"
  "A string with quotes, a backslash, non-ASCII and control characters.")

(ert-deftest devtools-mappers-test-json ()
  (should (equal (devtools-mapper-json devtools-mappers-test--string)
                 "\"it's \\\"q\\\" \\\\ é\\n\\t\\u0001\""))
  ;; What the JSON parser reads back.
  (should (equal (json-parse-string (devtools-mapper-json devtools-mappers-test--string))
                 devtools-mappers-test--string))
  (should (equal (devtools-mapper-json "") "\"\""))
  (should (equal (devtools-mapper-json 42) "42"))
  (should (equal (devtools-mapper-json -1.5) "-1.5"))
  (should (equal (devtools-mapper-json t) "true"))
  (should (equal (devtools-mapper-json :true) "true"))
  (should (equal (devtools-mapper-json :false) "false"))
  (should (equal (devtools-mapper-json :null) "null"))
  (should (equal (devtools-mapper-json (devtools-mappers-test--object "a" "é" "b" :null)) "{\"a\":\"é\",\"b\":null}"))
  (should (equal (devtools-mapper-json (vector 1 "x\"y" :false (vector))) "[1,\"x\\\"y\",false,[]]"))
  ;; A number as written, while it is the number given.
  (let ((devtools-mapper-text "120.50"))
    (should (equal (devtools-mapper-json 120.5) "120.50"))
    (should (equal (devtools-mapper-json 7) "7"))))

(ert-deftest devtools-mappers-test-json-string ()
  (should (equal (devtools-mapper-json-string devtools-mappers-test--string)
                 "it's \\\"q\\\" \\\\ é\\n\\t\\u0001"))
  (should (equal (devtools-mapper-json-string 3) "3"))
  (should (equal (devtools-mapper-json-string :null) "null"))
  (should (equal (devtools-mapper-json-string t) "true"))
  ;; Not a string: its JSON, escaped.
  (should (equal (devtools-mapper-json-string (devtools-mappers-test--object "a" "b")) "{\\\"a\\\":\\\"b\\\"}"))
  (should (equal (devtools-mapper-json-string (vector "a\\b")) "[\\\"a\\\\\\\\b\\\"]")))

(ert-deftest devtools-mappers-test-sql ()
  (should (equal (devtools-mapper-sql "it's") "'it''s'"))
  (should (equal (devtools-mapper-sql devtools-mappers-test--string) "'it''s \"q\" \\ é\n\t\1'"))
  (should (equal (devtools-mapper-sql "") "''"))
  (should (equal (devtools-mapper-sql 42) "42"))
  (should (equal (devtools-mapper-sql -0.25) "-0.25"))
  (should (equal (devtools-mapper-sql :null) "NULL"))
  (should (equal (devtools-mapper-sql t) "TRUE"))
  (should (equal (devtools-mapper-sql :false) "FALSE"))
  (should (equal (devtools-mapper-sql (devtools-mappers-test--object "o" "it's")) "'{\"o\":\"it''s\"}'"))
  (should (equal (devtools-mapper-sql (vector 1 2)) "'[1,2]'"))
  (let ((devtools-mapper-text "12345678901234567890.0100"))
    (should (equal (devtools-mapper-sql (string-to-number devtools-mapper-text)) "12345678901234567890.0100"))))

(ert-deftest devtools-mappers-test-url ()
  (should (equal (devtools-mapper-url "acme corp") "acme%20corp"))
  (should (equal (devtools-mapper-url devtools-mappers-test--string)
                 "it%27s%20%22q%22%20%5C%20%C3%A9%0A%09%01"))
  (should (equal (devtools-mapper-url "a&b=c/d?e") "a%26b%3Dc%2Fd%3Fe"))
  (should (equal (devtools-mapper-url "safe-._~") "safe-._~"))
  (should (equal (devtools-mapper-url 12) "12"))
  (should (equal (devtools-mapper-url t) "true"))
  (should (equal (devtools-mapper-url :null) "null"))
  (should (equal (devtools-mapper-url (vector "a b")) "%5B%22a%20b%22%5D")))

(ert-deftest devtools-mappers-test-cell ()
  (should (eql (devtools-mapper-cell "42" "int4") 42))
  (should (eql (devtools-mapper-cell "-7" "int8") -7))
  (should (eql (devtools-mapper-cell "12345678901234567890" "numeric") 12345678901234567890))
  (should (eql (devtools-mapper-cell "1.5" "float8") 1.5))
  (should (eql (devtools-mapper-cell "1e+20" "float8") 1e20))
  (should (eql (devtools-mapper-cell "120.50" "numeric") 120.5))
  ;; Not numbers in JSON.
  (should (equal (devtools-mapper-cell "NaN" "numeric") "NaN"))
  (should (equal (devtools-mapper-cell "-Infinity" "float8") "-Infinity"))
  (should (eq (devtools-mapper-cell "t" "bool") t))
  (should (eq (devtools-mapper-cell "f" "bool") :false))
  (should (eq (devtools-mapper-cell nil "text") :null))
  (should (equal (devtools-mapper-cell "42" "text") "42"))
  (should (equal (devtools-mapper-cell "x" nil) "x"))
  (let ((value (devtools-mapper-cell "[1, {\"a\": null, \"b\": true}]" "jsonb")))
    (should (vectorp value))
    (should (eq (gethash "b" (aref value 1)) t))
    (should (equal (devtools-mapper-json value) "[1,{\"a\":null,\"b\":true}]")))
  (should (equal (devtools-mapper-cell "\"s\"" "json") "s"))
  ;; Numbers as written, for the built-in mappers; Emacs numbers otherwise.
  (should (equal (devtools-mapper-apply-cell 'json "120.50" "numeric") "120.50"))
  (should (equal (devtools-mapper-apply-cell 'sql "120.50" "numeric") "120.50"))
  (should (equal (devtools-mapper-apply-cell 'json "12345678901234567890.123456789" "numeric")
                 "12345678901234567890.123456789"))
  (should (equal (devtools-mapper-apply-cell 'devtools-mappers-test-text "120.50" "numeric") "120.5 \"120.50\""))
  (should (equal (devtools-mapper-apply-cell 'devtools-mappers-test-text "x" "text") "\"x\" nil"))
  (should (equal (devtools-mapper-apply-cell 'json "it's" "text") "\"it's\""))
  (should (equal (devtools-mapper-apply-cell 'sql "it's" "varchar") "'it''s'"))
  (should (equal (devtools-mapper-apply-cell 'sql nil "int4") "NULL"))
  (should (equal (devtools-mapper-apply-cell 'json "t" "bool") "true"))
  (should (equal (devtools-mapper-apply-cell 'json "{\"a\": [1, 2.50]}" "jsonb") "{\"a\":[1,2.5]}")))

(ert-deftest devtools-mappers-test-apply ()
  (should (equal (devtools-mapper-apply 'json "x") "\"x\""))
  ;; Not in `devtools-mappers': any function of that name.
  (should (equal (devtools-mapper-apply 'devtools-mappers-test-tags (vector "a" "b")) "a,b"))
  (should (equal (devtools-mapper-apply 'upcase "x") "X"))
  (should (eql (devtools-mapper-apply '1+ 41) 42))
  (let ((devtools-mappers '((tags . devtools-mappers-test-tags))))
    (should (equal (devtools-mapper-apply 'tags (vector "a")) "a")))
  (should (string-match-p "\\`Unknown mapper .nope.: not in .devtools-mappers., nor an Elisp function\\'"
                          (devtools-mappers-test--error (lambda () (devtools-mapper-apply 'nope "x")))))
  (should (string-match-p "\\`Mapper .devtools-mappers-test-list. returned (a b), not a string or a number\\'"
                          (devtools-mappers-test--error
                           (lambda () (devtools-mapper-apply 'devtools-mappers-test-list "x")))))
  (should (string-match-p "\\`Mapper .devtools-mappers-test-tags. failed: "
                          (devtools-mappers-test--error
                           (lambda () (devtools-mapper-apply 'devtools-mappers-test-tags 3))))))

;;; Responses and result sets

(defconst devtools-mappers-test--json
  "{\"headers\": {\"Accept\": \"application/json\"}, \"customer\": {\"name\": \"acme corp\", \"a.b\": \"it's \\\"x\\\"\"},
 \"tags\": [\"a\", \"b\"], \"total\": 120.50, \"ok\": true, \"none\": null}"
  "A JSON body.")

(ert-deftest devtools-mappers-test-response ()
  (devtools-mappers-test--fresh
    (devtools-mappers-test--add 'local devtools-mappers-test--json '("Content-Type" . "application/json"))
    (cl-flet ((field (path &optional mapper) (devtools-saved-response 0 path 'local mapper)))
      (should (equal (field "headers.Accept" 'json) "\"application/json\""))
      (should (equal (field '("customer" "a.b") 'json) "\"it's \\\"x\\\"\""))
      (should (equal (field '("customer" "a.b") 'json-string) "it's \\\"x\\\""))
      (should (equal (field '("customer" "a.b") 'sql) "'it''s \"x\"'"))
      (should (equal (field "customer.name" 'url) "acme%20corp"))
      (should (equal (field "tags" 'json) "[\"a\",\"b\"]"))
      (should (equal (field "tags.1" 'json) "\"b\""))
      (should (equal (field "total" 'json) "120.5"))
      (should (equal (field "ok" 'sql) "TRUE"))
      ;; true as json-parse-string reads it, as a bool column gives it.
      (should (equal (field "ok" 'devtools-mappers-test-text) "t nil"))
      (should (equal (field "none" 'sql) "NULL"))
      (should (equal (field "tags" 'devtools-mappers-test-tags) "a,b"))
      ;; Without a path, the body parsed.
      (should (equal (field nil 'devtools-mappers-test-text)
                     (format "%S nil" (json-parse-string devtools-mappers-test--json
                                                         :null-object :null :false-object :false))))
      (should (equal (field nil 'json)
                     (concat "{\"headers\":{\"Accept\":\"application/json\"},"
                             "\"customer\":{\"name\":\"acme corp\",\"a.b\":\"it's \\\"x\\\"\"},"
                             "\"tags\":[\"a\",\"b\"],\"total\":120.5,\"ok\":true,\"none\":null}")))
      ;; Without a mapper, as before.
      (should (equal (field "headers.Accept") "application/json"))
      (should (equal (field "total") "120.5"))
      (should (equal (field nil) devtools-mappers-test--json)))
    ;; A body that is not JSON: the body, a string.
    (devtools-mappers-test--add 'local "plain \"text\"")
    (should (equal (devtools-saved-response 'last nil 'local 'json) "\"plain \\\"text\\\"\""))
    (should (equal (devtools-saved-response 'last nil 'local) "plain \"text\""))
    ;; Headers are strings, statuses numbers.
    (devtools-mappers-test--add 'local "" '("Location" . "/orders?id=1 2"))
    (should (equal (devtools-saved-response-header 'last "location" 'local 'url) "%2Forders%3Fid%3D1%202"))
    (should (equal (devtools-saved-response-header 'last "location" 'local) "/orders?id=1 2"))
    (should (equal (devtools-saved-response-status 'last 'local 'json) "200"))
    (should (equal (devtools-saved-response-status 'last 'local 'devtools-mappers-test-text) "200 nil"))
    (should (eql (devtools-saved-response-status 'last 'local) 200))
    ;; A missing field is an error still.
    (should (string-match-p "has no nope"
                            (devtools-mappers-test--error (lambda () (devtools-saved-response 0 "nope" 'local 'json)))))))

(ert-deftest devtools-mappers-test-result ()
  (devtools-mappers-test--fresh
    (devtools-mappers-test--add-result
     'local '(("id" . "int4") ("total" . "numeric") ("big" . "numeric") ("rate" . "float8") ("ok" . "bool")
              ("name" . "text") ("data" . "jsonb") ("note" . "text"))
     '(("7" "120.50" "123456789012345678901234567890.000001" "0.25" "f" "it's" "{\"a\": [1, null]}" nil)))
    (cl-flet ((cell (column &optional mapper) (devtools-saved-result 0 0 column 'local mapper)))
      (should (equal (cell "id" 'json) "7"))
      (should (equal (cell "total" 'json) "120.50"))
      (should (equal (cell "total" 'sql) "120.50"))
      (should (equal (cell "big" 'json) "123456789012345678901234567890.000001"))
      (should (equal (cell "rate" 'json) "0.25"))
      (should (equal (cell "ok" 'json) "false"))
      (should (equal (cell "ok" 'sql) "FALSE"))
      (should (equal (cell "ok" 'devtools-mappers-test-text) ":false nil"))
      (should (equal (cell "name" 'json) "\"it's\""))
      (should (equal (cell "name" 'sql) "'it''s'"))
      (should (equal (cell "data" 'json) "{\"a\":[1,null]}"))
      (should (equal (cell "data" 'sql) "'{\"a\":[1,null]}'"))
      (should (equal (cell "note" 'json) "null"))
      (should (equal (cell "note" 'sql) "NULL"))
      ;; Custom mappers get Emacs numbers, the text aside.
      (should (equal (cell "total" 'devtools-mappers-test-text) "120.5 \"120.50\""))
      ;; Without a mapper, as before.
      (should (equal (cell "total") "120.50"))
      (should (equal (cell "ok") "f"))
      (should (equal (devtools-mappers-test--error (lambda () (cell "note")))
                     "Result set #0 in local is NULL at row 0, column note")))
    ;; A result set kept without its types: strings.
    (let* ((file (devtools-saved--data-file 'result 'local 0))
           (data (devtools-saved--read-file file)))
      (cl-remf data :types)
      (devtools-saved--write-file file data)
      (setq devtools-saved--cache nil)
      (should (equal (devtools-saved-result 0 0 "total" 'local 'json) "\"120.50\"")))))

(ert-deftest devtools-mappers-test-short-names ()
  (devtools-mappers-test--fresh
    (devtools-mappers-test--add 'local devtools-mappers-test--json '("Accept" . "text/plain"))
    (devtools-mappers-test--add-result 'local '(("id" . "int4") ("total" . "numeric")) '(("7" "120.50") ("8" "1.10")))
    (let ((devtools-http-context '(:profile local)))
      ;; response: a trailing bare word after WHICH and the path.
      (should (equal (devtools-saved--response-function 'last "headers.Accept" 'json) "\"application/json\""))
      (should (equal (devtools-saved--response-function 'last "customer" "a.b" 'json-string) "it's \\\"x\\\""))
      (should (equal (devtools-saved--response-function 'last "tags" 1 'sql) "'b'"))
      (should (equal (devtools-saved--response-function "0" "customer" "name" 'url) "acme%20corp"))
      (should (string-prefix-p "{\"headers\":" (devtools-saved--response-function 'last 'json)))
      (should (equal (devtools-saved--response-function 'last "customer" "name") "acme corp"))
      ;; response-header: after its name.
      (should (equal (devtools-saved--response-header-function 'last "accept" 'json) "\"text/plain\""))
      (should (equal (devtools-saved--response-header-function 'last "accept") "text/plain"))
      ;; response-status.
      (should (equal (devtools-saved--response-status-function 'last 'json) "200"))
      (should (eql (devtools-saved--response-status-function 'last) 200))
      ;; result: ROW and COLUMN optional before it.
      (should (equal (devtools-saved--result-function 'last 1 "total" 'json) "1.10"))
      (should (equal (devtools-saved--result-function 'last 1 'json) "8"))
      (should (equal (devtools-saved--result-function 'last 'json) "7"))
      (should (equal (devtools-saved--result-function 'last "1" "1") "1.10"))
      (should (string-match-p "Unknown mapper .total."
                              (devtools-mappers-test--error
                               (lambda () (devtools-saved--result-function 'last 0 'total))))))))

;;; In requests

(ert-deftest devtools-mappers-test-request-template ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (devtools-mappers-test--fresh
      (devtools-mappers-test--add 'local devtools-mappers-test--json '("Accept" . "text/plain"))
      (devtools-mappers-test--add-result 'local '(("total" . "numeric")) '(("120.50")))
      (devtools-http-test--with-file "## Customer
POST /orders
Content-Type: application/json

{\"customer\": {{(response last \"headers.Accept\" json)}}}
#!

## All
#@ path = customer.name
GET /orders?customer={{(response last \"customer.name\" url)}}&s={{(response-status last json)}}
X-Accept: {{(response-header last \"Accept\" json-string)}}

{\"total\": {{(result last 0 \"total\" json)}}, \"note\": \"for {{(response last \"customer\" \"a.b\" json-string)}}\", \"tags\": {{(response last \"tags\" devtools-mappers-test-tags)}}, \"p\": {{(response last {{path}} sql)}}}
#!

## Plain
GET /orders?customer={{(response last \"customer.name\")}}
#!

## Unknown
GET /orders?customer={{(response last \"customer.name\" nope)}}
#!

## Bad
GET /orders?tags={{(response last \"tags\" devtools-mappers-test-list)}}
#!
"
        (devtools-http-test--goto "## Customer")
        (let ((body (plist-get (devtools-http-test--resolve) :body)))
          (should (equal body "{\"customer\": \"application/json\"}"))
          (should (equal (json-parse-string body :object-type 'alist) '((customer . "application/json")))))
        (devtools-http-test--goto "## All")
        (let ((request (devtools-http-test--resolve)))
          (should (equal (plist-get request :url) "http://api.test/orders?customer=acme%20corp&s=200"))
          (should (equal (cdr (assoc "X-Accept" (plist-get request :headers))) "text/plain"))
          (should (equal (plist-get request :body)
                         "{\"total\": 120.50, \"note\": \"for it's \\\"x\\\"\", \"tags\": a,b, \"p\": 'acme corp'}")))
        (devtools-http-test--goto "## Plain")
        (should (equal (plist-get (devtools-http-test--resolve) :url) "http://api.test/orders?customer=acme corp"))
        (devtools-http-test--goto "## Unknown")
        (should (string-match-p "\\`Unknown mapper .nope.: not in .devtools-mappers., nor an Elisp function\\'"
                                (devtools-http-test--error #'devtools-http-test--resolve)))
        (devtools-http-test--goto "## Bad")
        (should (string-match-p "\\`Mapper .devtools-mappers-test-list. returned (a b), not a string or a number\\'"
                                (devtools-http-test--error #'devtools-http-test--resolve)))))))

;;; Against Postgres (DEVTOOLS_PG_PORT)

(ert-deftest devtools-mappers-test-postgres ()
  (skip-unless (devtools-test--server-p))
  (devtools-mappers-test--fresh
    (devtools-test--with-query-file
      (with-current-buffer
          (devtools-test--run
           "select 120.50::numeric as total, 12345678901234567890.0100::numeric as big, 7::int8 as id,
                   0.5::float8 as rate, true as ok, 'it''s' as name, '{\"a\": [1]}'::jsonb as data,
                   null::int4 as nothing, 'NaN'::numeric as nan")
        (should (eq (plist-get devtools-sql-result--info :state) 'done)))
      (cl-flet ((cell (column mapper) (devtools-saved-result 'last 0 column nil mapper)))
        (should (equal (cell "total" 'json) "120.50"))
        (should (equal (cell "big" 'sql) "12345678901234567890.0100"))
        (should (equal (cell "id" 'json) "7"))
        (should (equal (cell "rate" 'json) "0.5"))
        (should (equal (cell "ok" 'json) "true"))
        (should (equal (cell "ok" 'sql) "TRUE"))
        (should (equal (cell "name" 'sql) "'it''s'"))
        (should (equal (cell "data" 'json) "{\"a\":[1]}"))
        (should (equal (cell "nothing" 'json) "null"))
        (should (equal (cell "nan" 'json) "\"NaN\""))
        (should (equal (cell "total" 'devtools-mappers-test-text) "120.5 \"120.50\""))))))

;;; devtools-mappers-test.el ends here
