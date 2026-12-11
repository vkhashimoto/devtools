;;; devtools-section-motion-test.el --- Tests for M-n and M-p in query and request files  -*- lexical-binding: t; -*-

;; Run with the other tests: ./run-tests.sh (test/devtools-test.el is
;; loaded first, for its helpers).

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'devtools)

(defconst devtools-section-motion-test--sql
  (concat "-- Reports\n"                       ; 1  comments only: skipped
          "\n"                                 ; 2
          "@set customer = 'acme'\n"           ; 3  parameters: a stop
          "\n"                                 ; 4
          "select 1;\n"                        ; 5
          "\n"                                 ; 6
          "--# Monthly\n"                      ; 7
          "with paid as (\n"                   ; 8
          "  select 1\n"                       ; 9
          ")\n"                                ; 10
          "\n"                                 ; 11
          "select * from paid;\n"              ; 12
          "--!\n"                              ; 13
          "select 2;\n"                        ; 14 after a --!: a query of its own
          "\n"                                 ; 15
          "-- just a note\n"                   ; 16 comments only: skipped
          "\n"                                 ; 17
          "--@ id = 3\n"                       ; 18 a parameter line: a stop
          "\n"                                 ; 19
          "--@@ timeout = 2min\n"              ; 20 a setting only: skipped
          "\n"                                 ; 21
          "  select 3;\n")                     ; 22 indented
  "A query file: queries, parameter lines, comments and settings.")

(defconst devtools-section-motion-test--http
  (concat "# Orders API\n"                     ; 1
          "@id = 42\n"                         ; 2
          "#@@ base-url = https://localhost\n" ; 3
          "\n"                                 ; 4
          "## Get an order\n"                  ; 5
          "GET /orders/{{id}}\n"               ; 6
          "#!\n"                               ; 7
          "\n"                                 ; 8
          "#@@ insecure = yes\n"               ; 9
          "\n"                                 ; 10
          "## Create\n"                        ; 11
          "POST /orders\n"                     ; 12
          "\n"                                 ; 13
          "{}\n"                               ; 14
          "#!\n"                               ; 15
          "\n"                                 ; 16
          "  ## Broken\n"                      ; 17 without its #!
          "GET /y\n"                           ; 18
          "\n"                                 ; 19
          "## Last\n"                          ; 20
          "GET /z\n"                           ; 21
          "#!\n"                               ; 22
          "@unset id\n")                       ; 23
  "A request file: blocks, one without its #!, and lines outside blocks.")

(defmacro devtools-section-motion-test--in-sql (text &rest body)
  "Run BODY in a query file holding TEXT, point at its start."
  (declare (indent 1))
  `(with-temp-buffer
     (insert ,text)
     (delay-mode-hooks (sql-mode))
     (let ((devtools-sql-query-mode-hook nil))
       (devtools-sql-query-mode 1))
     (goto-char (point-min))
     ,@body))

(defmacro devtools-section-motion-test--in-http (text &rest body)
  "Run BODY in a request file holding TEXT, point at its start."
  (declare (indent 1))
  `(with-temp-buffer
     (insert ,text)
     (delay-mode-hooks (devtools-http-mode))
     (let ((devtools-http-request-mode-hook nil))
       (devtools-http-request-mode 1))
     (goto-char (point-min))
     ,@body))

(defun devtools-section-motion-test--goto (line &optional column)
  "Go to LINE, at COLUMN."
  (goto-char (point-min))
  (forward-line (1- line))
  (move-to-column (or column 0)))

(defun devtools-section-motion-test--at ()
  "Return the line and column of point."
  (list (line-number-at-pos) (current-column)))

