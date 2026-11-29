;;; devtools-expand-region-case-test.el --- Tests for CASE ... END in expand-region  -*- lexical-binding: t; -*-

;;; Commentary:

;; Loaded after test/devtools-test.el.

;;; Code:

(require 'ert)
(require 'devtools)

(defconst devtools-test--er-case-sql
  (concat "select o.id,\n"
          "       case when o.status = 'paid' and o.total > 10 then 'ok'\n"
          "            when o.status in ('new', 'open') then 'wait'\n"
          "            else 'no'\n"
          "       end as label, o.end_date\n"
          "from orders o\n"
          "where case when o.total between 1 and 5 then o.id end is not null\n"
          "  and o.id > 0;\n"))

(defconst devtools-test--er-case-nested-sql
  "select case when a = 1 then case when b = 2 or c = 3 then 'x' else 'y' end else 'z' end from t;\n")

(defun devtools-test--er-case (sql needle mark &optional region-end)
  "In SQL, select from NEEDLE to REGION-END and call MARK.
With no REGION-END, start from point at NEEDLE's start.  Return the
text selected after, or nil if nothing was."
  (with-temp-buffer
    (insert sql)
    (sql-mode)
    (transient-mark-mode 1)
    (goto-char (point-min))
    (search-forward needle)
    (goto-char (match-beginning 0))
    (deactivate-mark)
    (when region-end
      (set-mark (+ (point) (length region-end)))
      (activate-mark))
    (let ((before (and (use-region-p) (cons (region-beginning) (region-end)))))
      (funcall mark)
      (when (and (use-region-p)
                 (not (equal before (cons (region-beginning) (region-end)))))
        (buffer-substring-no-properties (region-beginning) (region-end))))))

(defconst devtools-test--er-case-label
  (concat "case when o.status = 'paid' and o.total > 10 then 'ok'\n"
          "            when o.status in ('new', 'open') then 'wait'\n"
          "            else 'no'\n"
          "       end"))

(ert-deftest devtools-test-er-case-inside ()
  (let ((sql devtools-test--er-case-sql))
    ;; Items of the CASE: AND splits the WHEN condition.
    (should (equal (devtools-test--er-case sql "'paid'" #'devtools-sql-er-mark-item "'paid'")
                   "o.status = 'paid'"))
    ;; Then the condition, then its branch.
    (should (equal (devtools-test--er-case sql "o.status = 'paid'" #'devtools-sql-er-mark-clause
                                           "o.status = 'paid'")
                   "o.status = 'paid' and o.total > 10"))
    (should (equal (devtools-test--er-case sql "o.status = 'paid'" #'devtools-sql-er-mark-clause
                                           "o.status = 'paid' and o.total > 10")
                   "when o.status = 'paid' and o.total > 10 then 'ok'"))
    (should (equal (devtools-test--er-case sql "'ok'" #'devtools-sql-er-mark-clause "'ok'")
                   "when o.status = 'paid' and o.total > 10 then 'ok'"))
    (should (equal (devtools-test--er-case sql "'no'" #'devtools-sql-er-mark-clause "'no'")
                   "else 'no'"))
    ;; From point, the condition or result first.
    (should (equal (devtools-test--er-case sql "'wait'" #'devtools-sql-er-mark-clause)
                   "'wait'"))
    ;; A region spanning parts of the CASE is no item of it.
    (should (equal (devtools-test--er-case sql "o.total > 10" #'devtools-sql-er-mark-item
                                           "o.total > 10 then 'ok'")
                   (concat devtools-test--er-case-label " as label")))
    ;; Parentheses inside a CASE have their own items.
    (should (equal (devtools-test--er-case sql "'open'" #'devtools-sql-er-mark-item) "'open'"))
    (should (equal (devtools-test--er-case sql "('new'" #'devtools-sql-er-mark-item
                                           "('new', 'open')")
                   "o.status in ('new', 'open')"))))

(ert-deftest devtools-test-er-case-whole ()
  (let ((sql devtools-test--er-case-sql))
    (should (equal (devtools-test--er-case sql "when o.status = 'paid'" #'devtools-sql-er-mark-case
                                           "when o.status = 'paid' and o.total > 10 then 'ok'")
                   devtools-test--er-case-label))
    (should (equal (devtools-test--er-case sql "'wait'" #'devtools-sql-er-mark-case)
                   devtools-test--er-case-label))
    ;; From its CASE or END word.
    (should (equal (devtools-test--er-case sql "case when o.status" #'devtools-sql-er-mark-case "case")
                   devtools-test--er-case-label))
    (should (equal (devtools-test--er-case sql "end as" #'devtools-sql-er-mark-case "end")
                   devtools-test--er-case-label))
    ;; Not from outside one.
    (should-not (devtools-test--er-case sql "o.id," #'devtools-sql-er-mark-case))))

(ert-deftest devtools-test-er-case-outside ()
  (let ((sql devtools-test--er-case-sql))
    ;; Atomic: its commas don't split the outer item, and end_date is no END.
    (should (equal (devtools-test--er-case sql "label" #'devtools-sql-er-mark-item)
                   (concat devtools-test--er-case-label " as label")))
    (should (equal (devtools-test--er-case sql "case when o.status" #'devtools-sql-er-mark-item
                                           devtools-test--er-case-label)
                   (concat devtools-test--er-case-label " as label")))
    (should (equal (devtools-test--er-case sql "end_date" #'devtools-sql-er-mark-item)
                   "o.end_date"))
    (should (string-prefix-p "select o.id,"
                             (devtools-test--er-case sql "label" #'devtools-sql-er-mark-clause)))
    ;; Its AND (and that of its BETWEEN) don't split a WHERE item.
    (should (equal (devtools-test--er-case sql "case when o.total" #'devtools-sql-er-mark-item "case")
                   "case when o.total between 1 and 5 then o.id end is not null"))
    (should (equal (devtools-test--er-case sql "o.id > 0" #'devtools-sql-er-mark-item) "o.id > 0"))
    (should (string-prefix-p "where case"
                             (devtools-test--er-case sql "o.id > 0" #'devtools-sql-er-mark-clause)))
    ;; Inside, BETWEEN's AND is no separator either.
    (should (equal (devtools-test--er-case sql "5" #'devtools-sql-er-mark-item)
                   "o.total between 1 and 5"))
    (should (equal (devtools-test--er-case sql "o.total between" #'devtools-sql-er-mark-clause
                                           "o.total between 1 and 5")
                   "when o.total between 1 and 5 then o.id"))))

(ert-deftest devtools-test-er-case-nested ()
  (let ((sql devtools-test--er-case-nested-sql)
        (inner "case when b = 2 or c = 3 then 'x' else 'y' end"))
    (should (equal (devtools-test--er-case sql "c = 3" #'devtools-sql-er-mark-item) "c = 3"))
    (should (equal (devtools-test--er-case sql "b = 2" #'devtools-sql-er-mark-clause "b = 2")
                   "b = 2 or c = 3"))
    (should (equal (devtools-test--er-case sql "'y'" #'devtools-sql-er-mark-case) inner))
    (should (equal (devtools-test--er-case sql "case when b" #'devtools-sql-er-mark-case "case")
                   inner))
    ;; The inner CASE is one result of the outer one.
    (should (equal (devtools-test--er-case sql inner #'devtools-sql-er-mark-clause inner)
                   (concat "when a = 1 then " inner)))
    (should (equal (devtools-test--er-case sql inner #'devtools-sql-er-mark-case inner)
                   (concat "case when a = 1 then " inner " else 'z' end")))
    ;; The outer ELSE is matched past the inner END.
    (should (equal (devtools-test--er-case sql "'z'" #'devtools-sql-er-mark-clause "'z'")
                   "else 'z'"))))

(ert-deftest devtools-test-er-case-in-parens ()
  (let ((sql "select coalesce(case when a and b then 1 end, 0), d from t;\n"))
    (should (equal (devtools-test--er-case sql "b then" #'devtools-sql-er-mark-item) "b"))
    (should (equal (devtools-test--er-case sql "a and" #'devtools-sql-er-mark-clause "a")
                   "a and b"))
    (should (equal (devtools-test--er-case sql "1" #'devtools-sql-er-mark-case)
                   "case when a and b then 1 end"))
    (should (equal (devtools-test--er-case sql "0" #'devtools-sql-er-mark-item) "0"))
    (should (equal (devtools-test--er-case sql "case" #'devtools-sql-er-mark-item
                                           "case when a and b then 1 end, 0")
                   "coalesce(case when a and b then 1 end, 0)"))))

(ert-deftest devtools-test-er-case-words-not-keywords ()
  ;; END in a string, a quoted name, a comment or after a dot closes nothing.
  (let ((sql (concat "select case when note = 'end' then \"end\" -- end, case\n"
                     "       when t.end > 0 then 'else, then' else x end as v, y\n"
                     "from t;\n")))
    (should (equal (devtools-test--er-case sql "y\n" #'devtools-sql-er-mark-item) "y"))
    (should (string-prefix-p "case when note"
                             (devtools-test--er-case sql "v," #'devtools-sql-er-mark-item)))
    (should (string-suffix-p "else x end as v"
                             (devtools-test--er-case sql "v," #'devtools-sql-er-mark-item)))
    (should (equal (devtools-test--er-case sql "x end" #'devtools-sql-er-mark-clause "x")
                   "else x"))
    (should (equal (devtools-test--er-case sql "'else, then'" #'devtools-sql-er-mark-clause
                                           "'else, then'")
                   "when t.end > 0 then 'else, then'")))
  ;; Nor does a comma or clause keyword in a quoted name split.
  (let ((sql "select \"a, from\" as q, y from t;\n"))
    (should (equal (devtools-test--er-case sql "q," #'devtools-sql-er-mark-item)
                   "\"a, from\" as q")))
  ;; A CASE never closed is no unit: its commas split as before.
  (let ((sql "select case when a then b, c from t;\n"))
    (should (equal (devtools-test--er-case sql "c from" #'devtools-sql-er-mark-item) "c"))
    (should-not (devtools-test--er-case sql "b," #'devtools-sql-er-mark-case))))

(ert-deftest devtools-test-er-case-expand-region ()
  (skip-unless (require 'expand-region nil t))
  (with-temp-buffer
    (insert devtools-test--er-case-sql)
    (sql-mode)
    (transient-mark-mode 1)
    (should (memq 'devtools-sql-er-mark-case er/try-expand-list))
    (goto-char (point-min))
    (search-forward "paid'")
    (goto-char (match-beginning 0))
    (let ((last-command nil)
          (steps nil))
      (dotimes (_ 10)
        (setq this-command 'er/expand-region)
        (let ((inhibit-message t)) (er/expand-region 1))
        (setq last-command 'er/expand-region)
        (let ((text (buffer-substring-no-properties (region-beginning) (region-end))))
          (unless (equal text (car steps)) (push text steps))))
      (setq steps (nreverse steps))
      (should (equal (seq-take steps 7)
                     (list "paid" "'paid'" "o.status = 'paid'"
                           "o.status = 'paid' and o.total > 10"
                           "when o.status = 'paid' and o.total > 10 then 'ok'"
                           devtools-test--er-case-label
                           (concat devtools-test--er-case-label " as label"))))
      (should (string-prefix-p "select o.id," (nth 7 steps)))
      (should (string-suffix-p "o.end_date" (nth 7 steps)))
      (should (string-suffix-p "o.id > 0;" (nth 8 steps))))))

;;; devtools-expand-region-case-test.el ends here
