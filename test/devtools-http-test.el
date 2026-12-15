;;; devtools-http-test.el --- Tests for HTTP request files  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers.  With devtools-server on the path, the integration tests send
;; requests to an HTTP server run by Emacs itself.

;;; Code:

(require 'ert)
(require 'devtools)

(defmacro devtools-http-test--with-profiles (apis &rest body)
  "Run BODY with a local environment whose :http is APIS.
auth-source has a token for api.test."
  (declare (indent 1))
  `(let* ((authinfo (make-temp-file "devtools-authinfo"))
          (auth-sources (list authinfo))
          (devtools--current-profile nil)
          (devtools-default-profile nil)
          (devtools-profiles (list (list 'local :http ,apis))))
     (unwind-protect
         (progn
           (with-temp-file authinfo
             (insert "machine api.test login token password t0k\n"))
           (auth-source-forget-all-cached)
           ,@body)
       (delete-file authinfo)
       (auth-source-forget-all-cached))))

(defmacro devtools-http-test--with-file (text &rest body)
  "Run BODY in a request buffer of local/api holding TEXT, point at its start.
Use inside `devtools-http-test--with-profiles'."
  (declare (indent 1))
  `(with-temp-buffer
     (devtools-http--link-request-buffer (car (devtools-env :http 'local)) 'local)
     (insert ,text)
     (goto-char (point-min))
     ,@body))

(defun devtools-http-test--goto (text)
  "Put point at the start of the line holding TEXT."
  (goto-char (point-min))
  (search-forward text)
  (forward-line 0))

(defun devtools-http-test--resolve ()
  "Return the request of the block at point."
  (apply #'devtools-http-resolve-request (devtools-http--block-bounds)))

(defun devtools-http-test--error (form-thunk)
  "Return the message of the `user-error' FORM-THUNK signals."
  (cadr (should-error (funcall form-thunk) :type 'user-error)))

(defun devtools-http-test--expired-p (response _request &rest _)
  "Return non-nil if RESPONSE's body says expired: an invalidate-on function."
  (string-search "expired" (plist-get response :body)))

;;; Blocks

(defconst devtools-http-test--blocks
  "# Orders API
@id = 1

## Get
GET /orders/{{id}}
#!

## Broken
GET /x

## After
GET /y
#!
")

(ert-deftest devtools-http-test-block-at ()
  (devtools-http-test--with-profiles '((:name "api"))
    (devtools-http-test--with-file devtools-http-test--blocks
      (let ((get (progn (devtools-http-test--goto "## Get") (point)))
            (get-end (progn (devtools-http-test--goto "#!") (line-end-position))))
        (dolist (line '("## Get" "GET /orders" "#!"))
          (devtools-http-test--goto line)
          (should (equal (devtools-http--block-at (point)) (list get get-end))))
        ;; Outside blocks: the file's lines, between blocks.
        (dolist (line '("# Orders" "@id"))
          (devtools-http-test--goto line)
          (should-not (devtools-http--block-at (point))))
        (goto-char get-end)
        (forward-line 1)
        (should-not (devtools-http--block-at (point)))
        ;; A ## without its #! is no block, even with another block after it.
        (devtools-http-test--goto "GET /x")
        (should (equal (devtools-http--block-at (point))
                       (list (save-excursion (devtools-http-test--goto "## Broken") (point)))))
        (should (string-match-p "no #! line" (devtools-http-test--error #'devtools-http--block-bounds)))
        (devtools-http-test--goto "GET /y")
        (should (length= (devtools-http--block-at (point)) 2))
        (devtools-http-test--goto "@id")
        (should (string-match-p "Not in a request block"
                                (devtools-http-test--error #'devtools-http--block-bounds)))))))

;;; Reading requests

(ert-deftest devtools-http-test-parse ()
  (devtools-http-test--with-profiles '((:name "api"))
    (devtools-http-test--with-file "## Create
#@ customer = acme
#@@ timeout = 5s
# a comment
POST /orders HTTP/1.1
Content-Type: application/json
# not sent
X-Empty:

{\"a\": 1,

 \"b\": \"# kept\"}

#!
"
      (let ((block (apply #'devtools-http--parse-block (devtools-http--block-bounds))))
        (should (equal (plist-get block :method) "POST"))
        (should (equal (plist-get block :url) "/orders"))
        (should (equal (plist-get block :headers)
                       '(("Content-Type" . "application/json") ("X-Empty" . ""))))
        (should (equal (plist-get block :body) "{\"a\": 1,\n\n \"b\": \"# kept\"}"))
        (should (equal (plist-get block :lines)
                       '((parameter "customer" "acme") (setting "timeout" "5s"))))))
    ;; A URL alone is a GET, without headers or body.
    (devtools-http-test--with-file "## Health\nhttps://api.test/health\n#!\n"
      (let ((block (apply #'devtools-http--parse-block (devtools-http--block-bounds))))
        (should (equal (list (plist-get block :method) (plist-get block :url)
                             (plist-get block :headers) (plist-get block :body))
                       '("GET" "https://api.test/health" nil nil)))))
    (pcase-dolist (`(,text . ,message)
                   '(("## A\n#!\n" . "No request in this block")
                     ("## A\nget /x\n#!\n" . "Not a request line")
                     ("## A\nGET /x\n{\"a\": 1}\n#!\n" . "Not a header")
                     ("## A\n@unset id\nGET /x\n#!\n" . "@unset works outside blocks")))
      (devtools-http-test--with-file text
        (should (string-match-p message (devtools-http-test--error #'devtools-http-test--resolve)))))))

(ert-deftest devtools-http-test-resolve ()
  (devtools-http-test--with-profiles
      '((:name "api" :base-url "http://api.test/v1/" :auth bearer
         :headers (("Accept" . "application/json") ("X-Env" . "local"))))
    (devtools-http-test--with-file "#@@ timeout = 5s

## Create
#@ customer = acme
POST orders?c={{customer}}
X-Env: {{ customer }}
Content-Type: application/json

{\"customer\": \"{{customer}}\", \"n\": {{n}}, \"system\": \"{{$guid}}\"}
#!
"
      (devtools-http-test--goto "POST")
      ;; n has no value: nothing is sent, and the message says which.
      (should (string-match-p "No value for the parameter n;"
                              (devtools-http-test--error #'devtools-http-test--resolve)))
      (setq devtools-http-parameters-bound '(("n" . "3") ("customer" . "globex")))
      (let ((request (devtools-http-test--resolve)))
        ;; The block's own value wins over the bound one.
        (should (equal (plist-get request :url) "http://api.test/v1/orders?c=acme"))
        (should (equal (plist-get request :method) "POST"))
        ;; The API's headers first, a request header replacing its namesake,
        ;; then the User-Agent and the Authorization.
        (should (equal (plist-get request :headers)
                       `(("Accept" . "application/json")
                         ("X-Env" . "acme")
                         ("Content-Type" . "application/json")
                         ("User-Agent" . ,devtools-http-user-agent)
                         ("Authorization" . "Bearer t0k"))))
        ;; {{$guid}} is not a parameter name: sent as written.
        (should (equal (plist-get request :body)
                       "{\"customer\": \"acme\", \"n\": 3, \"system\": \"{{$guid}}\"}"))
        (should (eql (plist-get request :timeout) 5000))))))

(ert-deftest devtools-http-test-authorization ()
  (devtools-http-test--with-profiles
      '((:name "api" :base-url "http://api.test" :auth bearer))
    ;; A request's own Authorization wins.
    (devtools-http-test--with-file "## A\nGET /x\nAuthorization: Bearer mine\n#!\n"
      (should (equal (plist-get (devtools-http-test--resolve) :headers)
                     `(("Authorization" . "Bearer mine") ("User-Agent" . ,devtools-http-user-agent)))))
    ;; Credentials go by the host the request goes to.
    (devtools-http-test--with-file "## A\n#@@ base-url = http://other.test\nGET /x\n#!\n"
      (should (string-match-p "No bearer credentials for other.test"
                              (devtools-http-test--error #'devtools-http-test--resolve)))))
  (devtools-http-test--with-profiles
      '((:name "api" :base-url "http://api.test" :auth basic))
    (devtools-http-test--with-file "## A\nGET /x\n#!\n"
      (should (equal (plist-get (devtools-http-test--resolve) :headers)
                     `(("User-Agent" . ,devtools-http-user-agent)
                       ("Authorization" . ,(concat "Basic " (base64-encode-string "token:t0k" t)))))))))

(ert-deftest devtools-http-test-settings ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (devtools-http-test--with-file "#@@ base-url = http://file.test/

## A
GET /a
#!

## B
#@@ base-url = http://block.test
GET b
#!
#@@ base-url = http://below.test

## C
GET https://absolute.test/c
#!

## D
#@@ retries = 3
GET /d
#!
"
      (devtools-http-test--goto "GET /a")
      (should (equal (plist-get (devtools-http-test--resolve) :url) "http://file.test/a"))
      (devtools-http-test--goto "GET b")
      (should (equal (plist-get (devtools-http-test--resolve) :url) "http://block.test/b"))
      (devtools-http-test--goto "GET https")
      (should (equal (plist-get (devtools-http-test--resolve) :url) "https://absolute.test/c"))
      (devtools-http-test--goto "GET /d")
      (should (string-match-p "Unknown setting #@@ retries"
                              (devtools-http-test--error #'devtools-http-test--resolve)))))
  ;; Without a base URL, a relative URL is an error.
  (devtools-http-test--with-profiles '((:name "api"))
    (devtools-http-test--with-file "## A\nGET /a\n#!\n"
      (should (string-match-p "/a is relative, and local/api has no :base-url"
                              (devtools-http-test--error #'devtools-http-test--resolve))))))

(defun devtools-http-test--settings-of (request)
  "Return the values of REQUEST that settings decide, as a plist."
  (list :url (plist-get request :url)
        :timeout (plist-get request :timeout)
        :authorization (cdr (assoc "Authorization" (plist-get request :headers)))
        :insecure (plist-get request :insecure)
        :invalidate-on (plist-get request :invalidate-on)
        :resend (plist-get request :resend)))

(ert-deftest devtools-http-test-settings-override ()
  (devtools-http-test--with-profiles
      '((:name "api" :base-url "http://api.test" :auth bearer :insecure t :request-timeout "30s"))
    (devtools-http-test--with-file "#@@ resend = yes
#@@ invalidate-on = 401, 5xx

## Defaults
GET /a
#!

## Overrides
#@ client = acme corp
#@@ base-url = https://other.test:8443/v2
#@@ timeout = 2s
#@@ AUTH = None
#@@ insecure = False
#@@ resend = NO
#@@ invalidate-on = 403 4XX (devtools-http-test--expired-p \"x y\" 3 :k {{client}})
GET /b
#!

## Basic
#@@ auth = basic
GET /c
#!
"
      ;; The API's keys, and the settings above the block.
      (devtools-http-test--goto "GET /a")
      (should (equal (devtools-http-test--settings-of (devtools-http-test--resolve))
                     '(:url "http://api.test/a" :timeout 30000 :authorization "Bearer t0k"
                       :insecure t :invalidate-on (401 5xx) :resend t)))
      ;; Every key overridden by the block, names and booleans in any case;
      ;; a call is kept as data, a parameter in it one string.
      (devtools-http-test--goto "GET /b")
      (should (equal (devtools-http-test--settings-of (devtools-http-test--resolve))
                     '(:url "https://other.test:8443/v2/b" :timeout 2000 :authorization nil
                       :insecure nil :invalidate-on (403 4xx (devtools-http-test--expired-p "x y" 3 :k "acme corp"))
                       :resend nil)))
      (devtools-http-test--goto "GET /c")
      (should (equal (plist-get (devtools-http-test--settings-of (devtools-http-test--resolve))
                                :authorization)
                     (concat "Basic " (base64-encode-string "token:t0k" t))))))
  ;; Settings turn on what the API leaves off.
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (devtools-http-test--with-file "## A\n#@@ auth = bearer\n#@@ insecure = true\nGET /a\n#!\n"
      (let ((request (devtools-http-test--resolve)))
        (should (equal (plist-get (devtools-http-test--settings-of request) :authorization)
                       "Bearer t0k"))
        (should (eq (plist-get request :insecure) t))
        (should-not (plist-get request :resend))
        (should-not (plist-get request :invalidate-on))))))

(ert-deftest devtools-http-test-settings-booleans ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (dolist (setting '("insecure" "resend"))
      (pcase-dolist (`(,value . ,expected)
                     '(("true" . t) ("TRUE" . t) ("yes" . t) ("Yes" . t)
                       ("false" . nil) ("False" . nil) ("no" . nil) ("NO" . nil)))
        (devtools-http-test--with-file (format "## A\n#@@ %s = %s\nGET /a\n#!\n" setting value)
          (should (eq (plist-get (devtools-http-test--resolve) (intern (concat ":" setting)))
                      expected))))
      ;; Anything else stops the request.
      (dolist (value '("1" "on" "maybe" ""))
        (devtools-http-test--with-file (format "## A\n#@@ %s = %s\nGET /a\n#!\n" setting value)
          (should (string-match-p (regexp-quote (format-message "Invalid #@@ %s `%s'" setting value))
                                  (devtools-http-test--error #'devtools-http-test--resolve))))))))

(ert-deftest devtools-http-test-settings-invalid ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (pcase-dolist (`(,line . ,message)
                   '(("base-url = api.test" . "Invalid #@@ base-url `api.test'")
                     ("base-url =" . "Invalid #@@ base-url `'")
                     ("timeout = soon" . "Invalid timeout `soon' (#@@ timeout)")
                     ("auth = token" . "Invalid #@@ auth `token'")
                     ("invalidate-on = 600" . "Invalid #@@ invalidate-on `600'")
                     ("invalidate-on = 401 errors" . "Invalid #@@ invalidate-on `errors'")
                     ("invalidate-on = 6xx" . "Invalid #@@ invalidate-on `6xx'")
                     ("invalidate-on = (1 2)" . "Not a function call")
                     ("invalidate-on = (f (g))" . "Arguments are strings")
                     ("invalidate-on = (f {{ x }})" . "without spaces")
                     ("invalidate-on = 401 (f \"x\"" . "Unbalanced or invalid call")))
      (devtools-http-test--with-file (format "## A\n@x = 1\n#@@ %s\nGET /a\n#!\n" line)
        (should (string-match-p (regexp-quote (format-message message))
                                (devtools-http-test--error #'devtools-http-test--resolve)))))
    ;; Empty or none: nothing to invalidate on, also over a file-level one.
    (devtools-http-test--with-file "#@@ invalidate-on = 401\n\n## A\n#@@ invalidate-on = none\nGET /a\n#!\n\n## B\n#@@ invalidate-on =\nGET /b\n#!\n"
      (devtools-http-test--goto "GET /a")
      (should-not (plist-get (devtools-http-test--resolve) :invalidate-on))
      (devtools-http-test--goto "GET /b")
      (should-not (plist-get (devtools-http-test--resolve) :invalidate-on))))
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test" :auth token))
    (devtools-http-test--with-file "## A\nGET /a\n#!\n\n## B\n#@@ auth = none\nGET /b\n#!\n"
      (should (string-match-p ":auth of api must be bearer or basic"
                              (devtools-http-test--error #'devtools-http-test--resolve)))
      ;; Overridden, the API's :auth is not used.
      (devtools-http-test--goto "GET /b")
      (should-not (assoc "Authorization" (plist-get (devtools-http-test--resolve) :headers))))))

(ert-deftest devtools-http-test-settings-parameters ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (devtools-http-test--with-file "#@@ base-url = http://{{host}}/v1

## A
#@ secs = 7s
#@@ timeout = {{secs}}
#@@ invalidate-on = {{code}} (devtools-http-test--expired-p {{host}})
GET /a
#!

## B
#@@ resend = {{again}}
GET /b
#!
"
      (devtools-http-test--goto "GET /a")
      ;; A parameter in a setting value has to have a value, as in the request.
      (should (string-match-p "No value for the parameters \\(code, host\\|host, code\\);"
                              (devtools-http-test--error #'devtools-http-test--resolve)))
      (setq devtools-http-parameters-bound '(("host" . "bound.test") ("code" . "409") ("again" . "yes")))
      (let ((request (devtools-http-test--resolve)))
        (should (equal (plist-get request :url) "http://bound.test/v1/a"))
        (should (eql (plist-get request :timeout) 7000))
        (should (equal (plist-get request :invalidate-on) '(409 (devtools-http-test--expired-p "bound.test")))))
      (devtools-http-test--goto "GET /b")
      (should (eq (plist-get (devtools-http-test--resolve) :resend) t)))))

(ert-deftest devtools-http-test-settings-precedence ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test" :request-timeout "30s"))
    (devtools-http-test--with-file "#@@ timeout = 5s
#@@ insecure = yes
#@@ timeout = 10s

## File
GET /a
#!

## Block
#@@ timeout = 1s
#@@ insecure = no
#@@ timeout = 2s
GET /b
#!
#@@ timeout = none

## Below
GET /c
#!
"
      ;; The latest file-level line above the block wins over the API.
      (devtools-http-test--goto "GET /a")
      (let ((request (devtools-http-test--resolve)))
        (should (eql (plist-get request :timeout) 10000))
        (should (eq (plist-get request :insecure) t)))
      ;; The block's latest wins over the file's; a line below it does nothing.
      (devtools-http-test--goto "GET /b")
      (let ((request (devtools-http-test--resolve)))
        (should (eql (plist-get request :timeout) 2000))
        (should-not (plist-get request :insecure)))
      (devtools-http-test--goto "GET /c")
      (should-not (plist-get (devtools-http-test--resolve) :timeout)))))

(ert-deftest devtools-http-test-settings-not-parameters ()
  ;; A parameter named after a setting is just a parameter.
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (devtools-http-test--with-file "## A
#@ base-url = http://param.test
#@ timeout = 1s
#@ insecure = true
GET /a
X-Base: {{base-url}}
#!

## B
#@ base-url = http://param.test
#@@ base-url = http://setting.test
GET {{base-url}}/b
#!
"
      (devtools-http-test--goto "GET /a")
      (setq devtools-http-parameters-bound '(("auth" . "none")))
      (let ((request (devtools-http-test--resolve)))
        (should (equal (plist-get request :url) "http://api.test/a"))
        (should (equal (plist-get request :headers)
                       `(("X-Base" . "http://param.test") ("User-Agent" . ,devtools-http-user-agent))))
        (should-not (plist-get request :timeout))
        (should-not (plist-get request :insecure)))
      (devtools-http-test--goto "GET {{base-url}}")
      (should (equal (plist-get (devtools-http-test--resolve) :url) "http://param.test/b")))))

(defconst devtools-http-test--two-logins
  "machine api.test login token password t0k\nmachine api.test login user password pass\n"
  "An authinfo with a bearer token and a basic login for the same host.")

(defun devtools-http-test--basic (login secret)
  "Return the Basic Authorization of LOGIN and SECRET."
  (concat "Basic " (base64-encode-string (concat login ":" secret) t)))

(ert-deftest devtools-http-test-auth-login ()
  ;; Without a login, the first entry of the host, whatever its login.
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test" :auth basic))
    (with-temp-file authinfo (insert devtools-http-test--two-logins))
    (auth-source-forget-all-cached)
    (devtools-http-test--with-file "## A\nGET /x\n#!\n"
      (should (equal (plist-get (devtools-http-test--resolve) :headers)
                     `(("User-Agent" . ,devtools-http-user-agent)
                       ("Authorization" . ,(devtools-http-test--basic "token" "t0k")))))))
  (devtools-http-test--with-profiles
      '((:name "api" :base-url "http://api.test" :auth basic :auth-login "user"))
    (with-temp-file authinfo (insert devtools-http-test--two-logins))
    (auth-source-forget-all-cached)
    ;; The API's :auth-login picks the second entry.
    (devtools-http-test--with-file "## A\nGET /x\n#!\n"
      (should (equal (plist-get (devtools-http-test--resolve) :headers)
                     `(("User-Agent" . ,devtools-http-user-agent)
                       ("Authorization" . ,(devtools-http-test--basic "user" "pass"))))))
    ;; A setting overrides it, with a parameter too.
    (devtools-http-test--with-file
        "## A\n#@ who = token\n#@@ auth = bearer\n#@@ auth-login = {{who}}\nGET /x\n#!\n"
      (should (equal (plist-get (devtools-http-test--resolve) :headers)
                     `(("User-Agent" . ,devtools-http-user-agent) ("Authorization" . "Bearer t0k")))))
    ;; No entry with that login: the error names it.
    (devtools-http-test--with-file "## A\n#@@ auth-login = nobody\nGET /x\n#!\n"
      (should (string-match-p "No basic credentials for api.test with login nobody in auth-source; add: machine api.test login nobody password"
                              (devtools-http-test--error #'devtools-http-test--resolve))))
    (devtools-http-test--with-file "## A\n#@@ auth-login =\nGET /x\n#!\n"
      (should (string-match-p "Invalid #@@ auth-login"
                              (devtools-http-test--error #'devtools-http-test--resolve)))))
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test" :auth basic :auth-login 3))
    (devtools-http-test--with-file "## A\nGET /x\n#!\n"
      (should (string-match-p ":auth-login of api must be a string"
                              (devtools-http-test--error #'devtools-http-test--resolve))))))

(ert-deftest devtools-http-test-timeouts ()
  (let ((text "## A\nGET http://api.test/\n#!\n\n## B\n#@@ timeout = none\nGET http://api.test/\n#!\n"))
    (devtools-http-test--with-profiles '((:name "api"))
      (devtools-http-test--with-file text
        (should-not (plist-get (devtools-http-test--resolve) :timeout))))
    (let ((env-timeout '((:name "api"))))
      (devtools-http-test--with-profiles env-timeout
        (setcdr (car devtools-profiles) (append '(:request-timeout "30s") (cdar devtools-profiles)))
        (devtools-http-test--with-file text
          (should (eql (plist-get (devtools-http-test--resolve) :timeout) 30000))
          (devtools-http-test--goto "GET")
          (devtools-http-test--goto "## B")
          (should-not (plist-get (devtools-http-test--resolve) :timeout)))))
    ;; The API's wins over the environment's, even to say none.
    (devtools-http-test--with-profiles '((:name "api" :request-timeout "2min"))
      (setcdr (car devtools-profiles) (append '(:request-timeout "30s") (cdar devtools-profiles)))
      (devtools-http-test--with-file text
        (should (eql (plist-get (devtools-http-test--resolve) :timeout) 120000))))
    (devtools-http-test--with-profiles '((:name "api" :request-timeout "soon"))
      (devtools-http-test--with-file text
        (should (string-match-p ":request-timeout of local/api"
                                (devtools-http-test--error #'devtools-http-test--resolve)))))))

;;; Binding parameters

(ert-deftest devtools-http-test-bind ()
  (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
    (devtools-http-test--with-file "@id = 42\n#@ name = acme\n@unset id\nnot a parameter\n\n## A\n@inner = 1\nGET /x\n#!\n"
      (devtools-http-test--goto "@id")
      (devtools-http-send)
      (devtools-http-test--goto "#@ name")
      (devtools-http-send)
      (should (equal devtools-http-parameters-bound '(("name" . "acme") ("id" . "42"))))
      (should (string-match-p "id=42 name=acme" (devtools-http--header-line)))
      (devtools-http-test--goto "@unset")
      (devtools-http-send)
      (should (equal devtools-http-parameters-bound '(("name" . "acme"))))
      (devtools-http-test--goto "not a")
      (should (string-match-p "Not in a request block" (devtools-http-test--error #'devtools-http-send)))
      ;; A region binds every line of it, if all are parameter lines.
      (transient-mark-mode 1)
      (goto-char (point-min))
      (set-mark (point))
      (forward-line 2)
      (activate-mark)
      (devtools-http-send)
      (should (equal devtools-http-parameters-bound '(("name" . "acme") ("id" . "42"))))
      (forward-line 2)
      (should (string-match-p "A region binds parameter lines only"
                              (devtools-http-test--error #'devtools-http-send)))
      (deactivate-mark)
      (devtools-http-parameters-clear)
      (should-not devtools-http-parameters-bound))))

;;; Response buffer

(ert-deftest devtools-http-test-indent-json ()
  (should (equal (devtools-http-response--indent-json
                  "{\"a\":[1, 2.10,{ }, []],\"b\":{\"c\":\"x,y:{\\\"\"},\"d\":null}")
                 "{\n  \"a\": [\n    1,\n    2.10,\n    {},\n    []\n  ],\n  \"b\": {\n    \"c\": \"x,y:{\\\"\"\n  },\n  \"d\": null\n}")))

;;; Against devtools-server

(defun devtools-http-test--serve (respond)
  "Start an HTTP server on localhost; return its process.
Each request is answered with what RESPOND returns given its text, or
not at all if that is nil."
  (make-network-process
   :name "devtools-http-test" :server t :host "127.0.0.1" :service t :family 'ipv4
   :coding 'binary :noquery t
   :filter (lambda (process string)
             (let ((data (concat (or (process-get process :data) "") string)))
               (process-put process :data data)
               (when-let* ((end (string-search "\r\n\r\n" data))
                           (length (if (string-match "^content-length: *\\([0-9]+\\)" data)
                                       (string-to-number (match-string 1 data))
                                     0))
                           ((>= (length data) (+ end 4 length)))
                           (response (funcall respond data)))
                 (process-send-string process response)
                 (delete-process process))))))

(defun devtools-http-test--reply (content-type body)
  "Return an HTTP 200 response with BODY of CONTENT-TYPE."
  (format "HTTP/1.1 200 OK\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
          content-type (string-bytes body) body))

(defun devtools-http-test--wait (buffer)
  "Wait up to 10s for the request of response BUFFER to end; return its state."
  (let ((deadline (+ (float-time) 10)))
    (while (and (< (float-time) deadline)
                (eq (plist-get (buffer-local-value 'devtools-http-response--info buffer) :state)
                    'running))
      (accept-process-output nil 0.05))
    (plist-get (buffer-local-value 'devtools-http-response--info buffer) :state)))

(defmacro devtools-http-test--with-server (respond &rest body)
  "Run BODY in a request file of local/api, served by RESPOND.
See `devtools-http-test--serve'; `response' is the response buffer."
  (declare (indent 1))
  `(let* ((server (devtools-http-test--serve ,respond))
          (base (format "http://127.0.0.1:%d" (process-contact server :service)))
          (devtools-http-request-directory (make-temp-file "devtools-http" t)))
     (devtools-http-test--with-profiles
         (list (list :name "api" :base-url base :headers '(("X-Env" . "local"))))
       (let ((request-buffer (save-window-excursion
                               (devtools-http-request (car (devtools-env :http 'local)))))
             (response "*HTTP Response: local/api*"))
         (unwind-protect
             (with-current-buffer request-buffer ,@body)
           (when (get-buffer response) (kill-buffer response))
           (with-current-buffer request-buffer (set-buffer-modified-p nil))
           (kill-buffer request-buffer)
           (delete-process server)
           (delete-directory devtools-http-request-directory t))))))

(ert-deftest devtools-http-test-send ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-test--with-server (lambda (request) (devtools-http-test--reply "text/plain" request))
    (should (eq major-mode 'devtools-http-mode))
    (should devtools-http-request-mode)
    (insert "## Create\n#@ customer = acme\nPOST /orders\nContent-Type: application/json\n\n{\"customer\": \"{{customer}}\"}\n#!\n")
    (devtools-http-test--goto "POST")
    (save-window-excursion (devtools-http-send))
    (should (eq (devtools-http-test--wait (get-buffer response)) 'done))
    (with-current-buffer response
      (let ((text (buffer-string)))
        (should (string-prefix-p "HTTP/1.1 200 OK\n" text))
        (should (string-match-p "^POST /orders HTTP/1.1\r$" text))
        (should (string-match-p "^X-Env: local\r$" text))
        (should (string-match-p "{\"customer\": \"acme\"}\\'" (string-trim-right text))))
      (should (string-match-p "POST http://127.0.0.1:[0-9]+/orders  200 OK  [0-9]+ ms"
                              (devtools-http-response--header-line)))
      ;; Headers show on h.
      (should (string-match-p "^[0-9]+ headers, h shows them$" (buffer-string)))
      (devtools-http-response-toggle-headers)
      (should (string-match-p "^Content-Type: text/plain$" (buffer-string)))
      ;; g sends the same request again, as it was sent.
      (save-window-excursion (devtools-http-response-rerun))
      (should (eq (devtools-http-test--wait (current-buffer)) 'done))
      (should (string-match-p "acme" (buffer-string))))))

(ert-deftest devtools-http-test-send-json ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-test--with-server
      (lambda (_) (devtools-http-test--reply "application/json; charset=utf-8" "{\"id\":7,\"total\":1.10}"))
    (insert "## Get\nGET /orders/7\n#!\n")
    (devtools-http-test--goto "GET")
    (save-window-excursion (devtools-http-send))
    (should (eq (devtools-http-test--wait (get-buffer response)) 'done))
    (with-current-buffer response
      (should (string-suffix-p "\n{\n  \"id\": 7,\n  \"total\": 1.10\n}\n" (buffer-string))))))

(ert-deftest devtools-http-test-send-timeout-and-cancel ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-test--with-server #'ignore
    (insert "## Slow\n#@@ timeout = 300ms\nGET /slow\n#!\n")
    (devtools-http-test--goto "GET")
    (save-window-excursion (devtools-http-send))
    (should (eq (devtools-http-test--wait (get-buffer response)) 'error))
    (with-current-buffer response
      (should (string-match-p "Error: request timed out (devtools timeout 300ms)" (buffer-string)))
      (should (string-match-p "timeout 300ms" (devtools-http-response--header-line))))
    ;; With a typed timeout of none, it waits until cancelled.
    (save-window-excursion (devtools-http-send-with-timeout 0))
    (should-not (plist-get (plist-get (buffer-local-value 'devtools-http-response--info
                                                          (get-buffer response))
                                      :request)
                           :timeout))
    (accept-process-output nil 0.2)
    (devtools-http-cancel)
    (should (eq (devtools-http-test--wait (get-buffer response)) 'error))
    (with-current-buffer response
      (should (string-match-p "Error: request cancelled" (buffer-string))))
    (should-error (devtools-http-cancel) :type 'user-error)))

;;; Response buffer keys: ?, RET, w and W

(defconst devtools-http-test--response-json
  '(:status 200 :statusText "OK" :proto "HTTP/1.1"
    :headers [["Content-Type" "application/json"] ["X-Count" "1"]]
    :body "{\"a\":1}" :size 7 :elapsedMs 5)
  "A JSON response, as the server replies it.")

(defmacro devtools-http-test--response-with-buffer (location &rest body)
  "Run BODY in a response buffer of local/api, sending, from LOCATION."
  (declare (indent 1))
  `(let ((buffer (save-window-excursion
                   (devtools-http-response-start
                    '(:name "api") 'local '(:method "GET" :url "http://api.test/x")
                    nil #'ignore ,location))))
     (unwind-protect
         (with-current-buffer buffer
           (let ((kill-ring nil))
             ,@body))
       (kill-buffer buffer))))

(defun devtools-http-test--response-inapt-keys ()
  "Return the keys of the faded entries of the response menu, sorted."
  (transient--init-objects 'devtools-http-response-dispatch nil nil)
  (sort (delq nil (mapcar (lambda (suffix) (and (oref suffix inapt) (oref suffix key)))
                          transient--suffixes))
        #'string<))

(defun devtools-http-test--response-show (response)
  "Show RESPONSE, a plist as the server replies, in the current buffer."
  (devtools-http-response-show (current-buffer) response 0.1))

(defmacro devtools-http-test--response-messages (&rest body)
  "Run BODY; return the messages it shows, latest first."
  `(let (messages)
     (cl-letf (((symbol-function 'message)
                (lambda (format &rest args)
                  (when format (push (apply #'format-message format args) messages)))))
       ,@body)
     messages))

(ert-deftest devtools-http-test-response-inapt ()
  ;; Sending, from no file: nothing to copy, no file to go to.
  (devtools-http-test--response-with-buffer nil
    (should (equal (devtools-http-test--response-inapt-keys) '("C-c C-r" "RET" "W" "h" "w")))
    (devtools-http-test--response-show devtools-http-test--response-json)
    (should (equal (devtools-http-test--response-inapt-keys) '("C-c C-r" "RET" "k"))))
  (devtools-http-test--response-with-buffer '(:file "/tmp/api.http" :line 1 :text "## A\nGET /x\n#!")
    (devtools-http-test--response-show devtools-http-test--response-json)
    (should (equal (devtools-http-test--response-inapt-keys) '("k")))
    ;; After an error, w copies the error message.
    (devtools-http-response-show-error (current-buffer) '(:code -32001 :message "connection refused") 0.1)
    (should (equal (devtools-http-test--response-inapt-keys) '("W" "h" "k"))))
  ;; A binary body or none: w has nothing to copy, but the region.
  (dolist (response (list (append '(:binary t :body "AAE=" :size 2) devtools-http-test--response-json)
                          (append '(:body "" :size 0) devtools-http-test--response-json)))
    (devtools-http-test--response-with-buffer nil
      (devtools-http-test--response-show response)
      (should (equal (devtools-http-test--response-inapt-keys) '("C-c C-r" "RET" "k" "w")))
      (transient-mark-mode 1)
      (set-mark (point-min))
      (goto-char (line-end-position))
      (activate-mark)
      (should (equal (devtools-http-test--response-inapt-keys) '("C-c C-r" "RET" "k")))
      (deactivate-mark))))

(ert-deftest devtools-http-test-response-keys ()
  (dolist (key '("?" "RET" "w" "W" "g" "h" "k"))
    (should (lookup-key devtools-http-response-mode-map (kbd key))))
  (should (eq (lookup-key devtools-http-response-mode-map "?") #'devtools-http-response-dispatch)))

(ert-deftest devtools-http-test-response-copy ()
  (devtools-http-test--response-with-buffer nil
    (should (string-match-p "No response yet"
                            (devtools-http-test--error #'devtools-http-response-copy)))
    (should-error (devtools-http-response-copy-all) :type 'user-error)
    (devtools-http-test--response-show devtools-http-test--response-json)
    ;; The body as shown, JSON indented.
    (devtools-http-response-copy)
    (should (equal (car kill-ring) "{\n  \"a\": 1\n}"))
    ;; Every header, even hidden.
    (should-not devtools-http-response--show-headers)
    (devtools-http-response-copy-all)
    (should (equal (car kill-ring)
                   "HTTP/1.1 200 OK\nContent-Type: application/json\nX-Count: 1\n\n{\n  \"a\": 1\n}"))
    ;; The region instead, when active.
    (transient-mark-mode 1)
    (goto-char (point-min))
    (set-mark (point))
    (goto-char (line-end-position))
    (activate-mark)
    (devtools-http-response-copy)
    (should (equal (car kill-ring) "HTTP/1.1 200 OK"))
    (deactivate-mark)
    ;; After an error, the error message.
    (devtools-http-response-show-error (current-buffer) '(:code -32001 :message "connection refused") 0.1)
    (devtools-http-response-copy)
    (should (equal (car kill-ring) "connection refused"))
    (should-error (devtools-http-response-copy-all) :type 'user-error)))

(ert-deftest devtools-http-test-response-copy-binary ()
  (devtools-http-test--response-with-buffer nil
    (devtools-http-test--response-show
     '(:status 200 :statusText "OK" :proto "HTTP/1.1"
       :headers [["Content-Type" "image/png"]] :body "iVBORw0KGgo=" :binary t :size 8 :elapsedMs 5))
    ;; Never the base64 text.
    (should (string-match-p "The body is binary (8 B); nothing copied"
                            (devtools-http-test--error #'devtools-http-response-copy)))
    (should-not kill-ring)
    (should (equal (devtools-http-test--response-messages (devtools-http-response-copy-all))
                   '("Copied the response, without its binary body")))
    (should (equal (car kill-ring) "HTTP/1.1 200 OK\nContent-Type: image/png\n\n")))
  (devtools-http-test--response-with-buffer nil
    (devtools-http-test--response-show
     (append '(:body "" :size 0) devtools-http-test--response-json))
    (should (string-match-p "no body" (devtools-http-test--error #'devtools-http-response-copy)))))

(defconst devtools-http-test--response-file
  "# Orders

## Get
GET /orders/1
#!

## Create
POST /orders
Content-Type: application/json

{}
#!
"
  "A request file of two blocks.")

(defmacro devtools-http-test--response-with-request-file (&rest body)
  "Run BODY in a buffer visiting a request file of local/api.
It holds `devtools-http-test--response-file', and `file' is its name."
  (declare (indent 0))
  `(let* ((devtools-http-request-directory (make-temp-file "devtools-http" t))
          (file (expand-file-name "local/api.http" devtools-http-request-directory)))
     (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
       (make-directory (file-name-directory file) t)
       (write-region devtools-http-test--response-file nil file nil 'silent)
       (unwind-protect
           (with-current-buffer (find-file-noselect file)
             (devtools-http--link-request-buffer (car (devtools-env :http 'local)) 'local)
             ,@body)
         (when-let* ((buffer (find-buffer-visiting file)))
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer))
         (delete-directory devtools-http-request-directory t)))))

(defun devtools-http-test--response-location (description)
  "Return the location of the block DESCRIPTION, ## DESCRIPTION, in this buffer."
  (save-excursion
    (devtools-http-test--goto (concat "## " description))
    (apply #'devtools-http--request-location (devtools-http--block-bounds))))

(defun devtools-http-test--response-visit (response)
  "Press RET in the RESPONSE buffer; return (BUFFER LINE TEXT MESSAGES).
LINE is the number of the line it went to, TEXT that line."
  (save-window-excursion
    (let* (place
           (messages (devtools-http-test--response-messages
                      (with-current-buffer response
                        (devtools-http-response-visit-request)
                        (setq place (list (current-buffer)
                                          (line-number-at-pos)
                                          (buffer-substring-no-properties
                                           (line-beginning-position) (line-end-position))))))))
      (append place (list messages)))))

(ert-deftest devtools-http-test-response-visit ()
  (devtools-http-test--response-with-request-file
    (let* ((request-buffer (current-buffer))
           (location (devtools-http-test--response-location "Create")))
      (should (equal (plist-get location :file) file))
      (should (eql (plist-get location :line) 7))
      (should (equal (plist-get location :text)
                     "## Create\nPOST /orders\nContent-Type: application/json\n\n{}\n#!"))
      (devtools-http-test--response-with-buffer location
        (let ((response (current-buffer)))
          (should (equal (devtools-http-test--response-visit response)
                         (list request-buffer 7 "## Create" nil)))
          ;; Lines added above: the marker follows them.
          (with-current-buffer request-buffer
            (goto-char (point-min))
            (insert "@id = 1\n\n"))
          (should (equal (devtools-http-test--response-visit response)
                         (list request-buffer 9 "## Create" nil)))
          ;; The block edited: the marker followed it, so this is where
          ;; it is now, changed.
          (with-current-buffer request-buffer
            (devtools-http-test--goto "POST /orders")
            (insert "#@ customer = acme\n"))
          (should (equal (devtools-http-test--response-visit response)
                         (list request-buffer 9 "## Create"
                               '("The request changed since it was sent; this is where it is now"))))
          ;; Its text cut and pasted elsewhere: found there.
          (with-current-buffer request-buffer
            (devtools-http-test--goto "#@ customer")
            (delete-region (point) (line-beginning-position 2))
            (devtools-http-test--goto "## Create")
            (let ((text (delete-and-extract-region (point) (point-max))))
              (devtools-http-test--goto "## Get")
              (insert text "\n")))
          (should (equal (devtools-http-test--response-visit response)
                         (list request-buffer 5 "## Create"
                               '("The request moved since it was sent; this is where it is now")))))))))

(ert-deftest devtools-http-test-response-visit-block-typed-above ()
  ;; A block typed at the start of the ## line goes above the block; the
  ;; marker moves on with it, as it does for lines added further up.
  (devtools-http-test--response-with-request-file
    (let ((request-buffer (current-buffer)))
      (devtools-http-test--response-with-buffer (devtools-http-test--response-location "Get")
        (let ((response (current-buffer)))
          (with-current-buffer request-buffer
            (devtools-http-test--goto "## Get")
            (insert "## New\nGET /new\n#!\n\n"))
          (should (equal (devtools-http-test--response-visit response)
                         (list request-buffer 7 "## Get" nil))))))))

(ert-deftest devtools-http-test-response-visit-closed-file ()
  (devtools-http-test--response-with-request-file
    (let ((location (devtools-http-test--response-location "Create")))
      (devtools-http-test--response-with-buffer location
        (let ((response (current-buffer)))
          ;; The file closed, the marker goes with it: the line it was on.
          (kill-buffer (find-buffer-visiting file))
          (pcase-let ((`(,buffer . ,place) (devtools-http-test--response-visit response)))
            (should (equal (buffer-file-name buffer) file))
            (should (equal place '(7 "## Create" nil)))
            (kill-buffer buffer))
          ;; Moved in the file meanwhile: found by its text.
          (write-region (concat "@id = 1\n\n" devtools-http-test--response-file) nil file nil 'silent)
          (pcase-let ((`(,buffer . ,place) (devtools-http-test--response-visit response)))
            (should (equal place '(9 "## Create"
                                     ("The request moved since it was sent; this is where it is now"))))
            (kill-buffer buffer))
          ;; Changed, and no marker: only the line it was on.
          (write-region (string-replace "POST" "PUT" devtools-http-test--response-file) nil file nil 'silent)
          (pcase-let ((`(,buffer . ,place) (devtools-http-test--response-visit response)))
            (should (equal place '(7 "## Create"
                                     ("The request changed since it was sent; this is where it was"))))
            (kill-buffer buffer))
          ;; Gone.
          (delete-file file)
          (should (string-match-p "no longer exists"
                                  (devtools-http-test--error
                                   (lambda () (save-window-excursion
                                                (devtools-http-response-visit-request)))))))))))

(ert-deftest devtools-http-test-response-visit-no-file ()
  (devtools-http-test--response-with-buffer nil
    (should (string-match-p "This request was not sent from a file"
                            (devtools-http-test--error #'devtools-http-response-visit-request))))
  ;; A request buffer visiting no file has no location.
  (devtools-http-test--with-profiles '((:name "api"))
    (devtools-http-test--with-file "## A\nGET http://api.test/\n#!\n"
      (should-not (apply #'devtools-http--request-location (devtools-http--block-bounds))))))

(ert-deftest devtools-http-test-response-send ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-test--with-server
      (lambda (_) (devtools-http-test--reply "application/json" "{\"id\":7}"))
    (insert "## Health\nGET /health\n#!\n\n## Get\nGET /orders/7\n#!\n")
    (devtools-http-test--goto "GET /orders")
    (save-window-excursion (devtools-http-send))
    (should (eq (devtools-http-test--wait (get-buffer response)) 'done))
    (let ((request-buffer (current-buffer)))
      (with-current-buffer response
        (let ((kill-ring nil))
          (should (eql (plist-get (plist-get devtools-http-response--info :location) :line) 5))
          (devtools-http-response-copy)
          (should (equal (car kill-ring) "{\n  \"id\": 7\n}"))
          (devtools-http-response-copy-all)
          (should (string-match-p "\\`HTTP/1.1 200 OK\n\\(?:.+\n\\)*Content-Type: application/json\n\\(?:.+\n\\)*\n{\n  \"id\": 7\n}\\'"
                                  (car kill-ring))))
        ;; g sends it again from the same place.
        (save-window-excursion (devtools-http-response-rerun))
        (should (eq (devtools-http-test--wait (current-buffer)) 'done))
        (should (equal (devtools-http-test--response-visit (current-buffer))
                       (list request-buffer 5 "## Get" nil)))))))

(ert-deftest devtools-http-test-response-send-binary ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-test--with-server
      (lambda (_) (devtools-http-test--reply "application/octet-stream" (unibyte-string 0 255 1 254)))
    (insert "## Bytes\nGET /bytes\n#!\n")
    (devtools-http-test--goto "GET")
    (save-window-excursion (devtools-http-send))
    (should (eq (devtools-http-test--wait (get-buffer response)) 'done))
    (with-current-buffer response
      (let ((kill-ring nil))
        (should (string-match-p "binary" (devtools-http-test--error #'devtools-http-response-copy)))
        (devtools-http-response-copy-all)
        (should (string-suffix-p "\n\n" (car kill-ring)))
        (should-not (string-match-p (regexp-quote (base64-encode-string (unibyte-string 0 255 1 254)))
                                    (car kill-ring)))))))

(provide 'devtools-http-test)
;;; devtools-http-test.el ends here
