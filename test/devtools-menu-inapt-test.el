;;; devtools-menu-inapt-test.el --- Faded entries in the result menu  -*- lexical-binding: t; -*-

;; The `?' menu of a result buffer fades the commands that would not
;; work: the table ones without a table, cancelling with nothing
;; running, going back to a query file when it ran from none.  After an error, `w' copies the error message.

;;; Code:

(require 'ert)
(require 'devtools)

(defun devtools-menu-inapt-test--inapt-keys ()
  "Return the keys of the faded entries of the result menu, sorted."
  (transient--init-objects 'devtools-sql-result-dispatch nil nil)
  (sort (delq nil (mapcar (lambda (suffix) (and (oref suffix inapt) (oref suffix key)))
                          transient--suffixes))
        #'string<))

(ert-deftest devtools-menu-inapt-test-with-a-table ()
  (devtools-test--with-result
      (devtools-test--response (devtools-test--table '("n") '(("1"))))
    (should-not (devtools-sql-result--no-table-p))
    (should-not (devtools-sql-result--nothing-to-copy-p))
    ;; Only cancelling, with nothing running.
    (should (equal (devtools-menu-inapt-test--inapt-keys) '("C-c C-r" "M" "M-n" "M-p" "c" "k")))))

(ert-deftest devtools-menu-inapt-test-several-results ()
  ;; With several results, ] and [ move between them.
  (devtools-test--with-result
      (devtools-test--response (devtools-test--table '("n") '(("1")))
                               (devtools-test--table '("m") '(("2"))))
    (should (equal (devtools-menu-inapt-test--inapt-keys) '("C-c C-r" "M" "c" "k")))))

(ert-deftest devtools-menu-inapt-test-more-rows ()
  ;; A result showing only its first rows: M fetches more.
  (devtools-test--with-result
      (devtools-test--response (devtools-test--table '("n") '(("1") ("2")) 5))
    (should-not (member "M" (devtools-menu-inapt-test--inapt-keys)))
    ;; Counted already: nothing for c to count.
    (should (member "c" (devtools-menu-inapt-test--inapt-keys)))))

(ert-deftest devtools-menu-inapt-test-rows-not-counted ()
  ;; A query that stopped at the rows shown: c counts them, M fetches more.
  (devtools-test--with-result
      (devtools-test--response (append (devtools-test--table '("n") '(("1") ("2")) 2) '(:more t)))
    (should-not (seq-intersection '("M" "c") (devtools-menu-inapt-test--inapt-keys)))))

(ert-deftest devtools-menu-inapt-test-running ()
  (let ((buffer (save-window-excursion
                  (devtools-sql-result-start '(:name "app") 'local #'ignore "select pg_sleep(9)"))))
    (unwind-protect
        (with-current-buffer buffer
          (let ((devtools-profiles '((local))))
            (should (devtools-sql-result--no-table-p))
            (should-not (devtools-sql-result--not-running-p))
            (should (equal (devtools-menu-inapt-test--inapt-keys)
                           '("C" "C-c C-r" "M" "M-n" "M-p" "R" "U" "W" "b" "c" "e" "f" "m" "n" "p" "w")))))
      (kill-buffer buffer))))

(ert-deftest devtools-menu-inapt-test-command-tag ()
  (devtools-test--with-result
      (devtools-test--response (list :totalRows 0 :command "UPDATE 3"))
    (should (devtools-sql-result--no-table-p))
    (should (equal (devtools-menu-inapt-test--inapt-keys)
                   '("C" "C-c C-r" "M" "M-n" "M-p" "R" "U" "W" "b" "c" "e" "f" "k" "m" "n" "p" "w")))))

(ert-deftest devtools-menu-inapt-test-error ()
  (let ((buffer (save-window-excursion
                  (devtools-sql-result-start '(:name "app") 'local #'ignore
                                             "select 1;\nselect nope from orders"))))
    (unwind-protect
        (with-current-buffer buffer
          (let ((devtools-profiles '((local)))
                (kill-ring nil))
            (devtools-sql-result-show-error
             buffer '(:code -32001 :message "column \"nope\" does not exist"
                      :data (:position 18 :hint "Check the name."))
             0.1)
            ;; Copying stays: it copies the error, as shown.
            (should (equal (devtools-menu-inapt-test--inapt-keys)
                           '("C" "C-c C-r" "M" "M-n" "M-p" "R" "U" "W" "b" "c" "e" "f" "k" "m" "n" "p")))
            (devtools-sql-result-copy)
            (should (equal (car kill-ring)
                           (concat "ERROR:  column \"nope\" does not exist\n"
                                   "LINE 2: select nope from orders\n"
                                   "               ^\n"
                                   "HINT:  Check the name.")))
            (should (string-suffix-p (car kill-ring) (devtools-test--body)))))
      (kill-buffer buffer))))

;;; devtools-menu-inapt-test.el ends here
