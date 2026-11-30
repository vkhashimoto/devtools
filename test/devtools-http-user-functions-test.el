;;; devtools-http-user-functions-test.el --- Tests for functions in requests  -*- lexical-binding: t; -*-

;; Run with run-tests.sh.  {{(...)}} calls, devtools-http-fetch, the
;; cache and invalidate-on/resend; the integration tests send requests,
;; and fetch tokens, from an HTTP server run by Emacs itself.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-http-test
         (expand-file-name "devtools-http-test" (file-name-directory (or load-file-name buffer-file-name))))

(defun devtools-http-user-functions-test--echo (&rest args)
  "Return ARGS as text: a function for {{(...)}}."
  (format "%S" args))

(defun devtools-http-user-functions-test--template ()
  "Return the template of the request of the block at point."
  (apply #'devtools-http-request-template (devtools-http--block-bounds)))

(defun devtools-http-user-functions-test--header (request name)
  "Return the value of the header NAME of REQUEST."
  (cdr (assoc-string name (plist-get request :headers) t)))

;;; Calls

(ert-deftest devtools-http-user-functions-test-template ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (devtools-http-test--with-file "## A
#@ client = acme corp
#@ path = x
GET /{{path}}/{{(devtools-http-user-functions-test--echo {{client}} \"lit }}\" 42 sym :k)}}
X-Client: {{( devtools-http-user-functions-test--echo  {{client}} ) }}

{\"c\": \"{{client}}\", \"n\": {{(identity 1.5)}}, \"s\": \"{{(devtools-http-user-functions-test--echo \"{{client}}\")}}\"}
#!
"
      (devtools-http-test--goto "GET")
      ;; Parameters replaced, even in calls, each one string; the calls
      ;; kept for when the request is sent.
      (let ((template (devtools-http-user-functions-test--template)))
        (should (equal (plist-get template :url)
                       "/x/{{(devtools-http-user-functions-test--echo \"acme corp\" \"lit }}\" 42 sym :k)}}"))
        (should (equal (plist-get template :headers)
                       '(("X-Client" . "{{(devtools-http-user-functions-test--echo \"acme corp\")}}"))))
        (should (equal (plist-get template :body)
                       "{\"c\": \"acme corp\", \"n\": {{(identity 1.5)}}, \"s\": \"{{(devtools-http-user-functions-test--echo \"{{client}}\")}}\"}"))
        (should (equal (assoc "client" (plist-get template :parameters)) '("client" . "acme corp"))))
      (let ((request (devtools-http-test--resolve)))
        (should (equal (plist-get request :url)
                       "http://api.test/x/(\"acme corp\" \"lit }}\" 42 sym :k)"))
        (should (equal (devtools-http-user-functions-test--header request "X-Client") "(\"acme corp\")"))
        ;; A number returned is formatted; a string argument is literal.
        (should (equal (plist-get request :body)
                       "{\"c\": \"acme corp\", \"n\": 1.5, \"s\": \"(\"{{client}}\")\"}"))))))

(ert-deftest devtools-http-user-functions-test-call-errors ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (pcase-dolist (`(,line . ,message)
                   '(("GET /{{(f (g))}}" . "Arguments are strings, numbers, symbols or {{name}}, in the URL")
                     ("GET /a\nX: {{(f \"x\"" . "Unbalanced or invalid call in the header X")
                     ("GET /a\nX: {{(f) x}}" . "No }} after the call in the header X: {{(f) x}}")
                     ("GET /{{(1 2)}}" . "Not a function call")
                     ("GET /{{(f {{nope}})}}" . "No value for the parameter nope;")
                     ("GET /a\nX: {{(devtools-http-no-such-function)}}"
                      . "Unknown function `devtools-http-no-such-function' in the header X")
                     ("GET /{{(identity nil)}}" . "`identity' returned nil in the URL, not a string")
                     ("GET /{{(identity sym)}}" . "`identity' returned sym in the URL")
                     ("GET /a\n\n{{(car \"x\")}}" . "(car \"x\") in the body failed: Wrong type argument")
                     ("GET /{{(user-error \"No token for %s\" \"acme\")}}" . "\\`No token for acme\\'")))
      (devtools-http-test--with-file (format "## A\n%s\n#!\n" line)
        (should (string-match-p (if (string-prefix-p "\\`" message) message (regexp-quote (format-message message)))
                                (devtools-http-test--error #'devtools-http-test--resolve)))))))

(ert-deftest devtools-http-user-functions-test-authinfo ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (with-temp-buffer
      (insert "machine other.test login alice password a1\nmachine other.test login bob password b2\n")
      (append-to-file (point-min) (point-max) (car auth-sources)))
    (auth-source-forget-all-cached)
    (devtools-http-test--with-file "## A
#@ who = bob
GET /a
X-Default: {{(authinfo)}}
X-Host: {{(authinfo \"other.test\")}}
X-Login: {{(authinfo other.test {{who}})}}
#!

## Missing
GET /b
X: {{(authinfo \"missing.test\" \"carol\")}}
#!

## In the URL
GET /{{(authinfo)}}
#!
"
      (devtools-http-test--goto "GET /a")
      (let ((request (devtools-http-test--resolve)))
        ;; Without a host, the request's.
        (should (equal (devtools-http-user-functions-test--header request "X-Default") "t0k"))
        (should (equal (devtools-http-user-functions-test--header request "X-Host") "a1"))
        (should (equal (devtools-http-user-functions-test--header request "X-Login") "b2")))
      (devtools-http-test--goto "GET /b")
      (should (string-match-p "No credentials for missing.test carol in auth-source; add: machine missing.test login carol password"
                              (devtools-http-test--error #'devtools-http-test--resolve)))
      ;; The URL is not known while it is being made.
      (devtools-http-test--goto "GET /{{")
      (should (string-match-p "(authinfo) takes the host the request goes to"
                              (devtools-http-test--error #'devtools-http-test--resolve))))))

(ert-deftest devtools-http-user-functions-test-settings ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (devtools-http-test--with-file "#@@ timeout = {{(identity \"5s\")}}

## A
#@ base-url = http://param.test
#@ host = block.test
#@@ base-url = http://{{(identity {{host}})}}/v1
POST /a
X-Base: {{(setting \"base-url\")}}
X-Timeout: {{(setting timeout)}}
X-Auth: {{(setting \"auth\")}}
X-Resend: {{(setting \"resend\")}}

{{base-url}}
#!

## Itself
#@@ base-url = {{(setting \"base-url\")}}
GET /b
#!

## Unknown
GET /c
X: {{(setting \"retries\")}}
#!

## Invalid
#@@ auth = {{(identity \"token\")}}
GET /d
#!
"
      ;; Settings' calls are made, and setting gives their values after
      ;; overrides; a parameter named base-url is just a parameter.
      (devtools-http-test--goto "POST")
      (let ((request (devtools-http-test--resolve)))
        (should (equal (plist-get request :url) "http://block.test/v1/a"))
        (should (eql (plist-get request :timeout) 5000))
        (should (equal (mapcar (lambda (name) (devtools-http-user-functions-test--header request name))
                               '("X-Base" "X-Timeout" "X-Auth" "X-Resend"))
                       '("http://block.test/v1" "5s" "none" "false")))
        (should (equal (plist-get request :body) "http://param.test")))
      (dolist (case '(("GET /b" . "#@@ base-url needs its own value")
                      ("GET /c" . "Unknown setting retries")
                      ("GET /d" . "Invalid #@@ auth `token'")))
        (devtools-http-test--goto (car case))
        (should (string-match-p (regexp-quote (format-message (cdr case)))
                                (devtools-http-test--error #'devtools-http-test--resolve))))))
  (devtools-http-test--with-profiles '((:name "api"))
    (devtools-http-test--with-file "## A\nGET http://api.test/a\nX: {{(setting \"base-url\")}}\n#!\n"
      (should (string-match-p "The setting base-url has no value"
                              (devtools-http-test--error #'devtools-http-test--resolve))))))

(defvar devtools-http-user-functions-test--seen nil
  "What `devtools-http-user-functions-test--context' saw.")

(defun devtools-http-user-functions-test--context ()
  "Note what a function sees of the request being made."
  (setq devtools-http-user-functions-test--seen
        (list (devtools-http-parameter "Client") (devtools-http-parameter "nope")
              (devtools-http-setting "base-url") (devtools-http-setting 'insecure)
              (plist-get devtools-http-context :profile)
              (plist-get (plist-get devtools-http-context :api) :name)
              (plist-get devtools-http-context :method)
              (plist-get devtools-http-context :url)
              (plist-get devtools-http-context :parameters)
              (plist-get (plist-get devtools-http-context :settings) :timeout)
              (plist-get (plist-get devtools-http-context :template) :url)))
  "ok")

(ert-deftest devtools-http-user-functions-test-context ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test" :insecure t))
    (devtools-http-test--with-file "## A
#@ client = acme
#@@ timeout = 2s
PUT /a/{{client}}
X: {{(devtools-http-user-functions-test--context)}}
#!
"
      (setq devtools-http-parameters-bound '(("client" . "globex") ("region" . "eu")))
      (should (equal (devtools-http-user-functions-test--header (devtools-http-test--resolve) "X") "ok"))
      (should (equal devtools-http-user-functions-test--seen
                     '("acme" nil "http://api.test" "true" local "api" "PUT" "http://api.test/a/acme"
                       (("client" . "acme") ("region" . "eu")) 2000 "/a/acme")))))
  ;; Outside a request, nothing to read.
  (should-not (devtools-http-parameter "client"))
  (should-not (devtools-http-setting "base-url")))

;;; Cache

(defvar devtools-http-user-functions-test--count 0
  "How many values the cached test functions computed.")

(defvar devtools-http-user-functions-test--ttl nil
  "TTL of `devtools-http-user-functions-test--token'.")

(defun devtools-http-user-functions-test--token (&optional who)
  "Return a new token for WHO and the parameter client, cached."
  (devtools-http-cached 'devtools-http-user-functions-test--token :ttl devtools-http-user-functions-test--ttl
    (format "%s-%d-%s" (or who "") (cl-incf devtools-http-user-functions-test--count)
            (devtools-http-parameter "client"))))

(defun devtools-http-user-functions-test--base ()
  "Return the base URL and a count, cached."
  (devtools-http-cached 'devtools-http-user-functions-test--base
    (format "%s#%d" (devtools-http-setting "base-url") (cl-incf devtools-http-user-functions-test--count))))

(defun devtools-http-user-functions-test--outer ()
  "Return a token in a value of its own, both cached."
  (devtools-http-cached 'devtools-http-user-functions-test--outer
    (format "outer(%s)#%d" (devtools-http-user-functions-test--token)
            (cl-incf devtools-http-user-functions-test--count))))

(defmacro devtools-http-user-functions-test--with-cache (&rest body)
  "Run BODY with an empty cache, and the count of computed values at 0."
  (declare (indent 0))
  `(let ((devtools-http--cache (make-hash-table :test #'equal))
         (devtools-http-user-functions-test--count 0)
         (devtools-http-user-functions-test--ttl nil))
     ,@body))

(defun devtools-http-user-functions-test--headers ()
  "Return the values of the X- headers of the request of the block at point."
  (mapcar #'cdr (seq-filter (lambda (header) (string-prefix-p "X-" (car header)))
                            (plist-get (devtools-http-test--resolve) :headers))))

(ert-deftest devtools-http-user-functions-test-cache-args-and-parameters ()
  (devtools-http-user-functions-test--with-cache
    (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
      (devtools-http-test--with-file "## A
GET /a
X-T: {{(devtools-http-user-functions-test--token)}}
X-U: {{(devtools-http-user-functions-test--token \"u\")}}
#!
"
        (setq devtools-http-parameters-bound '(("client" . "acme")))
        ;; One value per arguments, reused.
        (should (equal (devtools-http-user-functions-test--headers) '("-1-acme" "u-2-acme")))
        (should (equal (devtools-http-user-functions-test--headers) '("-1-acme" "u-2-acme")))
        (should (length= (plist-get (devtools-http-test--resolve) :cached) 2))
        ;; Not when a parameter it read changed; the old values are kept.
        (setq devtools-http-parameters-bound '(("client" . "globex")))
        (should (equal (devtools-http-user-functions-test--headers) '("-3-globex" "u-4-globex")))
        (setq devtools-http-parameters-bound '(("client" . "acme")))
        (should (equal (devtools-http-user-functions-test--headers) '("-1-acme" "u-2-acme")))
        ;; Per environment.
        (should (equal (mapcar #'car (hash-table-keys devtools-http--cache))
                       '(devtools-http-user-functions-test--token devtools-http-user-functions-test--token)))
        (should (equal (seq-uniq (mapcar #'cadr (hash-table-keys devtools-http--cache))) '(local)))
        ;; Until cleared.
        (devtools-http-clear-cache)
        (should (zerop (hash-table-count devtools-http--cache)))
        (should (equal (devtools-http-user-functions-test--headers) '("-5-acme" "u-6-acme")))
        ;; Outside a request, nothing is cached.
        (should (equal (devtools-http-user-functions-test--token "x") "x-7-nil"))
        (should (equal (devtools-http-user-functions-test--token "x") "x-8-nil"))
        (should (= (hash-table-count devtools-http--cache) 2))))))

(ert-deftest devtools-http-user-functions-test-cache-ttl ()
  (devtools-http-user-functions-test--with-cache
    (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
      (devtools-http-test--with-file "## A\nGET /a\nX-T: {{(devtools-http-user-functions-test--token)}}\n#!\n"
        (setq devtools-http-user-functions-test--ttl 0.2)
        (should (equal (devtools-http-user-functions-test--headers) '("-1-nil")))
        (should (equal (devtools-http-user-functions-test--headers) '("-1-nil")))
        (sleep-for 0.3)
        (should (equal (devtools-http-user-functions-test--headers) '("-2-nil")))
        ;; The expired value is gone.
        (should (length= (car (hash-table-values devtools-http--cache)) 1))))))

(ert-deftest devtools-http-user-functions-test-cache-settings-and-nesting ()
  (devtools-http-user-functions-test--with-cache
    (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
      (devtools-http-test--with-file "## One
#@@ base-url = http://one.test
GET /a
X-B: {{(devtools-http-user-functions-test--base)}}
#!

## Two
#@@ base-url = http://two.test
GET /a
X-B: {{(devtools-http-user-functions-test--base)}}
#!

## Outer
GET /a
X-O: {{(devtools-http-user-functions-test--outer)}}
#!
"
        ;; A setting read: reused only while its value is the same.
        (devtools-http-test--goto "## One")
        (should (equal (devtools-http-user-functions-test--headers) '("http://one.test#1")))
        (devtools-http-test--goto "## Two")
        (should (equal (devtools-http-user-functions-test--headers) '("http://two.test#2")))
        (devtools-http-test--goto "## One")
        (should (equal (devtools-http-user-functions-test--headers) '("http://one.test#1")))
        ;; A cached value using another depends on what that one read.
        (devtools-http-test--goto "## Outer")
        (setq devtools-http-parameters-bound '(("client" . "acme")))
        (should (equal (devtools-http-user-functions-test--headers) '("outer(-3-acme)#4")))
        (let ((request (devtools-http-test--resolve)))
          (should (equal (devtools-http-user-functions-test--header request "X-O") "outer(-3-acme)#4"))
          ;; Reused, it still marks the request with both.
          (should (length= (plist-get request :cached) 2))
          (should (= (devtools-http--drop-cached (plist-get request :cached)) 2)))
        (should (equal (devtools-http-user-functions-test--headers) '("outer(-5-acme)#6")))
        (setq devtools-http-parameters-bound '(("client" . "globex")))
        (should (equal (devtools-http-user-functions-test--headers) '("outer(-7-globex)#8")))))))

(ert-deftest devtools-http-user-functions-test-invalidate-match ()
  (devtools-http-user-functions-test--with-cache
    (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
      (devtools-http-test--with-file "## A
#@@ invalidate-on = 401, 5xx (devtools-http-test--expired-p \"x\")
GET /a
X-T: {{(devtools-http-user-functions-test--token)}}
#!

## Nothing cached
#@@ invalidate-on = 401
GET /b
#!
"
        (cl-flet ((reply (status &optional (body ""))
                    (list :status status :headers [["Content-Type" "text/plain"]] :body body
                          :binary :json-false)))
          (let ((request (devtools-http-test--resolve)))
            (should (equal (plist-get request :invalidate-on)
                           '(401 5xx (devtools-http-test--expired-p "x"))))
            (should-not (devtools-http--invalidate request (reply 200)))
            (should-not (devtools-http--invalidate request (reply 403)))
            (should (= (hash-table-count devtools-http--cache) 1))
            (dolist (reply (list (reply 401) (reply 503) (reply 200 "token expired")))
              (should (eql (devtools-http--invalidate request reply) 1))
              (should (zerop (hash-table-count devtools-http--cache)))
              ;; Dropped already: nothing more to drop.
              (should (eql (devtools-http--invalidate request reply) 0))
              (setq request (devtools-http-test--resolve)))
            ;; The function gets the response and the request.
            (let (seen)
              (cl-letf (((symbol-function 'devtools-http-test--expired-p)
                         (lambda (response request &rest args) (setq seen (list response request args)) nil)))
                (devtools-http--invalidate request (reply 200 "{\"a\": 1}")))
              (should (equal (plist-get (car seen) :headers) '(("Content-Type" . "text/plain"))))
              (should (equal (gethash "a" (plist-get (car seen) :json)) 1))
              (should (eq (nth 1 seen) request))
              (should (equal (nth 2 seen) '("x"))))))
        ;; A request that used no cached value has nothing to drop.
        (devtools-http-test--goto "GET /b")
        (should-not (devtools-http--invalidate (devtools-http-test--resolve)
                                               '(:status 401 :headers [] :body "")))
        (should (string-match-p (format-message "Unknown function `nope-p' in #@@ invalidate-on")
                                (progn (goto-char (point-max))
                                       (insert "\n## C\n#@@ invalidate-on = (nope-p)\nGET /c\n#!\n")
                                       (devtools-http-test--goto "GET /c")
                                       (devtools-http-test--error #'devtools-http-test--resolve))))))))

;;; Against devtools-server

(defvar devtools-http-user-functions-test--requests nil
  "Requests the test server got, newest first.")

(defun devtools-http-user-functions-test--reply (status body &optional type)
  "Return an HTTP response of STATUS with BODY of TYPE, text/plain by default."
  (format "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
          status (if (< status 400) "OK" "Error") (or type "text/plain") (string-bytes body) body))

(defun devtools-http-user-functions-test--respond (request)
  "Answer REQUEST as a token endpoint (.../token) and an API would."
  (push request devtools-http-user-functions-test--requests)
  (let ((path (and (string-match "\\`[A-Z]+ \\([^ ]+\\)" request) (match-string 1 request))))
    (cond ((string-suffix-p "/token" path)
           (devtools-http-user-functions-test--reply
            200 (format "{\"access_token\": \"tok-%d\"}" (length (devtools-http-user-functions-test--paths "/token")))
            "application/json"))
          ((string-suffix-p "/401" path) (devtools-http-user-functions-test--reply 401 "unauthorized"))
          ((string-suffix-p "/503" path) (devtools-http-user-functions-test--reply 503 "unavailable"))
          ((string-suffix-p "/expired" path) (devtools-http-user-functions-test--reply 200 "token expired"))
          (t (devtools-http-user-functions-test--reply 200 request)))))

(defun devtools-http-user-functions-test--paths (suffix)
  "Return the request lines the test server got for a path ending in SUFFIX, oldest first."
  (seq-filter (lambda (line) (string-match-p (concat (regexp-quote suffix) " HTTP/") line))
              (mapcar (lambda (request) (car (split-string request "\r\n")))
                      (reverse devtools-http-user-functions-test--requests))))

(defun devtools-http-user-functions-test--fetch-token ()
  "Fetch a token from the relative /token, cached."
  (devtools-http-cached 'devtools-http-user-functions-test--fetch-token
    (gethash "access_token"
             (plist-get (devtools-http-fetch
                         :url "/token"
                         :form `(("grant_type" . "client_credentials")
                                 ("client" . ,(devtools-http-parameter "client"))))
                        :json))))

(defvar devtools-http-user-functions-test--flaky 0
  "How many times `devtools-http-user-functions-test--flaky' ran.")

(defun devtools-http-user-functions-test--flaky ()
  "Return a value, cached, the first time; fail the next ones."
  (devtools-http-cached 'devtools-http-user-functions-test--flaky
    (if (= (cl-incf devtools-http-user-functions-test--flaky) 1)
        "first"
      (error "Token service down"))))

(defun devtools-http-user-functions-test--send (block)
  "Send the request of BLOCK, the line starting it; return the response buffer's state."
  (devtools-http-test--goto block)
  (save-window-excursion (devtools-http-send))
  (devtools-http-test--wait (get-buffer "*HTTP Response: local/api*")))

(defmacro devtools-http-user-functions-test--with-server (text &rest body)
  "Run BODY in a request file holding TEXT, its BASE replaced by the server's URL."
  (declare (indent 1))
  `(devtools-http-user-functions-test--with-cache
     (let ((devtools-http-user-functions-test--requests nil)
           (devtools-http-user-functions-test--flaky 0))
       (devtools-http-test--with-server #'devtools-http-user-functions-test--respond
         (insert (string-replace "BASE" base ,text))
         ,@body))))

(ert-deftest devtools-http-user-functions-test-fetch ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-user-functions-test--with-server "#@@ base-url = BASE/v2

## Token
#@ client = acme corp
GET /api/ok
Authorization: Bearer {{(devtools-http-user-functions-test--fetch-token)}}
#!
"
    (should (eq (devtools-http-user-functions-test--send "## Token") 'done))
    ;; The relative URL joined to the base URL after overrides; the form
    ;; URL-encoded.
    (let ((token (car (devtools-http-user-functions-test--paths "/token"))))
      (should (equal token "POST /v2/token HTTP/1.1")))
    (let ((request (car (last devtools-http-user-functions-test--requests))))
      (should (string-match-p "^Content-Type: application/x-www-form-urlencoded\r$" request))
      (should (string-suffix-p "\r\n\r\ngrant_type=client_credentials&client=acme%20corp" request)))
    (with-current-buffer response
      (should (string-match-p "^Authorization: Bearer tok-1\r$" (buffer-string))))
    ;; Reading the base URL counts: another one fetches another token.
    (let ((entry (car (hash-table-values devtools-http--cache))))
      (should (equal (plist-get (car entry) :reads)
                     `((setting "base-url" ,(concat base "/v2")) (parameter "client" "acme corp")))))
    ;; Outside a request: absolute URLs, any status returned, JSON bodies.
    (let ((reply (devtools-http-fetch :url (concat base "/401") :headers '(("X-A" . "1")))))
      (should (eql (plist-get reply :status) 401))
      (should (equal (plist-get reply :body) "unauthorized"))
      (should (equal (cdr (assoc "Content-Type" (plist-get reply :headers))) "text/plain"))
      (should-not (plist-get reply :json)))
    (let ((reply (devtools-http-fetch :url (concat base "/echo") :json-body '(:a 1 :b "é"))))
      (should (string-prefix-p "POST /echo HTTP/1.1\r\n" (plist-get reply :body)))
      (should (string-match-p "^Content-Type: application/json\r$" (plist-get reply :body)))
      (should (string-suffix-p "{\"a\":1,\"b\":\"é\"}" (plist-get reply :body))))
    (should-error (devtools-http-fetch :url "/token") :type 'error)
    ;; A network error signals.
    (should-error (devtools-http-fetch :url "http://127.0.0.1:1/" :timeout "2s") :type 'error)))

(defconst devtools-http-user-functions-test--invalidation-file
  "#@@ invalidate-on = 401 5xx (devtools-http-test--expired-p)

## Default
GET /api/401
Authorization: Bearer {{(devtools-http-user-functions-test--fetch-token)}}
#!

## Resend
#@@ resend = true
GET /api/401
Authorization: Bearer {{(devtools-http-user-functions-test--fetch-token)}}
#!

## Unavailable
#@@ resend = yes
GET /api/503
Authorization: Bearer {{(devtools-http-user-functions-test--fetch-token)}}
#!

## Expired
GET /api/expired
Authorization: Bearer {{(devtools-http-user-functions-test--fetch-token)}}
#!

## Fine
#@@ resend = true
GET /api/ok
Authorization: Bearer {{(devtools-http-user-functions-test--fetch-token)}}
#!

## Flaky
#@@ resend = true
GET /api/401
X-Value: {{(devtools-http-user-functions-test--flaky)}}
#!
"
  "Requests invalidating their cached values, and sent again or not.")

(ert-deftest devtools-http-user-functions-test-invalidate-and-resend ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-user-functions-test--with-server devtools-http-user-functions-test--invalidation-file
    (cl-flet ((tokens () (length (devtools-http-user-functions-test--paths "/token")))
              (sent (path) (length (devtools-http-user-functions-test--paths path)))
              (header-line () (with-current-buffer response (devtools-http-response--header-line))))
      ;; By default, a match only drops the values.
      (should (eq (devtools-http-user-functions-test--send "## Default") 'done))
      (should (= (tokens) 1))
      (should (= (sent "/api/401") 1))
      (should (string-match-p "401 Error .*  1 cached value dropped" (header-line)))
      (should-not (string-match-p "resent" (header-line)))
      (should (zerop (hash-table-count devtools-http--cache)))
      ;; With resend, sent once more, with a new token, and only once.
      (should (eq (devtools-http-user-functions-test--send "## Resend") 'done))
      (should (= (tokens) 3))
      (should (= (sent "/api/401") 3))
      (should (string-match-p "^Authorization: Bearer tok-3\r$" (car devtools-http-user-functions-test--requests)))
      (should (string-match-p "401 Error .*  resent after 401  1 cached value dropped" (header-line)))
      (should (eq (devtools-http-user-functions-test--send "## Unavailable") 'done))
      (should (= (tokens) 5))
      (should (= (sent "/api/503") 2))
      (should (string-match-p "resent after 503" (header-line)))
      ;; A function matching: the body says the token expired.
      (should (eq (devtools-http-user-functions-test--send "## Expired") 'done))
      (should (= (tokens) 6))
      (should (string-match-p "200 OK .*  1 cached value dropped" (header-line)))
      ;; No match: the token is kept, and reused.
      (should (eq (devtools-http-user-functions-test--send "## Fine") 'done))
      (should (eq (devtools-http-user-functions-test--send "## Fine") 'done))
      (should (= (tokens) 7))
      (should (= (sent "/api/ok") 2))
      (should-not (string-match-p "resent\\|dropped" (header-line)))
      ;; g makes the calls again.
      (devtools-http-clear-cache)
      (with-current-buffer response
        (save-window-excursion (devtools-http-response-rerun))
        (should (eq (devtools-http-test--wait (current-buffer)) 'done)))
      (should (= (tokens) 8))
      ;; A call failing when sent again shows in the response buffer.
      (should (eq (devtools-http-user-functions-test--send "## Flaky") 'error))
      (should (= devtools-http-user-functions-test--flaky 2))
      (with-current-buffer response
        (should (string-match-p "\\`Error: could not send again after 401: (devtools-http-user-functions-test--flaky) in the header X-Value failed: Token service down"
                                (buffer-string)))
        (should (string-match-p "resent after 401" (header-line)))))))

(ert-deftest devtools-http-user-functions-test-send-error ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-user-functions-test--with-server "## A\nGET /api/ok\nX: {{(car \"x\")}}\n#!\n"
    ;; A call failing on an interactive send: nothing is sent.
    (devtools-http-test--goto "GET")
    (should (string-match-p "(car \"x\") in the header X failed"
                            (devtools-http-test--error (lambda () (save-window-excursion (devtools-http-send))))))
    (should-not (get-buffer response))
    (should-not devtools-http-user-functions-test--requests)))

;;; Values per environment and the functions file

(defconst devtools-http-user-functions-test--apis
  '((:name "api" :base-url "http://api.test"
     :values (:client-id "api-client" :token-url "http://auth.test/token"))
    (:name "auth" :base-url "http://auth.test" :values (:client-id "auth-client")))
  "Two APIs of an environment, with :values.")

(ert-deftest devtools-http-user-functions-test-values ()
  (devtools-http-test--with-profiles devtools-http-user-functions-test--apis
    (devtools-http-test--with-file "## A
GET /x
X-Own: {{(value \"client-id\")}}
X-Auth: {{(value client-id \"auth\")}}
X-Url: {{(value :token-url)}}
#!
"
      (devtools-http-test--goto "GET")
      (let ((request (devtools-http-test--resolve)))
        (should (equal (devtools-http-user-functions-test--header request "X-Own") "api-client"))
        (should (equal (devtools-http-user-functions-test--header request "X-Auth") "auth-client"))
        (should (equal (devtools-http-user-functions-test--header request "X-Url") "http://auth.test/token"))))
    (pcase-dolist (`(,call . ,message)
                   '(("(value \"client-id\" \"nope\")" . "No API `nope' in local")
                     ("(value \"secret\")" . "No :secret in the :values of local/api")
                     ("(value \"token-url\" \"auth\")" . "No :token-url in the :values of local/auth")))
      (devtools-http-test--with-file (format "## A\nGET /x\nX: {{%s}}\n#!\n" call)
        (should (string-match-p (regexp-quote (format-message message))
                                (devtools-http-test--error #'devtools-http-test--resolve))))))
  ;; Outside a request, nothing.
  (should-not (devtools-http-value :client-id)))

(defvar devtools-http-user-functions-test--computed 0
  "How many times `devtools-http-user-functions-test--per-environment' computed its value.")

(defun devtools-http-user-functions-test--per-environment ()
  "A cached value made from the API's :values, as a token would be."
  (devtools-http-cached 'devtools-http-user-functions-test--per-environment
    (cl-incf devtools-http-user-functions-test--computed)
    (format "%s@%s" (devtools-http-value :client-id) (devtools-http-value :client-id "auth"))))

(ert-deftest devtools-http-user-functions-test-values-cached ()
  (let ((devtools-http--cache (make-hash-table :test #'equal))
        (devtools-http-user-functions-test--computed 0))
    (devtools-http-test--with-profiles (copy-tree devtools-http-user-functions-test--apis)
      (devtools-http-test--with-file
          "## A\nGET /x\nX: {{(devtools-http-user-functions-test--per-environment)}}\n#!\n"
        (devtools-http-test--goto "GET")
        (let ((value (lambda ()
                       (devtools-http-user-functions-test--header (devtools-http-test--resolve) "X"))))
          (should (equal (funcall value) "api-client@auth-client"))
          (should (equal (funcall value) "api-client@auth-client"))
          (should (= devtools-http-user-functions-test--computed 1))
          ;; The profile's :values edited, of the other API too: computed again.
          (plist-put (plist-get (cadr (plist-get (cdar devtools-profiles) :http)) :values)
                     :client-id "new-auth")
          (should (equal (funcall value) "api-client@new-auth"))
          (should (= devtools-http-user-functions-test--computed 2)))))))

(ert-deftest devtools-http-user-functions-test-functions-file ()
  (let* ((devtools-http-request-directory (make-temp-file "devtools-http" t))
         (devtools-http-functions-file nil)
         (devtools-http--functions-loaded nil)
         (file (expand-file-name "functions.el" devtools-http-request-directory))
         (define (lambda (body time)
                   (with-temp-file file
                     (insert ";;; functions.el  -*- lexical-binding: t; -*-\n" body "\n"))
                   (set-file-times file time))))
    (unwind-protect
        (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
          (devtools-http-test--with-file
              "## A\nGET /x\nX: {{(devtools-http-user-functions-test--from-file)}}\n#!\n"
            (devtools-http-test--goto "GET")
            ;; No file: the function is unknown, no error about the file.
            (should (string-match-p "Unknown function"
                                    (devtools-http-test--error #'devtools-http-test--resolve)))
            ;; Loaded when a call needs it.
            (funcall define "(defun devtools-http-user-functions-test--from-file () \"one\")"
                     (time-subtract nil 60))
            (should (equal (devtools-http-user-functions-test--header (devtools-http-test--resolve) "X")
                           "one"))
            ;; Loaded again once it changed.
            (funcall define "(defun devtools-http-user-functions-test--from-file () \"two\")" nil)
            (should (equal (devtools-http-user-functions-test--header (devtools-http-test--resolve) "X")
                           "two"))
            ;; A file that fails to load stops the request.
            (funcall define "(defun devtools-http-user-functions-test--from-file (" (time-add nil 60))
            (should (string-match-p "Loading .*functions\\.el failed"
                                    (devtools-http-test--error #'devtools-http-test--resolve)))))
      (fmakunbound 'devtools-http-user-functions-test--from-file)
      (delete-directory devtools-http-request-directory t))))

(provide 'devtools-http-user-functions-test)
;;; devtools-http-user-functions-test.el ends here
