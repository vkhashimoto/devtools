;;; devtools-sql-run-statement-test.el --- Tests for C-c C-s, the statement at point  -*- lexical-binding: t; -*-

;; C-c C-s runs only the statement at point, even in a --# ... --!
;; query, which C-c C-c runs whole.  Run with the other tests:
;; ./run-tests.sh (test/devtools-test.el is loaded first, for its
;; helpers).

;;; Code:

(require 'ert)
(require 'devtools)

(defvar devtools-sql-run-statement-test--calls nil
  "The calls of `devtools-sql-execute' recorded, newest first.")

(defconst devtools-sql-run-statement-test--text
  (concat "select 0;\n"                          ; 1
          "\n"                                   ; 2
          "--# Orders of a customer\n"           ; 3
          "--@ customer = 'acme'\n"              ; 4
          "--@@ ds = reporting\n"                ; 5
          "--@@ timeout = 2min\n"                ; 6
          "-- the first\n"                       ; 7
          "select :customer as first;\n"         ; 8
          "\n"                                   ; 9
          "select *\n"                           ; 10
          "  from orders\n"                      ; 11
          " where customer = :customer;\n"       ; 12
          "select $$a;b$$, 'c;d' as last\n"      ; 13
          "--!\n"                                ; 14
          "\n"                                   ; 15
          "select 1; select 2;\n")               ; 16
  "A query file: a statement, a --# ... --! query of three, two on a line.")

(defmacro devtools-sql-run-statement-test--with-file (text &rest body)
  "Run BODY in a query file of local/app holding TEXT, nothing sent.
local has a 30s timeout and a second datasource, reporting.
`devtools-sql-execute' records its calls in
`devtools-sql-run-statement-test--calls'."
  (declare (indent 1))
  `(let* ((devtools--current-profile nil)
          (devtools-default-profile nil)
          (devtools-profiles '((local :statement-timeout "30s"
                                      :postgres ((:name "app" :host "localhost" :database "app")
                                                 (:name "reporting" :host "localhost"
                                                  :database "app")))))
          (devtools-sql-query-files-use-session t)
          (devtools-sql-run-statement-test--calls nil)
          (file (make-temp-file "devtools-statement" nil ".sql" ,text))
          (buffer (find-file-noselect file)))
     (unwind-protect
         (with-current-buffer buffer
           (setq-local devtools-sql-connection (devtools-test--conn 'local "app")
                       devtools-sql-profile 'local)
           (cl-letf (((symbol-function 'devtools-sql-execute)
                      (lambda (&rest args) (push args devtools-sql-run-statement-test--calls))))
             ,@body))
       (with-current-buffer buffer (set-buffer-modified-p nil))
       (kill-buffer buffer)
       (delete-file file))))

(defun devtools-sql-run-statement-test--goto (anchor)
  "Put point at the start of the first occurrence of ANCHOR."
  (goto-char (point-min))
  (search-forward anchor)
  (goto-char (match-beginning 0)))

(defun devtools-sql-run-statement-test--call (command &optional prefix)
  "Run COMMAND interactively with PREFIX; return what it sent, or nil.
That is a plist: the :datasource, the :query, whether on the :session,
the :line of its location, its :text there and its :timeout."
  (let ((before devtools-sql-run-statement-test--calls)
        (current-prefix-arg prefix))
    (call-interactively command)
    (unless (eq before devtools-sql-run-statement-test--calls)
      (pcase-let ((`(,conn ,_ ,query ,_ ,session ,location ,_ ,_ ,timeout)
                   (car devtools-sql-run-statement-test--calls)))
        (list :datasource (plist-get conn :name) :query query :session session
              :line (plist-get location :line) :text (plist-get location :text)
              :timeout timeout)))))

