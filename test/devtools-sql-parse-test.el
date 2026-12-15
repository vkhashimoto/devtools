;;; devtools-sql-parse-test.el --- Tests for finding the tables and conditions of a query  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'devtools-sql-parse)

;;; Tables

(ert-deftest devtools-sql-parse-test-tables-of-joins ()
  ;; The schema stays, the aliases go, in the order they come.
  (should (equal (devtools-sql-parse-tables
                  "select * from public.orders o join customers c on c.id = o.customer_id")
                 '("public.orders" "customers")))
  (should (equal (devtools-sql-parse-tables
                  "select * from a left outer join b using (id) cross join c")
                 '("a" "b" "c")))
  ;; A list after FROM, LATERAL functions left out.
  (should (equal (devtools-sql-parse-tables
                  "select 1 from orders, customers as c, lateral generate_series(1, 3)")
                 '("orders" "customers"))))

(ert-deftest devtools-sql-parse-test-tables-of-writes ()
  (should (equal (devtools-sql-parse-tables "update orders set total = 0 where id = :id")
                 '("orders")))
  (should (equal (devtools-sql-parse-tables "insert into audit.log (a) select a from \"Weird Name\".t")
                 '("audit.log" "\"Weird Name\".t")))
  (should (equal (devtools-sql-parse-tables
                  "delete from orders using customers where orders.customer_id = customers.id")
                 '("orders" "customers")))
  (should (equal (devtools-sql-parse-tables
                  "merge into target t using source s on t.id = s.id when matched then update set v = s.v")
                 '("target" "source"))))

(ert-deftest devtools-sql-parse-test-tables-ctes-and-subqueries ()
  ;; A CTE is no table; the tables inside it and in subqueries are.
  (should (equal (devtools-sql-parse-tables
                  (concat "with recent as (select * from orders where created_at > now())\n"
                          "select * from recent r join (select id from customers) c on c.id = r.customer_id"))
                 '("orders" "customers")))
  (should (equal (devtools-sql-parse-tables "select * from t where a in (select b from u where c = 1)")
                 '("t" "u")))
  ;; Each table once.
  (should (equal (devtools-sql-parse-tables "select * from t join t t2 on t.id = t2.parent")
                 '("t"))))

(ert-deftest devtools-sql-parse-test-tables-not-fooled ()
  ;; FROM inside functions, strings and comments is no table.
  (should (equal (devtools-sql-parse-tables "select extract(year from created_at) from orders")
                 '("orders")))
  (should-not (devtools-sql-parse-tables "select 'from x' as a /* from y */ -- from z"))
  (should-not (devtools-sql-parse-tables "select 1"))
  (should-not (devtools-sql-parse-tables ""))
  ;; Never an error, even on broken SQL.
  (should-not (devtools-sql-parse-tables "select * from (unterminated"))
  (should (listp (devtools-sql-parse-tables "select $$ from x")))
  (should (listp (devtools-sql-parse-tables "select * from \"unterminated"))))

;;; Conditions

(ert-deftest devtools-sql-parse-test-conditions ()
  (should (equal (devtools-sql-parse-conditions
                  (concat "select * from orders o join customers c on c.id = o.customer_id\n"
                          "where o.total > 10 and c.name = 'a;b'\n"
                          "group by 1 having count(*) > 1 order by 1"))
                 '(("on" . "c.id = o.customer_id")
                   ("where" . "o.total > 10 and c.name = 'a;b'")
                   ("having" . "count(*) > 1"))))
  ;; A subquery's WHERE is part of the outer one.
  (should (equal (devtools-sql-parse-conditions "select * from t where a in (select b from u where c = 1)")
                 '(("where" . "a in (select b from u where c = 1)"))))
  (should (equal (devtools-sql-parse-conditions "update orders set total = 0 where id = :id")
                 '(("where" . "id = :id"))))
  ;; On one line, whatever the lines of the query.
  (should (equal (devtools-sql-parse-conditions "select 1 from t\nwhere a = 1\n  and b = 2\nlimit 3")
                 '(("where" . "a = 1 and b = 2")))))

(ert-deftest devtools-sql-parse-test-conditions-not-fooled ()
  ;; ON of DISTINCT ON and ON CONFLICT is no join condition.
  (should-not (devtools-sql-parse-conditions
               "select distinct on (a) a from t; insert into t values (1) on conflict (a) do nothing"))
  (should-not (devtools-sql-parse-conditions "select 1 -- where a = 1"))
  (should-not (devtools-sql-parse-conditions "select * from a join b using (id)"))
  ;; Broken SQL: what there is, no error.
  (should (equal (devtools-sql-parse-conditions "select * from t where (unterminated")
                 '(("where" . "(unterminated")))))

;;; devtools-sql-parse-test.el ends here
