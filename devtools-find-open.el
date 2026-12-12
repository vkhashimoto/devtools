;;; devtools-find-open.el --- Going to the other open query and request files  -*- lexical-binding: t; -*-

;;; Commentary:

;; `devtools-find-open-environment' goes to another open file of the
;; environment, query files and request files alike, grouped by module;
;; `devtools-find-open-module' to another open file of the current
;; buffer's module, in every environment, grouped by environment.  Each
;; file shows its environment, module, datasource or API and name, and
;; its description, so any word finds it:
;;
;;   Open file [staging]:
;;   Postgres
;;   staging  Postgres  app/report  Monthly revenue by customer
;;   HTTP
;;   staging  HTTP      api         (default file)
;;
;; Open buffers are read as they are, unsaved changes included; those
;; visiting no file count too.  The environment is that of
;; `devtools-http-command-profile': the menu's -e, else the current
;; buffer's, else the current one.  Outside a buffer of a module,
;; `devtools-find-open-module' lists the open files of every module.
;; In the menu they are C-c d E, and o in the Postgres and HTTP
;; submenus (C-c d p o, C-c d h o); in a query or request file, C-c C-o
;; and C-u C-c C-o.
;;
;; `devtools-find-open-previous' (C-c d o) goes back to the open file
;; shown before this one, of any module and environment: again, and it
;; goes back and forth between the last two.
;;
;; A module has its files listed with `devtools-find-open-register-module';
;; Postgres and HTTP are registered below.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'devtools-profiles)
(require 'devtools-sql)
(require 'devtools-http)
(require 'devtools-http-find)

(defvar devtools-find-open-modules nil
  "Modules whose open files the devtools-find-open commands list.
An alist of (MODULE . PLIST), in the order they are listed; see
`devtools-find-open-register-module'.")

(defun devtools-find-open-register-module (module &rest properties)
  "Have the open files of MODULE, a symbol, listed by devtools-find-open.
PROPERTIES is a plist:

  :label      the module's name in the list (\"Postgres\").
  :files      its files, as messages name them (\"query files\").
  :file-p     a function called in a buffer, non-nil if the buffer is
              one of the module's files, visiting a file or not.
  :current-p  a function called in the current buffer, non-nil if it
              belongs to the module (a file, a REPL, a result...);
              :file-p if absent.
  :info       a function called in one of the module's files, returning
              a plist: :profile, its environment; :target, the name of
              its datasource, API...; :name, the file's name, nil for
              the target's default file; :description, the file's
              description, or nil.

Registering MODULE again replaces it, in the same place."
  (if-let* ((entry (assq module devtools-find-open-modules)))
      (setcdr entry properties)
    (setq devtools-find-open-modules
          (append devtools-find-open-modules (list (cons module properties))))))

(defun devtools-find-open--current-module ()
  "Return the entry of the module the current buffer belongs to, or nil."
  (seq-find (pcase-lambda (`(,_ . ,properties))
              (funcall (or (plist-get properties :current-p) (plist-get properties :file-p))))
            devtools-find-open-modules))

(defun devtools-find-open--files (modules)
  "Return the open files of MODULES, entries of `devtools-find-open-modules'.
The current buffer is left out.  Each is the plist :info returns, with
:buffer and :module added."
  (let ((current (current-buffer))
        files)
    (dolist (buffer (buffer-list))
      (unless (eq buffer current)
        (with-current-buffer buffer
          (when-let* ((module (seq-find (lambda (module)
                                          (funcall (plist-get (cdr module) :file-p)))
                                        modules)))
            (push (append (list :buffer buffer :module module)
                          (funcall (plist-get (cdr module) :info)))
                  files)))))
    files))

