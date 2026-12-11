;;; devtools-sql-star-word-test.el --- Tests for * as a word in query files  -*- lexical-binding: t; -*-

;; Run with the other tests: ./run-tests.sh (test/devtools-test.el is
;; loaded first, for its helpers).

;;; Code:

(require 'ert)
(require 'devtools)

(defmacro devtools-star-word-test--in (text &rest body)
  "Run BODY in a temporary query buffer holding TEXT, | marking point.
Return the buffer's text after, | at point."
  (declare (indent 1))
  `(with-temp-buffer
     (sql-mode)
     (sql-set-product 'postgres)
     (insert ,text)
     (goto-char (point-min))
     (search-forward "|")
     (delete-char -1)
     ,@body
     (insert "|")
     (buffer-string)))

(defun devtools-star-word-test--move (text &optional arg backward)
  "Move ARG words forward, or BACKWARD, in TEXT; return it with | at point."
  (devtools-star-word-test--in text
    (if backward (devtools-sql-backward-word arg) (devtools-sql-forward-word arg))))

(defun devtools-star-word-test--moves (text n &optional backward)
  "Move N times one word in TEXT, or BACKWARD; return each step's text."
  (let (steps)
    (dotimes (_ n (nreverse steps))
      (setq text (devtools-star-word-test--move text 1 backward))
      (push text steps))))

(defun devtools-star-word-test--kill (text command &optional arg)
  "Call the kill COMMAND with ARG in TEXT; return (TEXT-AFTER . KILLED)."
  (let ((kill-ring nil) (kill-ring-yank-pointer nil) (interprogram-cut-function nil))
    (cons (devtools-star-word-test--in text (funcall command (or arg 1)))
          (car kill-ring))))

(ert-deftest devtools-test-star-word-keys ()
  (with-temp-buffer
    (sql-mode)
    (devtools-sql-query-mode 1)
    (should (eq (key-binding (kbd "M-f")) #'devtools-sql-forward-word))
    (should (eq (key-binding (kbd "M-b")) #'devtools-sql-backward-word))
    (should (eq (key-binding (kbd "M-d")) #'devtools-sql-kill-word))
    (should (eq (key-binding (kbd "M-DEL")) #'devtools-sql-backward-kill-word)))
  ;; Only in query files.
  (with-temp-buffer
    (sql-mode)
    (should (eq (key-binding (kbd "M-f")) #'forward-word))))

(ert-deftest devtools-test-star-word-select-star ()
  (should (equal (devtools-star-word-test--moves "select| * from t" 3)
                 '("select *| from t" "select * from| t" "select * from t|")))
  (should (equal (devtools-star-word-test--moves "select * from t|" 4 t)
                 '("select * from |t" "select * |from t" "select |* from t" "|select * from t")))
  ;; From inside a word, its end or start first.
  (should (equal (devtools-star-word-test--move "sel|ect * from") "select| * from"))
  (should (equal (devtools-star-word-test--move "select * fr|om" 1 t) "select * |from"))
  ;; On the *, over it.
  (should (equal (devtools-star-word-test--move "select |* from") "select *| from"))
  (should (equal (devtools-star-word-test--move "select *| from" 1 t) "select |* from")))

(ert-deftest devtools-test-star-word-in-expressions ()
  ;; count(*)
  (should (equal (devtools-star-word-test--moves "select count|(*) from t" 2)
                 '("select count(*|) from t" "select count(*) from| t")))
  (should (equal (devtools-star-word-test--moves "select count(*)| from t" 2 t)
                 '("select count(|*) from t" "select |count(*) from t")))
  ;; t.*
  (should (equal (devtools-star-word-test--moves "select t|.*, u.id from t" 2)
                 '("select t.*|, u.id from t" "select t.*, u|.id from t")))
  ;; a*b, multiplication: the * is a word between the two.
  (should (equal (devtools-star-word-test--moves "select |a*b from t" 3)
                 '("select a|*b from t" "select a*|b from t" "select a*b| from t")))
  (should (equal (devtools-star-word-test--moves "select a*b| from t" 3 t)
                 '("select a*|b from t" "select a|*b from t" "select |a*b from t")))
  ;; A run of * is one word.
  (should (equal (devtools-star-word-test--move "select| ** from") "select **| from"))
  (should (equal (devtools-star-word-test--move "select **| from" 1 t) "select |** from"))
  (should (equal (devtools-star-word-test--move "select *|* from") "select **| from"))
  (should (equal (devtools-star-word-test--move "select *|* from" 1 t) "select |** from")))

(ert-deftest devtools-test-star-word-comments-and-strings ()
  ;; The * of /* and */ are no words, nor a * inside a comment.
  (should (equal (devtools-star-word-test--moves "select| /* a * b */ x" 3)
                 '("select /* a| * b */ x" "select /* a * b| */ x" "select /* a * b */ x|")))
  (should (equal (devtools-star-word-test--moves "select /* a * b */ x|" 3 t)
                 '("select /* a * b */ |x" "select /* a * |b */ x" "select /* |a * b */ x")))
  (should (equal (devtools-star-word-test--move "select| /**/ * from") "select /**/ *| from"))
  (should (equal (devtools-star-word-test--move "select */* c */| from" 2 t) "select |*/* c */ from"))
  (should (equal (devtools-star-word-test--move "-- all| * of it\nselect * from")
                 "-- all * of| it\nselect * from"))
  ;; In a string.
  (should (equal (devtools-star-word-test--move "select| '*' from") "select '*' from|"))
  ;; After a comment, a * of the code counts again.
  (should (equal (devtools-star-word-test--move "-- note|\nselect * from" 2) "-- note\nselect *| from")))

(ert-deftest devtools-test-star-word-arguments ()
  (should (equal (devtools-star-word-test--move "select| * from t" 2) "select * from| t"))
  (should (equal (devtools-star-word-test--move "select * from| t" -2) "select |* from t"))
  (should (equal (devtools-star-word-test--move "select| * from t" -1 t) "select *| from t"))
  (should (equal (devtools-star-word-test--move "select| * from t" 0) "select| * from t"))
  ;; Return values: nil when it runs out of words.
  (with-temp-buffer
    (sql-mode)
    (insert "select *")
    (goto-char (point-min))
    (should (devtools-sql-forward-word 2))
    (should (eobp))
    (should-not (devtools-sql-forward-word 1))
    (should (eq (devtools-sql-backward-word 1) t))
    (goto-char (point-min))
    (should-not (devtools-sql-forward-word 3))
    (should (eobp))))

(ert-deftest devtools-test-star-word-interactive ()
  (with-temp-buffer
    (sql-mode)
    (insert "select * from t")
    (transient-mark-mode 1)
    (goto-char 7)
    ;; Prefix argument.
    (let ((current-prefix-arg 2))
      (call-interactively #'devtools-sql-forward-word))
    (should (= (point) 14))
    ;; Shift-selection.
    (let ((shift-select-mode t) (this-command-keys-shift-translated t))
      (call-interactively #'devtools-sql-backward-word))
    (should (= (point) 10))
    (should (region-active-p))
    (should (equal (buffer-substring (region-beginning) (region-end)) "from"))
    (let ((shift-select-mode t) (this-command-keys-shift-translated t))
      (call-interactively #'devtools-sql-backward-word))
    (should (equal (buffer-substring (region-beginning) (region-end)) "* from"))))

(ert-deftest devtools-test-star-word-kill ()
  (should (equal (devtools-star-word-test--kill "select| * from t" #'devtools-sql-kill-word)
                 '("select| from t" . " *")))
  (should (equal (devtools-star-word-test--kill "select| * from t" #'devtools-sql-kill-word 2)
                 '("select| t" . " * from")))
  (should (equal (devtools-star-word-test--kill "select count(*|) from t"
                                                #'devtools-sql-backward-kill-word)
                 '("select count(|) from t" . "*")))
  (should (equal (devtools-star-word-test--kill "select * from| t"
                                                #'devtools-sql-backward-kill-word 2)
                 '("select | t" . "* from")))
  (should (equal (devtools-star-word-test--kill "select |a*b from t" #'devtools-sql-kill-word -1)
                 '("|a*b from t" . "select "))))

(ert-deftest devtools-test-star-word-subword-superword ()
  ;; Real words move as those modes say, * stays a word.
  (should (equal (devtools-star-word-test--in "select| fooBar * x"
                   (subword-mode 1)
                   (dotimes (_ 3) (devtools-sql-forward-word)))
                 "select fooBar *| x"))
  (should (equal (devtools-star-word-test--in "select| fooBar * x"
                   (subword-mode 1)
                   (devtools-sql-forward-word))
                 "select foo|Bar * x"))
  (should (equal (devtools-star-word-test--in "select| foo_bar * x"
                   (superword-mode 1)
                   (devtools-sql-forward-word))
                 "select foo_bar| * x"))
  (should (equal (devtools-star-word-test--in "select| foo_bar * x"
                   (superword-mode 1)
                   (devtools-sql-forward-word 2))
                 "select foo_bar *| x"))
  (should (equal (devtools-star-word-test--in "select foo_bar *| x"
                   (superword-mode 1)
                   (devtools-sql-backward-word 2))
                 "select |foo_bar * x")))

;;; devtools-sql-star-word-test.el ends here
