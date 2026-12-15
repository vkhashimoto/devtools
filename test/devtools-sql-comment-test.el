;;; devtools-sql-comment-test.el --- Tests for C-c C-S-c, commenting out the query at point  -*- lexical-binding: t; -*-

;; Run with the other tests: ./run-tests.sh (test/devtools-test.el is
;; loaded first, for its helpers).

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'devtools)

(defmacro devtools-sql-comment-test--in (text &rest body)
  "Run BODY in a temporary query buffer holding TEXT.
Point is where TEXT has a `|', which is left out, else at its start.
The buffer is linked to local/app, without its file; undo is on."
  (declare (indent 1))
  `(let ((devtools-profiles '((local :postgres ((:name "app"))))))
     (with-temp-buffer
       (sql-mode)
       (devtools-sql-query-mode 1)
       (setq-local devtools-sql-connection '(:name "app")
                   devtools-sql-profile 'local)
       (transient-mark-mode 1)
       (buffer-enable-undo)
       (insert ,text)
       (goto-char (point-min))
       (when (search-forward "|" nil t)
         (delete-char -1))
       ,@body)))

(defun devtools-sql-comment-test--toggle ()
  "Run C-c C-S-c and return the buffer's text."
  (call-interactively (key-binding (kbd "C-c C-S-c")))
  (buffer-string))

(defun devtools-sql-comment-test--round-trip (text commented &optional looking-at)
  "Check that C-c C-S-c at TEXT's `|' gives COMMENTED, then TEXT again.
The second time from the same text as the first, point having moved to
the next line.  LOOKING-AT, if given, is the text point is before after
each, at the start of the next line's text."
  (devtools-sql-comment-test--in text
    (let ((original (buffer-string))
          (at (copy-marker (point) t)))
      (should (equal (devtools-sql-comment-test--toggle) commented))
      (when looking-at
        (should (looking-at (regexp-quote looking-at))))
      (goto-char at)
      (should (equal (devtools-sql-comment-test--toggle) original))
      (when looking-at
        (should (looking-at (regexp-quote looking-at)))))))

;;; Statements

(ert-deftest devtools-sql-comment-test-key ()
  (should (eq (lookup-key devtools-sql-query-mode-map (kbd "C-c C-S-c"))
              #'devtools-sql-comment-statement)))

(ert-deftest devtools-sql-comment-test-statements ()
  ;; Among statements split at their ;, only the one at point; point
  ;; goes to the next line.
  (devtools-sql-comment-test--round-trip
   "select 1;\nsel|ect 2;\nselect 3;\n"
   "select 1;\n-- select 2;\nselect 3;\n"
   "select 3;")
  ;; At the start of its line too, and on its own ; or after it.
  (devtools-sql-comment-test--round-trip
   "select 1;\n|select 2;\nselect 3;\n" "select 1;\n-- select 2;\nselect 3;\n" "select 3;")
  (devtools-sql-comment-test--round-trip
   "select 1;\nselect 2;|  -- the second\nselect 3;\n"
   "select 1;\n-- select 2;  -- the second\nselect 3;\n")
  ;; The first and the last, the last without its ;.
  (devtools-sql-comment-test--round-trip
   "sel|ect 1;\nselect 2;\n" "-- select 1;\nselect 2;\n")
  (devtools-sql-comment-test--round-trip
   "select 1;\nselect| 2\n" "select 1;\n-- select 2\n")
  ;; Several lines, indented: -- at the least indented one's column.
  (devtools-sql-comment-test--round-trip
   "select 0;\n  select *\n    fr|om t\n   where x = 1;\nselect 9;\n"
   "select 0;\n  -- select *\n  --   from t\n  --  where x = 1;\nselect 9;\n"
   "select 9;"))

(ert-deftest devtools-sql-comment-test-next-line ()
  ;; Point goes to the line after the last one changed, at its
  ;; indentation, so that pressing again goes down statement by statement.
  (devtools-sql-comment-test--in "sel|ect 1;\n  select 2;\nselect 3;\n"
    (should (equal (devtools-sql-comment-test--toggle) "-- select 1;\n  select 2;\nselect 3;\n"))
    (should (looking-at "select 2;"))
    (should (equal (devtools-sql-comment-test--toggle) "-- select 1;\n  -- select 2;\nselect 3;\n"))
    (should (looking-at "select 3;"))
    ;; The last line, with or without a newline after it: point stays.
    (forward-char 3)
    (should (equal (devtools-sql-comment-test--toggle) "-- select 1;\n  -- select 2;\n-- select 3;\n"))
    (should (looking-at "ect 3;"))
    (should (equal (devtools-sql-comment-test--toggle) "-- select 1;\n  -- select 2;\nselect 3;\n"))
    (should (looking-at "ect 3;")))
  (devtools-sql-comment-test--in "select 1;\nsel|ect 2;"
    (should (equal (devtools-sql-comment-test--toggle) "select 1;\n-- select 2;"))
    (should (looking-at "ect 2;")))
  ;; In a --# query, to the --! line after its last statement.
  (devtools-sql-comment-test--in "--# Q\nselect 1;\nsel|ect 2;\n--!\nselect 3;\n"
    (devtools-sql-comment-test--toggle)
    (should (looking-at "--!"))))

(ert-deftest devtools-sql-comment-test-paragraph ()
  ;; A statement alone in its paragraph: the blank lines bound it.
  (devtools-sql-comment-test--round-trip
   "select 1;\n\nselect *\nfrom| t\nwhere x = 1\n\nselect 3;\n"
   "select 1;\n\n-- select *\n-- from t\n-- where x = 1\n\nselect 3;\n")
  ;; With a comment line inside it, which gets one -- more.
  (devtools-sql-comment-test--round-trip
   "select *\n-- the filter\nwhere| x = 1;\n"
   "-- select *\n-- -- the filter\n-- where x = 1;\n"))

(ert-deftest devtools-sql-comment-test-description ()
  ;; The comment lines right above a statement describe it: they are
  ;; commented out with it, one -- more, and the round trip is exact,
  ;; from the statement or from its description.
  (dolist (at '("select| 1" "-- no|te" "-- more| notes"))
    (devtools-sql-comment-test--round-trip
     (string-replace (string-replace "|" "" at) at
                     "select 0;\n-- note\n-- more notes\nselect 1;\nselect 2;\n")
     "select 0;\n-- -- note\n-- -- more notes\n-- select 1;\nselect 2;\n"))
  ;; From the commented-out description line too, once commented.
  (devtools-sql-comment-test--in "select 0;\n-- note\nselect| 1;\nselect 2;\n"
    (devtools-sql-comment-test--toggle)
    (goto-char (point-min))
    (search-forward "-- -- no")
    (should (equal (devtools-sql-comment-test--toggle)
                   "select 0;\n-- note\nselect 1;\nselect 2;\n"))))

(ert-deftest devtools-sql-comment-test-commented-statements-next-to-each-other ()
  ;; Statements commented out one by one are uncommented one by one.
  (devtools-sql-comment-test--in "select 1;\nselect 2;\nselect 3;\n"
    (devtools-sql-comment-test--toggle)
    (should (equal (devtools-sql-comment-test--toggle)
                   "-- select 1;\n-- select 2;\nselect 3;\n"))
    (goto-char (point-min))
    (should (equal (devtools-sql-comment-test--toggle)
                   "select 1;\n-- select 2;\nselect 3;\n"))
    (should (equal (devtools-sql-comment-test--toggle)
                   "select 1;\nselect 2;\nselect 3;\n")))
  ;; A statement of several lines commented out comes back whole, from
  ;; any of its lines; the live one below is left alone.
  (dolist (at '("-- sel|ect *" "--   fr|om t" "--  where| x"))
    (devtools-sql-comment-test--in
        (string-replace (string-replace "|" "" at) at
                        "-- select 1;\n-- select *\n--   from t\n--  where x = 1;\nselect 3;\n")
      (should (equal (devtools-sql-comment-test--toggle)
                     "-- select 1;\nselect *\n  from t\n where x = 1;\nselect 3;\n"))))
  ;; Comment lines below the last statement are a statement commented out.
  (devtools-sql-comment-test--round-trip
   "select 1;\n-- select| 2\n" "select 1;\nselect 2\n"))

(ert-deftest devtools-sql-comment-test-region ()
  ;; The lines of the region, whole, parameter lines left alone.
  (devtools-sql-comment-test--in "select 1;\n@set x = 1\nselect :x;\nselect 3;\n"
    (forward-char 3)
    (set-mark (point))
    (forward-line 2)
    (forward-char 2)
    (activate-mark)
    (should (equal (devtools-sql-comment-test--toggle)
                   "-- select 1;\n@set x = 1\n-- select :x;\nselect 3;\n"))
    (should-not (region-active-p))
    (should (looking-at "select 3;"))
    ;; The region over them again: all comments, so uncommented.
    (set-mark (point-min))
    (activate-mark)
    (should (equal (devtools-sql-comment-test--toggle)
                   "select 1;\n@set x = 1\nselect :x;\nselect 3;\n")))
  ;; A region ending at the start of a line leaves that line out; with
  ;; SQL among its lines, comment lines get one -- more.
  (devtools-sql-comment-test--in "-- a\nselect 1;\nselect 2;\n"
    (set-mark (point))
    (forward-line 2)
    (activate-mark)
    (should (equal (devtools-sql-comment-test--toggle)
                   "-- -- a\n-- select 1;\nselect 2;\n"))))

(ert-deftest devtools-sql-comment-test-block ()
  ;; A --# ... --! query: its SQL and comment lines, wherever point is
  ;; in it, blank lines included; its description, its parameters and
  ;; its end are left as they are.
  (let ((text (concat "select 0;\n\n"
                      "--# Two\n--@ x = 1\n--@@ timeout = 5s\n@set y = 2\n"
                      "-- the first\nselect :x;\n\nselect :y;\n--!\n\nselect 9;\n"))
        (commented (concat "select 0;\n\n"
                           "--# Two\n--@ x = 1\n--@@ timeout = 5s\n@set y = 2\n"
                           "-- -- the first\n-- select :x;\n\n-- select :y;\n--!\n\nselect 9;\n")))
    (dolist (at '("--# T|wo" "--@ x| = 1" "@set| y" "--|!"))
      (devtools-sql-comment-test--round-trip
       (string-replace (string-replace "|" "" at) at text) commented))
    ;; On one of its statements, that one only, its comment lines with it.
    (devtools-sql-comment-test--round-trip
     (string-replace "select :x" "sel|ect :x" text)
     (string-replace "-- the first\nselect :x;" "-- -- the first\n-- select :x;" text))
    (devtools-sql-comment-test--round-trip
     (string-replace "-- the first" "-- the| first" text)
     (string-replace "-- the first\nselect :x;" "-- -- the first\n-- select :x;" text))
    (devtools-sql-comment-test--round-trip
     (string-replace "select :y" "select :|y" text)
     (string-replace "select :y;" "-- select :y;" text)
     "--!")
    ;; Both commented out one by one, then the whole block brought back
    ;; from its --# line.
    (devtools-sql-comment-test--in (string-replace "select :y" "select :|y" text)
      (devtools-sql-comment-test--toggle)
      (search-backward "select :x")
      (should (equal (devtools-sql-comment-test--toggle) commented))
      (goto-char (point-min))
      (search-forward "--# T")
      (should (equal (devtools-sql-comment-test--toggle) text)))
    ;; From the blank line inside it.
    (devtools-sql-comment-test--in text
      (search-forward ":x;\n")
      (should (equal (devtools-sql-comment-test--toggle) commented))
      ;; Still one query, with its parameters.
      (goto-char (point-min))
      (search-forward ":x;\n\n")
      (should (equal (apply #'buffer-substring-no-properties (devtools-sql--query-bounds))
                     (substring commented 11 -12)))
      (let ((values (devtools-sql-query-settings (point) (point))))
        (should (equal (cdr (assoc "x" values)) "1"))
        (should (equal (cdr (assoc "y" values)) "2")))
      ;; Back on the blank line: the whole block again.
      (forward-line -1)
      (should (equal (devtools-sql-comment-test--toggle) text))))
  ;; A statement over two lines in a block, the cursor on its second
  ;; line, with or without the --!: only that statement.
  (dolist (end '("--!\n" ""))
    (devtools-sql-comment-test--round-trip
     (concat "--# ID = 9\nselect *\nfrom or|ders where id = 2;\nselect * from orders where id = 2;\n" end)
     (concat "--# ID = 9\n-- select *\n-- from orders where id = 2;\nselect * from orders where id = 2;\n" end)
     "select * from orders where id = 2;"))
  ;; A --# heading alone has nothing to comment out.
  (devtools-sql-comment-test--in "--# Heading|\n\nselect 1;\n"
    (should-error (devtools-sql-comment-test--toggle) :type 'user-error)))

(ert-deftest devtools-sql-comment-test-errors ()
  ;; On a blank line, outside a --# query: nothing, and the text stays.
  (dolist (text '("select 1;\n|\nselect 2;\n" "select 1;\n\n|" "|"))
    (devtools-sql-comment-test--in text
      (let ((before (buffer-string)))
        (should-error (devtools-sql-comment-test--toggle) :type 'user-error)
        (should (equal (buffer-string) before)))))
  ;; A statement sharing its line with another: commenting the line
  ;; would comment out both.
  (dolist (text '("select 1; sel|ect 2;\n" "sel|ect 1; select 2;\n"))
    (devtools-sql-comment-test--in text
      (should-error (devtools-sql-comment-test--toggle) :type 'user-error)))
  ;; An @set line alone has nothing to comment out.
  (devtools-sql-comment-test--in "@set x = 1|\n"
    (should-error (devtools-sql-comment-test--toggle) :type 'user-error)))

(ert-deftest devtools-sql-comment-test-undo ()
  ;; Several lines changed, undone in one step.
  (dolist (text '("select 0;\n-- note\nselect *\nfr|om t;\nselect 2;\n"
                  "-- select *\n-- fr|om t;\n"))
    (devtools-sql-comment-test--in text
      (let ((before (buffer-string)))
        (undo-boundary)
        (devtools-sql-comment-test--toggle)
        (should-not (equal (buffer-string) before))
        (undo-boundary)
        (let ((last-command nil))
          (undo))
        (should (equal (buffer-string) before))))))

;;; Running what is left

(ert-deftest devtools-sql-comment-test-run-after ()
  ;; The statement after one commented out runs alone: the commented
  ;; one goes along as a comment, its parameters not needed.
  (devtools-sql-comment-test--in "select 1;\nselect :missing;\nselect 3;\n"
    (forward-line 1)
    (devtools-sql-comment-test--toggle)
    (let (sent)
      (cl-letf (((symbol-function 'devtools-sql-execute)
                 (lambda (_conn _profile query &rest _) (push query sent))))
        ;; Point is on the next statement already.
        (call-interactively #'devtools-sql-run)
        (should (equal sent '("-- select :missing;\nselect 3;")))
        (goto-char (point-min))
        (call-interactively #'devtools-sql-run)
        (should (equal (car sent) "select 1;"))))))

;;; devtools-sql-comment-test.el ends here