(defun devtools-find-open--sort-key (file by-profile)
  "Return the key FILE sorts by: module, target, name and buffer.
BY-PROFILE puts its environment first."
  (let ((profile (plist-get file :profile)))
    (append (and by-profile
                 (list (or (cl-position profile devtools-profiles :key #'car)
                           (length devtools-profiles))
                       (format "%s" profile)))
            (list (cl-position (plist-get file :module) devtools-find-open-modules)
                  (or (plist-get file :target) "")
                  ;; The default file first.
                  (or (plist-get file :name) "")
                  (buffer-name (plist-get file :buffer))))))

(defun devtools-find-open--before-p (a b)
  "Return non-nil if the sort key A, numbers and strings, comes before B."
  (cl-loop for x in a
           for y in b
           unless (equal x y)
           return (if (numberp x) (< x y) (string< x y))))

(defun devtools-find-open--candidates (files)
  "Return completion candidates for FILES, as (CANDIDATE . FILE) pairs.
A candidate is the file's environment, module, target and name, and its
description, so any of them can be matched."
  (let* ((rows (mapcar (lambda (file)
                         (let ((profile (plist-get file :profile))
                               (name (plist-get file :name)))
                           (list (propertize (format "%s" profile)
                                             'face (devtools-profile-face profile))
                                 (plist-get (cdr (plist-get file :module)) :label)
                                 (concat (plist-get file :target) (and name (concat "/" name)))
                                 (or (plist-get file :description)
                                     (and (null name) "(default file)")))))
                       files))
         (widths (mapcar (lambda (column)
                           (apply #'max (mapcar (lambda (row) (string-width (nth column row)))
                                                rows)))
                         '(0 1 2)))
         (candidates
          (cl-mapcar (lambda (row file)
                       (cons (string-trim-right
                              (concat (mapconcat
                                       (lambda (column)
                                         (let ((text (nth column row)))
                                           (concat text (make-string (- (nth column widths)
                                                                        (string-width text))
                                                                     ?\s))))
                                       '(0 1 2) "  ")
                                      "  "
                                      (and (nth 3 row)
                                           (propertize (nth 3 row)
                                                       'face 'completions-annotations))))
                             file))
                     rows files)))
    ;; Buffers alike (a file and an unsaved copy) are told apart by name.
    (mapcar (lambda (candidate)
              (if (> (cl-count (car candidate) candidates :key #'car :test #'equal) 1)
                  (cons (concat (car candidate) "  "
                                (propertize (format "<%s>" (buffer-name (plist-get (cdr candidate)
                                                                                   :buffer)))
                                            'face 'shadow))
                        (cdr candidate))
                candidate))
            candidates)))

(defun devtools-find-open--go (prompt files group)
  "Pick one of FILES with PROMPT and go to its buffer.
GROUP returns the title of a file's group in the list."
  (let* ((candidates (devtools-find-open--candidates files))
         (table (lambda (string predicate action)
                  (if (eq action 'metadata)
                      `(metadata
                        (group-function
                         . ,(lambda (candidate transform)
                              (if transform
                                  candidate
                                (funcall group (cdr (assoc candidate candidates))))))
                        (display-sort-function . identity)
                        (cycle-sort-function . identity))
                    (complete-with-action action candidates string predicate))))
         (choice (completing-read prompt table nil t)))
    (pop-to-buffer-same-window (plist-get (cdr (assoc choice candidates)) :buffer))))

(defun devtools-find-open--files-label (modules)
  "Return what MODULES' files are called, \"query files or request files\"."
  (mapconcat (lambda (module) (plist-get (cdr module) :files)) modules " or "))

;;;###autoload
(defun devtools-find-open-environment (&optional module)
  "Go to another open file of the environment, of any module.
That is the environment of `devtools-http-command-profile': the one
chosen with the menu's -e, else the current buffer's, else the current
environment.  Each file is listed with its module, datasource or API,
name and description.  With a prefix argument MODULE, go to an open
file of the current buffer's module instead, in every environment, as
`devtools-find-open-module' does."
  (interactive "P")
  (if module
      (devtools-find-open-module)
    (let* ((profile (devtools-http-command-profile))
           (files (or (sort (seq-filter (lambda (file) (eq (plist-get file :profile) profile))
                                        (devtools-find-open--files devtools-find-open-modules))
                            (lambda (a b)
                              (devtools-find-open--before-p
                               (devtools-find-open--sort-key a nil)
                               (devtools-find-open--sort-key b nil))))
                      (user-error "No other open %s of %s"
                                  (devtools-find-open--files-label devtools-find-open-modules)
                                  profile))))
      (devtools-find-open--go (format "Open file [%s]: " profile) files
                              (lambda (file)
                                (plist-get (cdr (plist-get file :module)) :label))))))

;;;###autoload
(defun devtools-find-open-module (&optional module)
  "Go to another open file of the current buffer's module, in any environment.
In a query file, a psql REPL or a result buffer, that is the open query
files; in a request file or a response buffer, the open request files.
Elsewhere, the open files of every module.  MODULE, a symbol of
`devtools-find-open-modules', names the module instead.  Each file is
listed with its environment, datasource or API, name and description."
  (interactive)
  (let* ((current (if module
                      (assq module devtools-find-open-modules)
                    (devtools-find-open--current-module)))
         (modules (if current (list current) devtools-find-open-modules))
         (files (or (sort (devtools-find-open--files modules)
                          (lambda (a b)
                            (devtools-find-open--before-p
                             (devtools-find-open--sort-key a t)
                             (devtools-find-open--sort-key b t))))
                    (user-error "No other open %s" (devtools-find-open--files-label modules)))))
    (devtools-find-open--go (if current
                                (format "Open %s file: " (plist-get (cdr current) :label))
                              "Open file: ")
                            files
                            (lambda (file) (format "%s" (plist-get file :profile))))))

;;;###autoload
(defun devtools-find-open-query-files ()
  "Go to another open query file, in any environment.
See `devtools-find-open-module'."
  (interactive)
  (devtools-find-open-module 'postgres))

;;;###autoload
(defun devtools-find-open-request-files ()
  "Go to another open request file, in any environment.
See `devtools-find-open-module'."
  (interactive)
  (devtools-find-open-module 'http))

(defun devtools-find-open--file-p ()
  "Return non-nil if the current buffer is an open file of a module."
  (seq-some (lambda (module) (funcall (plist-get (cdr module) :file-p)))
            devtools-find-open-modules))

;;;###autoload
(defun devtools-find-open-previous ()
  "Go back to the open file shown before this one.
That is the query or request file, of any environment, selected most
recently but for the current buffer; again, and it goes back and forth
between the last two."
  (interactive)
  (pop-to-buffer-same-window
   (or (seq-find (lambda (buffer)
                   (and (not (eq buffer (current-buffer)))
                        (with-current-buffer buffer (devtools-find-open--file-p))))
                 (buffer-list))
       (user-error "No other open %s"
                   (devtools-find-open--files-label devtools-find-open-modules)))))

;;; Postgres and HTTP

(defun devtools-find-open--sql-file-p ()
  "Return non-nil in a query file."
  (and devtools-sql-query-mode devtools-sql-connection t))

(defun devtools-find-open--sql-info ()
  "Return what devtools-find-open shows of the query file in the current buffer."
  (list :profile devtools-sql-profile
        :target (plist-get devtools-sql-connection :name)
        :name devtools-sql-query-name
        :description (devtools-sql--description)))

(defun devtools-find-open--http-file-p ()
  "Return non-nil in a request file."
  (and devtools-http-request-mode devtools-http-api t))

(defun devtools-find-open--http-info ()
  "Return what devtools-find-open shows of the request file in the current buffer."
  (list :profile devtools-http-profile
        :target (plist-get devtools-http-api :name)
        :name devtools-http-request-name
        :description (devtools-http--description)))

(devtools-find-open-register-module
 'postgres
 :label "Postgres"
 :files "query files"
 :file-p #'devtools-find-open--sql-file-p
 :current-p #'devtools-sql--buffer-context
 :info #'devtools-find-open--sql-info)

(devtools-find-open-register-module
 'http
 :label "HTTP"
 :files "request files"
 :file-p #'devtools-find-open--http-file-p
 :current-p #'devtools-http--buffer-context
 :info #'devtools-find-open--http-info)

(provide 'devtools-find-open)
;;; devtools-find-open.el ends here