(defun devtools-section-motion-test--walk (key)
  "Press KEY until it fails; return the lines and columns it went to.
The last element is the message it failed with; point must not have moved."
  (let ((command (key-binding (kbd key)))
        stops)
    (catch 'done
      (while t
        (let ((before (point)))
          (condition-case err
              (progn (call-interactively command)
                     (push (devtools-section-motion-test--at) stops))
            (user-error
             (should (= (point) before))
             (push (cadr err) stops)
             (throw 'done nil))))))
    (nreverse stops)))

(ert-deftest devtools-section-motion-test-sql-keys ()
  (devtools-section-motion-test--in-sql ""
    (should (eq (key-binding (kbd "M-n")) #'devtools-sql-next-query))
    (should (eq (key-binding (kbd "M-p")) #'devtools-sql-previous-query))))

(ert-deftest devtools-section-motion-test-sql-walk ()
  (devtools-section-motion-test--in-sql devtools-section-motion-test--sql
    ;; Every query that does something when run, at its first line (the
    ;; --# one), at its first non-blank character; comment-only and
    ;; setting-only paragraphs are skipped.
    (should (equal (devtools-section-motion-test--walk "M-n")
                   '((3 0) (5 0) (7 0) (14 0) (18 0) (22 2) "No next query")))
    (goto-char (point-max))
    (should (equal (devtools-section-motion-test--walk "M-p")
                   '((22 2) (18 0) (14 0) (7 0) (5 0) (3 0) "No previous query")))
    ;; Moving pushes no mark.
    (should-not (mark t))
    (should-not mark-ring)))

(ert-deftest devtools-section-motion-test-sql-inside ()
  (devtools-section-motion-test--in-sql devtools-section-motion-test--sql
    ;; Inside a --# ... --! query, blank lines included: M-p goes to its
    ;; start, M-n to the next query.
    (dolist (line '(8 9 11 12 13))
      (devtools-section-motion-test--goto line)
      (devtools-sql-previous-query)
      (should (equal (devtools-section-motion-test--at) '(7 0)))
      (devtools-section-motion-test--goto line)
      (devtools-sql-next-query)
      (should (equal (devtools-section-motion-test--at) '(14 0))))
    ;; Past the start of a one-line query: to its start.
    (devtools-section-motion-test--goto 5 3)
    (devtools-sql-previous-query)
    (should (equal (devtools-section-motion-test--at) '(5 0)))
    ;; At its start, or before it in its indentation: to the one above.
    (devtools-sql-previous-query)
    (should (equal (devtools-section-motion-test--at) '(3 0)))
    (devtools-section-motion-test--goto 22 1)
    (devtools-sql-previous-query)
    (should (equal (devtools-section-motion-test--at) '(18 0)))
    ;; Between queries.
    (devtools-section-motion-test--goto 4)
    (devtools-sql-next-query)
    (should (equal (devtools-section-motion-test--at) '(5 0)))
    (devtools-section-motion-test--goto 4)
    (devtools-sql-previous-query)
    (should (equal (devtools-section-motion-test--at) '(3 0)))
    ;; In a comment-only paragraph, as between queries.
    (devtools-section-motion-test--goto 16 4)
    (devtools-sql-previous-query)
    (should (equal (devtools-section-motion-test--at) '(14 0)))
    (devtools-section-motion-test--goto 16 4)
    (devtools-sql-next-query)
    (should (equal (devtools-section-motion-test--at) '(18 0)))))

(ert-deftest devtools-section-motion-test-sql-count ()
  (devtools-section-motion-test--in-sql devtools-section-motion-test--sql
    (let ((current-prefix-arg 3))
      (call-interactively #'devtools-sql-next-query))
    (should (equal (devtools-section-motion-test--at) '(7 0)))
    ;; Negative: the other way.
    (devtools-sql-next-query -2)
    (should (equal (devtools-section-motion-test--at) '(3 0)))
    (devtools-sql-previous-query -4)
    (should (equal (devtools-section-motion-test--at) '(18 0)))
    (devtools-sql-next-query 0)
    (should (equal (devtools-section-motion-test--at) '(18 0)))
    ;; Fewer queries than the count: point stays.
    (should (equal (should-error (devtools-sql-next-query 2) :type 'user-error)
                   '(user-error "No next query")))
    (should (equal (devtools-section-motion-test--at) '(18 0)))
    (should (equal (should-error (devtools-sql-previous-query 6) :type 'user-error)
                   '(user-error "No previous query")))
    (should (equal (devtools-section-motion-test--at) '(18 0)))))

(ert-deftest devtools-section-motion-test-sql-follows-query-bounds ()
  ;; Moving goes by what `devtools-sql--query-bounds-at' returns: with
  ;; statements split at semicolons, from one statement to the next.
  (cl-letf (((symbol-function 'devtools-sql--query-bounds-at)
             (lambda (pos)
               (save-excursion
                 (goto-char pos)
                 (let ((start (if (search-backward ";" nil t) (1+ (point)) (point-min))))
                   (goto-char pos)
                   (list start (if (search-forward ";" nil t) (point) (point-max))))))))
    (devtools-section-motion-test--in-sql "select 1; select 2;\nselect 3;\n"
      (should (equal (devtools-section-motion-test--walk "M-n")
                     '((1 10) (2 0) "No next query")))
      (should (equal (devtools-section-motion-test--walk "M-p")
                     '((1 10) (1 0) "No previous query"))))))

(ert-deftest devtools-section-motion-test-sql-empty ()
  (devtools-section-motion-test--in-sql "\n-- only a comment\n\n"
    (should (equal (devtools-section-motion-test--walk "M-n") '("No next query")))
    (goto-char (point-max))
    (should (equal (devtools-section-motion-test--walk "M-p") '("No previous query")))))

(ert-deftest devtools-section-motion-test-http-keys ()
  (devtools-section-motion-test--in-http ""
    (should (eq (key-binding (kbd "M-n")) #'devtools-http-next-request))
    (should (eq (key-binding (kbd "M-p")) #'devtools-http-previous-request))))

(ert-deftest devtools-section-motion-test-http-walk ()
  (devtools-section-motion-test--in-http devtools-section-motion-test--http
    ;; Every ## line, a block without its #! too; the lines outside
    ;; blocks are skipped.
    (should (equal (devtools-section-motion-test--walk "M-n")
                   '((5 0) (11 0) (17 2) (20 0) "No next request")))
    (goto-char (point-max))
    (should (equal (devtools-section-motion-test--walk "M-p")
                   '((20 0) (17 2) (11 0) (5 0) "No previous request")))
    (should-not (mark t))))

(ert-deftest devtools-section-motion-test-http-inside ()
  (devtools-section-motion-test--in-http devtools-section-motion-test--http
    ;; In a block, its body after a blank line included.
    (dolist (line '(12 13 14 15))
      (devtools-section-motion-test--goto line)
      (devtools-http-previous-request)
      (should (equal (devtools-section-motion-test--at) '(11 0)))
      (devtools-section-motion-test--goto line)
      (devtools-http-next-request)
      (should (equal (devtools-section-motion-test--at) '(17 2))))
    ;; In a block without its #!.
    (devtools-section-motion-test--goto 18)
    (devtools-http-previous-request)
    (should (equal (devtools-section-motion-test--at) '(17 2)))
    (devtools-http-next-request)
    (should (equal (devtools-section-motion-test--at) '(20 0)))
    ;; Outside blocks.
    (devtools-section-motion-test--goto 9)
    (devtools-http-previous-request)
    (should (equal (devtools-section-motion-test--at) '(5 0)))
    (devtools-section-motion-test--goto 9)
    (devtools-http-next-request)
    (should (equal (devtools-section-motion-test--at) '(11 0)))
    ;; With a count.
    (devtools-section-motion-test--goto 1)
    (devtools-http-next-request 3)
    (should (equal (devtools-section-motion-test--at) '(17 2)))
    (devtools-http-previous-request 2)
    (should (equal (devtools-section-motion-test--at) '(5 0)))
    (should (equal (should-error (devtools-http-previous-request) :type 'user-error)
                   '(user-error "No previous request")))
    (should (equal (devtools-section-motion-test--at) '(5 0)))))

(ert-deftest devtools-section-motion-test-http-no-blocks ()
  (devtools-section-motion-test--in-http "# Notes\n@id = 1\n#@@ timeout = 5s\n"
    (should (equal (devtools-section-motion-test--walk "M-n") '("No next request")))
    (goto-char (point-max))
    (should (equal (devtools-section-motion-test--walk "M-p") '("No previous request")))))

;;; devtools-section-motion-test.el ends here
