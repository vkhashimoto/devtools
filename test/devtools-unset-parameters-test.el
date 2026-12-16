;;; devtools-unset-parameters-test.el --- Tests for unbinding some parameters  -*- lexical-binding: t; -*-

;; Run with the other tests: ./run-tests.sh (test/devtools-test.el and
;; test/devtools-http-test.el are loaded first, for their helpers;
;; test/devtools-parameters-test.el comes before this file).

;;; Code:

(require 'ert)
(require 'devtools)

(defconst devtools-unset-parameters-test--sql
  "@set id = 1\n--@ name = 'acme'\n@set since = now()\n\nselect :id, :name, :since\n"
  "A query file binding three parameters, and a query using them.")

(defun devtools-unset-parameters-test--top ()
  "Return where the first blank line of the buffer ends: its lines above it."
  (save-excursion
    (goto-char (point-min))
    (search-forward "\n\n")))

(defun devtools-unset-parameters-test--bind-all ()
  "Bind the parameter lines at the top of the query file in the buffer."
  (devtools-sql-parameters-run-set (point-min) (devtools-unset-parameters-test--top)))

(ert-deftest devtools-unset-parameters-test-sql-at-point ()
  (devtools-parameters-test--in-query-buffer devtools-unset-parameters-test--sql
					     (let (said)
					       (cl-letf (((symbol-function 'message)
							  (lambda (format &rest args) (setq said (apply #'format format args)))))
						 (should (eq (keymap-lookup devtools-sql-query-mode-map "C-c C-u")
							     #'devtools-sql-parameters-unbind))
						 (devtools-unset-parameters-test--bind-all)
						 ;; On a --@ line: only its parameter, whatever the value written.
						 (goto-char (point-min))
						 (search-forward "name")
						 (call-interactively #'devtools-sql-parameters-unbind)
						 (should (equal (mapcar #'car devtools-sql-parameters-bound) '("since" "id")))
						 (should (equal said "Unbound name"))
						 (should-not (string-match-p "name=" (devtools-sql--header-line)))
						 ;; Again: it was not bound.
						 (call-interactively #'devtools-sql-parameters-unbind)
						 (should (equal said "name was not bound"))
						 (should (equal (mapcar #'car devtools-sql-parameters-bound) '("since" "id")))
						 ;; A region of parameter lines: theirs, and the region goes.
						 (transient-mark-mode 1)
						 (goto-char (point-min))
						 (set-mark (point))
						 (forward-line 3)
						 (activate-mark)
						 (call-interactively #'devtools-sql-parameters-unbind)
						 (should-not (region-active-p))
						 (should-not devtools-sql-parameters-bound)
						 (should (equal said "Unbound id, since; name was not bound"))
						 ;; Elsewhere: all of them, as before.
						 (devtools-unset-parameters-test--bind-all)
						 (search-forward "select")
						 (call-interactively #'devtools-sql-parameters-unbind)
						 (should-not devtools-sql-parameters-bound)
						 (should (equal said "No parameters bound"))))))

(ert-deftest devtools-unset-parameters-test-sql-pick ()
  (devtools-parameters-test--in-query-buffer devtools-unset-parameters-test--sql
					     (let (offered annotations)
					       (cl-letf (((symbol-function 'completing-read)
							  (lambda (_prompt table &rest _)
							    (setq offered (all-completions "" table)
								  annotations (mapcar (alist-get 'annotation-function
												 (cdr (funcall table "" nil 'metadata)))
										      offered))
							    "since")))
						 ;; Nothing bound: nothing to ask.
						 (let ((current-prefix-arg '(4)))
						   (should-error (call-interactively #'devtools-sql-parameters-unbind) :type 'user-error))
						 (devtools-unset-parameters-test--bind-all)
						 ;; Anywhere, the prefix asks which one, offering the values.
						 (goto-char (point-min))
						 (let ((current-prefix-arg '(4)))
						   (call-interactively #'devtools-sql-parameters-unbind))
						 (should (equal (sort offered #'string<) '("id" "name" "since")))
						 (should (member " = now()" (mapcar #'substring-no-properties annotations)))
						 (should (equal (mapcar #'car devtools-sql-parameters-bound) '("name" "id")))
						 ;; Where it was bound is forgotten with it.
						 (should-not (assoc-string "since" devtools-sql--parameters-bound-lines))))))

(ert-deftest devtools-unset-parameters-test-http ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
				     (devtools-http-test--with-file "@id = 42\n#@ name = acme\n\n## A\nGET /x/{{id}}\n#!\n"
								    (should (eq (keymap-lookup devtools-http-request-mode-map "C-c C-u")
										#'devtools-http-parameters-unbind))
								    (devtools-http-parameters-run-set (point-min) (devtools-unset-parameters-test--top))
								    (should (equal (mapcar #'car devtools-http-parameters-bound) '("name" "id")))
								    ;; On its line: that one.
								    (devtools-http-test--goto "@id")
								    (call-interactively #'devtools-http-parameters-unbind)
								    (should (equal (mapcar #'car devtools-http-parameters-bound) '("name")))
								    ;; Picked.
								    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "name")))
								      (let ((current-prefix-arg '(4)))
									(call-interactively #'devtools-http-parameters-unbind)))
								    (should-not devtools-http-parameters-bound)
								    ;; In a block: all of them.
								    (devtools-http-parameters-run-set (point-min) (devtools-unset-parameters-test--top))
								    (devtools-http-test--goto "GET")
								    (call-interactively #'devtools-http-parameters-unbind)
								    (should-not devtools-http-parameters-bound))))

;;; devtools-unset-parameters-test.el ends here
