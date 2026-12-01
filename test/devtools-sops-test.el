;;; devtools-sops-test.el --- Tests for secrets from sops files  -*- lexical-binding: t; -*-

;; Run with run-tests.sh.  They need sops, age-keygen and gpg on the
;; path (the flake's dev shell has them), and are skipped without.  A
;; run makes a GPG key without passphrase and an age key of its own, in
;; a temporary directory, and encrypts a file for each.

;;; Code:

(require 'ert)
(require 'devtools)
(require 'devtools-http-test
         (expand-file-name "devtools-http-test" (file-name-directory (or load-file-name buffer-file-name))))

(defconst devtools-sops-test--plain
  "db:
  password: s3cret
  port: 5432
api:
  token: tok
list:
  - first
  - second
enabled: true
"
  "The secrets every encrypted file of the fixture holds.")

(defvar devtools-sops-test--dir nil
  "The fixture's directory, made on first use, see `devtools-sops-test--fixture'.")

(defconst devtools-sops-test--examples
  (expand-file-name "../examples/" (file-name-directory (or load-file-name buffer-file-name)))
  "The directory of the examples, secrets.yaml and sops.yaml among them.")

(defvar devtools-sops-test--fingerprint nil
  "The fingerprint of the fixture's GPG key.")

(defun devtools-sops-test--run (program &rest args)
  "Run PROGRAM with ARGS and return its output; signal an error if it fails."
  (with-temp-buffer
    (unless (eql 0 (apply #'call-process program nil t nil args))
      (error "%s failed: %s" program (buffer-string)))
    (buffer-string)))

(defun devtools-sops-test--gnupg-environment (dir)
  "Return `process-environment' with the GNUPGHOME of the fixture in DIR."
  (cons (concat "GNUPGHOME=" (expand-file-name "gnupg" dir)) process-environment))

(defun devtools-sops-test--fixture ()
  "Return the fixture's directory, made on first use.
It holds gnupg/ (a GNUPGHOME with a key without passphrase),
age.txt (an age key), plain.yaml and the same secrets encrypted with
sops for both keys (both.yaml), for age only (age.yaml) and for GPG
only (gpg.yaml)."
  (or devtools-sops-test--dir
      (let* ((dir (file-name-as-directory (make-temp-file "devtools-sops" t)))
             (process-environment (devtools-sops-test--gnupg-environment dir))
             (age-file (expand-file-name "age.txt" dir))
             (plain (expand-file-name "plain.yaml" dir)))
        (add-hook 'kill-emacs-hook
                  (lambda ()
                    (let ((process-environment (devtools-sops-test--gnupg-environment dir)))
                      (call-process "gpgconf" nil nil nil "--kill" "gpg-agent"))
                    (delete-directory dir t)))
        (make-directory (expand-file-name "gnupg" dir))
        (set-file-modes (expand-file-name "gnupg" dir) #o700)
        (devtools-sops-test--run "gpg" "--batch" "--passphrase" "" "--quick-gen-key"
                                 "devtools test <test@devtools.test>" "default" "default" "never")
        (devtools-sops-test--run "age-keygen" "-o" age-file)
        (with-temp-file plain (insert devtools-sops-test--plain))
        (let* ((keys (devtools-sops-test--run "gpg" "--list-keys" "--with-colons"))
               (fingerprint (and (string-match "^fpr:+\\([0-9A-F]+\\):" keys) (match-string 1 keys)))
               (recipient (string-trim (devtools-sops-test--run "age-keygen" "-y" age-file))))
          (pcase-dolist (`(,name . ,keys) `(("both.yaml" "--pgp" ,fingerprint "--age" ,recipient)
                                            ("age.yaml" "--age" ,recipient)
                                            ("gpg.yaml" "--pgp" ,fingerprint)))
            (apply #'devtools-sops-test--run "sops" "encrypt"
                   (append keys (list "--output" (expand-file-name name dir) plain))))
          (setq devtools-sops-test--fingerprint fingerprint))
        (setq devtools-sops-test--dir dir))))

(defmacro devtools-sops-test--with-keys (&rest body)
  "Run BODY with the fixture's keys and nothing decrypted yet.
`devtools-sops-file' is its both.yaml, and GPG tried first.  Skip
the test without sops, age-keygen or gpg."
  (declare (indent 0))
  `(progn
     (skip-unless (and (executable-find "sops") (executable-find "age-keygen") (executable-find "gpg")))
     (let* ((dir (devtools-sops-test--fixture))
            (process-environment (devtools-sops-test--gnupg-environment dir))
            (devtools-sops-program "sops")
            (devtools-sops-file (expand-file-name "both.yaml" dir))
            (devtools-sops-try-first 'gpg)
            (devtools-sops-age-key-file (expand-file-name "age.txt" dir)))
       (devtools-sops-forget)
       (unwind-protect
           (progn ,@body)
         (devtools-sops-forget)))))

(defun devtools-sops-test--script (dir name program)
  "Write in DIR a script NAME logging its environment, then running PROGRAM.
It appends the SOPS_ variables it was run with to NAME.log in DIR,
one line per run.  Return the script's file name."
  (let ((script (expand-file-name name dir)))
    (with-temp-file script
      (insert (format "#!/bin/sh\necho \"order=$SOPS_DECRYPTION_ORDER age=$SOPS_AGE_KEY_FILE\" >> %s\nexec %s \"$@\"\n"
                      (shell-quote-argument (concat script ".log"))
                      (shell-quote-argument (executable-find program)))))
    (set-file-modes script #o755)
    (delete-file (concat script ".log"))
    script))

(defun devtools-sops-test--log (script)
  "Return the lines SCRIPT logged, see `devtools-sops-test--script'."
  (let ((log (concat script ".log")))
    (and (file-exists-p log)
         (with-temp-buffer
           (insert-file-contents log)
           (split-string (buffer-string) "\n" t)))))

(defun devtools-sops-test--error (thunk)
  "Return the message of the `user-error' THUNK signals."
  (cadr (should-error (funcall thunk) :type 'user-error)))

;;; Lookups

(ert-deftest devtools-sops-test-secret ()
  (devtools-sops-test--with-keys
    (should (equal (devtools-sops-secret "db.password") "s3cret"))
    ;; A number is formatted; a number in the path is an element of a list.
    (should (equal (devtools-sops-secret "db.port") "5432"))
    (should (equal (devtools-sops-secret "list.1") "second"))
    (should (equal (devtools-sops-secret 'api.token) "tok"))
    ;; Another file, relative to the directory of `devtools-sops-file'.
    (should (equal (devtools-sops-secret "api.token" "age.yaml") "tok"))
    (should (equal (devtools-sops-secret "api.token" (expand-file-name "gpg.yaml" dir)) "tok"))))

(ert-deftest devtools-sops-test-secret-errors ()
  (devtools-sops-test--with-keys
    (pcase-dolist (`(,key ,file ,message)
                   '(("db.nope" nil "\\`No db.nope in .*both.yaml\\'")
                     ("list.5" nil "\\`No list.5 in")
                     ("db.password.x" nil "\\`No db.password.x in")
                     ("db" nil "\\`db in .*both.yaml is not a string or a number\\'")
                     ("enabled" nil "\\`enabled in .* is not a string or a number")
                     ("db.password" "missing.yaml" "\\`No sops file .*missing.yaml\\'")))
      (should (string-match-p message (devtools-sops-test--error
                                       (lambda () (devtools-sops-secret key file))))))
    (let ((devtools-sops-file nil))
      (should (string-match-p (regexp-quote (format-message "(sops KEY) needs a file: set `devtools-sops-file'"))
                              (devtools-sops-test--error (lambda () (devtools-sops-secret "db.password")))))
      ;; Without `devtools-sops-file', a relative file is in the home directory.
      (should (string-match-p "\\`No sops file ~/devtools-no-such-file.yaml\\'"
                              (devtools-sops-test--error
                               (lambda () (devtools-sops-secret "db.password" "devtools-no-such-file.yaml"))))))))

(ert-deftest devtools-sops-test-value ()
  (devtools-sops-test--with-keys
    (should (equal (devtools-sops-value '(sops "db.password") "here") "s3cret"))
    (should (equal (devtools-sops-value '(sops api.token "gpg.yaml") "here") "tok"))
    (dolist (spec '((sops) (sops nil) (sops 1) (sops "a" b) (sops "a" "b" "c") (pass "a") "s3cret"))
      (should (equal (devtools-sops-test--error (lambda () (devtools-sops-value spec ":password of app")))
                     (format ":password of app must be (sops KEY) or (sops KEY FILE), not %S" spec))))))

;;; Decrypting

(ert-deftest devtools-sops-test-kept-until-changed ()
  (devtools-sops-test--with-keys
    (let* ((devtools-sops-program (devtools-sops-test--script dir "sops-logged" "sops")))
      (should (equal (devtools-sops-secret "db.password") "s3cret"))
      (should (equal (devtools-sops-secret "api.token") "tok"))
      (should (= (length (devtools-sops-test--log devtools-sops-program)) 1))
      ;; Decrypted again once the file changed...
      (set-file-times devtools-sops-file (time-add nil 10))
      (should (equal (devtools-sops-secret "api.token") "tok"))
      (should (= (length (devtools-sops-test--log devtools-sops-program)) 2))
      ;; ... or forgotten.
      (devtools-sops-forget)
      (should (equal (devtools-sops-secret "api.token") "tok"))
      (should (= (length (devtools-sops-test--log devtools-sops-program)) 3)))))

(ert-deftest devtools-sops-test-try-first ()
  (devtools-sops-test--with-keys
    (let ((devtools-sops-program (devtools-sops-test--script dir "sops-logged" "sops"))
          (gpg (devtools-sops-test--script dir "gpg-logged" "gpg")))
      (setq process-environment (cons (concat "SOPS_GPG_EXEC=" gpg) process-environment))
      ;; GPG first by default: a file for both keys is decrypted with GPG...
      (should (equal (devtools-sops-secret "db.password") "s3cret"))
      (should (equal (devtools-sops-test--log devtools-sops-program)
                     (list (format "order=pgp,age age=%s" devtools-sops-age-key-file))))
      (should (devtools-sops-test--log gpg))
      ;; ... and with age first, without GPG.
      (devtools-sops-forget)
      (delete-file (concat gpg ".log"))
      (let ((devtools-sops-try-first 'age)
            (devtools-sops-age-key-file nil)
            (process-environment (cons (concat "SOPS_AGE_KEY_FILE=" (expand-file-name "age.txt" dir))
                                       process-environment)))
        (should (equal (devtools-sops-secret "db.password") "s3cret"))
        ;; Without `devtools-sops-age-key-file', sops's own.
        (should (equal (cadr (devtools-sops-test--log devtools-sops-program))
                       (format "order=age,pgp age=%s" (expand-file-name "age.txt" dir))))
        (should-not (devtools-sops-test--log gpg)))
      ;; A file for one key only is decrypted with it, whichever comes first.
      (let ((devtools-sops-try-first 'gpg))
        (should (equal (devtools-sops-secret "db.password" "age.yaml") "s3cret")))
      (let ((devtools-sops-try-first 'age))
        (should (equal (devtools-sops-secret "db.password" "gpg.yaml") "s3cret"))))))

(ert-deftest devtools-sops-test-failures ()
  (devtools-sops-test--with-keys
    (let ((devtools-sops-age-key-file (expand-file-name "no-such-key.txt" dir)))
      (should (string-match-p "\\`sops could not decrypt .*age.yaml: .* (see \\*devtools sops\\*)\\'"
                              (devtools-sops-test--error (lambda () (devtools-sops-secret "db.password" "age.yaml")))))
      ;; What sops said, whole.
      (should (string-match-p "no-such-key.txt\\|Recovery failed"
                              (with-current-buffer "*devtools sops*" (buffer-string))))
      ;; Not kept: decrypted once it can be.
      (let ((devtools-sops-age-key-file (expand-file-name "age.txt" dir)))
        (should (equal (devtools-sops-secret "db.password" "age.yaml") "s3cret"))))
    (should (string-match-p "\\`sops could not decrypt .*plain.yaml: "
                            (devtools-sops-test--error (lambda () (devtools-sops-secret "db.password" "plain.yaml")))))
    (let ((devtools-sops-program "devtools-no-such-sops"))
      (should (equal (devtools-sops-test--error (lambda () (devtools-sops-secret "db.password")))
                     (format-message "No devtools-no-such-sops program: install sops, or set `devtools-sops-program'"))))))

(ert-deftest devtools-sops-test-example ()
  ;; examples/secrets.yaml, encrypted as its comment says, with
  ;; examples/sops.yaml as .sops.yaml, the fixture's key in it.
  (devtools-sops-test--with-keys
    (let* ((examples devtools-sops-test--examples)
           (secrets (expand-file-name "secrets" dir))
           (default-directory (file-name-as-directory secrets))
           (devtools-sops-file (expand-file-name "devtools.yaml" secrets)))
      (make-directory secrets t)
      (copy-file (expand-file-name "secrets.yaml" examples) devtools-sops-file t)
      (with-temp-file ".sops.yaml"
        (insert-file-contents (expand-file-name "sops.yaml" examples))
        (should (search-forward "0000000000000000000000000000000000000000" nil t))
        (replace-match devtools-sops-test--fingerprint t t))
      (devtools-sops-test--run "sops" "encrypt" "-i" "devtools.yaml")
      (with-temp-buffer
        (insert-file-contents devtools-sops-file)
        (should-not (search-forward "devpass" nil t)))
      (pcase-dolist (`(,key . ,value) '(("local.db" . "devpass")
                                        ("staging.client-secret" . "STG-SECRET")
                                        ("prod.httpbin.token" . "any-token")
                                        ("prod.httpbin.password" . "pass")
                                        ("prod.client-secret" . "PRD-SECRET")
                                        ("prod.replicas.0" . "devpass")))
        (should (equal (devtools-sops-secret key) value)))
      ;; The sops environment of examples/profiles.el finds its secrets there.
      (let ((devtools-profiles nil)
            (devtools-http-functions-file nil)
            (devtools--current-profile nil))
        (load (expand-file-name "profiles.el" examples) nil t)
        (should (equal (devtools-sql--password (car (devtools-env :postgres 'sops))) "devpass"))
        (pcase-dolist (`(,api . ,authorization)
                       `(("httpbin" . "Bearer any-token")
                         ("httpbin-basic" . ,(concat "Basic " (base64-encode-string "user:pass" t)))))
          (let ((request (devtools-http-evaluate-request
                          '(:method "GET" :url "/get")
                          (seq-find (lambda (a) (equal (plist-get a :name) api)) (devtools-env :http 'sops))
                          'sops)))
            (should (equal (cdr (assoc "Authorization" (plist-get request :headers))) authorization))))))))

;;; Postgres and HTTP

(ert-deftest devtools-sops-test-sql-password ()
  (devtools-sops-test--with-keys
    (devtools-test--with-profiles
      (let ((conn '(:name "app" :host "localhost" :port 5432 :user "dev" :database "app"
                    :password (sops "db.password"))))
        (should (equal (devtools-sql--password conn) "s3cret"))
        (should (member "PGPASSWORD=s3cret" (devtools-sql--environment conn 'local)))
        (should (equal (plist-get (devtools-sql--server-params conn 'local) :password) "s3cret"))
        (should (equal (devtools-sops-test--error
                        (lambda () (devtools-sql--password (plist-put (copy-sequence conn) :password "s3cret"))))
                       ":password of app must be (sops KEY) or (sops KEY FILE), not \"s3cret\""))
        ;; Without :password, auth-source's, as before.
        (should (equal (devtools-sql--password (devtools-test--conn 'local "app")) "devpass"))))))

(ert-deftest devtools-sops-test-http ()
  (devtools-sops-test--with-keys
    (devtools-http-test--with-profiles
        '((:name "api" :base-url "http://api.test" :auth bearer :auth-secret (sops "api.token"))
          (:name "basic" :base-url "http://api.test" :auth basic :auth-login "alice"
           :auth-secret (sops "db.password" "gpg.yaml"))
          (:name "bad" :base-url "http://api.test" :auth bearer :auth-secret "tok"))
      (devtools-http-test--with-file "## A
GET /a
X-Token: {{(sops api.token)}}
X-Other: {{(sops \"db.password\" \"gpg.yaml\")}}
#!

## None
#@@ auth = none
GET /b
#!
"
        (devtools-http-test--goto "GET /a")
        (let ((request (devtools-http-test--resolve)))
          ;; The API's :auth-secret, not auth-source's t0k.
          (should (equal (cdr (assoc "Authorization" (plist-get request :headers))) "Bearer tok"))
          (should (equal (cdr (assoc "X-Token" (plist-get request :headers))) "tok"))
          (should (equal (cdr (assoc "X-Other" (plist-get request :headers))) "s3cret"))
          ;; The template, kept in the history, has the calls, not the secrets.
          (should (equal (plist-get (plist-get request :template) :headers)
                         '(("X-Token" . "{{(sops api.token)}}")
                           ("X-Other" . "{{(sops \"db.password\" \"gpg.yaml\")}}")))))
        (devtools-http-test--goto "GET /b")
        (should-not (assoc "Authorization" (plist-get (devtools-http-test--resolve) :headers))))
      (let ((basic (devtools-http-evaluate-request '(:method "GET" :url "/a")
                                                   (nth 1 (devtools-env :http 'local)) 'local))
            (bad (lambda () (devtools-http-evaluate-request '(:method "GET" :url "/a")
                                                            (nth 2 (devtools-env :http 'local)) 'local))))
        (should (equal (cdr (assoc "Authorization" (plist-get basic :headers)))
                       (concat "Basic " (base64-encode-string "alice:s3cret" t))))
        (should (equal (devtools-sops-test--error bad)
                       ":auth-secret of local/bad must be (sops KEY) or (sops KEY FILE), not \"tok\""))))))

(provide 'devtools-sops-test)
;;; devtools-sops-test.el ends here
