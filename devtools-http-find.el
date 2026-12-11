;;; devtools-http-find.el --- Finding request files and requests  -*- lexical-binding: t; -*-

;;; Commentary:

;; `devtools-http-find-file' opens a request file of the environment,
;; found by its name or its description, the first line of the file when
;; it is a # comment (not ##, #@ or #!).  Every API's default file is
;; listed, even before it exists:
;;
;;   Request file [staging]:
;;   api         (default file)
;;   api/orders  Orders: create, list, cancel
;;
;; `devtools-http-find-request' goes to a request, found by the
;; description on its ## line or by the file it is in; open files are
;; read with their unsaved changes:
;;
;;   Request [staging]:
;;   Get an order     api:4
;;   Create an order  api/orders:8
;;
;; Both look in the environment of `devtools-http-command-profile', or in
;; every environment with a prefix argument; `devtools-http-find-file-everywhere'
;; and `devtools-http-find-request-everywhere' do that without one.  In
;; the menu they are C-c d h f, F, s and S.

;;; Code:

(require 'cl-lib)
(require 'pulse)
(require 'devtools-profiles)
(require 'devtools-http)

;;; Finding request files

(defun devtools-http--description ()
  "Return the description of the request file in the current buffer, or nil.
That is its first line, if a comment.  A ## line starts a request
instead, see `devtools-http-find-request'; #@ lines set parameters and
settings, and #! ends a request.  Unsaved changes count."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (when (and (not (looking-at "[ \t]*#[#@!]"))
                 (looking-at "[ \t]*#[ \t]*\\(.*?\\)[ \t]*$"))
        (let ((text (match-string-no-properties 1)))
          (unless (string-empty-p text) text))))))

(defun devtools-http--file-description (file)
  "Return the description of the request FILE, see `devtools-http--description'."
  (with-temp-buffer
    (insert-file-contents file nil 0 4096)
    (devtools-http--description)))

(defun devtools-http--request-files (profiles)
  "Return the request files of the APIs of PROFILES.
Each is a list (FILE PROFILE API NAME), NAME being nil for an API's
default file, which is listed even before it exists."
  (let (files)
    (dolist (profile profiles)
      (dolist (api (devtools-env :http profile))
        (push (list (devtools-http--request-file api profile) profile api nil) files)
        (dolist (name (devtools-http--request-names api profile))
          (push (list (devtools-http--request-file api profile name) profile api name)
                files))))
    (nreverse files)))

(defun devtools-http--file-label (profile api name with-profile)
  "Return \"API[/NAME]\" for a request file, PROFILE/ in front WITH-PROFILE."
  (concat (if with-profile (format "%s/" profile) "")
          (plist-get api :name)
          (if name (concat "/" name) "")))

