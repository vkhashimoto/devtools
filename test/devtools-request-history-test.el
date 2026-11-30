;;; devtools-request-history-test.el --- Tests for the HTTP and combined histories  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el and
;; test/devtools-http-test.el first for their helpers.  The HTTP history
;; (devtools-http-history.el) and the list of both histories
;; (devtools-history.el); the integration tests send requests to an HTTP
;; server run by Emacs itself.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-http-test
         (expand-file-name "devtools-http-test" (file-name-directory (or load-file-name buffer-file-name))))

(defmacro devtools-request-history-test--with-history (&rest body)
  "Run BODY with an empty HTTP history in a file of its own, recording requests."
  (declare (indent 0))
  `(let* ((devtools-http-history-file (make-temp-file "devtools-http-history" nil ".eld"))
          (devtools-http-history--entries nil)
          (devtools-http-history--loaded nil)
          (devtools-http-history--file-count 0)
          (devtools-http-send-functions '(devtools-http-history-add)))
     (unwind-protect (progn ,@body)
       (delete-file devtools-http-history-file)
       (dolist (name '("*HTTP History*" "*HTTP History Entry*"
                       "*Devtools History*" "*Devtools History Entry*"))
         (when-let* ((buffer (get-buffer name))) (kill-buffer buffer))))))

(defun devtools-request-history-test--entry (url &rest props)
  "An HTTP history entry for GET URL on local/api, with PROPS."
  (append props (list :time 1764400000.0 :profile 'local :api "api" :name nil
                      :method "GET" :url (concat "http://api.test" url)
                      :elapsed 0.25 :status 200 :size 120
                      :template (list :method "GET" :url url :headers nil :body nil
                                      :settings nil :parameters nil))))

(defun devtools-request-history-test--urls (entries)
  "Return the URLs of ENTRIES."
  (mapcar (lambda (entry) (plist-get entry :url)) entries))

(defun devtools-request-history-test--file-text ()
  "Return the text of the HTTP history file."
  (with-temp-buffer
    (insert-file-contents devtools-http-history-file)
    (buffer-string)))

(defun devtools-request-history-test--rows ()
  "Return the rows of the current history list, as lists of strings."
  (mapcar (lambda (row) (mapcar #'substring-no-properties (append (cadr row) nil)))
          tabulated-list-entries))

(defun devtools-request-history-test--inapt-keys (prefix)
  "Return the keys of the faded entries of the menu PREFIX, sorted."
  (transient--init-objects prefix nil nil)
  (sort (delq nil (mapcar (lambda (suffix) (and (oref suffix inapt) (oref suffix key)))
                          transient--suffixes))
        #'string<))

;;; The file

(ert-deftest devtools-request-history-test-file ()
  (devtools-request-history-test--with-history
    (let ((devtools-http-history-size 3))
      (devtools-http-history-add (devtools-request-history-test--entry "/a\nb"))
      ;; Saved on one line, readable by the user only, read back whole.
      (with-temp-buffer
        (insert-file-contents devtools-http-history-file)
        (should (= (count-lines (point-min) (point-max)) 1)))
      (should (= (file-modes devtools-http-history-file) #o600))
      (should (equal (devtools-http-history--read-file)
                     (list (devtools-request-history-test--entry "/a\nb"))))
      ;; Only the newest are kept; the file is trimmed now and then.
      (dotimes (i 13)
        (devtools-http-history-add (devtools-request-history-test--entry (format "/%d" i))))
      (should (equal (devtools-request-history-test--urls devtools-http-history--entries)
                     '("http://api.test/12" "http://api.test/11" "http://api.test/10")))
      (should (= (length (devtools-http-history--read-file)) 3))
      ;; A line cut off, as by a crash, is skipped, as are lines that are
      ;; no entries; the next entry still starts on a line of its own.
      (write-region "(:sql \"select 1\")\n(:method \"GET\" :url" nil devtools-http-history-file 'append 'silent)
      (devtools-http-history-add (devtools-request-history-test--entry "/after"))
      (should (equal (devtools-request-history-test--urls (devtools-http-history--read-file))
                     '("http://api.test/after" "http://api.test/12" "http://api.test/11"
                       "http://api.test/10")))
      ;; Another Emacs reads the same history.
      (let ((devtools-http-history--loaded nil))
        (devtools-http-history--load)
        (should (equal (plist-get (car devtools-http-history--entries) :url) "http://api.test/after")))))
  (devtools-request-history-test--with-history
    (let ((devtools-http-history-size 0))
      (devtools-http-history-add (devtools-request-history-test--entry "/a"))
      (should-not (devtools-http-history--read-file)))))

(ert-deftest devtools-request-history-test-mode-hook ()
  (let ((devtools-mode-was devtools-mode)
        (devtools-http-send-functions nil)
        (devtools-sql-run-functions nil)
        (display-buffer-alist nil)
        (mode-line-misc-info nil)
        (devtools--installed-display-rules nil))
    (unwind-protect
        (progn
          (devtools-mode 1)
          (should (equal devtools-http-send-functions '(devtools-http-history-add)))
          (should (equal devtools-sql-run-functions '(devtools-sql-history-add)))
          (devtools-mode 1)
          (should (equal devtools-http-send-functions '(devtools-http-history-add)))
          (devtools-mode -1)
          (should-not devtools-http-send-functions))
      (devtools-mode (if devtools-mode-was 1 -1)))))

;;; Entries

(ert-deftest devtools-request-history-test-description ()
  ;; A block's ## line is its description, in its template and its entry.
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (devtools-http-test--with-file "## Create an order\nPOST /orders\n#!\n\n##\nGET /x\n#!\n"
      (devtools-http-test--goto "POST")
      (let ((template (apply #'devtools-http-request-template (devtools-http--block-bounds))))
        (should (equal (plist-get template :description) "Create an order"))
        (should (equal (plist-get (devtools-http-send-entry '(:name "api") 'local nil nil
                                                            (list :template template) (float-time))
                                  :description)
                       "Create an order")))
      ;; An empty ## line describes nothing.
      (devtools-http-test--goto "GET /x")
      (let ((template (apply #'devtools-http-request-template (devtools-http--block-bounds))))
        (should-not (plist-get template :description))
        (should-not (plist-member (devtools-http-send-entry '(:name "api") 'local nil nil
                                                            (list :template template) (float-time))
                                  :description))))))

(ert-deftest devtools-request-history-test-request-text ()
  (let ((entry (devtools-request-history-test--entry
                "/orders"
                :text "## Create an order\n#@ customer = acme\nPOST /orders\n\n{}\n#!"
                :description "Create an order"
                :template '(:method "POST" :url "/orders?c={{(my-client)}}"
                            :headers (("Authorization" . "Bearer {{(my-token \"acme\")}}")
                                      ("Content-Type" . "application/json"))
                            :body "{\"customer\": \"acme\"}"
                            :settings (("timeout" . "5s") ("resend" . "true"))
                            :parameters (("customer" . "acme"))
                            :typed-timeout 2000))))
    ;; The template as a block, a typed timeout as a setting.
    (should (equal (devtools-http-history-request-text entry)
                   "## Create an order
#@@ resend = true
#@@ timeout = 2s
POST /orders?c={{(my-client)}}
Authorization: Bearer {{(my-token \"acme\")}}
Content-Type: application/json

{\"customer\": \"acme\"}
#!
"))
    (let ((kill-ring nil))
      (devtools-http-history-copy entry)
      (should (equal (car kill-ring) (devtools-http-history-request-text entry)))))
  ;; Without a block as written, nor headers or body.
  (should (equal (devtools-http-history-request-text (devtools-request-history-test--entry "/a"))
                 "##\nGET /a\n#!\n"))
  ;; The URL is the template's, joined to the base URL as written.
  (should (equal (devtools-http--template-url '(:url "/a/{{(f)}}" :settings (("base-url" . "http://{{(host)}}/v1/")))
                                              '(:base-url "http://api.test"))
                 "http://{{(host)}}/v1/a/{{(f)}}"))
  (should (equal (devtools-http--template-url '(:url "a") '(:base-url "http://api.test/v1"))
                 "http://api.test/v1/a"))
  (should (equal (devtools-http--template-url '(:url "{{(f)}}/a") '(:base-url "http://api.test"))
                 "{{(f)}}/a"))
  (should (equal (devtools-http--template-url '(:url "/a") '(:name "api")) "/a")))

(ert-deftest devtools-request-history-test-buffer ()
  (devtools-request-history-test--with-history
    (let ((devtools-profiles '((local) (prod :production t))))
      (devtools-http-history-add (devtools-request-history-test--entry "/orders" :time 1764400001.0))
      (devtools-http-history-add (devtools-request-history-test--entry
                                  "/users" :time 1764400002.0 :profile 'prod :status nil :size nil
                                  :error "connection refused"))
      (devtools-http-history-add (devtools-request-history-test--entry
                                  "/orders/7" :time 1764400003.0 :name "orders" :status 404
                                  :description "Order 7"))
      (save-window-excursion (devtools-http-history))
      (with-current-buffer "*HTTP History*"
        (should (equal (mapcar (lambda (row) (cdr row)) (devtools-request-history-test--rows))
                       '(("local/api/orders" "120 B" "0.25" "404" "Order 7" "GET http://api.test/orders/7")
                         ("prod/api" "" "0.25" "error" "" "GET http://api.test/users")
                         ("local/api" "120 B" "0.25" "200" "" "GET http://api.test/orders"))))
        (should (eq (get-text-property 0 'face (aref (cadr (nth 1 tabulated-list-entries)) 1))
                    'devtools-production))
        (devtools-http-history-filter-text "ORDERS")
        (should (= (length tabulated-list-entries) 2))
        (devtools-http-history-filter-environment "local")
        (should (= (length tabulated-list-entries) 2))
        (should (equal mode-line-process " [text \"ORDERS\", local]"))
        (devtools-http-history-filter-text "orders/7")
        (should (= (length tabulated-list-entries) 1))
        (devtools-http-history-clear-filters)
        (should (= (length tabulated-list-entries) 3))
        (should-not mode-line-process)
        ;; Delete the entry at point, from the file too, once confirmed.
        (goto-char (point-min))
        (search-forward "prod/api")
        (let (prompt)
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (p) (setq prompt p) nil)))
            (should-error (devtools-http-history-delete (tabulated-list-get-id)) :type 'user-error))
          (should (equal prompt "Delete the entry of prod/api, GET http://api.test/users? ")))
        (cl-letf (((symbol-function 'y-or-n-p) #'always))
          (devtools-http-history-delete (tabulated-list-get-id)))
        (should (= (length tabulated-list-entries) 2))
        (should (= (length (devtools-http-history--read-file)) 2))
        ;; A new entry shows in the open list.
        (devtools-http-history-add (devtools-request-history-test--entry "/new" :time 1764400004.0))
        (should (equal (car (last (car (devtools-request-history-test--rows))))
                       "GET http://api.test/new"))
        ;; D deletes them all, once confirmed.
        (cl-letf (((symbol-function 'yes-or-no-p) #'always))
          (devtools-http-history-clear))
        (should-not tabulated-list-entries)
        (should-not (file-exists-p devtools-http-history-file))))))

(ert-deftest devtools-request-history-test-menu ()
  (devtools-request-history-test--with-history
    (let ((devtools-profiles '((local))))
      (save-window-excursion (devtools-http-history))
      (with-current-buffer "*HTTP History*"
        ;; Empty: nothing to act on.
        (should (equal (devtools-request-history-test--inapt-keys 'devtools-http-history-dispatch)
                       '("D" "RET" "c" "k" "r" "v" "w")))
        (devtools-http-history-add (devtools-request-history-test--entry "/a"))
        (goto-char (point-min))
        ;; An entry not sent from a file: RET faded.
        (should (equal (devtools-request-history-test--inapt-keys 'devtools-http-history-dispatch)
                       '("RET" "c")))
        (devtools-http-history-add (devtools-request-history-test--entry "/b" :file "/tmp/x.http" :line 1))
        (goto-char (point-min))
        (devtools-http-history-filter-text "b")
        (should (equal (devtools-request-history-test--inapt-keys 'devtools-http-history-dispatch) nil))))))

(ert-deftest devtools-request-history-test-visit ()
  (should-error (devtools-http-history-visit (devtools-request-history-test--entry "/a")) :type 'user-error)
  (let* ((block "## Get\nGET /a\n#!")
         (file (make-temp-file "devtools-request" nil ".http" (concat "# api\n\n## Other\nGET /b\n#!\n\n" block "\n"))))
    (unwind-protect
        (save-window-excursion
          ;; Found by its text, though lines were added above it since.
          (devtools-http-history-visit (devtools-request-history-test--entry "/a" :file file :line 1 :text block))
          (should (equal buffer-file-name file))
          (should (equal (buffer-substring (point) (line-end-position)) "## Get"))
          ;; Changed since: the line it was on, saying so.
          (let ((messages (devtools-test--messages-after
                           (lambda ()
                             (devtools-http-history-visit
                              (devtools-request-history-test--entry "/a" :file file :line 3
                                                                    :text "## Gone\nGET /a\n#!"))))))
            (should (equal (buffer-substring (point) (line-end-position)) "## Other"))
            (should (member "The request changed since; this is the line it was on" messages)))
          (kill-buffer))
      (delete-file file)))
  (should-error (devtools-http-history-visit
                 (devtools-request-history-test--entry "/a" :file "/nonexistent/devtools/x.http" :line 1))
                :type 'user-error))

(ert-deftest devtools-request-history-test-entry-navigation ()
  (devtools-request-history-test--with-history
    (let ((devtools-profiles '((local))))
      (save-window-excursion
        (devtools-http-history-add (devtools-request-history-test--entry "/old" :time 1764400001.0))
        (devtools-http-history-add (devtools-request-history-test--entry "/new" :time 1764400002.0
                                                                         :resent 401 :timeout 5000))
        (devtools-http-history)
        (goto-char (point-min))
        (devtools-http-history-view (tabulated-list-get-id))
        (with-current-buffer "*HTTP History Entry*"
          (should (string-match-p "^Status +200$" (buffer-string)))
          (should (string-match-p "^Resent +after 401" (buffer-string)))
          (should (string-match-p "^Timeout +5s$" (buffer-string)))
          (should (string-match-p "^GET /new$" (buffer-string)))
          (should (eq (key-binding "n") #'devtools-http-history-entry-next))
          (devtools-http-history-entry-next)
          (should (equal (plist-get devtools-http-history--shown :url) "http://api.test/old"))
          (should-error (devtools-http-history-entry-next) :type 'user-error)
          (devtools-http-history-entry-previous)
          (should (equal (plist-get devtools-http-history--shown :url) "http://api.test/new")))
        ;; With the entry shown, n/p in the list show the entry they move to.
        (with-current-buffer "*HTTP History*"
          (devtools-http-history-next-line)
          (should (equal (plist-get (buffer-local-value 'devtools-http-history--shown
                                                        (get-buffer "*HTTP History Entry*"))
                                    :url)
                         "http://api.test/old")))))))

;;; Against devtools-server

(defvar devtools-request-history-test--count 0
  "How many values `devtools-request-history-test--token' made.")

(defun devtools-request-history-test--token (kind)
  "Return a new secret of KIND: a function for {{(...)}}."
  (format "%s-s3cret-%d" kind (cl-incf devtools-request-history-test--count)))

(defvar devtools-request-history-test--requests nil
  "Requests the test server got, newest first.")

(defun devtools-request-history-test--respond (request)
  "Answer REQUEST with its own text, or not at all for /slow."
  (push request devtools-request-history-test--requests)
  (unless (string-match-p "\\`GET /slow " request)
    (devtools-http-test--reply "text/plain" request)))

(ert-deftest devtools-request-history-test-record ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-request-history-test--with-history
    (let ((devtools-request-history-test--count 0)
          (devtools-request-history-test--requests nil))
      (devtools-http-test--with-server #'devtools-request-history-test--respond
        ;; The API adds an Authorization of its own, from auth-source.
        (nconc (car (devtools-env :http 'local)) (list :auth 'bearer))
        (append-to-file (format "machine 127.0.0.1 port %d login token password auth-s3cret\n"
                                (process-contact server :service))
                        nil (car auth-sources))
        (auth-source-forget-all-cached)
        (insert "## Orders
#@ client = acme
GET /orders?client={{client}}&sig={{(devtools-request-history-test--token \"sig\")}}
Authorization: Bearer {{(devtools-request-history-test--token \"auth\")}}
#!

## Health
GET /health
X-Key: {{(devtools-request-history-test--token \"key\")}}
#!

## Slow
#@@ timeout = 300ms
GET /slow
#!
")
        (dolist (block '("## Orders" "## Health" "## Slow"))
          (devtools-http-test--goto block)
          (save-window-excursion (devtools-http-send))
          (devtools-http-test--wait (get-buffer response)))
        (pcase-let ((`(,slow ,health ,orders) devtools-http-history--entries))
          (should (= (length devtools-http-history--entries) 3))
          ;; The secrets were sent...
          (should (string-match-p "^GET /orders\\?client=acme&sig=sig-s3cret-1 "
                                  (nth 2 devtools-request-history-test--requests)))
          (should (string-match-p "^Authorization: Bearer auth-s3cret-2\r$"
                                  (nth 2 devtools-request-history-test--requests)))
          (should (string-match-p "^Authorization: Bearer auth-s3cret\r$"
                                  (nth 1 devtools-request-history-test--requests)))
          ;; ...but not kept: calls as written, no Authorization of :auth.
          (should-not (string-search "s3cret" (devtools-request-history-test--file-text)))
          (should (equal (plist-get orders :url)
                         (concat base "/orders?client=acme&sig={{(devtools-request-history-test--token \"sig\")}}")))
          (should (equal (plist-get (plist-get orders :template) :headers)
                         '(("Authorization" . "Bearer {{(devtools-request-history-test--token \"auth\")}}"))))
          (should (equal (plist-get (plist-get health :template) :headers)
                         '(("X-Key" . "{{(devtools-request-history-test--token \"key\")}}"))))
          (should-not (plist-member (plist-get orders :template) :location))
          ;; Where and how it went.
          (should (equal (list (plist-get orders :profile) (plist-get orders :api) (plist-get orders :name)
                               (plist-get orders :method) (plist-get orders :status))
                         '(local "api" nil "GET" 200)))
          (should (equal (plist-get orders :file) buffer-file-name))
          (should (eql (plist-get orders :line) 1))
          (should (string-prefix-p "## Orders\n#@ client = acme\nGET" (plist-get orders :text)))
          (should (string-suffix-p "\n#!" (plist-get orders :text)))
          (should (> (plist-get orders :size) 0))
          (should (numberp (plist-get orders :elapsed)))
          (should (eql (plist-get health :line) 7))
          ;; A request that failed is recorded with its error.
          (should (string-match-p "timed out" (plist-get slow :error)))
          (should-not (plist-get slow :status))
          (should (eql (plist-get slow :timeout) 300))
          ;; r sends the template again, its calls made anew.
          (save-window-excursion (devtools-http-history-send orders))
          (should (eq (devtools-http-test--wait (get-buffer response)) 'done))
          (should (string-match-p "^GET /orders\\?client=acme&sig=sig-s3cret-4 "
                                  (car devtools-request-history-test--requests)))
          (should (string-match-p "^Authorization: Bearer auth-s3cret-5\r$"
                                  (car devtools-request-history-test--requests)))
          (let ((again (car devtools-http-history--entries)))
            (should (= (length devtools-http-history--entries) 4))
            (should (equal (plist-get again :template) (plist-get orders :template)))
            (should (equal (plist-get again :text) (plist-get orders :text)))
            (should (equal (plist-get again :file) buffer-file-name)))
          ;; No marker is kept; r passes the location without one, and
          ;; RET in the response buffer goes to the block.
          (should-not (string-search "marker" (devtools-request-history-test--file-text)))
          (let ((file buffer-file-name)
                (location (plist-get (buffer-local-value 'devtools-http-response--info
                                                         (get-buffer response))
                                     :location)))
            (should (equal location (list :file file :line 1 :text (plist-get orders :text))))
            (goto-char (point-max))
            (save-window-excursion
              (with-current-buffer response
                (devtools-http-response-visit-request))
              (should (equal buffer-file-name file))
              (should (looking-at "## Orders\n"))))
          ;; Its file gone, there is no location to go to.
          (should-not (devtools-http-history--location
                       (list :file (expand-file-name "gone.http" temporary-file-directory)
                             :line 1 :text "## Gone\nGET /\n#!")))
          ;; w copies the request as sent, calls as written.
          (let ((kill-ring nil))
            (devtools-http-history-copy orders)
            (should (equal (car kill-ring)
                           "## Orders\nGET /orders?client=acme&sig={{(devtools-request-history-test--token \"sig\")}}\nAuthorization: Bearer {{(devtools-request-history-test--token \"auth\")}}\n#!\n")))
          (should-not (string-search "s3cret" (devtools-request-history-test--file-text)))
          ;; Its API gone from the profiles, it cannot be sent again.
          (let ((devtools-profiles '((local))))
            (should (string-match-p "local/api is no longer in the profiles"
                                    (cadr (should-error (devtools-http-history-send orders)
                                                        :type 'user-error))))))))))

;;; Both histories

(ert-deftest devtools-request-history-test-combined ()
  (devtools-test--with-history
    (devtools-request-history-test--with-history
      (let ((devtools-profiles '((local) (prod))))
        (devtools-sql-history-add (devtools-test--entry "--# One\nselect 1" :time 1764400001.0
                                                        :description "One"))
        (devtools-http-history-add (devtools-request-history-test--entry "/a" :time 1764400002.0))
        (devtools-sql-history-add (devtools-test--entry "select * from users" :time 1764400003.0
                                                        :profile 'prod
                                                        :export '(:format "csv" :file "/tmp/u.csv")))
        (devtools-http-history-add (devtools-request-history-test--entry "/b" :time 1764400004.0
                                                                         :file "/tmp/b.http" :line 1
                                                                         :description "B"))
        (save-window-excursion (devtools-history))
        (with-current-buffer "*Devtools History*"
          ;; Merged by time, newest first, a Kind column saying which.
          (should (equal (mapcar #'cdr (devtools-request-history-test--rows))
                         '(("HTTP" "local/api" "0.25" "200" "B" "GET http://api.test/b")
                           ("SQL" "prod/app" "0.25" "→ csv" "" "select * from users")
                           ("HTTP" "local/api" "0.25" "200" "" "GET http://api.test/a")
                           ("SQL" "local/app" "0.25" "SELECT 3" "One" "select 1"))))
          ;; Each key acts as the row's own history does.
          (let (called)
            (cl-letf (((symbol-function 'devtools-sql-history-run) (lambda (e) (push (list 'sql e) called)))
                      ((symbol-function 'devtools-http-history-send) (lambda (e) (push (list 'http e) called)))
                      ((symbol-function 'devtools-sql-history-visit) (lambda (e) (push (list 'sql-visit e) called)))
                      ((symbol-function 'devtools-http-history-visit) (lambda (e) (push (list 'http-visit e) called))))
              (goto-char (point-min))
              (devtools-history-run (tabulated-list-get-id))
              (devtools-history-visit (tabulated-list-get-id))
              (forward-line 1)
              (devtools-history-run (tabulated-list-get-id))
              (devtools-history-visit (tabulated-list-get-id)))
            (should (equal (mapcar (lambda (call) (list (car call) (plist-get (cadr call) :time)))
                                   (reverse called))
                           '((http 1764400004.0) (http-visit 1764400004.0)
                             (sql 1764400003.0) (sql-visit 1764400003.0)))))
          (let ((kill-ring nil))
            (goto-char (point-min))
            (devtools-history-copy (tabulated-list-get-id))
            (should (equal (car kill-ring) "## B\nGET /b\n#!\n"))
            (forward-line 1)
            (devtools-history-copy (tabulated-list-get-id))
            (should (equal (car kill-ring) "select * from users")))
          ;; Exports' keys act on exports of queries only.
          (goto-char (point-min))
          (should (equal (devtools-request-history-test--inapt-keys 'devtools-history-dispatch)
                         '("c" "e" "o")))
          (should (string-match-p "HTTP request, not an export"
                                  (cadr (should-error (devtools-history-open-export (tabulated-list-get-id))
                                                      :type 'user-error))))
          (should-error (devtools-history-export-again (tabulated-list-get-id)) :type 'user-error)
          (forward-line 1)
          (should (equal (devtools-request-history-test--inapt-keys 'devtools-history-dispatch)
                         '("RET" "c")))
          (forward-line 1)
          (should (equal (devtools-request-history-test--inapt-keys 'devtools-history-dispatch)
                         '("RET" "c" "e" "o")))
          ;; Filters, over both kinds.
          (devtools-history-filter-text "users")
          (should (equal (mapcar #'cadr (devtools-request-history-test--rows)) '("SQL")))
          (devtools-history-filter-text "api.test/a")
          (should (equal (mapcar #'cadr (devtools-request-history-test--rows)) '("HTTP")))
          (devtools-history-clear-filters)
          (devtools-history-filter-environment "local")
          (should (equal (mapcar #'cadr (devtools-request-history-test--rows)) '("HTTP" "HTTP" "SQL")))
          (should (equal mode-line-process " [local]"))
          (devtools-history-clear-filters)
          (devtools-history-filter-exports)
          (should (equal (mapcar #'cadr (devtools-request-history-test--rows)) '("SQL")))
          (devtools-history-clear-filters)
          ;; v shows either kind; n/p there move along this list.
          (save-window-excursion
            (goto-char (point-min))
            (devtools-history-view (tabulated-list-get-id))
            (with-current-buffer "*Devtools History Entry*"
              (should (string-match-p "^API +local/api$" (buffer-string)))
              (devtools-history-entry-next)
              (should (string-match-p "^Datasource +prod/app$" (buffer-string)))
              (should (string-match-p "^Export +csv to /tmp/u.csv" (buffer-string)))
              (devtools-history-entry-next 2)
              (should (equal (plist-get devtools-history--shown :sql) "--# One\nselect 1"))
              (should-error (devtools-history-entry-next) :type 'user-error)
              (devtools-history-entry-previous)
              (should (equal (plist-get devtools-history--shown :url) "http://api.test/a"))))
          ;; Either history changing refreshes this list.
          (devtools-http-history-add (devtools-request-history-test--entry "/c" :time 1764400005.0))
          (devtools-sql-history-add (devtools-test--entry "select 2" :time 1764400006.0))
          (should (equal (mapcar (lambda (row) (car (last row))) (seq-take (devtools-request-history-test--rows) 2))
                         '("select 2" "GET http://api.test/c")))
          ;; k deletes from the row's own history.
          (goto-char (point-min))
          (forward-line 1)
          (cl-letf (((symbol-function 'y-or-n-p) #'always))
            (devtools-history-delete (tabulated-list-get-id)))
          (should (= (length tabulated-list-entries) 5))
          (should (= (length (devtools-http-history--read-file)) 2))
          (should (= (length (devtools-sql-history--read-file)) 3))
          ;; D deletes both.
          (cl-letf (((symbol-function 'yes-or-no-p) #'always))
            (devtools-history-clear))
          (should-not tabulated-list-entries)
          (should-not (devtools-http-history--read-file))
          (should-not (devtools-sql-history--read-file)))))))

(provide 'devtools-request-history-test)
;;; devtools-request-history-test.el ends here
