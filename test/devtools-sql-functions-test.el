;;; devtools-sql-functions-test.el --- Tests for queries from Elisp and requests  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers.  devtools-sql-fetch and its kin, and {{(sql ...)}} and
;; {{(sql-json ...)}} in requests and in the values of query parameters,
;; mappers included; with DEVTOOLS_PG_PORT set (demo database running),
;; the integration tests query Postgres.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-show-value)
(require 'devtools-http-test
         (expand-file-name "devtools-http-test" (file-name-directory (or load-file-name buffer-file-name))))

(defmacro devtools-sql-functions-test--with-profiles (&rest body)
  "Run BODY with the sample profiles, local having an API too."
  (declare (indent 0))
  `(devtools-test--with-profiles
     (let ((devtools-profiles
            (cons (append (assq 'local devtools-profiles)
                          '(:http ((:name "api" :base-url "http://api.test"))))
                  (cdr devtools-profiles))))
       ,@body)))

(defmacro devtools-sql-functions-test--stubbed (response &rest body)
  "Run BODY with the sample profiles and the server stubbed.
Each query gets RESPONSE.  `sent' is the list of (METHOD PARAMS
SESSION) the server got, newest first; `prompts' the prompts
`y-or-n-p' got, answered with `answer'."
  (declare (indent 1))
  `(devtools-sql-functions-test--with-profiles
     (let ((devtools-sql-confirm-production-writes t)
           (sent nil)
           (prompts nil)
           (answer nil))
       (cl-letf (((symbol-function 'devtools-server) #'ignore)
                 ((symbol-function 'devtools-sql--refresh-connection) #'ignore)
                 ((symbol-function 'y-or-n-p) (lambda (prompt) (push prompt prompts) answer))
                 ((symbol-function 'devtools-sql-server-run)
                  (lambda (_conn _profile method params callback &optional session)
                    (push (list method params session) sent)
                    (funcall callback ,response nil))))
         ,@body))))

(defun devtools-sql-functions-test--quits-p (thunk)
  "Return non-nil if calling THUNK quits, as \\[keyboard-quit] does."
  (condition-case nil
      (progn (funcall thunk) nil)
    (quit t)))

(defconst devtools-sql-functions-test--typed
  (devtools-test--response
   (list :command "UPDATE 2")
   (list :columns [(:name "id" :type "int4") (:name "name" :type "text")
                   (:name "total" :type "numeric") (:name "paid" :type "bool")
                   (:name "data" :type "jsonb") (:name "ratio" :type "float8")
                   (:name "note" :type "text")]
         :rows [["1" "acme \"inc\"" "120.50" "t" "{\"a\": [1]}" "NaN" nil]
                ["2" "é" "-3" "f" "null" "1e+20" ""]]
         :totalRows 2 :command "SELECT 2")
   (list :command "COMMIT"))
  "A reply with an UPDATE, then rows of several types, then a COMMIT.")

;;; devtools-sql-fetch

(ert-deftest devtools-sql-functions-test-fetch ()
  (devtools-sql-functions-test--stubbed devtools-sql-functions-test--typed
    (let ((recorded nil)
          (devtools-sql-run-functions (list (lambda (entry) (push entry recorded)))))
      ;; The last statement returning rows, values as the server sent them.
      (should (equal (devtools-sql-fetch "app" "update t set x = 1; select * from t; commit"
                                         :params '("a" 2 nil))
                     '(:columns ("id" "name" "total" "paid" "data" "ratio" "note")
                       :types ("int4" "text" "numeric" "bool" "jsonb" "float8" "text")
                       :rows (("1" "acme \"inc\"" "120.50" "t" "{\"a\": [1]}" "NaN" nil)
                              ("2" "é" "-3" "f" "null" "1e+20" ""))
                       :total-rows 2 :command "SELECT 2")))
      (pcase-let ((`(,method ,params ,session) (car sent)))
        (should (equal method "query/execute"))
        ;; On the pool, values as text or null, no timeout by default.
        (should-not session)
        (should (equal (plist-get params :params) ["a" "2" nil]))
        (should (eql (plist-get params :maxRows) devtools-sql-result-max-rows))
        (should (plist-get params :runId))
        (should-not (plist-member params :timeoutMs)))
      ;; Not recorded in the history.
      (should-not recorded))
    ;; Without values, none sent; a statement without rows is the result.
    (devtools-sql-fetch "app" "select 1" :max-rows 5)
    (should-not (plist-member (cadar sent) :params))
    (should (eql (plist-get (cadar sent) :maxRows) 5)))
  (devtools-sql-functions-test--stubbed (devtools-test--response (list :command "UPDATE 2"))
    (should (equal (devtools-sql-fetch "app" "update t set x = 1")
                   '(:columns nil :types nil :rows nil :total-rows 0 :command "UPDATE 2")))))

(ert-deftest devtools-sql-functions-test-fetch-value ()
  (devtools-sql-functions-test--stubbed devtools-sql-functions-test--typed
    (should (equal (devtools-sql-fetch-value "app" "select * from t") "1"))
    (should (eql (plist-get (cadar sent) :maxRows) 1)))
  (devtools-sql-functions-test--stubbed (devtools-test--response (devtools-test--table '("n") nil))
    (should-not (devtools-sql-fetch-value "app" "select 1 where false")))
  (devtools-sql-functions-test--stubbed (devtools-test--response (devtools-test--table '("n") '((nil))))
    (should-not (devtools-sql-fetch-value "app" "select null"))))

(ert-deftest devtools-sql-functions-test-environment ()
  (devtools-sql-functions-test--stubbed (devtools-test--response (devtools-test--table '("n") '(("1"))))
    (let ((profile nil))
      (cl-letf (((symbol-function 'devtools-sql-server-run)
                 (lambda (conn profile-used _method _params callback &optional _session)
                   (setq profile (list profile-used (plist-get conn :host)))
                   (funcall callback (devtools-test--response (devtools-test--table '("n") '(("1"))))
                            nil))))
        ;; The command profile by default: the current one here.
        (devtools-sql-fetch "app" "select 1")
        (should (equal profile '(local "localhost")))
        (let ((devtools-sql-command-profile-function (lambda () 'prod)))
          (devtools-sql-fetch "app" "select 1")
          (should (equal profile '(prod "pg.prod")))
          ;; A request's own environment wins.
          (let ((devtools-http-context '(:profile local)))
            (devtools-sql-fetch "app" "select 1")
            (should (equal profile '(local "localhost")))))
        ;; :profile wins over both.
        (let ((devtools-http-context '(:profile local)))
          (devtools-sql-fetch 'app "select 1" :profile 'prod)
          (should (equal profile '(prod "pg.prod"))))))
    (should (equal (format-message "No datasource `nope' in prod; there are app, writer")
                   (cadr (should-error (devtools-sql-fetch "nope" "select 1" :profile 'prod)
                                       :type 'user-error))))
    (should-error (devtools-sql-fetch "app" "select 1" :profile 'empty) :type 'user-error)))

(ert-deftest devtools-sql-functions-test-timeout ()
  (devtools-sql-functions-test--stubbed (devtools-test--response (devtools-test--table '("n") '(("1"))))
    (cl-flet ((timeout () (plist-get (cadar sent) :timeoutMs)))
      ;; The environment's, the connection's, then :timeout.
      (setcdr (assq 'local devtools-profiles)
              (append '(:statement-timeout "30s") (cdr (assq 'local devtools-profiles))))
      (devtools-sql-fetch "app" "select 1")
      (should (eql (timeout) 30000))
      (devtools-test--change-local-app :statement-timeout "2s")
      (devtools-sql-fetch "app" "select 1")
      (should (eql (timeout) 2000))
      (devtools-sql-fetch "app" "select 1" :timeout "500ms")
      (should (eql (timeout) 500))
      (devtools-sql-fetch "app" "select 1" :timeout 3)
      (should (eql (timeout) 3000))
      (devtools-sql-fetch "app" "select 1" :timeout "none")
      (should-not (plist-member (cadar sent) :timeoutMs))
      (should-error (devtools-sql-fetch "app" "select 1" :timeout "soon") :type 'user-error))))

(ert-deftest devtools-sql-functions-test-production-writes ()
  (devtools-sql-functions-test--stubbed (devtools-test--response (list :command "DELETE 0"))
    ;; A write on a writable production connection asks; no sends nothing.
    (should (string-match-p "\\`Nothing run on prod/writer\\'"
                            (cadr (should-error (devtools-sql-fetch "writer" "delete from orders"
                                                                    :profile 'prod)
                                                :type 'user-error))))
    (should-not sent)
    (should (string-match-p "\\`Run this write on prod/writer: delete from orders\\? \\'"
                            (substring-no-properties (car prompts))))
    (setq answer t)
    (should (equal (plist-get (devtools-sql-fetch "writer" "delete from orders" :profile 'prod)
                              :command)
                   "DELETE 0"))
    (should (length= sent 1))
    ;; Reads, and read-only connections, don't ask.
    (setq prompts nil)
    (devtools-sql-fetch "writer" "select 1" :profile 'prod)
    (devtools-sql-fetch "app" "delete from orders" :profile 'prod)
    (should-not prompts)))

(ert-deftest devtools-sql-functions-test-errors-and-quit ()
  (devtools-sql-functions-test--with-profiles
    (let (cancelled)
      (cl-letf (((symbol-function 'devtools-server) #'ignore)
                ((symbol-function 'devtools-sql--refresh-connection) #'ignore)
                ((symbol-function 'devtools-sql-server-run)
                 (lambda (_conn _profile _method _params callback &optional _session)
                   (funcall callback nil '(:code -32001 :message "relation \"nope\" does not exist")))))
        (should (equal (cadr (should-error (devtools-sql-fetch "app" "select * from nope")))
                       "local/app: relation \"nope\" does not exist")))
      ;; C-g while waiting cancels the run.
      (cl-letf (((symbol-function 'devtools-server) #'ignore)
                ((symbol-function 'devtools-sql--refresh-connection) #'ignore)
                ((symbol-function 'devtools-sql-server-run) #'ignore)
                ((symbol-function 'devtools-sql-cancel-run) (lambda (id) (push id cancelled)))
                ((symbol-function 'accept-process-output) (lambda (&rest _) (signal 'quit nil))))
        (should (devtools-sql-functions-test--quits-p
                 (lambda () (devtools-sql-fetch "app" "select pg_sleep(60)")))))
      (should (length= cancelled 1)))))

(ert-deftest devtools-sql-functions-test-json ()
  (devtools-sql-functions-test--stubbed devtools-sql-functions-test--typed
    (should (equal (devtools-sql-fetch-json "app" "select * from t")
                   (concat "[{\"id\":1,\"name\":\"acme \\\"inc\\\"\",\"total\":120.50,\"paid\":true,"
                           "\"data\":{\"a\": [1]},\"ratio\":\"NaN\",\"note\":null},"
                           "{\"id\":2,\"name\":\"é\",\"total\":-3,\"paid\":false,"
                           "\"data\":null,\"ratio\":1e+20,\"note\":\"\"}]"))))
  (devtools-sql-functions-test--stubbed (devtools-test--response (devtools-test--table '("n") nil))
    (should (equal (devtools-sql-fetch-json "app" "select 1 where false") "[]")))
  ;; No rows at all, or more than were fetched: an error.
  (devtools-sql-functions-test--stubbed (devtools-test--response (list :command "UPDATE 2"))
    (should (equal (cadr (should-error (devtools-sql-fetch-json "app" "update t set x = 1")
                                       :type 'user-error))
                   "No rows from local/app, only UPDATE 2: update t set x = 1")))
  (devtools-sql-functions-test--stubbed (devtools-test--response
                                         (devtools-test--table '("n") '(("1") ("2")) 1500))
    (should (equal (cadr (should-error (devtools-sql-fetch-json "app" "select n from t")
                                       :type 'user-error))
                   "1500 rows from local/app, more than the 2 fetched: add a LIMIT to select n from t"))))

;;; {{(sql ...)}} and {{(sql-json ...)}}

(ert-deftest devtools-sql-functions-test-request-calls ()
  (devtools-sql-functions-test--stubbed devtools-sql-functions-test--typed
    (devtools-http-test--with-file "## Create
#@ id = 7
POST /orders
X-Id: {{(sql \"app\" \"select id from t where name = $1 and n = $2\" {{id}} 3)}}

{\"customer\": {{(sql app \"select id from t\")}}, \"rows\": {{(sql-json \"app\" \"select * from t\")}}}
#!
"
      (devtools-http-test--goto "POST")
      (let* ((devtools-sql-command-profile-function (lambda () 'prod))
             (request (devtools-http-test--resolve)))
        ;; The request's environment, not the command's; values as $1, $2.
        (should (equal (cdr (assoc "X-Id" (plist-get request :headers))) "1"))
        (should (equal (mapcar (lambda (call) (plist-get (cadr call) :params)) (reverse sent))
                       '(["7" "3"] nil nil)))
        (should (string-prefix-p "{\"customer\": 1, \"rows\": [{\"id\":1," (plist-get request :body))))))
  ;; No row, or NULL: the request isn't made, and the error says why.
  (devtools-sql-functions-test--stubbed (devtools-test--response (devtools-test--table '("id") nil))
    (devtools-http-test--with-file "## A\nGET /{{(sql \"app\" \"select id from t\")}}\n#!\n"
      (should (equal (devtools-http-test--error #'devtools-http-test--resolve)
                     "No row from local/app: select id from t"))))
  (devtools-sql-functions-test--stubbed (devtools-test--response (devtools-test--table '("id") '((nil))))
    (devtools-http-test--with-file "## A\nGET /{{(sql \"app\" \"select null\")}}\n#!\n"
      (should (equal (devtools-http-test--error #'devtools-http-test--resolve)
                     "NULL from local/app: select null")))))

;;; Mappers

(defun devtools-sql-functions-test--cell (type text)
  "A reply with one row of one column, of the Postgres TYPE, holding TEXT."
  (devtools-test--response
   (list :columns (vector (list :name "v" :type type)) :rows (vector (vector text))
         :totalRows 1 :command "SELECT 1")))

(ert-deftest devtools-sql-functions-test-mapper ()
  (let ((reply nil))
    (devtools-sql-functions-test--stubbed reply
      (cl-flet ((sql (type text &rest args)
                  (setq reply (devtools-sql-functions-test--cell type text))
                  (apply #'devtools-sql--sql-function "app" "select v from t" args)))
        ;; By the column's type: a number bare, text quoted and escaped, a
        ;; numeric's digits kept, NULL null.
        (should (equal (sql "int4" "42" 'json) "42"))
        (should (equal (sql "text" "acme \"inc\"" 'json) "\"acme \\\"inc\\\"\""))
        (should (equal (sql "text" "42" 'json) "\"42\""))
        (should (equal (sql "numeric" "120.50" 'json) "120.50"))
        (should (equal (sql "numeric" "12345678901234567890.10" 'json) "12345678901234567890.10"))
        (should (equal (sql "bool" "t" 'json) "true"))
        (should (equal (sql "text" nil 'json) "null"))
        (should (equal (sql "text" "it's" 'sql) "'it''s'"))
        (should (equal (sql "int8" "7" 'sql) "7"))
        (should (equal (sql "text" nil 'sql) "NULL"))
        (should (equal (sql "text" "acme corp" 'url) "acme%20corp"))
        ;; Without a mapper, text as Postgres writes it.
        (should (equal (sql "numeric" "120.50") "120.50"))
        (should (equal (sql "text" "acme \"inc\"") "acme \"inc\""))
        ;; The values before the mapper go to $1, $2.
        (should (equal (sql "int4" "1" "a" 2 'json) "1"))
        (should (equal (plist-get (cadar sent) :params) ["a" "2"]))
        ;; nil is NULL, no mapper.
        (should (equal (sql "int4" "1" "a" nil) "1"))
        (should (equal (plist-get (cadar sent) :params) ["a" nil]))
        ;; An unknown mapper: nothing runs.
        (setq sent nil)
        (should (string-prefix-p (format-message "Unknown mapper `jsno'")
                                 (cadr (should-error (sql "int4" "1" 'jsno) :type 'user-error))))
        (should-not sent))
      ;; No row is an error, mapper or not.
      (setq reply (devtools-test--response (devtools-test--table '("v") nil)))
      (should (equal (cadr (should-error (devtools-sql--sql-function "app" "select v from t" 'json)
                                         :type 'user-error))
                     "No row from local/app: select v from t"))
      ;; sql-json takes no mapper.
      (setq sent nil)
      (should (equal (cadr (should-error (devtools-sql--sql-json-function "app" "select 1" "a" 'json)
                                         :type 'user-error))
                     (format-message "sql-json takes no mapper, `json': its rows are JSON already; use sql for one value")))
      (should-not sent))))

(ert-deftest devtools-sql-functions-test-fetch-value-mapper ()
  (devtools-sql-functions-test--stubbed (devtools-sql-functions-test--cell "numeric" "120.50")
    (should (equal (devtools-sql-fetch-value "app" "select v from t" :mapper 'json) "120.50"))
    (should (equal (devtools-sql-fetch-value "app" "select v from t" :mapper 'sql :params '(1))
                   "120.50"))
    ;; :mapper is not one of devtools-sql-fetch's keys.
    (should-not (plist-member (cadar sent) :mapper))
    (should (equal (plist-get (cadar sent) :params) ["1"])))
  (devtools-sql-functions-test--stubbed (devtools-sql-functions-test--cell "text" nil)
    (should (equal (devtools-sql-fetch-value "app" "select null" :mapper 'json) "null"))
    (should-not (devtools-sql-fetch-value "app" "select null")))
  (devtools-sql-functions-test--stubbed (devtools-test--response (devtools-test--table '("n") nil))
    (should-not (devtools-sql-fetch-value "app" "select 1 where false" :mapper 'json))))

(ert-deftest devtools-sql-functions-test-request-mapper ()
  (devtools-sql-functions-test--stubbed (devtools-sql-functions-test--cell "text" "acme \"inc\"")
    (devtools-http-test--with-file "## Create
#@ id = 7
POST /orders?customer={{(sql \"app\" \"select name from customers where id = $1\" {{id}} url)}}

{\"customer\": {{(sql \"app\" \"select name from customers where id = $1\" {{id}} json)}}}
#!
"
      (devtools-http-test--goto "POST")
      (let ((request (devtools-http-test--resolve)))
        (should (equal (plist-get request :url) "http://api.test/orders?customer=acme%20%22inc%22"))
        (should (equal (plist-get request :body) "{\"customer\": \"acme \\\"inc\\\"\"}"))
        (should (equal (mapcar (lambda (call) (plist-get (cadr call) :params)) sent)
                       '(["7"] ["7"])))))))

;;; In the values of query parameters

(ert-deftest devtools-sql-functions-test-query-parameter ()
  (devtools-sql-functions-test--stubbed (devtools-sql-functions-test--cell "text" "it's")
    (let ((profiles nil))
      (cl-letf (((symbol-function 'devtools-sql-server-run)
                 (lambda (_conn profile _method params callback &optional session)
                   (push (list "query/execute" params session) sent)
                   (push profile profiles)
                   (funcall callback (devtools-sql-functions-test--cell "text" "it's") nil))))
        (with-temp-buffer
          (sql-mode)
          (devtools-sql-query-mode 1)
          (insert "--# By customer\n"
                  "--@ id = 7\n"
                  "--@ customer = {{(sql \"app\" \"select name from customers where id = $1\" {{id}} sql)}}\n"
                  "select * from orders where customer = :customer;\n"
                  "--!\n")
          (setq-local devtools-sql-connection (devtools-test--conn 'local "app")
                      devtools-sql-profile 'local)
          ;; The query file's environment, not the command's.
          (let ((devtools-sql-command-profile-function (lambda () 'prod)))
            (should (equal (apply #'devtools-sql-resolve-query
                                  (devtools-sql--query-bounds-at (point-min)))
                           "--# By customer\nselect * from orders where customer = 'it''s';\n--!"))
            (should (equal profiles '(local)))
            (should (equal (plist-get (cadar sent) :params) ["7"]))
            ;; C-c C-v on the call: what it returns, the query run once.
            (goto-char (point-min))
            (search-forward "(sql ")
            (let (shown)
              (cl-letf (((symbol-function 'message)
                         (lambda (format &rest args) (setq shown (apply #'format-message format args)))))
                (save-window-excursion (devtools-show-value)))
              (should (equal shown "'it''s'")))
            (should (equal profiles '(local local)))))))))

;;; Against a running Postgres (DEVTOOLS_PG_PORT)

(ert-deftest devtools-sql-functions-test-postgres-fetch ()
  (skip-unless (devtools-test--server-p))
  (devtools-sql-functions-test--with-profiles
    (should (equal (devtools-sql-fetch "app" "select id, customer, total from orders order by id")
                   '(:columns ("id" "customer" "total") :types ("int4" "text" "numeric")
                     :rows (("1" "acme" "120.50") ("2" "globex" "89.90") ("3" "initech" "42.00"))
                     :total-rows 3 :command "SELECT 3")))
    ;; Values apart from the SQL: never SQL themselves.
    (should (equal (devtools-sql-fetch-value "app" "select customer from orders where id = $1"
                                             :params '(2))
                   "globex"))
    (should (equal (devtools-sql-fetch-value "app" "select count(*) from orders where customer = $1"
                                             :params '("x' or 'a' = 'a"))
                   "0"))
    (should (equal (devtools-sql-fetch-value "app" "select $1::text is null" :params '(nil)) "t"))
    (should (equal (devtools-sql-fetch-json
                    "app" "select id, customer, total, status = 'open' as open, null::text as note from orders where id <= 2 order by id")
                   (concat "[{\"id\":1,\"customer\":\"acme\",\"total\":120.50,\"open\":true,\"note\":null},"
                           "{\"id\":2,\"customer\":\"globex\",\"total\":89.90,\"open\":false,\"note\":null}]")))
    (should (string-match-p "\\`local/app: column \"nope\" does not exist\\'"
                            (cadr (should-error (devtools-sql-fetch "app" "select nope from orders")))))))

(ert-deftest devtools-sql-functions-test-postgres-pool-not-session ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    ;; The query file's session is in a transaction, with a temp table.
    (devtools-test--run "begin; create temp table fetch_probe (x int)")
    (should (equal devtools-sql--tx-status "transaction"))
    (should (equal (devtools-sql-fetch-value "app" "select to_regclass('fetch_probe') is null") "t"))
    (should (equal devtools-sql--tx-status "transaction"))
    (devtools-test--run "rollback")))

(ert-deftest devtools-sql-functions-test-postgres-timeout-and-read-only ()
  (skip-unless (devtools-test--server-p))
  (devtools-sql-functions-test--with-profiles
    (devtools-test--change-local-app :statement-timeout "200ms")
    (should (string-match-p "canceling statement due to statement timeout (devtools timeout 200ms)"
                            (cadr (should-error (devtools-sql-fetch "app" "select pg_sleep(5)")))))
    (should (equal (devtools-sql-fetch-value "app" "select 1" :timeout "none") "1"))
    (devtools-test--change-local-app :read-only t)
    (should (string-match-p "read-only transaction"
                            (cadr (should-error (devtools-sql-fetch "app" "delete from orders where false")))))))

(ert-deftest devtools-sql-functions-test-postgres-quit ()
  (skip-unless (devtools-test--server-p))
  (devtools-sql-functions-test--with-profiles
    (devtools-sql-fetch "app" "select 1")
    (let ((started (float-time))
          (id (format "r%d" (1+ devtools-sql--run-count)))
          (timer (run-at-time 0.3 nil (lambda () (signal 'quit nil)))))
      (unwind-protect
          (should (devtools-sql-functions-test--quits-p
                   (lambda () (devtools-sql-fetch "app" "select pg_sleep(10)"))))
        (cancel-timer timer))
      ;; Postgres cancelled it: the run ends at once.
      (devtools-test--wait-for (lambda () (not (gethash id devtools-sql--runs))))
      (should-not (gethash id devtools-sql--runs))
      (should (< (- (float-time) started) 5)))))

(ert-deftest devtools-sql-functions-test-postgres-request ()
  (skip-unless (devtools-test--server-p))
  (devtools-sql-functions-test--with-profiles
    (devtools-http-test--with-file "## Order
#@ id = 2
POST /orders/{{(sql \"app\" \"select customer from orders where id = $1\" {{id}})}}

{{(sql-json \"app\" \"select id, total from orders where id = $1\" {{id}})}}
#!

## Broken
GET /{{(sql \"app\" \"select nope from orders\")}}
#!
"
      (devtools-http-test--goto "POST")
      (let ((request (devtools-http-test--resolve)))
        (should (equal (plist-get request :url) "http://api.test/orders/globex"))
        (should (equal (plist-get request :body) "[{\"id\":2,\"total\":89.90}]")))
      (devtools-http-test--goto "GET")
      (should (equal (devtools-http-test--error #'devtools-http-test--resolve)
                     "(sql \"app\" \"select nope from orders\") in the URL failed: local/app: column \"nope\" does not exist")))))

(ert-deftest devtools-sql-functions-test-postgres-mapper ()
  (skip-unless (devtools-test--server-p))
  (devtools-sql-functions-test--with-profiles
    (devtools-http-test--with-file "## Order
#@ id = 2
POST /orders?customer={{(sql \"app\" \"select customer || ' corp' from orders where id = 1\" url)}}

{\"id\": {{(sql \"app\" \"select id from orders where customer = $1\" \"globex\" json)}},
 \"customer\": {{(sql \"app\" \"select customer || ' ' || chr(34) || 'x' || chr(34) from orders where id = $1\" {{id}} json)}},
 \"total\": {{(sql \"app\" \"select total from orders where id = 1\" json)}},
 \"big\": {{(sql \"app\" \"select 12345678901234567890.10::numeric\" json)}},
 \"note\": {{(sql \"app\" \"select null::text\" json)}},
 \"literal\": \"{{(sql \"app\" \"select customer from orders where id = $1\" {{id}} sql)}}\",
 \"plain\": \"{{(sql \"app\" \"select total from orders where id = 1\")}}\"}
#!

## Null
GET /{{(sql \"app\" \"select null::text\")}}
#!
"
      (devtools-http-test--goto "POST")
      (let ((request (devtools-http-test--resolve)))
        (should (equal (plist-get request :url) "http://api.test/orders?customer=acme%20corp"))
        (should (equal (plist-get request :body)
                       (concat "{\"id\": 2,\n \"customer\": \"globex \\\"x\\\"\",\n \"total\": 120.50,\n"
                               " \"big\": 12345678901234567890.10,\n \"note\": null,\n"
                               " \"literal\": \"'globex'\",\n \"plain\": \"120.50\"}"))))
      ;; Without a mapper, NULL is still an error.
      (devtools-http-test--goto "GET")
      (should (equal (devtools-http-test--error #'devtools-http-test--resolve)
                     "NULL from local/app: select null::text")))
    (should (equal (devtools-sql-fetch-value "app" "select total from orders where id = 1" :mapper 'json)
                   "120.50"))))

(ert-deftest devtools-sql-functions-test-postgres-query-parameter ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (insert "--# Orders of the customer of #2\n"
            "--@ id = 2\n"
            "--@ customer = {{(sql \"app\" \"select customer from orders where id = $1\" {{id}} sql)}}\n"
            "select id from orders where customer = :customer;\n"
            "--!\n")
    ;; The query file's environment: prod's app could not be reached.
    (let* ((devtools-sql-command-profile-function (lambda () 'prod))
           (query (apply #'devtools-sql-resolve-query (devtools-sql--query-bounds-at (point-min)))))
      (should (equal query "--# Orders of the customer of #2\nselect id from orders where customer = 'globex';\n--!"))
      (should (equal (devtools-sql-fetch-value "app" query :profile 'local) "2")))))

;;; devtools-sql-functions-test.el ends here
