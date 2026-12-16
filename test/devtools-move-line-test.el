;;; devtools-move-line-test.el --- Tests for moving lines up and down  -*- lexical-binding: t; -*-

;; Run with the other tests: ./run-tests.sh (test/devtools-test.el and
;; test/devtools-http-test.el are loaded first, for their helpers).

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-move-line)

(defun devtools-move-line-test--run (text command &optional n)
  "Run COMMAND, with prefix N, on TEXT; return the text after.
TEXT has | where point is, or [ ] around the region, point at its end;
the text after shows them the same way."
  (with-temp-buffer
    (transient-mark-mode 1)
    (insert text)
    (goto-char (point-min))
    (if (search-forward "[" nil t)
        (progn
          (delete-char -1)
          (set-mark (point))
          (search-forward "]")
          (delete-char -1)
          (activate-mark))
      (search-forward "|")
      (delete-char -1))
    (let ((current-prefix-arg n)
          (deactivate-mark nil))
      (call-interactively command)
      ;; A region stays active.
      (when mark-active
        (should-not deactivate-mark)))
    (if (region-active-p)
        (let ((start (region-beginning)) (end (region-end)))
          (should (= (point) end))
          (goto-char end) (insert "]")
          (goto-char start) (insert "["))
      (insert "|"))
    (buffer-string)))

(ert-deftest devtools-move-line-test-one-line ()
  (should (equal (devtools-move-line-test--run "a\nb|b\nc\n" #'devtools-move-line-down)
                 "a\nc\nb|b\n"))
  (should (equal (devtools-move-line-test--run "a\nb|b\nc\n" #'devtools-move-line-up)
                 "b|b\na\nc\n"))
  ;; A numeric prefix: that many lines, as far as there are.
  (should (equal (devtools-move-line-test--run "a|\nb\nc\nd\n" #'devtools-move-line-down 2)
                 "b\nc\na|\nd\n"))
  (should (equal (devtools-move-line-test--run "a|\nb\n" #'devtools-move-line-down 5)
                 "b\na|\n")))

(ert-deftest devtools-move-line-test-last-line-without-newline ()
  ;; Down onto it: it gets the newline, the moved line none.
  (should (equal (devtools-move-line-test--run "a|a\nb" #'devtools-move-line-down)
                 "b\na|a"))
  ;; It moving up: the same, the other way.
  (should (equal (devtools-move-line-test--run "a\nb|b" #'devtools-move-line-up)
                 "b|b\na")))

(ert-deftest devtools-move-line-test-edges ()
  (should-error (devtools-move-line-test--run "a|\nb\n" #'devtools-move-line-up) :type 'user-error)
  (should-error (devtools-move-line-test--run "a\nb|\n" #'devtools-move-line-down) :type 'user-error)
  (should-error (devtools-move-line-test--run "a\nb|" #'devtools-move-line-down) :type 'user-error))

(ert-deftest devtools-move-line-test-region ()
  ;; Every line it touches moves, and it stays active.
  (should (equal (devtools-move-line-test--run "x\na[a\nb]b\ny\n" #'devtools-move-line-down)
                 "x\ny\na[a\nb]b\n"))
  (should (equal (devtools-move-line-test--run "x\na[a\nb]b\ny\n" #'devtools-move-line-up)
                 "a[a\nb]b\nx\ny\n"))
  ;; Ending at the start of a line leaves it out.
  (should (equal (devtools-move-line-test--run "x\n[a\nb\n]y\nz\n" #'devtools-move-line-up)
                 "[a\nb\n]x\ny\nz\n")))

(ert-deftest devtools-move-line-test-keys ()
  (dolist (map (list devtools-sql-query-mode-map devtools-http-request-mode-map))
    (should (eq (keymap-lookup map "M-N") #'devtools-move-line-down))
    (should (eq (keymap-lookup map "M-P") #'devtools-move-line-up))))

;;; devtools-move-line-test.el ends here
