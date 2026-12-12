;;; devtools-find-open-test.el --- Tests for going to the other open files  -*- lexical-binding: t; -*-

;; Run with run-tests.sh.  Query and request files live in temporary
;; directories; nothing is run or sent.

;;; Code:

(require 'ert)
(require 'devtools)

(defmacro devtools-find-open-test--with-files (&rest body)
  "Run BODY with environments local and prod and empty file directories.
Both have the datasource app and the API api.  The buffers BODY opens
are killed afterwards, unsaved or not."
  (declare (indent 0))
  `(let* ((devtools--current-profile nil)
          (devtools-default-profile nil)
          (devtools-sql-command-profile-function nil)
          (devtools-profiles
           '((local :postgres ((:name "app" :host "localhost" :user "dev" :database "app"))
                    :http ((:name "api" :base-url "http://127.0.0.1:8088")))
             (prod :production t
                   :postgres ((:name "app" :host "pg.prod" :user "ro" :database "app"))
                   :http ((:name "api" :base-url "http://127.0.0.1:8088")))))
          (devtools-sql-query-directory (file-name-as-directory (make-temp-file "devtools-sql" t)))
          (devtools-http-request-directory (file-name-as-directory
                                            (make-temp-file "devtools-http" t)))
          (before (buffer-list)))
     (unwind-protect
         (progn ,@body)
       (dolist (buffer (buffer-list))
         (unless (memq buffer before)
           (with-current-buffer buffer
             (set-buffer-modified-p nil)
             (kill-buffer))))
       (delete-directory devtools-sql-query-directory t)
       (delete-directory devtools-http-request-directory t))))

(defun devtools-find-open-test--query (profile &optional name description)
  "Open the query file NAME of app in PROFILE, with DESCRIPTION if new."
  (save-window-excursion
    (devtools-sql-query (car (devtools-env :postgres profile)) name description profile)))

(defun devtools-find-open-test--request (profile &optional name description)
  "Open the request file NAME of api in PROFILE, with DESCRIPTION if new."
  (save-window-excursion
    (devtools-http-request (car (devtools-env :http profile)) name description profile)))

(defmacro devtools-find-open-test--choosing (var pick &rest body)
  "Run BODY with `completing-read' setting VAR to what it lists.
VAR gets the prompt, then (GROUP . CANDIDATE) for each candidate, as
text.  It returns the first candidate PICK, a function, accepts."
  (declare (indent 2))
  `(cl-letf (((symbol-function 'completing-read)
              (lambda (prompt table &rest _)
                (let* ((candidates (all-completions "" table))
                       (metadata (completion-metadata "" table nil))
                       (group (completion-metadata-get metadata 'group-function)))
                  (should (eq (completion-metadata-get metadata 'display-sort-function)
                              #'identity))
                  (setq ,var (cons prompt
                                   (mapcar (lambda (c)
                                             (cons (funcall group c nil) (substring-no-properties c)))
                                           candidates)))
                  (seq-find ,pick candidates)))))
     ,@body))

(ert-deftest devtools-find-open-test-environment ()
  (devtools-find-open-test--with-files
    (let ((default (devtools-find-open-test--query 'local))
          (report (devtools-find-open-test--query 'local "report" "Monthly revenue"))
          (orders (devtools-find-open-test--request 'local "orders" "Create and cancel orders"))
          listed)
      (devtools-find-open-test--request 'local "users")
      (devtools-find-open-test--query 'prod "fix" "Fix totals")
      (with-current-buffer report
        (devtools-find-open-test--choosing listed (lambda (c) (string-match-p "cancel" c))
          (should (eq (devtools-find-open-environment) orders)))
        ;; This environment's files of both modules, by module, but not this one.
        (should (equal listed
                       '("Open file [local]: "
                         ("Postgres" . "local  Postgres  app         (default file)")
                         ("HTTP" . "local  HTTP      api/orders  Create and cancel orders")
                         ("HTTP" . "local  HTTP      api/users")))))
      ;; In a request file, its environment, whatever the current one.
      (devtools-switch-profile 'prod)
      (with-current-buffer orders
        (devtools-find-open-test--choosing listed #'identity
          (should (eq (devtools-find-open-environment) default)))
        (should (equal (mapcar #'cdr (cdr listed))
                       '("local  Postgres  app         (default file)"
                         "local  Postgres  app/report  Monthly revenue"
                         "local  HTTP      api/users")))))))

(ert-deftest devtools-find-open-test-environment-elsewhere ()
  (devtools-find-open-test--with-files
    (let ((fix (devtools-find-open-test--query 'prod "fix" "Fix totals"))
          listed)
      (devtools-find-open-test--query 'local)
      (with-temp-buffer
        ;; The current environment.
        (devtools-find-open-test--choosing listed #'identity
          (devtools-find-open-environment))
        (should (equal (cdr listed) '(("Postgres" . "local  Postgres  app  (default file)"))))
        ;; The menu's -e.
        (let ((devtools-sql-command-profile-function (lambda () 'prod)))
          (devtools-find-open-test--choosing listed #'identity
            (should (eq (devtools-find-open-environment) fix)))
          (should (equal listed '("Open file [prod]: "
                                  ("Postgres" . "prod  Postgres  app/fix  Fix totals"))))
          ;; The production environment's name in its face.
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt table &rest _)
                       (let ((candidate (car (all-completions "" table))))
                         (should (eq (get-text-property 0 'face candidate) 'devtools-production))
                         candidate))))
            (with-temp-buffer (devtools-find-open-environment))))))))

(ert-deftest devtools-find-open-test-module ()
  (devtools-find-open-test--with-files
    (let ((orders (devtools-find-open-test--request 'local "orders" "Create and cancel orders"))
          (fix (devtools-find-open-test--request 'prod "fix" "Fix totals"))
          (report (devtools-find-open-test--query 'local "report" "Monthly revenue"))
          listed)
      (devtools-find-open-test--request 'local)
      ;; In a request file, the request files of every environment, by environment.
      (with-current-buffer orders
        (devtools-find-open-test--choosing listed (lambda (c) (string-match-p "prod" c))
          (should (eq (devtools-find-open-module) fix)))
        (should (equal listed
                       '("Open HTTP file: "
                         ("local" . "local  HTTP  api      (default file)")
                         ("prod" . "prod   HTTP  api/fix  Fix totals")))))
      ;; The prefix argument of `devtools-find-open-environment' does the same.
      (with-current-buffer fix
        (devtools-find-open-test--choosing listed #'identity
          (let ((current-prefix-arg '(4)))
            (call-interactively #'devtools-find-open-environment)))
        (should (equal (car listed) "Open HTTP file: "))
        (should (equal (length (cdr listed)) 2)))
      ;; In a result buffer, the query files.
      (devtools-test--with-result (devtools-test--response (devtools-test--table '("n") '(("1"))))
        (let ((devtools-profiles (list '(local) '(prod))))
          (devtools-find-open-test--choosing listed #'identity
            (should (eq (devtools-find-open-module) report)))
          (should (equal listed '("Open Postgres file: "
                                  ("local" . "local  Postgres  app/report  Monthly revenue"))))))
      ;; Elsewhere, the files of every module.
      (with-temp-buffer
        (devtools-find-open-test--choosing listed #'identity
          (devtools-find-open-module))
        (should (equal listed
                       '("Open file: "
                         ("local" . "local  Postgres  app/report  Monthly revenue")
                         ("local" . "local  HTTP      api         (default file)")
                         ("local" . "local  HTTP      api/orders  Create and cancel orders")
                         ("prod" . "prod   HTTP      api/fix     Fix totals"))))))))

(ert-deftest devtools-find-open-test-unsaved-buffers ()
  (devtools-find-open-test--with-files
    (let ((report (devtools-find-open-test--query 'local "report" "Monthly revenue"))
          (scratch (generate-new-buffer "scratch query"))
          listed)
      ;; Unsaved changes to the description show.
      (with-current-buffer report
        (goto-char (point-min))
        (insert "-- Yearly revenue\n"))
      ;; A buffer linked to app without a file, alike the default file.
      (with-current-buffer scratch
        (insert "-- Scratch\nselect 1;\n")
        (devtools-sql--link-query-buffer (car (devtools-env :postgres 'local)) 'local))
      (let ((twin (generate-new-buffer "twin query")))
        (with-current-buffer twin
          (devtools-sql--link-query-buffer (car (devtools-env :postgres 'local)) 'local)
          (insert "-- Scratch\n")))
      (with-temp-buffer
        (devtools-find-open-test--choosing listed (lambda (c) (string-match-p "scratch query" c))
          (should (eq (devtools-find-open-environment) scratch)))
        (should (equal (mapcar #'cdr (cdr listed))
                       '("local  Postgres  app         Scratch  <scratch query>"
                         "local  Postgres  app         Scratch  <twin query>"
                         "local  Postgres  app/report  Yearly revenue")))))))

(ert-deftest devtools-find-open-test-nothing-open ()
  (devtools-find-open-test--with-files
    (let ((report (devtools-find-open-test--query 'local "report")))
      (with-current-buffer report
        (should (equal (cadr (should-error (devtools-find-open-environment) :type 'user-error))
                       "No other open query files or request files of local"))
        (should (equal (cadr (should-error (devtools-find-open-module) :type 'user-error))
                       "No other open query files"))
        ;; Those of other environments do not count.
        (devtools-find-open-test--query 'prod)
        (should-error (devtools-find-open-environment) :type 'user-error))
      (kill-buffer report)
      (with-temp-buffer
        (should-error (devtools-find-open-environment) :type 'user-error)))))

(ert-deftest devtools-find-open-test-register-module ()
  (let ((devtools-find-open-modules (copy-tree devtools-find-open-modules))
        listed)
    (devtools-find-open-test--with-files
      (devtools-find-open-test--query 'local)
      (devtools-find-open-register-module
       'notes :label "Notes" :files "notes"
       :file-p (lambda () (string-prefix-p "note " (buffer-name)))
       :info (lambda () (list :profile 'local :target "notes" :name (substring (buffer-name) 5))))
      (should (equal (mapcar #'car devtools-find-open-modules) '(postgres http notes)))
      ;; Registering again replaces it, in its place.
      (devtools-find-open-register-module 'postgres :label "PG" :files "query files"
                                          :file-p #'devtools-find-open--sql-file-p
                                          :info #'devtools-find-open--sql-info)
      (should (equal (mapcar #'car devtools-find-open-modules) '(postgres http notes)))
      (let ((todo (generate-new-buffer "note todo")))
        (devtools-find-open-test--choosing listed (lambda (c) (string-match-p "Notes" c))
          (should (eq (devtools-find-open-environment) todo)))
        (should (equal (cdr listed) '(("PG" . "local  PG     app         (default file)")
                                      ("Notes" . "local  Notes  notes/todo"))))
        ;; Without :current-p, :file-p says which module a buffer is of.
        (with-current-buffer todo
          (should (equal (cadr (should-error (devtools-find-open-module) :type 'user-error))
                         "No other open notes")))))))

(ert-deftest devtools-find-open-test-module-commands ()
  ;; The submenus' o list one module's files, wherever they are called.
  (devtools-find-open-test--with-files
    (let ((report (devtools-find-open-test--query 'prod "report" "Monthly revenue"))
          (orders (devtools-find-open-test--request 'local "orders" "Create orders"))
          listed)
      (with-temp-buffer
        (devtools-find-open-test--choosing listed #'identity
          (should (eq (devtools-find-open-query-files) report)))
        (should (equal listed '("Open Postgres file: "
                                ("prod" . "prod  Postgres  app/report  Monthly revenue"))))
        (devtools-find-open-test--choosing listed #'identity
          (should (eq (devtools-find-open-request-files) orders)))
        (should (equal listed '("Open HTTP file: "
                                ("local" . "local  HTTP  api/orders  Create orders")))))
      ;; From a request file too: the module asked for, not the buffer's.
      (with-current-buffer orders
        (devtools-find-open-test--choosing listed #'identity
          (should (eq (devtools-find-open-query-files) report)))))))

(ert-deftest devtools-find-open-test-previous ()
  (devtools-find-open-test--with-files
    (let ((query (devtools-find-open-test--query 'local))
          (request (devtools-find-open-test--request 'prod "orders"))
          (other (devtools-find-open-test--query 'local "report")))
      (save-window-excursion
        ;; Query file, request file, the query file again: back to the
        ;; request file, then forth to the query file.
        (switch-to-buffer other)
        (switch-to-buffer query)
        (switch-to-buffer request)
        (switch-to-buffer query)
        (should (eq (devtools-find-open-previous) request))
        (should (eq (current-buffer) request))
        (devtools-find-open-previous)
        (should (eq (current-buffer) query))
        (devtools-find-open-previous)
        (should (eq (current-buffer) request))
        ;; From another buffer, the last one.
        (switch-to-buffer (get-buffer-create " *devtools-find-open-test*"))
        (devtools-find-open-previous)
        (should (eq (current-buffer) request))
        (kill-buffer " *devtools-find-open-test*"))))
  ;; None open.
  (devtools-find-open-test--with-files
    (with-temp-buffer
      (should (equal (cadr (should-error (devtools-find-open-previous) :type 'user-error))
                     "No other open query files or request files")))))

(ert-deftest devtools-find-open-test-keys ()
  (should (eq (devtools-test--menu-command 'devtools-menu "E") 'devtools-find-open-environment))
  (should (eq (devtools-test--menu-command 'devtools-menu "o") 'devtools-find-open-previous))
  (should-error (transient-get-suffix 'devtools-menu "O"))
  (should (eq (devtools-test--menu-command 'devtools-menu-postgres "o")
              'devtools-find-open-query-files))
  (should (eq (devtools-test--menu-command 'devtools-menu-http "o")
              'devtools-find-open-request-files))
  (should (eq (keymap-lookup devtools-sql-query-mode-map "C-c C-o")
              'devtools-find-open-environment))
  (should (eq (keymap-lookup devtools-http-request-mode-map "C-c C-o")
              'devtools-find-open-environment)))

(provide 'devtools-find-open-test)
;;; devtools-find-open-test.el ends here
