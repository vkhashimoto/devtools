;;; devtools-saved-insert-number-test.el --- Tests for inserting a kept number  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers.  C-c C-y in query and request files: the responses and result
;; sets an environment keeps, offered by alias, and the number inserted.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-http-test
         (expand-file-name "devtools-http-test" (file-name-directory (or load-file-name buffer-file-name))))

(defmacro devtools-saved-insert-number-test--fresh (&rest body)
  "Run BODY with nothing kept yet, in a directory of its own; no warnings."
  (declare (indent 0))
  `(let ((devtools-saved-directory (make-temp-file "devtools-saved" t))
         (devtools-saved--stores (make-hash-table :test #'equal))
         (devtools-saved--cache nil)
         (devtools-saved--warned nil)
         (devtools-saved-responses-max 10000)
         (devtools-saved-results-max 10000))
     (unwind-protect
         (cl-letf (((symbol-function 'display-warning) #'ignore))
           ,@body)
       (delete-directory devtools-saved-directory t))))

(defun devtools-saved-insert-number-test--add (profile status method url &optional description)
  "Keep a response of STATUS to METHOD URL, with DESCRIPTION, for PROFILE."
  (devtools-saved-add-response
   profile
   (list :status status :statusText "" :proto "HTTP/1.1" :headers [] :body "{}" :size 2 :elapsedMs 1)
   :api "api" :method method :url url :description description))

(defun devtools-saved-insert-number-test--add-result (profile sql rows)
  "Keep a result set of SQL with ROWS rows for PROFILE."
  (devtools-saved-add-results profile "app" sql
                              (devtools-test--response
                               (devtools-test--table '("n") (make-list rows '("1"))))))

(defun devtools-saved-insert-number-test--keep (profile)
  "Keep 4 responses, #1 pinned, and 2 result sets for PROFILE."
  (devtools-saved-insert-number-test--add profile 200 "GET" "http://api.test/orders" "List orders")
  (devtools-saved-insert-number-test--add profile 201 "POST" "http://api.test/orders")
  (devtools-saved-insert-number-test--add profile 404 "GET" "http://api.test/orders/7" "Get an order")
  (devtools-saved-insert-number-test--add profile 200 "GET" "https://api.test" "Health")
  (devtools-saved-toggle-pin 'response profile 1)
  (devtools-saved-insert-number-test--add-result
   profile "select id, customer, total,\n       created_at from orders where customer = 'acme' order by id" 12)
  (devtools-saved-insert-number-test--add-result profile "select 1" 1))

(defconst devtools-saved-insert-number-test--responses
  '("last      #3         200  GET /          Health"
    "previous  #2         404  GET /orders/7  Get an order  last-1"
    "last-2    #1 pinned  201  POST /orders"
    "first     #0         200  GET /orders    List orders  last-3")
  "The responses `devtools-saved-insert-number-test--keep' keeps, as offered.")

(defconst devtools-saved-insert-number-test--results
  '("last      #1  1 row    local/app  select 1"
    "previous  #0  12 rows  local/app  select id, customer, total, created_at from orders where cu…  last-1 first")
  "The result sets `devtools-saved-insert-number-test--keep' keeps, as offered.")

