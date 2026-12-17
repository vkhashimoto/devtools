;;; devtools-sql-restore-test.el --- Tests for the UPDATEs restoring a result  -*- lexical-binding: t; -*-

;; Run with the other tests: ./run-tests.sh (test/devtools-test.el and
;; test/devtools-http-test.el are loaded first, for their helpers).

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-sql-restore)

(defvar devtools-sql-restore-test--orders
  '(:schema "public" :name "orders" :kind "table"
    :columns [(:name "id" :type "integer" :default "nextval('orders_id_seq'::regclass)")
              (:name "customer" :type "text" :default nil)
              (:name "total" :type "numeric(10,2)" :default nil)
              (:name "paid" :type "boolean" :default nil)
              (:name "note" :type "text" :default nil)
              (:name "Odd Name" :type "text" :default nil)
              (:name "doubled" :type "numeric" :default "generated always as (total * 2) stored")]
    :primaryKey (:name "orders_pkey" :columns ["id"]))
  "What schema/table replies for the orders table of these tests.")

(defun devtools-sql-restore-test--set (columns rows)
  "A result set with COLUMNS, (NAME . TYPE) pairs, and ROWS (lists, nil for NULL)."
  (list :columns (vconcat (mapcar (lambda (column) (list :name (car column) :type (cdr column)))
                                  columns))
        :rows (vconcat (mapcar #'vconcat rows))
        :totalRows (length rows)
        :command (format "SELECT %d" (length rows))))

(defconst devtools-sql-restore-test--columns
  '(("id" . "int4") ("customer" . "text") ("total" . "numeric") ("paid" . "bool")
    ("note" . "text") ("Odd Name" . "text"))
  "The columns of `select * from orders' in these tests, as the server types them.")

(defconst devtools-sql-restore-test--rows
  '(("1" "acme" "120.50" "t" nil "x")
    ("2" "o'hara" "89.90" "f" "a|b\nc" "y")
    ("3" "initech" "42.00" "t" "" "z"))
  "The rows of `select * from orders' in these tests.")

