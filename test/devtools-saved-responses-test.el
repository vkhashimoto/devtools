;;; devtools-saved-responses-test.el --- Tests for responses and result sets kept  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers.  The integration tests send requests to an HTTP server run by
;; Emacs itself, and run queries on the demo database (DEVTOOLS_PG_PORT).

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-http-test
         (expand-file-name "devtools-http-test" (file-name-directory (or load-file-name buffer-file-name))))

(defvar devtools-saved-test--warnings nil
  "Warnings given, newest first, by `devtools-saved-test--fresh'.")

(defmacro devtools-saved-test--restart (&rest body)
  "Run BODY as in a new Emacs session: nothing read from disk yet."
  (declare (indent 0))
  `(let ((devtools-saved--stores (make-hash-table :test #'equal))
         (devtools-saved--cache nil)
         (devtools-saved--warned nil))
     ,@body))

(defmacro devtools-saved-test--fresh (&rest body)
  "Run BODY with nothing kept yet in a directory of its own, default limits.
Warnings go to `devtools-saved-test--warnings'."
  (declare (indent 0))
  `(let ((devtools-saved-directory (make-temp-file "devtools-saved" t))
         (devtools-saved-responses-max 10000)
         (devtools-saved-results-max 10000)
         (devtools-saved-test--warnings nil))
     (unwind-protect
         (cl-letf (((symbol-function 'display-warning)
                    (lambda (type message &rest _)
                      (push (cons type message) devtools-saved-test--warnings))))
           (devtools-saved-test--restart ,@body))
       (delete-directory devtools-saved-directory t))))

(defun devtools-saved-test--kept (kind profile)
  "Return the numbers of KIND kept for PROFILE, newest first."
  (mapcar (lambda (entry) (plist-get entry :number))
          (devtools-saved--store-entries (devtools-saved--store kind profile))))

(defun devtools-saved-test--reply (status body &rest headers)
  "A reply to http/send with STATUS, BODY and HEADERS, (NAME . VALUE)."
  (list :status status :statusText "OK" :proto "HTTP/1.1"
        :headers (vconcat (mapcar (lambda (header) (vector (car header) (cdr header))) headers))
        :body body :size (string-bytes body) :elapsedMs 1))

(defun devtools-saved-test--add (profile status &optional body &rest headers)
  "Keep a reply with STATUS, BODY and HEADERS for PROFILE; return its number."
  (devtools-saved-add-response profile (apply #'devtools-saved-test--reply status (or body "") headers)
                               :api "api" :method "GET" :url "http://api.test/x"))

(defun devtools-saved-test--error (thunk)
  "Return the message of the `user-error' THUNK signals."
  (cadr (should-error (funcall thunk) :type 'user-error)))

;;; Numbers

(ert-deftest devtools-saved-test-numbers ()
  (devtools-saved-test--fresh
    ;; Per environment, from 0.
    (should (equal (mapcar (lambda (status) (devtools-saved-test--add 'local status)) '(200 201 202))
                   '(0 1 2)))
    (should (= (devtools-saved-test--add 'prod 500) 0))
    (should (= (devtools-saved-response-status 1 'local) 201))
    (should (= (devtools-saved-response-status 0 'prod) 500))
    ;; Aliases, symbols or strings, and numbers as strings (parameters).
    (pcase-dolist (`(,which . ,status) '((first . 200) (last . 202) (previous . 201) (last-0 . 202)
                                         (last-2 . 200) ("LAST" . 202) ("2" . 202) ("#1" . 201)))
      (should (= (devtools-saved-response-status which 'local) status)))
    (should (= (devtools-saved-response-status 0 "local") 200))
    ;; What is missing says what there is.
    (should (equal (devtools-saved-test--error (lambda () (devtools-saved-response-status 7 'local)))
                   "No response #7 in local (#0–#2)"))
    (should (equal (devtools-saved-test--error (lambda () (devtools-saved-response-status 'last-3 'local)))
                   "No response last-3 in local (#0–#2)"))
    (should (equal (devtools-saved-test--error (lambda () (devtools-saved-response-status 1 'prod)))
                   "No response #1 in prod (#0)"))
    (should (equal (devtools-saved-test--error (lambda () (devtools-saved-response-status 'last 'staging)))
                   "No response last in staging: none yet"))
    (should (string-match-p "Which response: nope is not a number"
                            (devtools-saved-test--error (lambda () (devtools-saved-response-status 'nope 'local)))))
    (should (string-match-p "Which response: -1 is not"
                            (devtools-saved-test--error (lambda () (devtools-saved-response-status -1 'local)))))
    ;; Dropping the oldest keeps the numbers.
    (let ((devtools-saved-responses-max 2))
      (should (= (devtools-saved-test--add 'local 203) 3))
      (should (= (devtools-saved-response-status 'first 'local) 202))
      (should (equal (devtools-saved-test--error (lambda () (devtools-saved-response-status 1 'local)))
                     "No response #1 in local (#2–#3)")))
    (let ((devtools-saved-responses-max 0))
      (should-not (devtools-saved-test--add 'local 204)))
    ;; Clearing keeps them too: numbers are never reused.
    (devtools-saved-clear t)
    (should (equal (devtools-saved-test--error (lambda () (devtools-saved-response-status 3 'local)))
                   "No response #3 in local: none is kept now"))
    (should (= (devtools-saved-test--add 'local 200) 4))
    (should (= (devtools-saved-test--add 'prod 200) 1))))

(ert-deftest devtools-saved-test-clear-one-environment ()
  (devtools-http-test--with-profiles '((:name "api"))
    (devtools-saved-test--fresh
      (devtools-saved-test--add 'local 200)
      (devtools-saved-test--add 'other 200)
      (devtools-saved-add-results 'local "app" "select 1"
                                  (devtools-test--response (devtools-test--table '("n") '(("1")))))
      (should (equal (devtools-http-test--response-messages (devtools-saved-clear))
                     '("Dropped 1 response and 1 result set of local")))
      (should-error (devtools-saved-response-status 0 'local) :type 'user-error)
      (should (= (devtools-saved-response-status 0 'other) 200)))))

(ert-deftest devtools-saved-test-result-sets-numbered-apart ()
  (devtools-saved-test--fresh
    (devtools-saved-test--add 'local 200)
    (let ((response (devtools-saved-add-results
                     'local "app" "select 1; update t set a = a; select 2"
                     (devtools-test--response (devtools-test--table '("a") '(("1")))
                                              (list :totalRows 0 :command "UPDATE 3")
                                              (devtools-test--table '("b") '(("2")))))))
      ;; Only sets with columns, from 0, apart from responses.
      (should (equal (mapcar (lambda (set) (plist-get set :saved)) (plist-get response :results))
                     '(0 nil 1)))
      (should (equal (devtools-saved-result 'last 0 0 'local) "2"))
      (should (equal (devtools-saved-result 'previous 0 0 'local) "1")))
    (let ((devtools-saved-results-max 0))
      (should-not (plist-get (aref (plist-get (devtools-saved-add-results
                                               'local "app" "select 1"
                                               (devtools-test--response (devtools-test--table '("a") '(("1")))))
                                              :results)
                                   0)
                             :saved)))))

;;; Responses

(defconst devtools-saved-test--json
  "{\"data\": {\"items\": [{\"id\": 7, \"name\": \"é\"}, {\"id\": 8}], \"a.b\": true,
 \"n\": null, \"no\": false, \"f\": 1.5, \"s\": \"x y\", \"e\": {}}, \"list\": [1, 2]}"
  "A JSON body.")

(ert-deftest devtools-saved-test-response-fields ()
  (devtools-saved-test--fresh
    (devtools-saved-test--add 'local 200 devtools-saved-test--json '("Content-Type" . "application/json"))
    (cl-flet ((field (path) (devtools-saved-response 0 path 'local)))
      (should (equal (field "data.items.0.id") "7"))
      (should (equal (field "data.items.0.name") "é"))
      (should (equal (field "data.s") "x y"))
      (should (equal (field "data.f") "1.5"))
      (should (equal (field "data.n") "null"))
      (should (equal (field "data.no") "false"))
      (should (equal (field "data.e") "{}"))
      (should (equal (field "data.items.1") "{\"id\":8}"))
      (should (equal (field "data.items") "[{\"id\":7,\"name\":\"é\"},{\"id\":8}]"))
      (should (equal (field "list") "[1,2]"))
      ;; Segments as they are, for a key holding a dot.
      (should (equal (field '("data" "a.b")) "true"))
      (should (equal (field '("data" "items" 1 "id")) "8"))
      ;; Without a path, the body.
      (should (equal (field nil) devtools-saved-test--json))
      (should (equal (field "") devtools-saved-test--json)))
    ;; {{(response N ...)}}, in a request of local: one argument is
    ;; dotted, several are segments.
    (let ((devtools-http-context '(:profile local)))
      (should (equal (devtools-saved--response-function 0 "data.items.0.id") "7"))
      (should (equal (devtools-saved--response-function 0 "data" "a.b") "true"))
      (should (equal (devtools-saved--response-function 0) devtools-saved-test--json))
      (devtools-saved-test--add 'local 200 "[{\"id\": 1}]")
      (should (equal (devtools-saved--response-function 'last 0 "id") "1")))
    ;; What is missing says what there is.
    (cl-flet ((fails (path) (devtools-saved-test--error (lambda () (devtools-saved-response 0 path 'local)))))
      (should (equal (fails "data.nope")
                     "Response #0 in local has no data.nope: data has the keys a.b, e, f, items, n, no, s"))
      (should (equal (fails "nope")
                     "Response #0 in local has no nope: the body has the keys data, list"))
      (should (equal (fails "data.items.5")
                     "Response #0 in local has no data.items.5: data.items has 2 items"))
      (should (equal (fails "data.items.x")
                     "Response #0 in local has no data.items.x: data.items is an array, indexed from 0"))
      (should (equal (fails "data.s.x")
                     "Response #0 in local has no data.s.x: data.s is \"x y\", not an object or an array"))
      (should (equal (fails "data.e.x")
                     "Response #0 in local has no data.e.x: data.e has no keys")))
    ;; A body that is not JSON has no fields, but is itself.
    (devtools-saved-test--add 'local 500 "<html>oops</html>")
    (should (equal (devtools-saved-response 'last nil 'local) "<html>oops</html>"))
    (should (equal (devtools-saved-test--error (lambda () (devtools-saved-response 'last "id" 'local)))
                   "Response #2 in local is not JSON, so it has no fields"))
    (devtools-saved-add-response 'local (plist-put (devtools-saved-test--reply 200 "{\"a\": [1,") :truncated t))
    (should (string-match-p "is not JSON (its body was cut"
                            (devtools-saved-test--error (lambda () (devtools-saved-response 'last "a" 'local)))))
    (devtools-saved-add-response 'local (plist-put (devtools-saved-test--reply 200 "AAEC") :binary t))
    (should (equal (devtools-saved-test--error (lambda () (devtools-saved-response 'last nil 'local)))
                   "Response #4 in local has a binary body, not kept"))))

(ert-deftest devtools-saved-test-response-header-and-status ()
  (devtools-saved-test--fresh
    (devtools-saved-test--add 'local 201 "" '("Location" . "/orders/9") '("X-Count" . "2"))
    (should (equal (devtools-saved-response-header 'last "location" 'local) "/orders/9"))
    (should (equal (devtools-saved-response-header 0 'X-Count 'local) "2"))
    (should (equal (devtools-saved-test--error (lambda () (devtools-saved-response-header 0 "ETag" 'local)))
                   "Response #0 in local has no header ETag; it has Location, X-Count"))
    (should (eql (devtools-saved-response-status 'last 'local) 201))))

;;; Result sets

(ert-deftest devtools-saved-test-result ()
  (devtools-saved-test--fresh
    (devtools-saved-add-results
     'local "app" "select id, email, note from users"
     (devtools-test--response
      (devtools-test--table '("id" "Email" "note") '(("1" "a@x" nil) ("2" "b@x" "n")) 5)))
    (should (equal (devtools-saved-result 0 nil nil 'local) "1"))
    (should (equal (devtools-saved-result 'last 1 "Email" 'local) "b@x"))
    (should (equal (devtools-saved-result 'last 1 "email" 'local) "b@x"))
    (should (equal (devtools-saved-result 'last 1 2 'local) "n"))
    ;; Parameters are strings.
    (should (equal (devtools-saved-result "0" "1" "2" 'local) "n"))
    (cl-flet ((fails (row column) (devtools-saved-test--error (lambda () (devtools-saved-result 0 row column 'local)))))
      (should (equal (fails 0 "note") "Result set #0 in local is NULL at row 0, column note"))
      (should (equal (fails 2 0) "Result set #0 in local has no row 2: it has 2 rows, 0 to 1 fetched, of 5"))
      (should (equal (fails 0 "nope") "Result set #0 in local has no column nope; its columns are id, Email, note"))
      (should (equal (fails 0 3) "Result set #0 in local has no column 3; its columns are id, Email, note"))
      (should (string-match-p "the row is a number from 0, not -1" (fails -1 0))))
    (devtools-saved-add-results 'local "app" "select 1 where false"
                                (devtools-test--response (devtools-test--table '("a") nil)))
    (should (equal (devtools-saved-test--error (lambda () (devtools-saved-result 'last 0 0 'local)))
                   "Result set #1 in local has no row 0: it has no rows"))
    (should (equal (devtools-saved-test--error (lambda () (devtools-saved-result 5 0 0 'local)))
                   "No result set #5 in local (#0–#1)"))))

(ert-deftest devtools-saved-test-list ()
  (devtools-saved-test--fresh
    (devtools-saved-add-response 'local (devtools-saved-test--reply 201 "{}")
                                 :api "api" :method "POST" :url "http://api.test/orders"
                                 :description "Create an order")
    (devtools-saved-add-results 'local "app" "select id\n  from orders"
                                (devtools-test--response (devtools-test--table '("id") '(("1") ("2")))))
    (save-window-excursion (devtools-saved-list 'local))
    (with-current-buffer "*Saved: local*"
      (unwind-protect
          (let ((text (buffer-string)))
            (should (string-match-p "^  #0 +[0-9-]+ [0-9:]+  201  POST local/api http://api.test/orders  Create an order$" text))
            (should (string-match-p "^  #0 +[0-9-]+ [0-9:]+  local/app  2 rows  select id from orders$" text))
            ;; g shows what is kept now.
            (devtools-saved-clear t)
            (revert-buffer)
            (should (equal (buffer-string) "Responses\n  none\n\nResult sets\n  none\n")))
        (kill-buffer)))))

;;; On disk

(ert-deftest devtools-saved-test-persist ()
  (devtools-saved-test--fresh
    (devtools-saved-test--add 'local 201 "{\"id\": 7}" '("Location" . "/o/7"))
    (devtools-saved-test--add 'local 200 "é\n\"x\"")
    (devtools-saved-add-results 'local "app" "select 1, null"
                                (devtools-test--response (devtools-test--table '("n" "m") '(("1" nil)))))
    (devtools-saved-toggle-pin 'response 'local 0)
    ;; Readable by you only, written whole.
    (let ((directory (devtools-saved--directory 'response 'local)))
      (should (= (file-modes directory) #o700))
      (should (= (file-modes (file-name-directory (directory-file-name directory))) #o700))
      (dolist (file '("index.eld" "0.eld" "1.eld"))
        (should (= (file-modes (expand-file-name file directory)) #o600)))
      (should-not (directory-files directory nil "\\`\\.tmp-")))
    (should (file-exists-p (expand-file-name "local/results/0.eld" devtools-saved-directory)))
    ;; Another session reads them back, bodies when needed.
    (devtools-saved-test--restart
      (should (equal (devtools-saved-test--kept 'response 'local) '(1 0)))
      (should (devtools-saved-pinned-p 'response 'local 0))
      (should-not (devtools-saved-pinned-p 'response 'local 1))
      (should (equal (devtools-saved-number-text 'response 'local 0) "#0 pinned"))
      (should (equal (devtools-saved-response 0 "id" 'local) "7"))
      (should (equal (devtools-saved-response-header 0 "location" 'local) "/o/7"))
      (should (equal (devtools-saved-response 'last nil 'local) "é\n\"x\""))
      (should (equal (devtools-saved-result 0 0 "n" 'local) "1"))
      (should-error (devtools-saved-result 0 0 "m" 'local) :type 'user-error)
      ;; The status is in the index; the body in its file.
      (delete-file (devtools-saved--data-file 'response 'local 1))
      (setq devtools-saved--cache nil)
      (should (= (devtools-saved-response-status 1 'local) 200))
      (should (string-match-p "Response #1 in local: its file .* is missing or damaged"
                              (devtools-saved-test--error (lambda () (devtools-saved-response 1 nil 'local)))))
      ;; Numbers go on; clearing keeps the pinned ones.
      (should (= (devtools-saved-test--add 'local 200) 2))
      (should (equal (devtools-http-test--response-messages (devtools-saved-clear t))
                     '("Dropped 2 responses and 1 result set; 1 pinned kept")))
      (should (equal (devtools-saved-test--kept 'response 'local) '(0)))
      (should-not (file-exists-p (devtools-saved--data-file 'response 'local 2))))
    (devtools-saved-test--restart
      (should (equal (devtools-saved-test--kept 'response 'local) '(0)))
      (should (= (devtools-saved-test--add 'local 200) 3))
      (should (= (plist-get (aref (plist-get (devtools-saved-add-results
                                              'local "app" "select 2"
                                              (devtools-test--response (devtools-test--table '("n") '(("2")))))
                                             :results)
                                  0)
                            :saved)
                 1)))))

(ert-deftest devtools-saved-test-two-sessions ()
  (devtools-saved-test--fresh
    (should (= (devtools-saved-test--add 'local 200) 0))
    ;; Another Emacs adds one: this one reads the index again first.
    (devtools-saved-test--restart
      (should (= (devtools-saved-test--add 'local 201) 1)))
    (should (= (devtools-saved-response-status 'last 'local) 201))
    (should (= (devtools-saved-test--add 'local 202) 2))
    (devtools-saved-test--restart
      (should (equal (devtools-saved-test--kept 'response 'local) '(2 1 0))))))

(ert-deftest devtools-saved-test-damaged-index ()
  (devtools-saved-test--fresh
    (dotimes (_ 3) (devtools-saved-test--add 'local 200))
    (devtools-saved-delete 'response 'local 1)
    (devtools-saved-delete 'response 'local 2)
    (with-temp-file (expand-file-name "local/responses/index.eld" devtools-saved-directory)
      (insert "(:next 3 :entries ((:number"))
    (devtools-saved-test--restart
      ;; Found again from the files; the numbers after the highest left.
      (should (equal (devtools-saved-test--kept 'response 'local) '(0)))
      (should (string-match-p "index of the responses kept for local .* was damaged"
                              (cdar devtools-saved-test--warnings)))
      (should (= (devtools-saved-test--add 'local 200) 1)))))

;;; Pins and the limit

(ert-deftest devtools-saved-test-pins-and-limit ()
  (devtools-saved-test--fresh
    (let ((devtools-saved-responses-max 3))
      (dotimes (_ 3) (devtools-saved-test--add 'local 200))
      ;; At 95% of the limit, a warning, once.
      (should (equal (mapcar #'car devtools-saved-test--warnings) '((devtools saved))))
      (should (string-match-p "local keeps 3 responses of at most 3 .*devtools-saved-clear.*pinned ones are kept"
                              (cdar devtools-saved-test--warnings)))
      (devtools-saved-toggle-pin 'response 'local 0)
      ;; At the limit, the oldest one not pinned goes, with its file.
      (should (= (devtools-saved-test--add 'local 200) 3))
      (should (equal (devtools-saved-test--kept 'response 'local) '(3 2 0)))
      (should-not (file-exists-p (devtools-saved--data-file 'response 'local 1)))
      (should (string-match-p "oldest one not pinned is dropped for each new one, #1 first"
                              (cdar devtools-saved-test--warnings)))
      (should (= (devtools-saved-test--add 'local 200) 4))
      (should (equal (devtools-saved-test--kept 'response 'local) '(4 3 0)))
      (should (length= devtools-saved-test--warnings 2))
      ;; All pinned: the new one is not kept.
      (devtools-saved-toggle-pin 'response 'local 3)
      (devtools-saved-toggle-pin 'response 'local 4)
      (should-not (devtools-saved-test--add 'local 200))
      (should (string-match-p "all pinned.*new ones are not kept" (cdar devtools-saved-test--warnings)))
      (should (equal (devtools-saved-test--kept 'response 'local) '(4 3 0)))
      ;; Unpinned, one goes again; numbers were not used meanwhile.
      (devtools-saved-toggle-pin 'response 'local 3)
      (should (= (devtools-saved-test--add 'local 200) 5))
      (should (equal (devtools-saved-test--kept 'response 'local) '(5 4 0))))
    ;; Result sets have their own limit and warnings.
    (let ((devtools-saved-results-max 20))
      (dotimes (_ 18)
        (devtools-saved-add-results 'local "app" "select 1"
                                    (devtools-test--response (devtools-test--table '("n") '(("1"))))))
      (should-not (seq-some (lambda (warning) (string-match-p "result sets" (cdr warning)))
                            devtools-saved-test--warnings))
      (devtools-saved-add-results 'local "app" "select 1"
                                  (devtools-test--response (devtools-test--table '("n") '(("1")))))
      (should (string-match-p "local keeps 19 result sets of at most 20 (.devtools-saved-results-max.)"
                              (cdar devtools-saved-test--warnings))))))

(ert-deftest devtools-saved-test-pin-in-buffers ()
  (devtools-saved-test--fresh
    (let ((number (devtools-saved-test--add 'local 200 "{}")))
      (devtools-http-test--response-with-buffer nil
        (setq devtools-http-response--info (plist-put devtools-http-response--info :saved number))
        (devtools-http-test--response-show devtools-http-test--response-json)
        (should (eq (key-binding "t") #'devtools-http-response-toggle-pin))
        (devtools-http-response-toggle-pin)
        (should (string-match-p "  #0 pinned  sent " (devtools-http-response--header-line)))
        (devtools-http-response-toggle-pin)
        (should (string-match-p "  #0  sent " (devtools-http-response--header-line)))))
    (devtools-test--with-result
        (devtools-saved-add-results 'local "app" "select 1; select 2"
                                    (devtools-test--response (devtools-test--table '("a") '(("1")))
                                                             (devtools-test--table '("b") '(("2")))))
      ;; The result at point.
      (should (eq (key-binding "t") #'devtools-sql-result-toggle-pin))
      (devtools-sql-result-next-result)
      (devtools-sql-result--track-point)
      (devtools-sql-result-toggle-pin)
      (should (devtools-saved-pinned-p 'result 'local 1))
      (should-not (devtools-saved-pinned-p 'result 'local 0))
      (should (string-match-p "result 2/2: 1 row  #1 pinned  " (devtools-sql-result--header-line))))
    (devtools-test--with-result (devtools-test--response (devtools-test--table '("a") '(("1"))))
      (should (equal (devtools-saved-test--error #'devtools-sql-result-toggle-pin) "This result is not kept")))))

(ert-deftest devtools-saved-test-list-pin-and-delete ()
  (devtools-saved-test--fresh
    (dotimes (_ 2) (devtools-saved-test--add 'local 200))
    (save-window-excursion (devtools-saved-list 'local))
    (with-current-buffer "*Saved: local*"
      (unwind-protect
          (progn
            (goto-char (point-min))
            (search-forward "#0 ")
            (devtools-saved-list-toggle-pin)
            (should (string-match-p "^  #0 +pinned  " (buffer-string)))
            (should (devtools-saved-pinned-p 'response 'local 0))
            ;; A pinned one is deleted only once confirmed.
            (cl-letf (((symbol-function 'y-or-n-p) #'ignore))
              (devtools-saved-list-delete))
            (should (equal (devtools-saved-test--kept 'response 'local) '(1 0)))
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
              (devtools-saved-list-delete))
            (should (equal (devtools-saved-test--kept 'response 'local) '(1)))
            (should-not (file-exists-p (devtools-saved--data-file 'response 'local 0)))
            ;; Others without asking.
            (goto-char (point-min))
            (search-forward "#1 ")
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (error "Asked"))))
              (devtools-saved-list-delete))
            (should (equal (buffer-string) "Responses\n  none\n\nResult sets\n  none\n"))
            (should (= (devtools-saved-test--add 'local 200) 2)))
        (kill-buffer)))))

;;; In requests

(ert-deftest devtools-saved-test-request-template ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (devtools-saved-test--fresh
      (devtools-saved-test--add 'local 201 "{\"data\": {\"id\": 7, \"tags\": [\"a\"]}}" '("Location" . "/orders/7"))
      (devtools-saved-test--add 'local 200 "{\"data\": {\"id\": 8, \"tags\": []}}")
      (devtools-saved-test--add 'staging 200 "{\"data\": {\"id\": 99}}")
      (devtools-saved-add-results 'local "app" "select email from users"
                                  (devtools-test--response (devtools-test--table '("email") '(("a@x")))))
      (devtools-http-test--with-file "## Use
#@ n = 0
GET /orders/{{(response last \"data.id\")}}?s={{(response-status previous)}}&n={{(response {{n}} \"data.id\")}}
Location: {{(response-header first \"location\")}}

{\"email\": \"{{(result last 0 \"email\")}}\", \"tags\": {{(response 0 \"data\" \"tags\")}}}
#!

## Missing
GET /orders/{{(response 9 \"data.id\")}}
#!
"
        ;; The request's environment, local, not staging's.
        (devtools-http-test--goto "GET /orders/{{(response last")
        (let ((request (devtools-http-test--resolve)))
          (should (equal (plist-get request :url) "http://api.test/orders/8?s=201&n=7"))
          (should (equal (cdr (assoc "Location" (plist-get request :headers))) "/orders/7"))
          (should (equal (plist-get request :body) "{\"email\": \"a@x\", \"tags\": [\"a\"]}")))
        (devtools-http-test--goto "## Missing")
        (should (equal (devtools-http-test--error #'devtools-http-test--resolve)
                       "No response #9 in local (#0–#1)"))))))

;;; Header lines

(ert-deftest devtools-saved-test-header-lines ()
  (devtools-http-test--response-with-buffer nil
    (setq devtools-http-response--info (plist-put devtools-http-response--info :saved 3))
    (devtools-http-test--response-show devtools-http-test--response-json)
    (should (string-match-p "200 OK  [0-9]+ ms  7 B  #3" (devtools-http-response--header-line))))
  (devtools-saved-test--fresh
    (devtools-test--with-result
        (devtools-saved-add-results 'local "app" "select 1"
                                    (devtools-test--response (devtools-test--table '("n") '(("1") ("2")))))
      (should (string-match-p "app  2 rows  #0  " (devtools-sql-result--header-line))))
    (devtools-test--with-result
        (devtools-saved-add-results 'local "app" "select 1; update t set a = a; select 2"
                                    (devtools-test--response (devtools-test--table '("a") '(("1")))
                                                             (list :totalRows 0 :command "UPDATE 3")
                                                             (devtools-test--table '("b") '(("2")))))
      (should (equal (devtools-test--body)
                     "1/3  1 row  #1\n| a |\n|---|\n| 1 |\n\n2/3  UPDATE 3\n\n3/3  1 row  #2\n| b |\n|---|\n| 2 |\n"))
      (should (string-match-p "result 1/3: 1 row  #1  " (devtools-sql-result--header-line)))
      (devtools-sql-result-next-result)
      (devtools-sql-result--track-point)
      (should (string-match-p "result 2/3: UPDATE 3  [0-9.]+s" (devtools-sql-result--header-line)))
      (devtools-sql-result-next-result)
      (devtools-sql-result--track-point)
      (should (string-match-p "result 3/3: 1 row  #2  " (devtools-sql-result--header-line))))))

;;; Against devtools-server

(defvar devtools-saved-test--count 0
  "Requests the test server answered.")

(defun devtools-saved-test--respond (request)
  "Answer REQUEST with its path and a count as JSON; /slow not at all."
  (let ((path (and (string-match "\\`[A-Z]+ \\([^ ]+\\)" request) (match-string 1 request))))
    (unless (equal path "/slow")
      (devtools-http-test--reply
       "application/json"
       (format "{\"id\": %d, \"path\": \"%s\"}" (cl-incf devtools-saved-test--count) path)))))

(defun devtools-saved-test--send (description)
  "Send the request under DESCRIPTION; return the response buffer's state."
  (devtools-http-test--goto description)
  (save-window-excursion (devtools-http-send))
  (devtools-http-test--wait (get-buffer "*HTTP Response: local/api*")))

(ert-deftest devtools-saved-test-http-send ()
  (skip-unless (executable-find devtools-server-program))
  (setq devtools-saved-test--count 0)
  (devtools-saved-test--fresh
    (devtools-http-test--with-server #'devtools-saved-test--respond
      (insert "## First\nGET /orders\n#!\n\n## Second\nGET /orders/{{(response last \"id\")}}\n#!\n\n"
              "## Slow\n#@@ timeout = 300ms\nGET /slow\n#!\n")
      (should (eq (devtools-saved-test--send "## First") 'done))
      (should (string-match-p "  #0" (with-current-buffer response (devtools-http-response--header-line))))
      ;; The next request reads it.
      (should (eq (devtools-saved-test--send "## Second") 'done))
      (with-current-buffer response
        (should (string-match-p "GET http://127.0.0.1:[0-9]+/orders/1  200 OK .*  #1"
                                (devtools-http-response--header-line))))
      (should (equal (devtools-saved-response 'last "path" 'local) "/orders/1"))
      (let ((entry (car (devtools-saved--store-entries (devtools-saved--store 'response 'local)))))
        (should (equal (plist-get entry :description) "Second"))
        ;; The URL as written, its calls not made.
        (should (string-suffix-p "/orders/{{(response last \"id\")}}" (plist-get entry :url))))
      ;; g: a response of its own.
      (with-current-buffer response
        (save-window-excursion (devtools-http-response-rerun))
        (should (eq (devtools-http-test--wait (current-buffer)) 'done))
        (should (string-match-p "  #2" (devtools-http-response--header-line))))
      (should (equal (devtools-saved-response 'last "path" 'local) "/orders/2"))
      ;; No response, nothing kept; nor what devtools-http-fetch gets.
      (should (eq (devtools-saved-test--send "## Slow") 'error))
      (should-not (string-match-p "#[0-9]" (with-current-buffer response (devtools-http-response--header-line))))
      (devtools-http-fetch :url (concat base "/fetched"))
      (should (equal (devtools-saved-test--kept 'response 'local) '(2 1 0))))))

(defun devtools-saved-test--token ()
  "A cached token, for invalidate-on to drop."
  (devtools-http-cached 'devtools-saved-test--token "tok"))

(ert-deftest devtools-saved-test-http-resend ()
  (skip-unless (executable-find devtools-server-program))
  (let ((count 0)
        (devtools-http--cache (make-hash-table :test #'equal)))
    (devtools-saved-test--fresh
      (devtools-http-test--with-server
          (lambda (_)
            (if (= (cl-incf count) 1)
                "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
              (devtools-http-test--reply "application/json" "{\"ok\": true}")))
        (insert "## Resend\n#@@ invalidate-on = 401\n#@@ resend = true\nGET /r\nX-Token: {{(devtools-saved-test--token)}}\n#!\n")
        (should (eq (devtools-saved-test--send "## Resend") 'done))
        (should (= count 2))
        ;; Only the response shown is kept.
        (should (string-match-p "200 OK .*  #0  sent [0-9:]+  resent after 401"
                                (with-current-buffer response (devtools-http-response--header-line))))
        (should (equal (devtools-saved-test--kept 'response 'local) '(0)))
        (should (equal (devtools-saved-response 'last "ok" 'local) "true"))))))

;;; Against Postgres (DEVTOOLS_PG_PORT)

(ert-deftest devtools-saved-test-postgres ()
  (skip-unless (devtools-test--server-p))
  (devtools-saved-test--fresh
    (devtools-test--with-query-file
      (let ((result (devtools-test--run
                     "select 1 as id, 'a@x' as email; set application_name = 'devtools'; select null::text as e")))
        (with-current-buffer result
          (should (eq (plist-get devtools-sql-result--info :state) 'done))
          (should (string-prefix-p "1/3  1 row  #0\n" (devtools-test--body)))
          (should (string-match-p "\n2/3  SET\n" (devtools-test--body)))
          (should (string-match-p "\n3/3  1 row  #1\n" (devtools-test--body)))
          (should (string-match-p "result 1/3: 1 row  #0" (devtools-sql-result--header-line))))
        ;; From Elisp, in the command's environment: the query file's.
        (should (equal (devtools-saved-result 'previous 0 "email") "a@x"))
        (should (equal (devtools-saved-result 0 0 0) "1"))
        (should (equal (devtools-saved-test--error (lambda () (devtools-saved-result 'last 0 "e")))
                       "Result set #1 in local is NULL at row 0, column e"))
        ;; A failing run keeps nothing.
        (devtools-test--run "select nope from orders")
        (should (equal (devtools-saved-test--kept 'result 'local) '(1 0))))
      ;; g runs it again: new numbers.
      (let ((result (devtools-test--run "select id from orders order by id")))
        (with-current-buffer result
          (should (string-match-p "app  3 rows  #2" (devtools-sql-result--header-line)))
          (save-window-excursion (devtools-sql-result-rerun))
          (should (eq (devtools-test--wait-for-result result) 'done))
          (should (string-match-p "app  3 rows  #3" (devtools-sql-result--header-line))))
        (should (equal (devtools-saved-result 'last 2 "id" 'local) "3"))))))

;;; devtools-saved-responses-test.el ends here
