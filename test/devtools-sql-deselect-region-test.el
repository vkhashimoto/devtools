;;; devtools-sql-deselect-region-test.el --- Tests for dropping the region after a run  -*- lexical-binding: t; -*-

;; Run with the other tests: ./run-tests.sh (test/devtools-test.el and
;; test/devtools-http-test.el are loaded first, for their helpers;
;; test/devtools-parameters-test.el comes before this file).

;;; Code:

(require 'ert)
(require 'devtools)

(defun devtools-sql-deselect-region-test--select (from to)
  "Make the region go from the start of the line holding FROM to the end of TO's."
  (goto-char (point-min))
  (search-forward from)
  (forward-line 0)
  (set-mark (point))
  (search-forward to)
  (end-of-line)
  (activate-mark))

(ert-deftest devtools-sql-deselect-region-test-runs ()
  (devtools-parameters-test--in-query-buffer
      "@set id = 1\n\nselect 1;\nselect :id;\n\nselect :missing;\n"
    (transient-mark-mode 1)
    (let (calls exported)
      (cl-letf (((symbol-function 'devtools-sql-execute)
                 (lambda (&rest args) (push (nth 2 args) calls)))
                ((symbol-function 'devtools-sql--read-timeout) (lambda (&rest _) 500))
                ((symbol-function 'devtools-sql-export--read-target)
                 (lambda (&rest _) '("csv" "/tmp/x.csv" nil)))
                ((symbol-function 'devtools-sql-export--run)
                 (lambda (_conn _profile query &rest _) (push query exported))))
        ;; Binding parameter lines from a region.
        (devtools-sql-deselect-region-test--select "@set id" "@set id")
        (call-interactively #'devtools-sql-run)
        (should (equal devtools-sql-parameters-bound '(("id" . "1"))))
        (should-not (region-active-p))
        ;; Each of the run commands, on a region.
        (dolist (command (list #'devtools-sql-run #'devtools-sql-run-statement
                               #'devtools-sql-run-with-timeout #'devtools-sql-export-query))
          (devtools-sql-deselect-region-test--select "select 1" "select :id")
          (setq calls nil exported nil)
          (call-interactively command)
          (should (equal (or calls exported) '("select 1;\nselect 1;")))
          (should-not (region-active-p)))
        ;; A run that stops before it starts leaves the region.
        (devtools-sql-deselect-region-test--select "select :missing" "select :missing")
        (should-error (call-interactively #'devtools-sql-run) :type 'user-error)
        (should (region-active-p))))))

;;; devtools-sql-deselect-region-test.el ends here