(defun devtools-http--find-file-candidates (files with-profile)
  "Return completion candidates for FILES, as (CANDIDATE . FILE) pairs.
A candidate is the file's name followed by its description, so both
can be matched.  WITH-PROFILE puts the environment in front."
  (let* ((labels (mapcar (pcase-lambda (`(,_ ,profile ,api ,name))
                           (devtools-http--file-label profile api name with-profile))
                         files))
         (width (apply #'max (mapcar #'length labels))))
    (cl-mapcar (lambda (label file)
                 (let ((description (or (and (file-exists-p (car file))
                                             (devtools-http--file-description (car file)))
                                        (and (null (nth 3 file)) "(default file)"))))
                   (cons (if description
                             (concat label (make-string (- width (length label)) ?\s) "  "
                                     (propertize description 'face 'completions-annotations))
                           label)
                         file)))
               labels files)))

;;;###autoload
(defun devtools-http-find-file (&optional all)
  "Open a request file, found by name or description.
It looks in the environment of `devtools-http-command-profile', or in
every environment with a prefix argument ALL.  The description is a
file's first line, when it is a # comment."
  (interactive "P")
  (let* ((profiles (if all (mapcar #'car devtools-profiles) (list (devtools-http-command-profile))))
         (files (or (devtools-http--request-files profiles)
                    (user-error "No :http APIs in %s"
                                (if all "the profiles" (car profiles)))))
         (candidates (devtools-http--find-file-candidates files all))
         (choice (completing-read (if all "Request file: "
                                    (format "Request file [%s]: " (car profiles)))
                                  candidates nil t)))
    (pcase-let ((`(,file ,profile ,api ,name) (cdr (assoc choice candidates))))
      (make-directory (file-name-directory file) t)
      (prog1 (find-file file)
        (devtools-http--link-request-buffer api profile name)))))

;;;###autoload
(defun devtools-http-find-file-everywhere ()
  "Open a request file of any environment, found by name or description.
Like `devtools-http-find-file' with a prefix argument."
  (interactive)
  (devtools-http-find-file t))

;;; Finding requests

(defun devtools-http--described-requests (file)
  "Return the requests of FILE described by their ## DESCRIPTION line.
Each is (LINE . DESCRIPTION), LINE being the ## line's.  A buffer
visiting FILE is read instead, with its unsaved changes."
  (let ((buffer (find-buffer-visiting file)))
    (when (or buffer (file-exists-p file))
      (with-temp-buffer
        (if buffer
            (insert (with-current-buffer buffer
                      (save-restriction
                        (widen)
                        (buffer-substring-no-properties (point-min) (point-max)))))
          (insert-file-contents file))
        (goto-char (point-min))
        (let ((line 1)
              (counted (point-min))
              requests)
          (while (re-search-forward devtools-http--block-start-regexp nil t)
            (setq line (+ line (count-lines counted (match-beginning 0)))
                  counted (match-beginning 0))
            (unless (string-empty-p (match-string 1))
              (push (cons line (match-string-no-properties 1)) requests)))
          (nreverse requests))))))

(defun devtools-http--find-request-candidates (files with-profile)
  "Return completion candidates for the described requests of FILES.
FILES are as `devtools-http--request-files' returns them.  Each
candidate is (CANDIDATE FILE LINE PROFILE API NAME); CANDIDATE is the
request's description followed by where it is, so both can be matched.
WITH-PROFILE puts the environment in front."
  (let* ((requests
          (mapcan (pcase-lambda (`(,file ,profile ,api ,name))
                    (mapcar (pcase-lambda (`(,line . ,description))
                              (list description
                                    (format "%s:%d" (devtools-http--file-label
                                                     profile api name with-profile)
                                            line)
                                    file line profile api name))
                            (devtools-http--described-requests file)))
                  files))
         (width (apply #'max 0 (mapcar (lambda (request) (string-width (car request))) requests))))
    (mapcar (pcase-lambda (`(,description ,where . ,rest))
              (cons (concat description
                            (make-string (- width (string-width description)) ?\s) "  "
                            (propertize where 'face 'completions-annotations))
                    rest))
            requests)))

;;;###autoload
(defun devtools-http-find-request (&optional all)
  "Go to a request, found by its description or the file it is in.
A request's description is the rest of its ## line:

  ## Create an order
  POST /orders
  #!

It looks in the request files of the environment of
`devtools-http-command-profile', or of every environment with a prefix
argument ALL."
  (interactive "P")
  (let* ((profiles (if all (mapcar #'car devtools-profiles) (list (devtools-http-command-profile))))
         (candidates (or (devtools-http--find-request-candidates
                          (devtools-http--request-files profiles) all)
                         (user-error "No request described with a ## line in %s"
                                     (if all "any environment" (car profiles)))))
         (choice (completing-read (if all "Request: " (format "Request [%s]: " (car profiles)))
                                  candidates nil t)))
    (pcase-let ((`(,file ,line ,profile ,api ,name) (cdr (assoc choice candidates))))
      (find-file file)
      (devtools-http--link-request-buffer api profile name)
      (goto-char (point-min))
      (forward-line (1- line))
      (recenter 1)
      (pulse-momentary-highlight-one-line (point))
      (current-buffer))))

;;;###autoload
(defun devtools-http-find-request-everywhere ()
  "Go to a request of any environment, found by its description.
Like `devtools-http-find-request' with a prefix argument."
  (interactive)
  (devtools-http-find-request t))

(provide 'devtools-http-find)
;;; devtools-http-find.el ends here
