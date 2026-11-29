;;; devtools-describe-table-test.el --- Tests for describing a table  -*- lexical-binding: t; -*-

;; Loaded after test/devtools-test.el, whose helpers it uses.

;;; Code:

(require 'ert)
(require 'devtools)

(defconst devtools-describe-table-test--tables
  '((:schema "public" :name "orders" :type "BASE TABLE"
             :columns (("id" . "integer") ("customer_id" . "integer")))
    (:schema "public" :name "customers" :type "BASE TABLE"
             :columns (("id" . "integer") ("email" . "text")))
    (:schema "sales" :name "leads" :type "VIEW" :columns (("id" . "integer")))
    (:schema "public" :name "Mixed Case" :type "BASE TABLE" :columns (("id" . "integer"))))
  "Tables of a connection, as `devtools-sql-schema' returns them.")

(defun devtools-describe-table-test--at (text &optional tables)
  "Return the table named at `|' in TEXT, resolved against TABLES."
  (with-temp-buffer
    (sql-mode)
    (insert text)
    (goto-char (point-min))
    (search-forward "|")
    (delete-char -1)
    (devtools-sql-table--at-point tables)))

(ert-deftest devtools-describe-table-test-name-at-point ()
  (let ((tables devtools-describe-table-test--tables))
    (should (equal (devtools-describe-table-test--at "select * from ord|ers" tables)
                   '("public" . "orders")))
    (should (equal (devtools-describe-table-test--at "select * from orders|;" tables)
                   '("public" . "orders")))
    (should (equal (devtools-describe-table-test--at "select * from |orders" tables)
                   '("public" . "orders")))
    ;; Schema-qualified, point on either part.
    (should (equal (devtools-describe-table-test--at "select * from sales.le|ads" tables)
                   '("sales" . "leads")))
    (should (equal (devtools-describe-table-test--at "select * from sa|les.leads" tables)
                   '("sales" . "leads")))
    (should (equal (devtools-describe-table-test--at "select * from public.\"Mixed |Case\"" tables)
                   '("public" . "Mixed Case")))
    (should (equal (devtools-describe-table-test--at "select * from \"Mixed Case|\" m" tables)
                   '("public" . "Mixed Case")))
    (should (equal (devtools-describe-table-test--at "select * from ORDERS|" tables)
                   '("public" . "orders")))
    ;; Aliases, and a column's table.
    (should (equal (devtools-describe-table-test--at
                    "select o|.id, c.email\nfrom orders o\njoin customers as c on c.id = o.customer_id"
                    tables)
                   '("public" . "orders")))
    (should (equal (devtools-describe-table-test--at
                    "select o.id, c.em|ail\nfrom orders o\njoin customers as c on c.id = o.customer_id"
                    tables)
                   '("public" . "customers")))
    (should (equal (devtools-describe-table-test--at "select orders.i|d from orders" tables)
                   '("public" . "orders")))
    ;; The alias of another statement does not count.
    (should-not (devtools-describe-table-test--at
                 "select * from orders o;\n\nselect o|.id from items" tables))
    ;; Not a table.
    (should-not (devtools-describe-table-test--at "sel|ect 1" tables))
    (should-not (devtools-describe-table-test--at "select 1 |  " tables))))

(ert-deftest devtools-describe-table-test-name-at-point-without-schema ()
  ;; Without the schema loaded, the name is taken as written.
  (should (equal (devtools-describe-table-test--at "select * from Sales.\"Leads|\"")
                 '("sales" . "Leads")))
  (should (equal (devtools-describe-table-test--at "select * from \"Or\"\"ders|\"")
                 '(nil . "Or\"ders")))
  (should (equal (devtools-describe-table-test--at "select * from nowhere|")
                 '(nil . "nowhere")))
  (should (equal (devtools-describe-table-test--at "select o|.id from sales.leads o")
                 '("sales" . "leads"))))

(ert-deftest devtools-describe-table-test-prompt ()
  (devtools-test--with-profiles
    (let ((devtools-sql-schema--cache (make-hash-table :test #'equal))
          offered args)
      (puthash '(local . "app") devtools-describe-table-test--tables devtools-sql-schema--cache)
      (with-temp-buffer
        (sql-mode)
        (setq devtools-sql-connection (devtools-test--conn 'local "app") devtools-sql-profile 'local)
        (insert "select 1")
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt collection &rest _)
                     (setq offered (mapcar #'car collection))
                     "sales.leads")))
          (setq args (devtools-sql-table--interactive-args)))
        (should (equal offered '("orders" "customers" "sales.leads" "Mixed Case")))
        (should (equal (cddr args) '("sales" "leads")))
        ;; A name that is not offered is taken as typed.
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "Other.\"T\"")))
          (should (equal (cddr (devtools-sql-table--interactive-args)) '("other" "T"))))
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "")))
          (should-error (devtools-sql-table--interactive-args) :type 'user-error))))))

(defconst devtools-describe-table-test--reply
  '(:schema "public" :name "orders" :kind "table" :comment "One per checkout" :definition nil
            :columns [(:name "id" :type "integer" :nullable :json-false
                             :default "nextval('orders_id_seq'::regclass)" :comment nil)
                      (:name "customer_id" :type "integer" :nullable t :default nil
                             :comment "Who ordered")
                      (:name "created_at" :type "timestamp with time zone" :nullable t
                             :default "now()" :comment nil)]
            :primaryKey (:name "orders_pkey" :columns ["id"])
            :indexes [(:name "orders_pkey"
                             :definition "CREATE UNIQUE INDEX orders_pkey ON public.orders USING btree (id)"
                             :primary t :unique t)
                      (:name "orders_customer"
                             :definition "CREATE INDEX orders_customer ON public.orders USING btree (customer_id)"
                             :primary :json-false :unique :json-false)]
            :checks [(:name "orders_created_recent" :definition "CHECK ((created_at > '2020-01-01 00:00:00+00'::timestamp with time zone))")
                     (:name "orders_id_positive" :definition "CHECK ((id > 0))")]
            :foreignKeys [(:name "orders_customer_id_fkey" :columns ["customer_id"]
                                 :refSchema "public" :refTable "customers" :refColumns ["id"]
                                 :definition "FOREIGN KEY (customer_id) REFERENCES customers(id) ON DELETE CASCADE")
                          (:name "orders_lead" :columns ["id" "customer_id"]
                                 :refSchema "sales" :refTable "leads" :refColumns ["order_id" "customer"]
                                 :definition "FOREIGN KEY (id, customer_id) REFERENCES sales.leads(order_id, customer)")]
            :referencedBy [(:name "lines_order_id_fkey" :schema "public" :table "lines"
                                  :columns ["order_id"] :refColumns ["id"]
                                  :definition "FOREIGN KEY (order_id) REFERENCES orders(id)")])
  "A schema/table reply, as jsonrpc hands it over.")

(defmacro devtools-describe-table-test--with-buffer (reply &rest body)
  "Show REPLY in a table buffer of local/app and run BODY there."
  (declare (indent 1))
  `(devtools-test--with-profiles
     (with-temp-buffer
       (devtools-sql-table-mode)
       (setq devtools-sql-table--target
             (list :connection (devtools-test--conn 'local "app") :profile 'local
                   :schema "public" :name "orders"))
       (devtools-sql-table--render ,reply nil)
       ,@body)))

(ert-deftest devtools-describe-table-test-render ()
  (devtools-describe-table-test--with-buffer devtools-describe-table-test--reply
    (should (eq devtools-sql-table--state 'done))
    (should buffer-read-only)
    (should (equal (buffer-string)
                   (concat
                    "public.orders  table\n"
                    "One per checkout\n"
                    "\n"
                    "Columns\n"
                    "  Column       Type                      Nullable  Default                             Comment\n"
                    "  id           integer                   not null  nextval('orders_id_seq'::regclass)\n"
                    "  customer_id  integer                                                                 Who ordered\n"
                    "  created_at   timestamp with time zone            now()\n"
                    "\n"
                    "Primary key\n"
                    "  (id)  orders_pkey\n"
                    "\n"
                    "Indexes\n"
                    "  CREATE UNIQUE INDEX orders_pkey ON public.orders USING btree (id)\n"
                    "  CREATE INDEX orders_customer ON public.orders USING btree (customer_id)\n"
                    "\n"
                    "Check constraints\n"
                    "  orders_created_recent  CHECK ((created_at > '2020-01-01 00:00:00+00'::timestamp with time zone))\n"
                    "  orders_id_positive     CHECK ((id > 0))\n"
                    "\n"
                    "Foreign keys\n"
                    "  orders_customer_id_fkey  (customer_id)      →  customers (id)                    ON DELETE CASCADE\n"
                    "  orders_lead              (id, customer_id)  →  sales.leads (order_id, customer)\n"
                    "\n"
                    "Referenced by\n"
                    "  lines_order_id_fkey  lines (order_id)  →  (id)\n")))
    (should (string-match-p " local " (devtools-sql-table--header-line)))
    (should (string-match-p "app/orders" (devtools-sql-table--header-line)))
    (should (eq (get-text-property 1 'face (devtools-sql-table--header-line))
                (devtools-profile-face 'local)))))

(ert-deftest devtools-describe-table-test-render-view-and-error ()
  (devtools-describe-table-test--with-buffer
      '(:schema "sales" :name "leads" :kind "view" :comment nil
                :definition " SELECT id\n   FROM leads_raw;"
                :columns [(:name "id" :type "integer" :nullable t :default nil :comment nil)]
                :primaryKey nil :indexes [] :foreignKeys [] :referencedBy [])
    (should (equal (buffer-string)
                   (concat "sales.leads  view\n"
                           "\n"
                           "Columns\n"
                           "  Column  Type     Nullable  Default  Comment\n"
                           "  id      integer\n"
                           "\n"
                           "Definition\n"
                           "SELECT id\n   FROM leads_raw;\n")))
    (devtools-sql-table--render nil '(:code -32001 :message "relation \"orders\" does not exist"))
    (should (eq devtools-sql-table--state 'failed))
    (should (equal (buffer-string)
                   "Could not describe orders: relation \"orders\" does not exist\n"))))

(ert-deftest devtools-describe-table-test-visit-foreign-key ()
  (devtools-describe-table-test--with-buffer devtools-describe-table-test--reply
    (let (described)
      (cl-letf (((symbol-function 'devtools-sql-describe-table)
                 (lambda (conn profile schema name)
                   (setq described (list (plist-get conn :name) profile schema name)))))
        (should-error (devtools-sql-table-visit) :type 'user-error)
        (search-forward "orders_lead")
        (should (eq (key-binding (kbd "RET")) #'devtools-sql-table-visit))
        (devtools-sql-table-visit)
        (should (equal described '("app" local "sales" "leads")))
        (search-forward "lines_order_id_fkey")
        (devtools-sql-table-visit)
        (should (equal described '("app" local "public" "lines")))))))

(ert-deftest devtools-describe-table-test-key ()
  (devtools-test--with-profiles
    (let ((devtools-sql-query-directory (make-temp-file "devtools-sql" t)))
      (unwind-protect
          (with-current-buffer (save-window-excursion
                                 (devtools-sql-query (devtools-test--conn 'local "app")))
            (unwind-protect
                (should (eq (key-binding (kbd "C-c C-d")) #'devtools-sql-describe-table))
              (kill-buffer)))
        (delete-directory devtools-sql-query-directory t)))))

(ert-deftest devtools-describe-table-test-buffer-name ()
  (should (equal (devtools-sql-table-buffer-name '(:name "app") 'prod "public" "orders")
                 "*SQL Table: prod/app/orders*"))
  (should (equal (devtools-sql-table-buffer-name '(:name "app") 'prod "sales" "leads")
                 "*SQL Table: prod/app/sales.leads*"))
  (should (equal (devtools-sql-table-buffer-name '(:name "app") 'prod nil "orders")
                 "*SQL Table: prod/app/orders*")))

;;; Against a running Postgres (DEVTOOLS_PG_PORT)

(defun devtools-describe-table-test--wait (buffer)
  "Wait up to 10s for the table BUFFER to load; return its state."
  (let ((deadline (+ (float-time) 10)))
    (while (and (< (float-time) deadline)
                (eq (buffer-local-value 'devtools-sql-table--state buffer) 'loading))
      (accept-process-output nil 0.05))
    (buffer-local-value 'devtools-sql-table--state buffer)))

(ert-deftest devtools-describe-table-test-postgres ()
  (skip-unless (devtools-test--server-p))
  (let* ((devtools-sql-schema--cache (make-hash-table :test #'equal))
         (devtools-sql-schema--loading (make-hash-table :test #'equal))
         (suffix (format "%d_%d" (emacs-pid) (random 1000000)))
         (parent (format "devtools_dt_customers_%s" suffix))
         (child (format "devtools_dt_orders_%s" suffix))
         buffers)
    (devtools-test--with-query-file
      (unwind-protect
          (progn
            (should (eq (devtools-test--wait-for-result
                         (devtools-test--run
                          (format "create table %s (id int primary key, email text not null);
create table %s (id serial primary key, customer int references %s (id));
comment on column %s.email is 'Where to write'"
                                  parent child parent parent)))
                        'done))
            (devtools-test--wait-for-schema conn 'local)
            (insert (format "select c.id\nfrom %s c\n" child))
            (goto-char (point-min))
            (search-forward "c.")
            (backward-char 2)
            (let ((table (save-current-buffer
                           (save-window-excursion
                             (call-interactively #'devtools-sql-describe-table)))))
              (push table buffers)
              (should (equal (buffer-name table) (format "*SQL Table: local/app/%s*" child)))
              (should (eq (devtools-describe-table-test--wait table) 'done))
              (with-current-buffer table
                (should (string-match-p (format "^public\\.%s  table$" child) (buffer-string)))
                (should (string-match-p "^  customer +integer *$" (buffer-string)))
                (should (string-match-p (format "^  CREATE UNIQUE INDEX %s_pkey" child)
                                        (buffer-string)))
                ;; RET on the foreign key describes the table it points at.
                (goto-char (point-min))
                (search-forward (concat "→  " parent))
                (let ((referenced (save-current-buffer
                                    (save-window-excursion
                                      (call-interactively #'devtools-sql-table-visit)))))
                  (push referenced buffers)
                  (should (eq (devtools-describe-table-test--wait referenced) 'done))
                  (with-current-buffer referenced
                    (should (string-match-p "Where to write" (buffer-string)))
                    (should (string-match-p (concat "^Referenced by\n  " child "_customer_fkey +"
                                                    (regexp-quote (format "%s (customer)" child)))
                                            (buffer-string)))
                    ;; g loads it again.
                    (revert-buffer)
                    (should (eq devtools-sql-table--state 'loading))
                    (should (eq (devtools-describe-table-test--wait referenced) 'done)))))))
        (mapc #'kill-buffer buffers)
        (with-current-buffer query-buf
          (devtools-test--run (format "drop table if exists %s, %s" child parent)))))))

(ert-deftest devtools-describe-table-test-postgres-missing ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-profiles
    (let ((table (save-window-excursion
                   (devtools-sql-describe-table (devtools-test--conn 'local "app") 'local
                                                nil "devtools_no_such_table"))))
      (unwind-protect
          (progn
            (should (eq (devtools-describe-table-test--wait table) 'failed))
            (should (string-match-p "relation \"devtools_no_such_table\" does not exist"
                                    (with-current-buffer table (buffer-string)))))
        (kill-buffer table)))))

;;; devtools-describe-table-test.el ends here