(defun devtools-saved-insert-number-test--pick (match)
  "Run `devtools-saved-insert-number', picking the candidate MATCH matches.
Return what was offered: (PROMPT (GROUP CANDIDATE) ...), without text
properties."
  (let (offered)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (prompt table &rest _)
                 (let* ((metadata (cdr (funcall table "" nil 'metadata)))
                        (group (alist-get 'group-function metadata))
                        (candidates (all-completions "" table)))
                   (should (eq (alist-get 'display-sort-function metadata) #'identity))
                   (setq offered (cons prompt
                                       (mapcar (lambda (candidate)
                                                 (list (funcall group candidate nil)
                                                       (substring-no-properties candidate)))
                                               candidates)))
                   (or (seq-find (lambda (candidate) (string-match-p match candidate)) candidates)
                       (error "No candidate matches %s" match))))))
      (call-interactively #'devtools-saved-insert-number))
    offered))

(ert-deftest devtools-saved-insert-number-test-aliases ()
  (should (equal (devtools-saved--aliases 0 1) '("last" "first")))
  (should (equal (devtools-saved--aliases 0 2) '("last")))
  (should (equal (devtools-saved--aliases 1 2) '("previous" "last-1" "first")))
  (should (equal (devtools-saved--aliases 1 3) '("previous" "last-1")))
  (should (equal (devtools-saved--aliases 2 4) '("last-2")))
  (should (equal (devtools-saved--aliases 3 4) '("first" "last-3"))))

(ert-deftest devtools-saved-insert-number-test-request-file ()
  (devtools-saved-insert-number-test--fresh
    (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
      (devtools-saved-insert-number-test--keep 'local)
      (devtools-http-test--with-file "GET /orders/{{(response  \"id\")}}\n"
        (should (eq (key-binding (kbd "C-c C-y")) #'devtools-saved-insert-number))
        (search-forward "response ")
        ;; Responses first, newest first; then the result sets.
        (should (equal (devtools-saved-insert-number-test--pick "\\`previous .* 404")
                       (cons "Number of [local]: "
                             (append (mapcar (lambda (text) (list "Responses" text))
                                             devtools-saved-insert-number-test--responses)
                                     (mapcar (lambda (text) (list "Result sets" text))
                                             devtools-saved-insert-number-test--results)))))
        ;; The digits, at point.
        (should (equal (buffer-string) "GET /orders/{{(response 2 \"id\")}}\n"))
        (should (looking-at-p " \"id\""))
        ;; Any word finds one: an other alias, the number, the SQL.
        (devtools-saved-insert-number-test--pick "last-3")
        (devtools-saved-insert-number-test--pick "#1  1 row")
        (should (equal (buffer-string) "GET /orders/{{(response 201 \"id\")}}\n"))))))

(ert-deftest devtools-saved-insert-number-test-query-file ()
  (devtools-saved-insert-number-test--fresh
    (devtools-test--with-profiles
      (devtools-saved-insert-number-test--keep 'local)
      (devtools-saved-insert-number-test--add 'prod 500 "GET" "http://api.prod/x")
      (with-temp-buffer
        (sql-mode)
        (devtools-sql-query-mode 1)
        (setq-local devtools-sql-connection (devtools-test--conn 'local "app")
                    devtools-sql-profile 'local)
        (should (eq (key-binding (kbd "C-c C-y")) #'devtools-saved-insert-number))
        (insert "--@ id = {{(result  0 \"id\")}}\n")
        (search-backward " 0")
        ;; Result sets first.
        (should (equal (devtools-saved-insert-number-test--pick "12 rows")
                       (cons "Number of [local]: "
                             (append (mapcar (lambda (text) (list "Result sets" text))
                                             devtools-saved-insert-number-test--results)
                                     (mapcar (lambda (text) (list "Responses" text))
                                             devtools-saved-insert-number-test--responses)))))
        (should (equal (buffer-string) "--@ id = {{(result 0 0 \"id\")}}\n"))
        ;; The file's environment, not the current one.
        (setq-local devtools-sql-profile 'prod)
        (should (equal (devtools-saved-insert-number-test--pick "500")
                       '("Number of [prod]: " ("Responses" "last  #0  500  GET /x  first"))))))))

(ert-deftest devtools-saved-insert-number-test-nothing-kept ()
  (devtools-saved-insert-number-test--fresh
    (devtools-test--with-profiles
      (devtools-saved-insert-number-test--add 'local 200 "GET" "http://api.test/x")
      (with-temp-buffer
        (sql-mode)
        (devtools-sql-query-mode 1)
        (setq-local devtools-sql-connection (devtools-test--conn 'prod "app")
                    devtools-sql-profile 'prod)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (&rest _) (error "Asked for one"))))
          (should (equal (cadr (should-error (call-interactively #'devtools-saved-insert-number)
                                             :type 'user-error))
                         "No response or result set is kept in prod")))
        (should (equal (buffer-string) ""))))))

(ert-deftest devtools-saved-insert-number-test-anywhere ()
  (devtools-saved-insert-number-test--fresh
    (devtools-test--with-profiles
      (devtools-saved-insert-number-test--add-result 'local "select 1" 1)
      (with-temp-buffer
        ;; Outside a query or request file: the command's environment.
        (should (equal (devtools-saved-insert-number-test--pick "last")
                       '("Number of [local]: " ("Result sets" "last  #0  1 row  local/app  select 1  first"))))
        (should (equal (buffer-string) "0"))
        (read-only-mode 1)
        (should-error (call-interactively #'devtools-saved-insert-number) :type 'buffer-read-only)))))

(ert-deftest devtools-saved-insert-number-test-described-query ()
  (devtools-saved-insert-number-test--fresh
    (devtools-test--with-profiles
      (devtools-saved-add-results 'local "app" "select * from invoices where not paid"
                                  (devtools-test--response (devtools-test--table '("n") '(("1"))))
                                  "Unpaid invoices")
      (devtools-saved-insert-number-test--add-result 'local "select 1" 1)
      (with-temp-buffer
        ;; Its --# description where the SQL would be; the SQL after it,
        ;; still matched.
        (should (equal (devtools-saved-insert-number-test--pick "not paid")
                       '("Number of [local]: "
                         ("Result sets" "last      #1  1 row  local/app  select 1")
                         ("Result sets" "previous  #0  1 row  local/app  Unpaid invoices  select * from invoices where not paid  last-1 first"))))
        (should (equal (buffer-string) "0")))
      ;; The list shows it too.
      (with-temp-buffer
        (devtools-saved--list-insert 'local)
        (should (string-match-p "local/app  1 row  Unpaid invoices  select \\* from invoices"
                                (buffer-string)))))))

;;; devtools-saved-insert-number-test.el ends here
