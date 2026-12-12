;;; devtools-sql-calls-test.el --- Tests for {{(...)}} calls in query parameters  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers.  Calls in the values of --@ and @set lines, made at each run
;; in the query file's environment; the integration test runs queries on
;; the demo database (DEVTOOLS_PG_PORT).

;;; Code:

(require 'ert)
(require 'devtools)

(defmacro devtools-sql-calls-test--fresh (&rest body)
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

(defmacro devtools-sql-calls-test--in (text &rest body)
  "Run BODY in a temporary buffer linked to local/app, holding TEXT."
  (declare (indent 1))
  `(devtools-test--with-profiles
     (with-temp-buffer
       (sql-mode)
       (insert ,text)
       (goto-char (point-min))
       (setq-local devtools-sql-connection (devtools-test--conn 'local "app")
                   devtools-sql-profile 'local)
       ,@body)))

(defun devtools-sql-calls-test--add-result (profile columns rows)
  "Keep a result set of COLUMNS (names) and ROWS for PROFILE; return its number."
  (devtools-saved-add-results profile "app" "select ..."
                              (devtools-test--response (devtools-test--table columns rows))))

(defun devtools-sql-calls-test--add-response (profile body)
  "Keep a 200 response with the JSON BODY for PROFILE."
  (devtools-saved-add-response
   profile
   (list :status 200 :statusText "OK" :proto "HTTP/1.1"
         :headers [["Content-Type" "application/json"]]
         :body body :size (string-bytes body) :elapsedMs 1)
   :api "api" :method "GET" :url "http://api.test/x"))

(defun devtools-sql-calls-test--resolve (anchor)
  "Return the query at the first occurrence of ANCHOR as it would run."
  (goto-char (point-min))
  (search-forward anchor)
  (apply #'devtools-sql-resolve-query (devtools-sql--query-bounds-at (match-beginning 0))))

(defun devtools-sql-calls-test--error (anchor)
  "Return the message of the `user-error' resolving the query at ANCHOR signals."
  (cadr (should-error (devtools-sql-calls-test--resolve anchor) :type 'user-error)))

(defun devtools-sql-calls-test-column ()
  "Return the name of a column, as a user function would."
  "email")

;;; Resolving

(ert-deftest devtools-sql-calls-test-values ()
  (devtools-sql-calls-test--fresh
    (devtools-sql-calls-test--add-result 'local '("id" "name") '(("7" "it's") ("8" "b")))
    (devtools-sql-calls-test--add-result 'local '("id" "email") '(("9" "a@x")))
    (devtools-sql-calls-test--add-response 'local "{\"customer\": {\"name\": \"acme corp\"}}")
    (devtools-sql-calls-test--in
        (concat "--# By id\n"
                "--@ id = {{(result last 0 \"id\")}}\n"
                "select * from orders where id = :id;\n"
                "--!\n"
                "--# Plain or SQL\n"
                "--@ plain = {{(response last \"customer.name\")}}\n"
                "--@ literal = {{(response last \"customer.name\" sql)}}\n"
                "--@ name = 'pre-' || {{(result previous 1 \"name\" sql)}} || {{(result previous 1 \"id\")}}\n"
                "select :plain, :literal, :name;\n"
                "--!\n"
                "--# Arguments\n"
                "--@ which = previous\n"
                "--@ column = {{(devtools-sql-calls-test-column)}}\n"
                "--@ email = {{(result last 0 {{column}} sql)}}\n"
                "--@ old = {{(result {{which}} 0 \"id\")}}\n"
                "select :email, :old;\n"
                "--!\n"
                "--# Not in SQL\n"
                "select '{{(result last 0 \"id\")}}';\n"
                "--!\n")
      ;; No mapper: the text as it is; the rest of the value as written.
      (should (equal (devtools-sql-calls-test--resolve "--# By id")
                     "--# By id\nselect * from orders where id = 9;\n--!"))
      (should (equal (devtools-sql-calls-test--resolve "--# Plain")
                     "--# Plain or SQL\nselect acme corp, 'acme corp', 'pre-' || 'b' || 8;\n--!"))
      ;; {{name}} arguments: the parameter's value, its own calls made.
      (should (equal (devtools-sql-calls-test--resolve "--# Arguments")
                     "--# Arguments\nselect 'a@x', 7;\n--!"))
      ;; Only in parameter values.
      (should (equal (devtools-sql-calls-test--resolve "--# Not in SQL")
                     "--# Not in SQL\nselect '{{(result last 0 \"id\")}}';\n--!")))))

(ert-deftest devtools-sql-calls-test-only-values-used ()
  (devtools-sql-calls-test--fresh
    (devtools-sql-calls-test--add-result 'local '("id") '(("1")))
    (devtools-sql-calls-test--in
        (concat "--# Used\n"
                "--@ unused = {{(nope)}}\n"
                "--@ id = {{(result last)}}\n"
                "select :id, :id;\n"
                "--!\n")
      (let ((count 0))
        (cl-letf* ((made (symbol-function 'devtools-saved-result))
                   ((symbol-function 'devtools-saved-result)
                    (lambda (&rest args) (cl-incf count) (apply made args))))
          ;; A value not used is not made; one used twice is made once.
          (should (equal (devtools-sql-calls-test--resolve "--# Used") "--# Used\nselect 1, 1;\n--!"))
          (should (= count 1)))))))

(ert-deftest devtools-sql-calls-test-environment ()
  (devtools-sql-calls-test--fresh
    (devtools-sql-calls-test--add-result 'local '("env") '(("local")))
    (devtools-sql-calls-test--add-result 'prod '("env") '(("prod")))
    (devtools-sql-calls-test--in "--# Env\n--@ env = {{(result last)}}\nselect :env;\n--!\n"
      ;; The query file's, not the current one.
      (setq-local devtools-sql-profile 'prod)
      (should (eq (devtools-current-profile) 'local))
      (should (equal (devtools-sql-calls-test--resolve "--# Env") "--# Env\nselect prod;\n--!")))))

(ert-deftest devtools-sql-calls-test-errors ()
  (devtools-sql-calls-test--fresh
    (devtools-sql-calls-test--add-result 'local '("id") '(("1")))
    (devtools-sql-calls-test--in
        (concat "--# Unknown\n--@ id = {{(nope 1)}}\nselect :id;\n--!\n"
                "--# Missing\n--@ id = {{(result 9)}}\nselect :id;\n--!\n"
                "--# Failing\n--@ id = {{(car 1)}}\nselect :id;\n--!\n"
                "--# Mapper\n--@ id = {{(result last 0 0 jsno)}}\nselect :id;\n--!\n"
                "--# Unbalanced\n--@ id = {{(result last}}\nselect :id;\n--!\n"
                "--# Argument\n--@ id = {{(result {{n}})}}\nselect :id;\n--!\n"
                "--# Itself\n--@ a = {{(concat {{b}})}}\n--@ b = {{(concat {{a}})}}\nselect :a;\n--!\n"
                "--# Nested\n--@ n = {{(result 5)}}\n--@ id = {{(result {{n}})}}\nselect :id;\n--!\n"
                "--# Setting\n--@ url = {{(setting \"base-url\")}}\nselect :url;\n--!\n"
                "--# Value\n--@ v = {{(value \"client-id\")}}\nselect :v;\n--!\n")
      (should (equal (devtools-sql-calls-test--error "--# Unknown")
                     (format-message "Parameter id: Unknown function `nope' in its value: not in `devtools-http-functions', nor an Elisp function")))
      (should (equal (devtools-sql-calls-test--error "--# Missing")
                     "Parameter id: No result set #9 in local (#0)"))
      (should (equal (devtools-sql-calls-test--error "--# Failing")
                     "Parameter id: (car 1) in its value failed: Wrong type argument: listp, 1"))
      (should (string-prefix-p (format-message "Parameter id: Unknown mapper `jsno'")
                               (devtools-sql-calls-test--error "--# Mapper")))
      (should (string-prefix-p "Parameter id: Unbalanced or invalid call in its value"
                               (devtools-sql-calls-test--error "--# Unbalanced")))
      (should (equal (devtools-sql-calls-test--error "--# Argument")
                     "Parameter id: No value for the parameter n its call refers to"))
      (should (equal (devtools-sql-calls-test--error "--# Itself")
                     "Parameter a needs its own value, through {{name}} in calls"))
      ;; A parameter's own call failing names it, not the one using it.
      (should (equal (devtools-sql-calls-test--error "--# Nested")
                     "Parameter n: No result set #5 in local (#0)"))
      ;; setting and value need a request.
      (should (equal (devtools-sql-calls-test--error "--# Setting")
                     "Parameter url: {{(setting ...)}} reads the request being sent: it works in request files only"))
      (should (equal (devtools-sql-calls-test--error "--# Value")
                     "Parameter v: {{(value ...)}} reads the request being sent: it works in request files only")))))

;;; Running

(ert-deftest devtools-sql-calls-test-bound-made-at-each-run ()
  (devtools-sql-calls-test--fresh
    (devtools-sql-calls-test--add-result 'local '("id") '(("1")))
    (devtools-sql-calls-test--in
        (concat "@set id = {{(result last 0 \"id\")}}\n"
                "\n"
                "select * from orders where id = :id\n")
      (let (calls)
        (cl-letf (((symbol-function 'devtools-sql-execute)
                   (lambda (&rest args) (push args calls))))
          ;; Bound as written, shown so.
          (call-interactively #'devtools-sql-run)
          (should-not calls)
          (should (equal devtools-sql-parameters-bound '(("id" . "{{(result last 0 \"id\")}}"))))
          (should (string-match-p "id={{(result last 0 \"id\")}}" (devtools-sql--header-line)))
          ;; Each run makes the calls again: last is the newest.
          (search-forward "select")
          (call-interactively #'devtools-sql-run)
          (should (equal (nth 2 (car calls)) "select * from orders where id = 1"))
          (devtools-sql-calls-test--add-result 'local '("id") '(("2")))
          (call-interactively #'devtools-sql-run)
          (should (equal (nth 2 (car calls)) "select * from orders where id = 2"))
          (should (equal devtools-sql-parameters-bound '(("id" . "{{(result last 0 \"id\")}}")))))))))

(defvar devtools-sql-calls-test--made 0
  "How many times `devtools-sql-calls-test-counted' was called.")

(defun devtools-sql-calls-test-counted ()
  "Return 7, counting the call in `devtools-sql-calls-test--made'."
  (cl-incf devtools-sql-calls-test--made)
  7)

(ert-deftest devtools-sql-calls-test-made-once-per-run ()
  (devtools-sql-calls-test--fresh
    (devtools-sql-calls-test--in
        "--# Counted\n--@ id = {{(devtools-sql-calls-test-counted)}}\nselect :id;\n--!\n"
      (search-forward "select")
      (let ((devtools-sql-calls-test--made 0)
            prompts calls)
        (cl-letf (((symbol-function 'devtools-sql-execute)
                   (lambda (&rest args) (push args calls)))
                  ((symbol-function 'read-string)
                   (lambda (prompt &rest _)
                     (push (cons prompt devtools-sql-calls-test--made) prompts)
                     "5s")))
          ;; C-c C-t: made before the question, not again after it.
          (call-interactively #'devtools-sql-run-with-timeout)
          (should (equal prompts '(("Timeout for this run (default none): " . 1))))
          (should (= devtools-sql-calls-test--made 1))
          (should (equal (nth 2 (car calls)) "--# Counted\nselect 7;\n--!"))
          (should (eql (nth 8 (car calls)) 5000))
          (call-interactively #'devtools-sql-run-with-timeout)
          (should (= devtools-sql-calls-test--made 2))
          ;; C-c C-c: once too.
          (call-interactively #'devtools-sql-run)
          (should (= devtools-sql-calls-test--made 3))
          (should (equal (nth 2 (car calls)) "--# Counted\nselect 7;\n--!"))
          (should (length= calls 3)))))))

(ert-deftest devtools-sql-calls-test-failing-call-runs-nothing ()
  (devtools-sql-calls-test--fresh
    (devtools-sql-calls-test--in "--# Fails\n--@ id = {{(result 3)}}\nselect :id;\n--!\n"
      (search-forward "select")
      (cl-letf (((symbol-function 'devtools-server)
                 (lambda (&rest _) (error "The server was started")))
                ((symbol-function 'devtools-server-request)
                 (lambda (&rest _) (error "Something was sent to the server")))
                ((symbol-function 'devtools-sql-export--read-target)
                 (lambda (&rest _) (error "The export asked for a file")))
                ((symbol-function 'devtools-sql--read-timeout)
                 (lambda (&rest _) (error "The timeout was asked for"))))
        (should (equal (cadr (should-error (call-interactively #'devtools-sql-run) :type 'user-error))
                       "Parameter id: No result set #3 in local: none yet"))
        (should-error (call-interactively #'devtools-sql-run-with-timeout) :type 'user-error)
        (should-error (call-interactively #'devtools-sql-export-query) :type 'user-error)))))

;;; Against Postgres (DEVTOOLS_PG_PORT)

(ert-deftest devtools-sql-calls-test-postgres ()
  (skip-unless (devtools-test--server-p))
  (devtools-sql-calls-test--fresh
    (devtools-test--with-query-file
      (let ((result (devtools-test--run "select id from orders where customer = 'globex'")))
        (should (eq (plist-get (buffer-local-value 'devtools-sql-result--info result) :state) 'done)))
      (insert "--# The order the last result names\n"
              "--@ id = {{(result last 0 \"id\")}}\n"
              "select id, customer from orders where id = :id;\n"
              "--!\n"
              "\n"
              "@set customer = {{(result last 0 \"customer\" sql)}}\n"
              "\n"
              "select id from orders where customer = :customer;\n")
      ;; A --@ value from the result before.
      (goto-char (point-min))
      (save-window-excursion (call-interactively #'devtools-sql-run))
      (let ((result (get-buffer "*SQL Result: local/app*")))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (equal (plist-get (buffer-local-value 'devtools-sql-result--info result) :sql)
                       (concat "--# The order the last result names\n"
                               "select id, customer from orders where id = 2;\n"
                               "--!")))
        (should (equal (devtools-test--result-text result)
                       (concat "| id | customer |\n"
                               "|----+----------|\n"
                               "|  2 | globex   |\n"))))
      ;; A bound @set: made again at each run, from the newest result.
      (search-forward "@set")
      (call-interactively #'devtools-sql-run)
      (should (equal (caar devtools-sql-parameters-bound) "customer"))
      (search-forward "select")
      (save-window-excursion (call-interactively #'devtools-sql-run))
      (let ((result (get-buffer "*SQL Result: local/app*")))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (equal (plist-get (buffer-local-value 'devtools-sql-result--info result) :sql)
                       "select id from orders where customer = 'globex';")))
      (devtools-test--run "select 'initech' as customer")
      (save-window-excursion (call-interactively #'devtools-sql-run))
      (let ((result (get-buffer "*SQL Result: local/app*")))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (equal (plist-get (buffer-local-value 'devtools-sql-result--info result) :sql)
                       "select id from orders where customer = 'initech';"))
        (should (equal (devtools-test--result-text result) "| id |\n|----|\n|  3 |\n"))
        ;; g runs what ran, its calls not made again.
        (devtools-saved-add-results 'local "app" "select 'acme' as customer"
                                    (devtools-test--response (devtools-test--table '("customer") '(("acme")))))
        (with-current-buffer result
          (save-window-excursion (devtools-sql-result-rerun)))
        (should (eq (devtools-test--wait-for-result result) 'done))
        (should (equal (devtools-test--result-text result) "| id |\n|----|\n|  3 |\n"))))))

;;; devtools-sql-calls-test.el ends here