(defun devtools-sql-run-statement-test--at (anchor &optional prefix)
  "Run the statement at ANCHOR with PREFIX; return what it sent, or nil."
  (devtools-sql-run-statement-test--goto anchor)
  (devtools-sql-run-statement-test--call #'devtools-sql-run-statement prefix))

;;; The key

(ert-deftest devtools-sql-run-statement-test-key ()
  (should (eq (keymap-lookup devtools-sql-query-mode-map "C-c C-s") #'devtools-sql-run-statement))
  (with-temp-buffer
    (sql-mode)
    (devtools-sql-query-mode 1)
    (should (eq (key-binding (kbd "C-c C-s")) #'devtools-sql-run-statement))))

;;; In a --# ... --! query

(ert-deftest devtools-sql-run-statement-test-middle ()
  ;; Only the statement, with the query's parameter, datasource and
  ;; timeout; at its own line.
  (devtools-sql-run-statement-test--with-file devtools-sql-run-statement-test--text
    (dolist (anchor '("select *" "from orders" "customer;"))
      (should (equal (devtools-sql-run-statement-test--at anchor)
                     '(:datasource "reporting"
                       :query "select *\n  from orders\n where customer = 'acme';"
                       :session t :line 10
                       :text "select *\n  from orders\n where customer = :customer;"
                       :timeout 120000))))
    ;; C-c C-c there runs the whole query.
    (devtools-sql-run-statement-test--goto "from orders")
    (let ((whole (devtools-sql-run-statement-test--call #'devtools-sql-run)))
      (should (string-prefix-p "--# Orders of a customer\n" (plist-get whole :query)))
      (should (string-suffix-p "as last\n--!" (plist-get whole :query)))
      (should (eql (plist-get whole :line) 3)))))

(ert-deftest devtools-sql-run-statement-test-first-and-last ()
  (devtools-sql-run-statement-test--with-file devtools-sql-run-statement-test--text
    ;; The first: the comment above it with it, not the query's lines.
    (dolist (anchor '("-- the first" "as first"))
      (should (equal (devtools-sql-run-statement-test--at anchor)
                     '(:datasource "reporting"
                       :query "-- the first\nselect 'acme' as first;"
                       :session t :line 7
                       :text "-- the first\nselect :customer as first;"
                       :timeout 120000))))
    ;; The last, without a ;, its ;s in literals not splitting it.
    (dolist (anchor '("select $$" "b$$" "d' as" "as last"))
      (should (equal (devtools-sql-run-statement-test--at anchor)
                     '(:datasource "reporting" :query "select $$a;b$$, 'c;d' as last"
                       :session t :line 13 :text nil :timeout 120000))))))

(ert-deftest devtools-sql-run-statement-test-literals ()
  ;; A ; in a string, a quoted name, a comment or a $$ body splits nothing.
  (devtools-sql-run-statement-test--with-file
      (concat "--# A function\n"
              "create function f() returns int as $$\n"
              "  select 1; select 2;\n"
              "$$ language sql;\n"
              "select 'a;b' as \"c;d\" -- e;f\n"
              "  , 1;\n"
              "--!\n")
    (should (equal (plist-get (devtools-sql-run-statement-test--at "select 1;") :query)
                   "create function f() returns int as $$\n  select 1; select 2;\n$$ language sql;"))
    (should (equal (plist-get (devtools-sql-run-statement-test--at ", 1") :query)
                   "select 'a;b' as \"c;d\" -- e;f\n  , 1;"))))

(ert-deftest devtools-sql-run-statement-test-bound-parameters ()
  ;; The query's own value wins over a bound one, as when it runs whole;
  ;; one it does not set comes from what is bound.
  (devtools-sql-run-statement-test--with-file
      (concat "--# Paid orders\n"
              "@set customer = 'acme'\n"
              "select 1;\n"
              "select :customer, :status;\n"
              "--!\n")
    (setq devtools-sql-parameters-bound '(("status" . "'paid'") ("customer" . "'globex'")))
    (should (equal (plist-get (devtools-sql-run-statement-test--at "select :customer") :query)
                   "select 'acme', 'paid';"))
    (setq devtools-sql-parameters-bound nil)
    (should-error (devtools-sql-run-statement-test--at "select :customer") :type 'user-error)
    (should (eql (length devtools-sql-run-statement-test--calls) 1))))

(ert-deftest devtools-sql-run-statement-test-without-end ()
  ;; A --# query without a --! line, to the blank line, is split too.
  (devtools-sql-run-statement-test--with-file
      "--# No end\n--@@ timeout = 1s\nselect 1;\nselect 2;\n\nselect 3;\n"
    (should (equal (devtools-sql-run-statement-test--at "select 2")
                   '(:datasource "app" :query "select 2;" :session t :line 4 :text nil
                     :timeout 1000)))
    (should (equal (plist-get (devtools-sql-run-statement-test--at "select 1") :query)
                   "select 1;"))))

(ert-deftest devtools-sql-run-statement-test-no-statement ()
  ;; On the query's own lines, a parameter line or a blank one, nothing
  ;; runs, and a parameter line binds nothing.
  (devtools-sql-run-statement-test--with-file
      (concat devtools-sql-run-statement-test--text
              "\n--# Only comments\n-- nothing\n--!\n")
    (dolist (line '(2 3 4 5 6 9 14 15 18 19 20))
      (goto-char (point-min))
      (forward-line (1- line))
      (should (string-prefix-p "No statement at point"
                               (cadr (should-error (call-interactively #'devtools-sql-run-statement)
                                                   :type 'user-error)))))
    (should-not devtools-sql-run-statement-test--calls)
    (should-not devtools-sql-parameters-bound)
    ;; A parameter line says what binds it.
    (devtools-sql-run-statement-test--goto "--@ customer")
    (should (string-match-p "C-c C-c on this parameter line binds it"
                            (cadr (should-error (call-interactively #'devtools-sql-run-statement)
                                                :type 'user-error)))))
  ;; Outside a query, a parameter line binds nothing either.
  (devtools-sql-run-statement-test--with-file "@set id = 1\nselect :id;\n"
    (should-error (call-interactively #'devtools-sql-run-statement) :type 'user-error)
    (should-not devtools-sql-parameters-bound)
    (should-not devtools-sql-run-statement-test--calls)))

;;; Outside --# queries

(ert-deftest devtools-sql-run-statement-test-outside ()
  ;; The statement C-c C-c runs, sent the same way.
  (devtools-sql-run-statement-test--with-file
      (concat devtools-sql-run-statement-test--text
              "\n--@@ timeout = 5s\n-- with a comment\nselect 3;\n")
    (dolist (anchor '("select 0" "select 1" "select 2" "-- with a comment" "select 3"))
      (devtools-sql-run-statement-test--goto anchor)
      (let ((run (devtools-sql-run-statement-test--call #'devtools-sql-run)))
        (should run)
        (should (equal (devtools-sql-run-statement-test--at anchor) run))))
    (should (equal (devtools-sql-run-statement-test--at "select 0")
                   '(:datasource "app" :query "select 0;" :session t :line 1 :text nil
                     :timeout 30000)))
    (should (equal (plist-get (devtools-sql-run-statement-test--at "select 2") :query) "select 2;"))
    (should (equal (devtools-sql-run-statement-test--at "select 3")
                   '(:datasource "app" :query "--@@ timeout = 5s\n-- with a comment\nselect 3;"
                     :session t :line 18 :text nil :timeout 5000)))))

;;; The pool, the region

(ert-deftest devtools-sql-run-statement-test-pool ()
  ;; C-u runs on the pool; with the pool as the default, on the session.
  (devtools-sql-run-statement-test--with-file devtools-sql-run-statement-test--text
    (should (plist-get (devtools-sql-run-statement-test--at "select 0") :session))
    (should-not (plist-get (devtools-sql-run-statement-test--at "select 0" '(4)) :session))
    (should-not (plist-get (devtools-sql-run-statement-test--at "from orders" '(4)) :session))
    (let ((devtools-sql-query-files-use-session nil))
      (should-not (plist-get (devtools-sql-run-statement-test--at "select 0") :session))
      (should (plist-get (devtools-sql-run-statement-test--at "select 0" '(4)) :session)))))

(ert-deftest devtools-sql-run-statement-test-region ()
  ;; An active region runs as with C-c C-c, unsplit.
  (devtools-sql-run-statement-test--with-file devtools-sql-run-statement-test--text
    (transient-mark-mode 1)
    (devtools-sql-run-statement-test--goto "select 1;")
    (set-mark (point))
    (end-of-line)
    (activate-mark)
    (let ((run (devtools-sql-run-statement-test--call #'devtools-sql-run-statement)))
      (should (equal (plist-get run :query) "select 1; select 2;"))
      ;; The run drops the region; selected again, C-c C-c runs the same.
      (should-not (region-active-p))
      (activate-mark)
      (should (equal (devtools-sql-run-statement-test--call #'devtools-sql-run) run)))
    ;; In a --# query: its parameter applies.
    (devtools-sql-run-statement-test--goto "select :customer")
    (set-mark (point))
    (forward-line 5)
    (activate-mark)
    (let ((run (devtools-sql-run-statement-test--call #'devtools-sql-run-statement '(4))))
      (should (equal (plist-get run :query)
                     "select 'acme' as first;\n\nselect *\n  from orders\n where customer = 'acme';"))
      (should-not (plist-get run :session))
      (should (equal (plist-get run :datasource) "reporting")))
    ;; A region of parameter lines binds them, as with C-c C-c.
    (let ((count (length devtools-sql-run-statement-test--calls)))
      (devtools-sql-run-statement-test--goto "--@ customer")
      (set-mark (point))
      (forward-line 1)
      (activate-mark)
      (should-not (devtools-sql-run-statement-test--call #'devtools-sql-run-statement))
      (should (equal devtools-sql-parameters-bound '(("customer" . "'acme'"))))
      (should (eql (length devtools-sql-run-statement-test--calls) count)))
    (deactivate-mark)))

(provide 'devtools-sql-run-statement-test)
;;; devtools-sql-run-statement-test.el ends here
