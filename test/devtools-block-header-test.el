;;; devtools-block-header-test.el --- Tests for the parameters of the block at point in the header line  -*- lexical-binding: t; -*-

;; Run with the other tests: ./run-tests.sh (test/devtools-test.el and
;; test/devtools-http-test.el are loaded first, for their helpers;
;; test/devtools-parameters-test.el for its query buffer).

;;; Code:

(require 'ert)
(require 'devtools)

(defconst devtools-block-header-test--sql
  (concat "@set customer = 'acme'\n"
          "@set since = date '2024-01-01'\n"
          "\n"
          "select * from invoices where customer = :customer;\n"
          "\n"
          "--# Globex's invoices\n"
          "@set customer = 'nobody'\n"
          "--@ customer = 'globex'\n"
          "--@ limit = 10\n"
          "--@@ timeout = 5s\n"
          "select * from invoices where customer = :customer limit :limit;\n"
          "--!\n"
          "\n"
          "--# Without parameter lines\n"
          "select * from invoices where customer = :customer;\n"
          "--!\n")
  "A query file: lines outside blocks, a block with parameter lines, one without.")

(defmacro devtools-block-header-test--in-sql (&rest body)
  "Run BODY in a query buffer of local/app holding the test file.
customer and since are bound."
  (declare (indent 0))
  `(devtools-parameters-test--in-query-buffer devtools-block-header-test--sql
     (setq devtools-sql-parameters-bound '(("since" . "date '2024-01-01'") ("customer" . "'acme'")))
     ,@body))

(defun devtools-block-header-test--goto (text)
  "Put point at the start of the line holding TEXT."
  (goto-char (point-min))
  (search-forward text)
  (forward-line 0))

(defun devtools-block-header-test--face-of (text line)
  "Return the face of TEXT in LINE, a header line."
  (get-text-property (string-search text line) 'face line))

;;; Query files

(ert-deftest devtools-block-header-test-sql-outside-blocks ()
  (devtools-block-header-test--in-sql
    (devtools-block-header-test--goto "select * from invoices where customer = :customer;")
    ;; As before: the bound ones, oldest first, in one face.
    (should (equal-including-properties
             (devtools-sql-parameters-header)
             (propertize "  customer='acme' since=date '2024-01-01'" 'face 'font-lock-constant-face)))
    (should (string-suffix-p "  customer='acme' since=date '2024-01-01'" (devtools-sql--header-line)))
    ;; Nothing bound, nothing shown.
    (setq devtools-sql-parameters-bound nil)
    (should-not (devtools-sql-parameters-header))))

(ert-deftest devtools-block-header-test-sql-in-block ()
  (devtools-block-header-test--in-sql
    (dolist (line '("--# Globex" "--@ limit" "select * from invoices where customer = :customer limit" "--!"))
      (devtools-block-header-test--goto line)
      (let ((header (devtools-sql--header-line)))
        ;; The block's values, the latest line of a name winning, after
        ;; block:; the bound customer it overrides is left out, since stays.
        (should (string-suffix-p "  since=date '2024-01-01'  block: customer='globex' limit=10" header))
        (should-not (string-match-p "acme\\|nobody" header))
        (should (eq (devtools-block-header-test--face-of "since=" header) 'font-lock-constant-face))
        (should (eq (devtools-block-header-test--face-of "block:" header) 'shadow))
        (should (eq (devtools-block-header-test--face-of "customer='globex'" header)
                    'devtools-parameters-block))
        (should (eq (devtools-block-header-test--face-of "limit=10" header) 'devtools-parameters-block))
        ;; A setting is not a parameter.
        (should-not (string-match-p "timeout" header))))
    ;; Nothing is bound by it.
    (should (equal devtools-sql-parameters-bound
                   '(("since" . "date '2024-01-01'") ("customer" . "'acme'"))))
    ;; Nothing bound: only the block's.
    (setq devtools-sql-parameters-bound nil)
    (devtools-block-header-test--goto "--@ limit")
    (should (equal (substring-no-properties (devtools-sql-parameters-header))
                   "  block: customer='globex' limit=10"))))

(ert-deftest devtools-block-header-test-sql-block-without-parameters ()
  (devtools-block-header-test--in-sql
    (devtools-block-header-test--goto "--# Without")
    (should (equal-including-properties
             (devtools-sql-parameters-header)
             (propertize "  customer='acme' since=date '2024-01-01'" 'face 'font-lock-constant-face)))))

(ert-deftest devtools-block-header-test-sql-values-as-written ()
  ;; Calls are shown, not made.
  (devtools-parameters-test--in-query-buffer
      "--# Last\n--@ id = {{(result last 0 \"id\")}}\nselect :id;\n--!\n"
    (cl-letf (((symbol-function 'devtools-calls-evaluate)
               (lambda (&rest _) (error "A call was made"))))
      (forward-line 1)
      (should (equal (substring-no-properties (devtools-sql-parameters-header))
                     "  block: id={{(result last 0 \"id\")}}")))))

(ert-deftest devtools-block-header-test-sql-cache ()
  (devtools-block-header-test--in-sql
    (let ((scans 0))
      (advice-add 'devtools-sql--scan :before (lambda (&rest _) (cl-incf scans))
                  '((name . devtools-block-header-test)))
      (unwind-protect
          (progn
            (devtools-block-header-test--goto "--@ limit")
            (devtools-sql-parameters-header)
            (should (= scans 1))
            ;; Elsewhere in the same block, or again: not read again.
            (devtools-block-header-test--goto "select * from invoices where customer = :customer limit")
            (devtools-sql-parameters-header)
            (devtools-sql-parameters-header)
            (should (= scans 1))
            ;; An edit in the block: read again, and shown.
            (devtools-block-header-test--goto "--@ limit")
            (search-forward "10")
            (insert "0")
            (should (string-suffix-p "block: customer='globex' limit=100"
                                     (devtools-sql-parameters-header)))
            (should (= scans 2))
            ;; A new parameter line too.
            (forward-line 1)
            (insert "--@ since = now()\n")
            (should (equal (substring-no-properties (devtools-sql-parameters-header))
                           "  block: customer='globex' limit=100 since=now()")))
        (advice-remove 'devtools-sql--scan 'devtools-block-header-test)))))

(ert-deftest devtools-block-header-test-sql-redraw ()
  (devtools-block-header-test--in-sql
    (let ((devtools-sql-query-mode-hook nil))
      (devtools-sql-query-mode 1))
    (should (memq #'devtools-sql--block-parameters-update post-command-hook))
    (let ((redraws 0))
      (cl-letf (((symbol-function 'force-mode-line-update) (lambda (&rest _) (cl-incf redraws))))
        (devtools-block-header-test--goto "select * from invoices where customer = :customer;")
        (devtools-sql--block-parameters-update)
        (should (= redraws 0))
        ;; Into the block: redrawn once, not again while in it.
        (devtools-block-header-test--goto "--@ limit")
        (devtools-sql--block-parameters-update)
        (should (= redraws 1))
        (forward-line 1)
        (devtools-sql--block-parameters-update)
        (should (= redraws 1))
        ;; An edit changing its values redraws.
        (devtools-block-header-test--goto "--@ limit")
        (search-forward "10")
        (insert "0")
        (devtools-sql--block-parameters-update)
        (should (= redraws 2))
        ;; Out of it, and into the block without parameter lines.
        (devtools-block-header-test--goto "--# Without")
        (devtools-sql--block-parameters-update)
        (should (= redraws 3))))
    (devtools-sql-query-mode -1)
    (should-not (memq #'devtools-sql--block-parameters-update post-command-hook))))

;;; Request files

(defconst devtools-block-header-test--http
  (concat "@customer = acme\n"
          "@id = 42\n"
          "\n"
          "## Globex's order\n"
          "# a comment\n"
          "#@ customer = nobody\n"
          "@customer = globex\n"
          "#@@ timeout = 5s\n"
          "#@ page = 2\n"
          "GET /orders/{{id}}?customer={{customer}}&page={{page}}\n"
          "\n"
          "@notaparameter = 1\n"
          "#!\n"
          "\n"
          "## Without parameter lines\n"
          "GET /orders/{{id}}\n"
          "#!\n"
          "\n"
          "## Without its end\n"
          "#@ customer = initech\n"
          "GET /orders\n")
  "A request file: lines outside blocks, blocks with and without parameter lines.")

(defmacro devtools-block-header-test--in-http (&rest body)
  "Run BODY in a request file of local/api holding the test file.
customer and id are bound."
  (declare (indent 0))
  `(devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
     (devtools-http-test--with-file devtools-block-header-test--http
       (setq devtools-http-parameters-bound '(("id" . "42") ("customer" . "acme")))
       ,@body)))

(ert-deftest devtools-block-header-test-http-outside-blocks ()
  (devtools-block-header-test--in-http
    (devtools-block-header-test--goto "@id")
    (let ((header (devtools-http--header-line)))
      (should (string-suffix-p "  customer=acme id=42" header))
      (should (eq (devtools-block-header-test--face-of "customer=acme" header) 'font-lock-constant-face))
      (should-not (string-match-p "block:" header)))
    (setq devtools-http-parameters-bound nil)
    (should (string-suffix-p "http://api.test" (devtools-http--header-line)))))

(ert-deftest devtools-block-header-test-http-in-block ()
  (devtools-block-header-test--in-http
    (dolist (line '("## Globex" "# a comment" "GET /orders/{{id}}?" "@notaparameter" "#!"))
      (devtools-block-header-test--goto line)
      (let ((header (devtools-http--header-line)))
        ;; The block's, the latest line winning; a setting and a line
        ;; after the request line are not parameters.
        (should (string-suffix-p "  id=42  block: customer=globex page=2" header))
        (should-not (string-match-p "acme\\|nobody\\|timeout\\|notaparameter" header))
        (should (eq (devtools-block-header-test--face-of "customer=globex" header)
                    'devtools-parameters-block))))
    (should (equal devtools-http-parameters-bound '(("id" . "42") ("customer" . "acme"))))
    ;; What it shows is what is sent.
    (devtools-block-header-test--goto "## Globex")
    (should (string-suffix-p "/orders/42?customer=globex&page=2"
                             (plist-get (devtools-http-test--resolve) :url)))))

(ert-deftest devtools-block-header-test-http-block-without-parameters ()
  (devtools-block-header-test--in-http
    (devtools-block-header-test--goto "GET /orders/{{id}}\n")
    (should (string-suffix-p "  customer=acme id=42" (devtools-http--header-line)))
    ;; A ## without its #! is not sent: its lines apply to nothing.
    (devtools-block-header-test--goto "#@ customer = initech")
    (should (string-suffix-p "  customer=acme id=42" (devtools-http--header-line)))))

(ert-deftest devtools-block-header-test-http-cache ()
  (devtools-block-header-test--in-http
    (should (memq #'devtools-sql--block-parameters-update post-command-hook))
    (let ((redraws 0))
      (cl-letf (((symbol-function 'force-mode-line-update) (lambda (&rest _) (cl-incf redraws))))
        (devtools-block-header-test--goto "#@ page")
        (devtools-sql--block-parameters-update)
        (should (= redraws 1))
        ;; An edit in the block is shown.
        (search-forward "2")
        (insert "0")
        (should (string-suffix-p "block: customer=globex page=20" (devtools-http--header-line)))
        (devtools-sql--block-parameters-update)
        (should (= redraws 2))
        ;; Out of the block: back to the bound ones.
        (goto-char (point-min))
        (devtools-sql--block-parameters-update)
        (should (= redraws 3))
        (should (string-suffix-p "  customer=acme id=42" (devtools-http--header-line)))))))

(provide 'devtools-block-header-test)
;;; devtools-block-header-test.el ends here
