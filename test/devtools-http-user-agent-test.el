;;; devtools-http-user-agent-test.el --- Tests for the User-Agent of requests  -*- lexical-binding: t; -*-

;; Run with run-tests.sh.  `devtools-http-user-agent', the API's and the
;; request's User-Agent; the integration tests send requests to an HTTP
;; server run by Emacs itself, which answers with the request it got.

;;; Code:

(require 'ert)
(require 'lisp-mnt)
(require 'devtools)
(require 'devtools-http-test
         (expand-file-name "devtools-http-test" (file-name-directory (or load-file-name buffer-file-name))))

(defun devtools-http-user-agent-test--echo (request)
  "Answer REQUEST with its own text."
  (devtools-http-test--reply "text/plain" request))

(defun devtools-http-user-agent-test--sent (text)
  "Return the User-Agent lines of TEXT, a request as the server got it."
  (let ((case-fold-search t) lines (start 0))
    (while (string-match "^User-Agent:.*\r$" text start)
      (push (match-string 0 text) lines)
      (setq start (match-end 0)))
    (nreverse lines)))

(defun devtools-http-user-agent-test--send (block)
  "Send the request of BLOCK, the line starting it; return the User-Agent lines it went with."
  (devtools-http-test--goto block)
  (save-window-excursion (devtools-http-send))
  (let ((buffer (get-buffer "*HTTP Response: local/api*")))
    (should (eq (devtools-http-test--wait buffer) 'done))
    (devtools-http-user-agent-test--sent (with-current-buffer buffer (buffer-string)))))

(ert-deftest devtools-http-user-agent-test-default ()
  ;; The version of devtools.el's header, not one written here.
  (should (equal devtools-version
                 (lm-version (expand-file-name "devtools.el" (file-name-directory
                                                              (locate-library "devtools-profiles"))))))
  (should devtools-version)
  (should (equal (eval (car (get 'devtools-http-user-agent 'standard-value)) t)
                 (concat "devtools/" devtools-version))))

(ert-deftest devtools-http-user-agent-test-precedence ()
  (let ((devtools-http-user-agent "devtools/test"))
    (devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
      ;; The option, after the request's headers.
      (devtools-http-test--with-file "## A\nGET /x\nAccept: text/plain\n#!\n"
        (should (equal (plist-get (devtools-http-test--resolve) :headers)
                       '(("Accept" . "text/plain") ("User-Agent" . "devtools/test")))))
      (let ((devtools-http-user-agent nil))
        (devtools-http-test--with-file "## A\nGET /x\n#!\n"
          (should-not (plist-get (devtools-http-test--resolve) :headers)))))
    (devtools-http-test--with-profiles
        '((:name "api" :base-url "http://api.test" :headers (("User-Agent" . "api/1"))))
      ;; The API's wins over the option, even nil.
      (devtools-http-test--with-file "## A\nGET /x\n#!\n"
        (should (equal (plist-get (devtools-http-test--resolve) :headers) '(("User-Agent" . "api/1"))))
        (let ((devtools-http-user-agent nil))
          (should (equal (plist-get (devtools-http-test--resolve) :headers) '(("User-Agent" . "api/1"))))))
      ;; The request's over both, whatever its case.
      (devtools-http-test--with-file "## A\nGET /x\nuser-agent: mine\n#!\n"
        (should (equal (plist-get (devtools-http-test--resolve) :headers) '(("user-agent" . "mine"))))))))

(ert-deftest devtools-http-user-agent-test-send ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-test--with-server #'devtools-http-user-agent-test--echo
    (insert "## Default\nGET /a\n#!\n\n## Own\nGET /b\nUser-Agent: mine/2\n#!\n\n## Empty\nGET /c\nUser-Agent:\n#!\n")
    (should (equal (devtools-http-user-agent-test--send "## Default")
                   (list (format "User-Agent: %s\r" devtools-http-user-agent))))
    (should (equal (devtools-http-user-agent-test--send "## Own") '("User-Agent: mine/2\r")))
    ;; An empty one sends none.
    (should-not (devtools-http-user-agent-test--send "## Empty"))
    ;; nil sends none, not Go's.
    (let ((devtools-http-user-agent nil))
      (should-not (devtools-http-user-agent-test--send "## Default"))
      (should (equal (devtools-http-user-agent-test--send "## Own") '("User-Agent: mine/2\r"))))))

(ert-deftest devtools-http-user-agent-test-fetch ()
  (skip-unless (executable-find devtools-server-program))
  (devtools-http-test--with-server #'devtools-http-user-agent-test--echo
    (let ((devtools-http-user-agent "devtools/test"))
      (should (equal (devtools-http-user-agent-test--sent
                      (plist-get (devtools-http-fetch :url (concat base "/token")) :body))
                     '("User-Agent: devtools/test\r")))
      ;; Its own, whatever its case (Go writes it in its own).
      (should (equal (devtools-http-user-agent-test--sent
                      (plist-get (devtools-http-fetch :url (concat base "/token")
                                                      :headers '(("user-agent" . "mine")))
                                 :body))
                     '("User-Agent: mine\r"))))
    (let ((devtools-http-user-agent nil))
      (should-not (devtools-http-user-agent-test--sent
                   (plist-get (devtools-http-fetch :url (concat base "/token")) :body))))))

(ert-deftest devtools-http-user-agent-test-history ()
  (skip-unless (executable-find devtools-server-program))
  ;; Like the API's headers, the option's User-Agent is not recorded; the
  ;; request's own is.
  (let (entries)
    (let ((devtools-http-send-functions (list (lambda (entry) (push entry entries)))))
      (devtools-http-test--with-server #'devtools-http-user-agent-test--echo
        (insert "## Default\nGET /a\n#!\n\n## Own\nGET /b\nUser-Agent: mine/2\n#!\n")
        (devtools-http-user-agent-test--send "## Default")
        (devtools-http-user-agent-test--send "## Own")))
    (should (equal (mapcar (lambda (entry) (plist-get (plist-get entry :template) :headers))
                           (reverse entries))
                   '(nil (("User-Agent" . "mine/2")))))))

(provide 'devtools-http-user-agent-test)
;;; devtools-http-user-agent-test.el ends here
