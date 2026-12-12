;;; devtools-saved-numbers-test.el --- Tests for response-number and result-number  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers.  The number first, last, previous or last-N stands for, in
;; Elisp, in requests and in query parameters.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-http-test
         (expand-file-name "devtools-http-test" (file-name-directory (or load-file-name buffer-file-name))))

(defmacro devtools-saved-numbers-test--fresh (&rest body)
  "Run BODY with nothing kept yet, in a directory of its own; no warnings."
  (declare (indent 0))
  `(let ((devtools-saved-directory (make-temp-file "devtools-saved" t))
         (devtools-saved--stores (make-hash-table :test #'equal))
         (devtools-saved--cache nil)
         (devtools-saved--warned nil)
         (devtools-saved-responses-max 10000)
         (devtools-saved-results-max 10000))
     (unwind-protect
         (cl-letf (((symbol-function 'display-warning) #'ignore))
           ,@body)
       (delete-directory devtools-saved-directory t))))

(defun devtools-saved-numbers-test--add (profile)
  "Keep a 200 response for PROFILE; return its number."
  (devtools-saved-add-response
   profile
   (list :status 200 :statusText "OK" :proto "HTTP/1.1" :headers [] :body "{}" :size 2 :elapsedMs 1)
   :api "api" :method "GET" :url "http://api.test/x"))

(defun devtools-saved-numbers-test--add-result (profile)
  "Keep a result set for PROFILE; return its number."
  (devtools-saved-add-results profile "app" "select 1"
                              (devtools-test--response (devtools-test--table '("n") '(("1"))))))

(defun devtools-saved-numbers-test--error (thunk)
  "Return the message of the `user-error' THUNK signals."
  (cadr (should-error (funcall thunk) :type 'user-error)))

(ert-deftest devtools-saved-numbers-test-elisp ()
  (devtools-saved-numbers-test--fresh
    (should (equal (devtools-saved-numbers-test--error (lambda () (devtools-saved-response-number 'last 'local)))
                   "No response last in local: none yet"))
    (dotimes (_ 4) (devtools-saved-numbers-test--add 'local))
    (dotimes (_ 2) (devtools-saved-numbers-test--add-result 'local))
    (pcase-dolist (`(,which . ,number) '((last . 3) (first . 0) (previous . 2) (last-3 . 0)
                                         (2 . 2) ("#1" . 1) ("LAST" . 3)))
      (should (eql (devtools-saved-response-number which 'local) number)))
    ;; Result sets are numbered apart.
    (should (eql (devtools-saved-result-number 'last 'local) 1))
    (should (eql (devtools-saved-result-number 'first "local") 0))
    ;; A mapper gets the number.
    (should (equal (devtools-saved-response-number 'last 'local 'json) "3"))
    ;; Errors as the other functions.
    (should (equal (devtools-saved-numbers-test--error (lambda () (devtools-saved-response-number 'last-4 'local)))
                   "No response last-4 in local (#0–#3)"))
    (should (equal (devtools-saved-numbers-test--error (lambda () (devtools-saved-result-number 7 'local)))
                   "No result set #7 in local (#0–#1)"))
    (should (string-prefix-p "Which response: nope is not a number"
                             (devtools-saved-numbers-test--error
                              (lambda () (devtools-saved-response-number 'nope 'local)))))
    ;; A number dropped is no longer found.
    (let ((devtools-saved-responses-max 2))
      (devtools-saved-numbers-test--add 'local)
      (should (eql (devtools-saved-response-number 'first 'local) 3))
      (should (equal (devtools-saved-numbers-test--error (lambda () (devtools-saved-response-number 0 'local)))
                     "No response #0 in local (#3–#4)")))))

(ert-deftest devtools-saved-numbers-test-short-names ()
  (devtools-saved-numbers-test--fresh
    (dotimes (_ 3) (devtools-saved-numbers-test--add 'local))
    (devtools-saved-numbers-test--add-result 'local)
    (let ((devtools-http-context '(:profile local)))
      (should (eq (alist-get 'response-number devtools-http-functions)
                  #'devtools-saved--response-number-function))
      (should (eq (alist-get 'result-number devtools-http-functions)
                  #'devtools-saved--result-number-function))
      (should (eql (devtools-saved--response-number-function 'previous) 1))
      (should (equal (devtools-saved--response-number-function 'last 'json) "2"))
      (should (eql (devtools-saved--result-number-function "last") 0))
      (should (string-match-p "Unknown mapper .jsno."
                              (devtools-saved-numbers-test--error
                               (lambda () (devtools-saved--result-number-function 'last 'jsno))))))))

(ert-deftest devtools-saved-numbers-test-in-requests-and-queries ()
  (devtools-saved-numbers-test--fresh
    (dotimes (_ 8) (devtools-saved-numbers-test--add 'local))
    (devtools-saved-numbers-test--add-result 'local)
    (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
      (devtools-http-test--with-file "## Numbers
GET /saved/{{(response-number last)}}/{{(result-number last json)}}
#!
"
        (devtools-http-test--goto "## Numbers")
        (should (equal (plist-get (devtools-http-test--resolve) :url) "http://api.test/saved/7/0"))))
    (devtools-test--with-profiles
      (with-temp-buffer
        (sql-mode)
        (insert "--# Numbers\n--@ n = {{(response-number previous)}}\nselect :n;\n--!\n")
        (setq-local devtools-sql-connection (devtools-test--conn 'local "app")
                    devtools-sql-profile 'local)
        (should (equal (apply #'devtools-sql-resolve-query (devtools-sql--query-bounds-at (point-min)))
                       "--# Numbers\nselect 6;\n--!"))))))

;;; devtools-saved-numbers-test.el ends here
