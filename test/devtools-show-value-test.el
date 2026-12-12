;;; devtools-show-value-test.el --- Tests for C-c C-v, showing a value  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers.  Values, queries and requests shown as they would be used,
;; nothing run or sent.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-show-value)
(require 'devtools-http-test
         (expand-file-name "devtools-http-test" (file-name-directory (or load-file-name buffer-file-name))))

(defmacro devtools-show-value-test--fresh (&rest body)
  "Run BODY with nothing kept yet, in a directory of its own; nothing sent.
Running a query or sending a request fails the test."
  (declare (indent 0))
  `(let ((devtools-saved-directory (make-temp-file "devtools-saved" t))
         (devtools-saved--stores (make-hash-table :test #'equal))
         (devtools-saved--cache nil)
         (devtools-saved--warned nil)
         (devtools-saved-responses-max 10000)
         (devtools-saved-results-max 10000))
     (unwind-protect
         (cl-letf (((symbol-function 'devtools-server-request)
                    (lambda (&rest _) (error "Something was sent to the server")))
                   ((symbol-function 'devtools-sql-execute)
                    (lambda (&rest _) (error "A query ran"))))
           ,@body)
       (delete-directory devtools-saved-directory t))))

(defmacro devtools-show-value-test--in-query (text &rest body)
  "Run BODY in a temporary buffer linked to local/app, holding TEXT."
  (declare (indent 1))
  `(devtools-test--with-profiles
     (with-temp-buffer
       (sql-mode)
       (devtools-sql-query-mode 1)
       (insert ,text)
       (goto-char (point-min))
       (setq-local devtools-sql-connection (devtools-test--conn 'local "app")
                   devtools-sql-profile 'local)
       ,@body)))

(defun devtools-show-value-test--add-result (profile columns rows)
  "Keep a result set of COLUMNS (names) and ROWS for PROFILE."
  (devtools-saved-add-results profile "app" "select ..."
                              (devtools-test--response (devtools-test--table columns rows))))

(defun devtools-show-value-test--add-response (profile body)
  "Keep a 200 response with the JSON BODY for PROFILE."
  (devtools-saved-add-response
   profile
   (list :status 200 :statusText "OK" :proto "HTTP/1.1"
         :headers [["Content-Type" "application/json"]]
         :body body :size (string-bytes body) :elapsedMs 1)
   :api "api" :method "GET" :url "http://api.test/x"))

(defun devtools-show-value-test--at (text)
  "Put point inside the first occurrence of TEXT, after its first character."
  (goto-char (point-min))
  (search-forward text)
  (goto-char (1+ (match-beginning 0))))

(defun devtools-show-value-test--show ()
  "Run C-c C-v at point; return what it showed.
That is (echo TEXT) for the echo area, or (buffer TEXT HEADER MODE)."
  (let (echoed)
    (when-let* ((buffer (get-buffer devtools-show-value-buffer-name)))
      (kill-buffer buffer))
    (cl-letf (((symbol-function 'message)
               (lambda (format &rest args) (setq echoed (apply #'format-message format args)))))
      (save-window-excursion
        (call-interactively (keymap-lookup nil "C-c C-v"))))
    (if-let* ((buffer (get-buffer devtools-show-value-buffer-name)))
        (with-current-buffer buffer
          (prog1 (list 'buffer (buffer-substring-no-properties (point-min) (point-max))
                       header-line-format major-mode)
            (kill-buffer buffer)))
      (list 'echo echoed))))

(defun devtools-show-value-test--error ()
  "Return the message of the `user-error' C-c C-v at point signals."
  (cadr (should-error (devtools-show-value-test--show) :type 'user-error)))

(defvar devtools-show-value-test--count 0
  "How many times `devtools-show-value-test-fetch' ran.")

(defun devtools-show-value-test-fetch (name)
  "Return a token for NAME, counting the calls: a function with an effect."
  (cl-incf devtools-show-value-test--count)
  (concat "tok-" name))

(ert-deftest devtools-show-value-test-keys ()
  (should (eq (keymap-lookup devtools-sql-query-mode-map "C-c C-v") #'devtools-show-value))
  (should (eq (keymap-lookup devtools-http-request-mode-map "C-c C-v") #'devtools-show-value))
  (with-temp-buffer
    (devtools-show-value-mode)
    (should (eq (keymap-lookup nil "q") #'quit-window))))

;;; Query files

(ert-deftest devtools-show-value-test-query ()
  (devtools-show-value-test--fresh
    (devtools-show-value-test--add-result 'local '("id" "name") '(("8" "it's")))
    (devtools-show-value-test--add-response
     'local (format "{\"customer\": {\"name\": \"acme corp\", \"notes\": \"%s\"}}" (make-string 100 ?x)))
    (devtools-show-value-test--in-query
        (concat "--# By id\n"
                "--@ code = 'ord-' || {{(result last 0 \"id\")}}\n"
                "--@ name = {{(result last 0 \"name\" sql)}}\n"
                "--@ customer = {{(response last \"customer\" json)}}\n"
                "--@ token = {{(devtools-show-value-test-fetch \"q\")}}\n"
                "select * from orders\n"
                "where code = :code and name = :name;\n"
                "--!\n"
                "\n"
                "@set column = name\n"
                "\n"
                "select :code;\n"
                "\n"
                "--@@ timeout = 5s\n")
      ;; On a call: what it returns, mapper and all.
      (devtools-show-value-test--at "result last 0 \"id\"")
      (should (equal (devtools-show-value-test--show) '(echo "8")))
      (devtools-show-value-test--at "{{(result last 0 \"name\" sql)}}")
      (should (equal (devtools-show-value-test--show) '(echo "'it''s'")))
      ;; On its first brace or its last one too.
      (devtools-show-value-test--at "--@ code")
      (search-forward "{{")
      (backward-char 2)
      (should (equal (devtools-show-value-test--show) '(echo "8")))
      (search-forward "}}")
      (backward-char 1)
      (should (equal (devtools-show-value-test--show) '(echo "8")))
      ;; On the line elsewhere: the parameter's value.
      (devtools-show-value-test--at "--@ code")
      (should (equal (devtools-show-value-test--show) '(echo "code = 'ord-' || 8")))
      ;; Long JSON: indented, in a buffer.
      (devtools-show-value-test--at "--@ customer")
      (pcase-let ((`(,where ,text ,header ,mode) (devtools-show-value-test--show)))
        (should (eq where 'buffer))
        (should (string-prefix-p "{\n  \"name\": \"acme corp\",\n  \"notes\": \"xxx" text))
        (should (equal header "Parameter customer"))
        (should (eq mode 'devtools-show-value-mode)))
      ;; Elsewhere in the query: the SQL as it would run.
      (devtools-show-value-test--at "select * from")
      (should (equal (devtools-show-value-test--show)
                     '(buffer "--# By id\nselect * from orders\nwhere code = 'ord-' || 8 and name = 'it''s';\n--!\n"
                              "The query as it would run; nothing ran" devtools-show-value-mode)))
      ;; A short one in the echo area; a --@@ line is no parameter.
      (devtools-show-value-test--at "--@@ timeout")
      (should (equal (devtools-show-value-test--show) '(echo "--@@ timeout = 5s")))
      (devtools-show-value-test--at "select :code")
      (should-error (devtools-show-value-test--show) :type 'user-error)
      (setq devtools-sql-parameters-bound '(("code" . "{{(result first 0 {{column}})}}")
                                            ("column" . "name")))
      (should (equal (devtools-show-value-test--show) '(echo "select it's;")))
      ;; A line outside blocks: its own value, bound ones for its arguments.
      (devtools-show-value-test--at "@set column")
      (should (equal (devtools-show-value-test--show) '(echo "column = name")))
      ;; The calls are made, once.
      (setq devtools-show-value-test--count 0)
      (devtools-show-value-test--at "devtools-show-value-test-fetch")
      (should (equal (devtools-show-value-test--show) '(echo "tok-q")))
      (should (= devtools-show-value-test--count 1)))))

(ert-deftest devtools-show-value-test-query-errors ()
  (devtools-show-value-test--fresh
    (devtools-show-value-test--in-query
        (concat "--# Errors\n"
                "--@ id = {{(result last)}}\n"
                "--@ other = {{(nope)}} and {{(result last}}\n"
                "select :id;\n"
                "--!\n")
      (devtools-show-value-test--at "result last)")
      (should (equal (devtools-show-value-test--error) "Parameter id: No result set last in local: none yet"))
      (devtools-show-value-test--at "select")
      (should (equal (devtools-show-value-test--error) "Parameter id: No result set last in local: none yet"))
      (devtools-show-value-test--at "nope")
      (should (string-prefix-p (format-message "Parameter other: Unknown function `nope'")
                               (devtools-show-value-test--error)))
      ;; A call that does not read is none: the line's value fails.
      (devtools-show-value-test--at "{{(result last}}")
      (forward-char 3)
      (should (string-prefix-p (format-message "Parameter other: Unbalanced or invalid call")
                               (devtools-show-value-test--error))))))

;;; Request files

(ert-deftest devtools-show-value-test-request ()
  (devtools-show-value-test--fresh
    (devtools-show-value-test--add-response 'local "{\"id\": 8, \"name\": \"acme\"}")
    (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test" :auth bearer
                                          :headers (("Accept" . "application/json"))))
      (devtools-http-test--with-file "@token = {{(devtools-show-value-test-fetch {{client}})}}
#@@ timeout = 5s

## Create
#@ client = acme
#@@ insecure = {{(concat \"tr\" \"ue\")}}
POST /orders/{{(response last \"id\")}}
Content-Type: application/json
X-Key: {{(authinfo)}}

{\"name\": {{(response last \"name\" json)}}, \"client\": \"{{client}}\"}
#!
"
        ;; On a call: in the body, a header, the URL.
        (devtools-show-value-test--at "response last \"name\"")
        (should (equal (devtools-show-value-test--show) '(echo "\"acme\"")))
        (devtools-show-value-test--at "{{(response last \"id\")}}")
        (should (equal (devtools-show-value-test--show) '(echo "8")))
        ;; The request's host: its URL made first.
        (devtools-show-value-test--at "{{(authinfo)}}")
        (should (equal (devtools-show-value-test--show) '(echo "t0k")))
        ;; Parameter and setting lines: their values.
        (devtools-show-value-test--at "#@ client")
        (should (equal (devtools-show-value-test--show) '(echo "client = acme")))
        (devtools-show-value-test--at "#@@ insecure")
        (should (equal (devtools-show-value-test--show) '(echo "insecure = true")))
        (devtools-show-value-test--at "#@@ timeout")
        (should (equal (devtools-show-value-test--show) '(echo "timeout = 5s")))
        ;; Outside blocks: the bound parameters.
        (devtools-show-value-test--at "@token")
        (should (equal (devtools-http-test--error #'devtools-show-value-test--show)
                       (format "No value for the parameter client; set it with #@ client = value in the block, or bind it with %s on such a line outside blocks"
                               (substitute-command-keys "\\<devtools-http-request-mode-map>\\[devtools-http-send]"))))
        (setq devtools-http-parameters-bound '(("client" . "globex")))
        (setq devtools-show-value-test--count 0)
        (should (equal (devtools-show-value-test--show) '(echo "token = tok-globex")))
        (should (= devtools-show-value-test--count 1))
        (devtools-show-value-test--at "\n\n## Create")
        (should (string-prefix-p "Nothing to show here" (devtools-show-value-test--error)))
        ;; Elsewhere in the block: the request as it would be sent.
        (devtools-show-value-test--at "Content-Type")
        (pcase-let ((`(,where ,text ,header ,mode) (devtools-show-value-test--show)))
          (should (eq where 'buffer))
          (should (eq mode 'devtools-show-value-mode))
          (should (equal header "The request as it would be sent; nothing was sent"))
          (should (string-prefix-p "POST http://api.test/orders/8\nAccept: application/json\n" text))
          (should (string-match-p "^X-Key: t0k$" text))
          (should (string-match-p "^Authorization: Bearer t0k$" text))
          (should (string-suffix-p "\n\n{\n  \"name\": \"acme\",\n  \"client\": \"acme\"\n}\n" text)))))))

(ert-deftest devtools-show-value-test-request-errors ()
  (devtools-show-value-test--fresh
    (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
      (devtools-http-test--with-file "## Fails
GET /x/{{(response last \"id\")}}
#!

## Open
GET /y
"
        (devtools-show-value-test--at "response last")
        (should (equal (devtools-show-value-test--error) "No response last in local: none yet"))
        (devtools-show-value-test--at "GET /x")
        (should (equal (devtools-show-value-test--error) "No response last in local: none yet"))
        (devtools-show-value-test--at "GET /y")
        (should (equal (devtools-show-value-test--error) "This ## block has no #! line ending it"))))))

;;; devtools-show-value-test.el ends here
