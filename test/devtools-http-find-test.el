;;; devtools-http-find-test.el --- Tests for finding request files and requests  -*- lexical-binding: t; -*-

;; Run with run-tests.sh.  Everything happens in a temporary request
;; directory; nothing is sent.

;;; Code:

(require 'ert)
(require 'devtools)

(defmacro devtools-http-find-test--with-files (&rest body)
  "Run BODY with environments local, empty and prod and an empty request directory.
local has the APIs api and auth, prod the API api, empty none.  Buffers
visiting the directory are killed afterwards, unsaved or not."
  (declare (indent 0))
  `(let* ((devtools--current-profile nil)
          (devtools-default-profile nil)
          (devtools-profiles
           '((local :http ((:name "api" :base-url "http://127.0.0.1:8088")
                           (:name "auth" :base-url "http://127.0.0.1:8088/auth")))
             (empty)
             (prod :production t
                   :http ((:name "api" :base-url "http://127.0.0.1:8088")))))
          (devtools-http-request-directory (file-name-as-directory
                                            (make-temp-file "devtools-http" t))))
     (unwind-protect
         (progn ,@body)
       (dolist (buffer (buffer-list))
         (when-let* ((file (buffer-file-name buffer))
                     ((string-prefix-p (file-truename devtools-http-request-directory)
                                       (file-truename file))))
           (with-current-buffer buffer
             (set-buffer-modified-p nil)
             (kill-buffer))))
       (delete-directory devtools-http-request-directory t))))

(defun devtools-http-find-test--api (profile name)
  "Return the API NAME of PROFILE."
  (seq-find (lambda (api) (equal (plist-get api :name) name))
            (devtools-env :http profile)))

(defun devtools-http-find-test--write (profile api &optional name text)
  "Write TEXT to the request file NAME of API in PROFILE."
  (let ((file (devtools-http--request-file (devtools-http-find-test--api profile api)
                                           profile name)))
    (make-directory (file-name-directory file) t)
    (write-region (or text "") nil file nil 'silent)
    file))

(defmacro devtools-http-find-test--choosing (var pick &rest body)
  "Run BODY with `completing-read' setting VAR to its candidates, as text.
It returns the first candidate PICK, a function, accepts."
  (declare (indent 2))
  `(cl-letf (((symbol-function 'completing-read)
              (lambda (_prompt candidates &rest _)
                (setq ,var (mapcar (lambda (c) (substring-no-properties (car c))) candidates))
                (seq-find ,pick ,var))))
     ,@body))

;;; Descriptions

(ert-deftest devtools-http-find-test-file-description ()
  (let ((file (make-temp-file "devtools-desc" nil ".http")))
    (unwind-protect
        (progn
          (write-region "#  Orders API  \n## Get\nGET /x\n#!\n" nil file nil 'silent)
          (should (equal (devtools-http--file-description file) "Orders API"))
          (write-region "#Users\n" nil file nil 'silent)
          (should (equal (devtools-http--file-description file) "Users"))
          ;; A request, a parameter, a setting or a block end is no description.
          (dolist (text '("## Get an order\nGET /x\n#!\n" "#@ id = 1\n" "#@@ timeout = 5s\n"
                          "#!\n" "GET /x # not a description\n" "#\nGET /x\n" ""))
            (write-region text nil file nil 'silent)
            (should-not (devtools-http--file-description file))))
      (delete-file file))))

;;; Finding request files

(ert-deftest devtools-http-find-test-find-file ()
  (devtools-http-find-test--with-files
    (let (collection)
      (devtools-http-find-test--write 'local "api" nil "# Orders API\n")
      (devtools-http-find-test--write 'local "api" "orders" "# Create, list and cancel orders\n")
      (devtools-http-find-test--write 'local "api" "users" "## Get a user\nGET /users/1\n#!\n")
      (devtools-http-find-test--write 'local "auth" "token" "#@ client = web\n")
      (devtools-http-find-test--write 'prod "api" "fix" "# Fix totals\n")
      (devtools-http-find-test--choosing collection
          (lambda (c) (string-match-p "cancel" c))
        (let ((buffer (save-window-excursion (devtools-http-find-file))))
          (should (equal collection
                         '("api         Orders API"
                           "api/orders  Create, list and cancel orders"
                           "api/users"
                           "auth        (default file)"
                           "auth/token")))
          (with-current-buffer buffer
            (should (string-suffix-p "/local/api/orders.http" buffer-file-name))
            (should (derived-mode-p 'devtools-http-mode))
            (should devtools-http-request-mode)
            (should (eq devtools-http-profile 'local))
            (should (equal (plist-get devtools-http-api :name) "api"))
            (should (equal devtools-http-request-name "orders")))))
      ;; Every environment, prefixed with its name.
      (devtools-http-find-test--choosing collection #'identity
        (save-window-excursion (devtools-http-find-file t))
        (should (member "prod/api/fix      Fix totals" collection))
        (should (member "prod/api          (default file)" collection))
        (should (member "local/auth/token" collection))
        (should-not (seq-find (lambda (c) (string-prefix-p "empty" c)) collection))))))

(ert-deftest devtools-http-find-test-default-files-not-created-yet ()
  (devtools-http-find-test--with-files
    (let (collection)
      (devtools-http-find-test--choosing collection
          (lambda (c) (string-prefix-p "prod/api " c))
        (let ((buffer (save-window-excursion (devtools-http-find-file-everywhere))))
          (should (equal collection '("local/api   (default file)"
                                      "local/auth  (default file)"
                                      "prod/api    (default file)")))
          (with-current-buffer buffer
            (should (string-suffix-p "/prod/api.http" buffer-file-name))
            (should-not (file-exists-p buffer-file-name))
            (should (file-directory-p (file-name-directory buffer-file-name)))
            (should (eq devtools-http-profile 'prod))
            (should (equal (plist-get devtools-http-api :name) "api"))
            (should-not devtools-http-request-name)))))))

(ert-deftest devtools-http-find-test-find-file-without-apis ()
  (devtools-http-find-test--with-files
    (let ((devtools--current-profile 'empty))
      (should-error (devtools-http-find-file) :type 'user-error)
      (should-error (devtools-http-find-request) :type 'user-error))))

(ert-deftest devtools-http-find-test-follows-buffer ()
  (devtools-http-find-test--with-files
    (let (collection)
      (with-temp-buffer
        (devtools-http--link-request-buffer (devtools-http-find-test--api 'prod "api") 'prod)
        ;; prod's files, though the current environment is local.
        (devtools-http-find-test--choosing collection #'identity
          (save-window-excursion (devtools-http-find-file))
          (should (equal collection '("api  (default file)"))))))))

;;; Finding requests

(ert-deftest devtools-http-find-test-find-request ()
  (devtools-http-find-test--with-files
    (let (collection)
      (devtools-http-find-test--write
       'local "api" nil
       (concat "# Orders API\n@id = 1\n\n"
               "## Get an order\nGET /orders/{{id}}\n#!\n\n"
               "# a plain comment\n"
               "##\nGET /no-description\n#!\n\n"
               "  ##   Create an order  \nPOST /orders\n\n{}\n#!\n"))
      ;; A ## first line describes its request, not the file.
      (devtools-http-find-test--write 'local "auth" "token" "## Get a token\nPOST /token\n#!\n")
      (devtools-http-find-test--write 'prod "api" "fix" "# Fix totals\n\n## Recompute totals\nPOST /totals\n#!\n")
      (devtools-http-find-test--choosing collection
          (lambda (c) (string-match-p "Create" c))
        (let ((buffer (save-window-excursion (devtools-http-find-request))))
          (should (equal collection
                         '("Get an order     api:4"
                           "Create an order  api:13"
                           "Get a token      auth/token:1")))
          (with-current-buffer buffer
            (should (string-suffix-p "/local/api.http" buffer-file-name))
            (should devtools-http-request-mode)
            (should (eq devtools-http-profile 'local))
            (should-not devtools-http-request-name)
            (should (equal (buffer-substring (point) (line-end-position))
                           "  ##   Create an order  ")))))
      ;; Every environment, prefixed with its name.
      (devtools-http-find-test--choosing collection
          (lambda (c) (string-prefix-p "Recompute" c))
        (let ((buffer (save-window-excursion (devtools-http-find-request-everywhere))))
          (should (member "Get an order      local/api:4" collection))
          (should (member "Recompute totals  prod/api/fix:3" collection))
          (with-current-buffer buffer
            (should (string-suffix-p "/prod/api/fix.http" buffer-file-name))
            (should (eq devtools-http-profile 'prod))
            (should (equal devtools-http-request-name "fix"))
            (should (= (line-number-at-pos) 3))))))))

(ert-deftest devtools-http-find-test-find-request-unsaved ()
  (devtools-http-find-test--with-files
    (let ((file (devtools-http-find-test--write 'local "api" "orders"
                                                "# Orders\n\n## Get an order\nGET /orders/1\n#!\n"))
          collection)
      (with-current-buffer (find-file-noselect file)
        ;; Unsaved: a request added, another renamed.
        (goto-char (point-min))
        (search-forward "Get an order")
        (replace-match "List orders")
        (goto-char (point-max))
        (insert "\n## Cancel an order\nDELETE /orders/1\n#!\n"))
      ;; A default file not saved yet is read from its buffer too.
      (make-directory (expand-file-name "prod" devtools-http-request-directory))
      (with-current-buffer (find-file-noselect
                            (devtools-http--request-file (devtools-http-find-test--api 'prod "api")
                                                         'prod))
        (insert "## Health\nGET /status/200\n#!\n"))
      (devtools-http-find-test--choosing collection
          (lambda (c) (string-prefix-p "Cancel" c))
        (let ((buffer (save-window-excursion (devtools-http-find-request))))
          (should (equal collection '("List orders      api/orders:3"
                                      "Cancel an order  api/orders:7")))
          (should (eq buffer (find-buffer-visiting file)))
          (with-current-buffer buffer
            (should (buffer-modified-p))
            (should (equal (buffer-substring (point) (line-end-position))
                           "## Cancel an order")))))
      (devtools-http-find-test--choosing collection #'identity
        (save-window-excursion (devtools-http-find-request t))
        (should (member "Health           prod/api:1" collection))))))

(ert-deftest devtools-http-find-test-commands ()
  (dolist (command '(devtools-http-find-file devtools-http-find-file-everywhere
                     devtools-http-find-request devtools-http-find-request-everywhere))
    (should (commandp command))))

;;; devtools-http-find-test.el ends here