(defmacro devtools-sql-restore-test--with-result (sql sets &rest body)
  "Show SETS, result sets of SQL, in a result buffer and run BODY there.
SQL's table is described as `devtools-sql-restore-test--orders' says;
`described' is set to the (CONN PROFILE TABLE) asked for."
  (declare (indent 2))
  `(let* ((devtools-profiles '((local)))
          (described nil)
          (kill-ring nil)
          (buffer (save-window-excursion
                    (devtools-sql-result-start '(:name "app") 'local #'ignore ,sql))))
     (unwind-protect
         (cl-letf (((symbol-function 'devtools-sql-restore--describe)
                    (lambda (conn profile table)
                      (setq described (list conn profile table))
                      devtools-sql-restore-test--orders)))
           (devtools-sql-result-show buffer (apply #'devtools-test--response ,sets) 0.1)
           (with-current-buffer buffer
             (transient-mark-mode 1)
             ,@body))
       (kill-buffer buffer))))

(defmacro devtools-sql-restore-test--with-orders (&rest body)
  "Show the orders of these tests for `select * from orders' and run BODY there."
  (declare (indent 0))
  `(devtools-sql-restore-test--with-result "select * from orders order by id"
       (list (devtools-sql-restore-test--set devtools-sql-restore-test--columns
                                             devtools-sql-restore-test--rows))
     ,@body))

(defun devtools-sql-restore-test--copy ()
  "Run `devtools-sql-restore-copy-updates'; return the message it shows."
  (let (shown)
    (cl-letf (((symbol-function 'message)
               (lambda (format &rest args) (setq shown (apply #'format-message format args)))))
      (devtools-sql-restore-copy-updates))
    shown))

(defun devtools-sql-restore-test--error ()
  "Run `devtools-sql-restore-copy-updates'; return the `user-error' it signals."
  (cadr (should-error (devtools-sql-restore-copy-updates) :type 'user-error)))

(defun devtools-sql-restore-test--goto (text &optional column)
  "Move to the table row holding TEXT, in COLUMN (default the first)."
  (goto-char (point-min))
  (search-forward text)
  (org-table-goto-column (or column 1)))

(ert-deftest devtools-sql-restore-test-every-row ()
  (devtools-sql-restore-test--with-orders
    (devtools-sql-restore-test--goto "acme")
    (should (equal (devtools-sql-restore-test--copy)
                   "Copied 3 UPDATEs of orders (customer, total, paid, note, Odd Name)"))
    (should (equal described '((:name "app") local "orders")))
    ;; The key goes in WHERE only; NULL, numbers, booleans, quotes, |
    ;; and newlines as Postgres sent them; names quoted when needed.
    (should (equal (car kill-ring)
                   (concat
                    "UPDATE orders SET customer = 'acme', total = 120.50, paid = TRUE, note = NULL, \"Odd Name\" = 'x' WHERE id = 1;\n"
                    "UPDATE orders SET customer = 'o''hara', total = 89.90, paid = FALSE, note = 'a|b\nc', \"Odd Name\" = 'y' WHERE id = 2;\n"
                    "UPDATE orders SET customer = 'initech', total = 42.00, paid = TRUE, note = '', \"Odd Name\" = 'z' WHERE id = 3;")))))

(ert-deftest devtools-sql-restore-test-marked-columns ()
  (devtools-sql-restore-test--with-orders
    ;; A marked column: only it, for every row.
    (devtools-sql-restore-test--goto "acme" 3)
    (devtools-sql-result-mark-whole-column)
    (devtools-sql-restore-copy-updates)
    (should (equal (car kill-ring)
                   (concat "UPDATE orders SET total = 120.50 WHERE id = 1;\n"
                           "UPDATE orders SET total = 89.90 WHERE id = 2;\n"
                           "UPDATE orders SET total = 42.00 WHERE id = 3;")))
    ;; Each row its own marked cells; a row without any is left out.
    (devtools-sql-result-unmark-all)
    (devtools-sql-restore-test--goto "acme" 2)
    (devtools-sql-result-mark)
    (devtools-sql-restore-test--goto "initech" 4)
    (devtools-sql-result-mark)
    (devtools-sql-restore-test--goto "initech" 2)
    (devtools-sql-result-mark)
    (should (equal (devtools-sql-restore-test--copy) "Copied 2 UPDATEs of orders (customer, paid)"))
    (should (equal (car kill-ring)
                   (concat "UPDATE orders SET customer = 'acme' WHERE id = 1;\n"
                           "UPDATE orders SET customer = 'initech', paid = TRUE WHERE id = 3;")))
    ;; A marked header cell marks its column for every row.
    (devtools-sql-restore-test--goto "| note" 5)
    (devtools-sql-result-mark)
    (devtools-sql-restore-copy-updates)
    (should (equal (car kill-ring)
                   (concat "UPDATE orders SET customer = 'acme', note = NULL WHERE id = 1;\n"
                           "UPDATE orders SET note = 'a|b\nc' WHERE id = 2;\n"
                           "UPDATE orders SET customer = 'initech', paid = TRUE, note = '' WHERE id = 3;")))
    ;; A marked key is no column to set.
    (devtools-sql-result-unmark-all)
    (devtools-sql-restore-test--goto "acme" 1)
    (devtools-sql-result-mark)
    (should (equal (devtools-sql-restore-test--error)
                   "No column to restore: left out id (the key)"))))

(ert-deftest devtools-sql-restore-test-region ()
  (devtools-sql-restore-test--with-orders
    ;; The rows the region spans; ending at the start of a line leaves it out.
    (devtools-sql-restore-test--goto "o'hara")
    (set-mark (point))
    (devtools-sql-restore-test--goto "initech")
    (forward-line 0)
    (activate-mark)
    (devtools-sql-restore-copy-updates)
    (should (equal (car kill-ring)
                   "UPDATE orders SET customer = 'o''hara', total = 89.90, paid = FALSE, note = 'a|b\nc', \"Odd Name\" = 'y' WHERE id = 2;"))
    (should-not (use-region-p))
    ;; With marks too: the marked columns of the region's rows.
    (devtools-sql-restore-test--goto "acme" 2)
    (devtools-sql-result-mark-whole-column)
    (devtools-sql-restore-test--goto "o'hara")
    (set-mark (point))
    (devtools-sql-restore-test--goto "initech")
    (activate-mark)
    (devtools-sql-restore-copy-updates)
    (should (equal (car kill-ring)
                   (concat "UPDATE orders SET customer = 'o''hara' WHERE id = 2;\n"
                           "UPDATE orders SET customer = 'initech' WHERE id = 3;")))
    ;; Only the header: no row.
    (devtools-sql-restore-test--goto "| id")
    (set-mark (point))
    (end-of-line)
    (activate-mark)
    (should (equal (devtools-sql-restore-test--error) "No row to restore in the region"))))

(ert-deftest devtools-sql-restore-test-left-out-columns ()
  ;; Expressions, renamed and generated columns are not set; the same
  ;; column twice is set once.
  (devtools-sql-restore-test--with-result
      "select id, customer, upper(customer) as shout, doubled, customer from orders"
      (list (devtools-sql-restore-test--set
             '(("id" . "int4") ("customer" . "text") ("shout" . "text") ("doubled" . "numeric")
               ("customer" . "text"))
             '(("1" "acme" "ACME" "241.00" "acme"))))
    (devtools-sql-restore-test--goto "acme")
    (should (equal (devtools-sql-restore-test--copy)
                   "Copied 1 UPDATE of orders (customer); left out shout (not in orders), doubled (generated)"))
    (should (equal (car kill-ring) "UPDATE orders SET customer = 'acme' WHERE id = 1;"))
    ;; Nothing left to set.
    (devtools-sql-restore-test--goto "acme" 3)
    (devtools-sql-result-mark-whole-column)
    (should (equal (devtools-sql-restore-test--error)
                   "No column to restore: left out shout (not in orders)"))))

(ert-deftest devtools-sql-restore-test-refused ()
  (let ((set (devtools-sql-restore-test--set '(("id" . "int4") ("customer" . "text"))
                                             '(("1" "acme")))))
    ;; Several tables, or none.
    (pcase-dolist (`(,sql . ,error)
                   '(("select o.id, c.name as customer from orders o join customers c on c.name = o.customer"
                      . "The query uses several tables (orders, customers): cannot tell which one to update")
                     ("select * from orders where customer in (select name from customers)"
                      . "The query uses several tables (orders, customers): cannot tell which one to update")
                     ("select 1 as id, 'acme' as customer"
                      . "Cannot tell which table this result comes from")))
      (devtools-sql-restore-test--with-result sql (list set)
        (devtools-sql-restore-test--goto "acme")
        (should (equal (devtools-sql-restore-test--error) error))
        (should-not described)))
    ;; The key is not in the result.
    (devtools-sql-restore-test--with-result "select customer, total from orders"
        (list (devtools-sql-restore-test--set '(("customer" . "text") ("total" . "numeric"))
                                              '(("acme" "1"))))
      (devtools-sql-restore-test--goto "acme")
      (should (equal (devtools-sql-restore-test--error)
                     "The result does not have the primary key of orders: id")))
    ;; No primary key.
    (devtools-sql-restore-test--with-result "select * from orders" (list set)
      (devtools-sql-restore-test--goto "acme")
      (let ((devtools-sql-restore-test--orders
             (plist-put (copy-sequence devtools-sql-restore-test--orders) :primaryKey nil)))
        (should (equal (devtools-sql-restore-test--error)
                       "orders has no primary key: cannot tell its rows apart"))))
    ;; A result without rows, and one that is a command tag.
    (devtools-sql-restore-test--with-result "select * from orders where false"
        (list (devtools-sql-restore-test--set '(("id" . "int4")) nil))
      (should (equal (devtools-sql-restore-test--error) "This result has no rows")))
    (devtools-sql-restore-test--with-result "update orders set total = total"
        (list (list :totalRows 0 :command "UPDATE 3"))
      (should-error (devtools-sql-restore-copy-updates) :type 'user-error))))

(ert-deftest devtools-sql-restore-test-composite-key-and-schema ()
  (devtools-sql-restore-test--with-result "select * from sales.\"Line Items\""
      (list (devtools-sql-restore-test--set '(("order_id" . "int4") ("line" . "int4") ("qty" . "int4"))
                                            '(("7" "2" "5"))))
    (let ((devtools-sql-restore-test--orders
           '(:schema "sales" :name "Line Items"
             :columns [(:name "order_id") (:name "line") (:name "qty")]
             :primaryKey (:name "pk" :columns ["order_id" "line"]))))
      (devtools-sql-result--goto-first-row)
      (devtools-sql-restore-copy-updates)
      (should (equal (nth 2 described) "sales.\"Line Items\""))
      (should (equal (car kill-ring)
                     "UPDATE sales.\"Line Items\" SET qty = 5 WHERE order_id = 7 AND line = 2;")))))

(ert-deftest devtools-sql-restore-test-statement-of-several ()
  ;; Each result's table is its own statement's.
  (let* ((devtools-profiles '((local)))
         (described nil)
         (kill-ring nil)
         (buffer (save-window-excursion
                   (devtools-sql-result-start '(:name "app") 'local #'ignore
                                              "select * from customers; select * from orders"))))
    (unwind-protect
        (cl-letf (((symbol-function 'devtools-sql-restore--describe)
                   (lambda (_conn _profile table)
                     (setq described table)
                     devtools-sql-restore-test--orders)))
          (with-current-buffer buffer
            (setq devtools-sql-result--info
                  (plist-put devtools-sql-result--info :parts
                             '((:sql "select * from customers") (:sql "select * from orders")))))
          (devtools-sql-result-show
           buffer
           (devtools-test--response
            (devtools-sql-restore-test--set '(("name" . "text")) '(("acme")))
            (devtools-sql-restore-test--set '(("id" . "int4") ("customer" . "text"))
                                            '(("1" "globex"))))
           0.1)
          (with-current-buffer buffer
            (devtools-sql-restore-test--goto "globex")
            (devtools-sql-restore-copy-updates)
            (should (equal described "orders"))
            (should (equal (car kill-ring) "UPDATE orders SET customer = 'globex' WHERE id = 1;"))))
      (kill-buffer buffer))))

(ert-deftest devtools-sql-restore-test-key-and-menu ()
  (devtools-sql-restore-test--with-orders
    (should (eq (key-binding "R") #'devtools-sql-restore-copy-updates)))
  (should (transient-get-suffix 'devtools-sql-result-dispatch "R")))

(ert-deftest devtools-sql-restore-test-postgres ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (let ((result (devtools-test--run "select id, customer, status, created_at from orders where id <= 2 order by id"))
          (kill-ring nil))
      (with-current-buffer result
        (should (eq (plist-get devtools-sql-result--info :state) 'done))
        (devtools-sql-result--goto-first-row)
        (devtools-sql-restore-copy-updates)
        (should (string-match-p
                 (concat "\\`UPDATE orders SET customer = '[^']+', status = '[^']+', created_at = '[^']+' WHERE id = 1;\n"
                         "UPDATE orders SET customer = '[^']+', status = '[^']+', created_at = '[^']+' WHERE id = 2;\\'")
                 (car kill-ring)))
        ;; The key, as the server describes the table, must be in the result.
        (with-current-buffer query-buf
          (devtools-test--run "select customer from orders"))
        (should (eq (plist-get devtools-sql-result--info :state) 'done))
        (devtools-sql-result--goto-first-row)
        (should (equal (devtools-sql-restore-test--error)
                       "The result does not have the primary key of orders: id"))))))

;;; devtools-sql-restore-test.el ends here
