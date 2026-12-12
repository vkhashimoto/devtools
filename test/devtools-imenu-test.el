;;; devtools-imenu-test.el --- Tests for going to a query or request of the file  -*- lexical-binding: t; -*-

;; Run with run-tests.sh.  Everything happens in temporary buffers;
;; nothing runs or is sent.

;;; Code:

(require 'ert)
(require 'devtools)

(defconst devtools-imenu-test--sql
  (concat "-- Invoices\n"                                  ; 1
          "\n"                                             ; 2
          "--# Unpaid invoices\n"                          ; 3
          "select * from invoices where not paid;\n"       ; 4
          "\n"                                             ; 5
          "select 1;\n"                                    ; 6
          "select 2;\n"                                    ; 7
          "\n"                                             ; 8
          "--@ customer = 'acme'\n"                        ; 9
          "@set since = date '2024-01-01'\n"               ; 10
          "\n"                                             ; 11
          "--# Monthly revenue\n"                          ; 12
          "with paid as (\n"                               ; 13
          "  select * from invoices where paid\n"          ; 14
          ")\n"                                            ; 15
          "\n"                                             ; 16
          "select sum(total) from paid;\n"                 ; 17
          "--!\n"                                          ; 18
          "select   right_after_the_end;\n"                ; 19
          "--# Twice\n"                                    ; 20
          "select 3;\n"                                    ; 21
          "\n"                                             ; 22
          "--# Twice\n"                                    ; 23
          "select 4;\n"                                    ; 24
          "--#\n"                                          ; 25
          "select empty_description;\n"                    ; 26
          "\n"                                             ; 27
          "-- A comment, then a parameter\n"               ; 28
          "@unset since\n"                                 ; 29
          "select " (make-string 70 ?x) ";\n")             ; 30
  "A query file: described queries, others, and lines that are no query.")

(defconst devtools-imenu-test--http
  (concat "# Orders API\n"                                 ; 1
          "@id = 42\n"                                     ; 2
          "\n"                                             ; 3
          "## Get an order\n"                              ; 4
          "GET /orders/{{id}}\n"                           ; 5
          "#!\n"                                           ; 6
          "\n"                                             ; 7
          "##\n"                                           ; 8
          "#@ customer = acme\n"                           ; 9
          "# Its URL alone: a GET\n"                       ; 10
          "https://example.test/health\n"                  ; 11
          "#!\n"                                           ; 12
          "##\n"                                           ; 13
          "POST /orders\n"                                 ; 14
          "Not a header\n"                                 ; 15
          "#!\n"                                           ; 16
          "##\n"                                           ; 17
          "# A comment and no request\n"                   ; 18
          "#!\n"                                           ; 19
          "## Get an order\n"                              ; 20
          "GET /orders/7\n"                                ; 21
          "#!\n"                                           ; 22
          "##\n"                                           ; 23
          "DELETE /orders/{{id}}\n")                       ; 24
  "A request file: described requests, others, and a block with no request.")

(defmacro devtools-imenu-test--with-query-buffer (text &rest body)
  "Run BODY in a query buffer holding TEXT."
  (declare (indent 1))
  `(with-temp-buffer
     (insert ,text)
     (delay-mode-hooks (sql-mode))
     (setq-local devtools-sql-connection '(:name "app")
                 devtools-sql-profile 'local)
     (let ((devtools-sql-query-mode-hook nil))
       (devtools-sql-query-mode 1))
     ,@body))

(defmacro devtools-imenu-test--with-request-buffer (text &rest body)
  "Run BODY in a request buffer holding TEXT."
  (declare (indent 1))
  `(with-temp-buffer
     (insert ,text)
     (delay-mode-hooks (devtools-http-mode))
     (setq-local devtools-http-api '(:name "api")
                 devtools-http-profile 'local)
     (let ((devtools-http-request-mode-hook nil))
       (devtools-http-request-mode 1))
     ,@body))

(defun devtools-imenu-test--index ()
  "Return this buffer's imenu index, as (LABEL LINE) in order."
  (mapcar (lambda (entry) (list (car entry) (line-number-at-pos (cdr entry))))
          (funcall imenu-create-index-function)))

;;; Query files

(ert-deftest devtools-imenu-test-sql-index ()
  (devtools-imenu-test--with-query-buffer devtools-imenu-test--sql
    (should (eq imenu-create-index-function #'devtools-sql-imenu-create-index))
    ;; Described queries at their --# line, others by their first SQL
    ;; line, at their start, each statement of a paragraph its own;
    ;; parameter and comment lines alone are none.
    (should (equal (devtools-imenu-test--index)
                   `(("Unpaid invoices" 3)
                     ("select 1;" 6)
                     ("select 2;" 7)
                     ("Monthly revenue" 12)
                     ("select right_after_the_end;" 19)
                     ("Twice (line 20)" 20)
                     ("Twice (line 23)" 23)
                     ("select empty_description;" 25)
                     (,(truncate-string-to-width (concat "select " (make-string 70 ?x) ";") 60 nil nil t) 28))))))

(ert-deftest devtools-imenu-test-sql-index-markers ()
  (devtools-imenu-test--with-query-buffer "--# One\nselect 1;\n"
    (let ((imenu-use-markers t))
      (should (markerp (cdar (devtools-sql-imenu-create-index)))))
    (let ((imenu-use-markers nil))
      (should (equal (devtools-sql-imenu-create-index) '(("One" . 1)))))))

(ert-deftest devtools-imenu-test-sql-index-empty ()
  (devtools-imenu-test--with-query-buffer ""
    (should-not (devtools-sql-imenu-create-index)))
  (devtools-imenu-test--with-query-buffer "-- Only a comment\n\n--@ x = 1\n"
    (should-not (devtools-sql-imenu-create-index))))

(ert-deftest devtools-imenu-test-sql-rescan ()
  ;; imenu goes to a query by its label, and finds one just written.
  (devtools-imenu-test--with-query-buffer devtools-imenu-test--sql
    (imenu "Monthly revenue")
    (should (= (line-number-at-pos) 12))
    (goto-char (point-max))
    (insert "\n--# Written just now\nselect now();\n")
    (imenu "Written just now")
    (should (= (line-number-at-pos) 32))
    (should (looking-at "--# Written just now"))))

(ert-deftest devtools-imenu-test-sql-mode-restores ()
  (with-temp-buffer
    (delay-mode-hooks (sql-mode))
    (let ((devtools-sql-query-mode-hook nil))
      (devtools-sql-query-mode 1)
      (should (eq imenu-create-index-function #'devtools-sql-imenu-create-index))
      (should imenu-auto-rescan)
      ;; Turning it on again keeps what was there before it.
      (devtools-sql-query-mode 1)
      (devtools-sql-query-mode -1))
    (should-not (local-variable-p 'imenu-create-index-function))
    (should-not (local-variable-p 'imenu-auto-rescan))
    (should (eq imenu-create-index-function #'imenu-default-create-index-function))))

;;; Request files

(ert-deftest devtools-imenu-test-http-index ()
  (devtools-imenu-test--with-request-buffer devtools-imenu-test--http
    (should (eq imenu-create-index-function #'devtools-http-imenu-create-index))
    ;; Described requests, others by METHOD URL (or their request line
    ;; as written, when the block can't be read), all at their ## line.
    (should (equal (devtools-imenu-test--index)
                   '(("Get an order (line 4)" 4)
                     ("GET https://example.test/health" 8)
                     ("POST /orders" 13)
                     ("Get an order (line 20)" 20)
                     ("DELETE /orders/{{id}}" 23))))))

(ert-deftest devtools-imenu-test-http-mode ()
  ;; devtools-http-mode has the index by itself; the request mode keeps it.
  (with-temp-buffer
    (insert "## Get an order\nGET /orders/1\n#!\n")
    (delay-mode-hooks (devtools-http-mode))
    (should (eq imenu-create-index-function #'devtools-http-imenu-create-index))
    (let ((devtools-http-request-mode-hook nil))
      (devtools-http-request-mode 1)
      (devtools-http-request-mode -1))
    (should (eq imenu-create-index-function #'devtools-http-imenu-create-index))
    (should imenu-auto-rescan)
    (imenu "Get an order")
    (should (bobp))))

;;; The command

(ert-deftest devtools-imenu-test-keys ()
  (should (eq (keymap-lookup devtools-sql-query-mode-map "C-S-o") #'devtools-imenu))
  (should (eq (keymap-lookup devtools-http-request-mode-map "C-S-o") #'devtools-imenu)))

(ert-deftest devtools-imenu-test-command ()
  (let (called)
    ;; With consult: consult-imenu.
    (cl-letf (((symbol-function 'consult-imenu) (lambda () (interactive) (push 'consult called)))
              ((symbol-function 'imenu) (lambda (_) (interactive (list nil)) (push 'imenu called))))
      (devtools-imenu))
    (should (equal called '(consult)))
    ;; Without: imenu.
    (setq called nil)
    (cl-letf (((symbol-function 'consult-imenu) nil)
              ((symbol-function 'imenu) (lambda (_) (interactive (list nil)) (push 'imenu called))))
      (devtools-imenu))
    (should (equal called '(imenu)))))

;;; devtools-imenu-test.el ends here
