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
        ;; The API's headers first, a request header replacing its namesake.
        (should (equal (plist-get request :headers)
                       '(("Accept" . "application/json")
                         ("X-Env" . "acme")
                         ("Content-Type" . "application/json")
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
                     '(("Authorization" . "Bearer mine")))))
    ;; Credentials go by the host the request goes to.
    (devtools-http-test--with-file "## A\n#@@ base-url = http://other.test\nGET /x\n#!\n"
      (should (string-match-p "No bearer credentials for other.test"
                              (devtools-http-test--error #'devtools-http-test--resolve)))))
  (devtools-http-test--with-profiles
      '((:name "api" :base-url "http://api.test" :auth basic))
    (devtools-http-test--with-file "## A\nGET /x\n#!\n"
      (should (equal (plist-get (devtools-http-test--resolve) :headers)
                     `(("Authorization" . ,(concat "Basic " (base64-encode-string "token:t0k" t)))))))))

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

(provide 'devtools-http-test)
;;; devtools-http-test.el ends here
