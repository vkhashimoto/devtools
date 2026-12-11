;;; devtools-calls.el --- {{(FN ARG ...)}} calls, in requests and queries  -*- lexical-binding: t; -*-

;;; Commentary:

;; A {{(FN ARG ...)}} call runs an Elisp function and puts what it
;; returns, a string or a number, in its place.  Request files have them
;; in the URL, headers, body and settings (see devtools-http.el), query
;; files in the values of their parameters (see
;; devtools-sql-parameters.el):
;;
;;   GET /orders/{{(response last "id")}}
;;   --@ id = {{(result last 0 "id")}}
;;
;; An argument is a string, a number, a symbol or a {{name}} reference
;; to a parameter, replaced by its value as one string; no call in a
;; call.  FN is looked up in `devtools-http-functions', else it is the
;; Elisp function FN, the functions file loaded first when it changed
;; (`devtools-http-functions-file').  Functions read where they are
;; called from in `devtools-http-context'.
;;
;; The table, the functions file and the context keep the names request
;; files gave them first: they are the same for query files.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'devtools-sops)
(require 'devtools-saved)

;; Defined in devtools-http.el, which requires this file.
(defvar devtools-http-request-directory)

(defconst devtools-calls-reference-regexp
  "{{[ \t]*\\([[:alpha:]_][[:alnum:]_-]*\\)[ \t]*}}"
  "A {{NAME}} reference to a parameter.")

;;; Functions

(defcustom devtools-http-functions
  '((authinfo . devtools-http-authinfo)
    (sops . devtools-sops-secret)
    (setting . devtools-http--setting-function)
    (value . devtools-http--value-function)
    (response . devtools-saved--response-function)
    (response-header . devtools-saved--response-header-function)
    (response-status . devtools-saved--response-status-function)
    (response-number . devtools-saved--response-number-function)
    (result . devtools-saved--result-function)
    (result-number . devtools-saved--result-number-function)
    (sql . devtools-sql--sql-function)
    (sql-json . devtools-sql--sql-json-function))
  "Functions {{(NAME ARG ...)}} calls by a short NAME, an alist (NAME . FUNCTION).
A call looks NAME up here first, then calls the Elisp function NAME.
The calls of request files and those of the parameters of query files
alike; setting and value need a request."
  :type '(alist :key-type symbol :value-type function)
  :group 'devtools)

(defcustom devtools-http-functions-file nil
  "File of Elisp functions for {{(...)}}, loaded before they are called.
It is shared by every environment: a function reads what differs per
environment with `devtools-http-value'.  Nil means functions.el in
`devtools-http-request-directory'.  It is loaded when a call needs a
function, the first time and again whenever it changed; a missing file
is no error.  It runs as any Elisp you load: only use one you trust."
  :type '(choice (const :tag "functions.el in the request directory" nil) file)
  :group 'devtools)

(defvar devtools-http--functions-loaded nil
  "The functions file loaded, as (FILE . MODIFICATION-TIME), or nil.")

(defun devtools-http--functions-file ()
  "Return the file `devtools-http-functions-file' names, or nil.
Nil only without devtools-http, which knows the request directory."
  (cond (devtools-http-functions-file (expand-file-name devtools-http-functions-file))
        ((bound-and-true-p devtools-http-request-directory)
         (expand-file-name "functions.el" devtools-http-request-directory))))

(defun devtools-http--load-functions ()
  "Load the functions file if it exists and changed since it was loaded.
Signal a `user-error' if loading it fails."
  (let* ((file (devtools-http--functions-file))
         (time (and file (file-attribute-modification-time (file-attributes file)))))
    (when (and time (not (equal devtools-http--functions-loaded (cons file time))))
      (condition-case err
          (load file nil t t)
        (error (user-error "Loading %s failed: %s" (abbreviate-file-name file)
                           (error-message-string err))))
      (setq devtools-http--functions-loaded (cons file time)))))

(defvar devtools-http-context nil
  "Where the {{(...)}} calls being made are, for the functions called.
For a request, a plist:
  :profile     the environment
  :api         the API plist
  :method      the method
  :url         the URL; nil while the settings and the URL are made
  :parameters  the parameters, (NAME . VALUE): the block's, then the
               bound ones
  :settings    the settings after overrides, a plist as
               `devtools-http-evaluate-request' puts them in the
               request; nil while they are made
  :template    the request's template, see `devtools-http-request-template'.
For the parameters of a query file, only :profile, its environment.
`devtools-http-parameter', `devtools-http-setting' and
`devtools-http-value' read parameters, settings and the APIs' :values
so that `devtools-http-cached' knows what a value depends on.")

;;; Reading calls

(defvar devtools-calls-missing nil
  "Names of the parameters without a value met while reading calls.
`devtools-calls-read' adds them, newest first; bind it around reading.")

(defun devtools-calls-print (call)
  "Return the function CALL, (FN ARG ...), written on one line."
  (let ((print-escape-newlines t)
        (print-escape-control-characters t)
        (print-length nil)
        (print-level nil))
    (prin1-to-string call)))

(defun devtools-calls-end (text start end where)
  "Return where the {{(...)}} call from START in TEXT ends.
END is where its (FN ARG ...) ends; }} comes next, after spaces maybe.
WHERE names where it is written: signal a `user-error' if no }} comes."
  (if (eq (string-match "[ \t]*}}" text end) end)
      (match-end 0)
    (user-error "No }} after the call in %s: %s" where (substring text start))))

(defun devtools-calls-read (text pos values where)
  "Read the function call (FN ARG ...) starting at POS in TEXT.
Return (CALL . END), END being where it ends in TEXT.  An argument is
a string, a number, a symbol, or a {{name}} reference, replaced by its
value in VALUES, an alist (NAME . VALUE), as one string, spaces and
all (one without a value is kept, and noted in `devtools-calls-missing').
The call is only read, not made.  WHERE names where it is written, for
errors: signal a `user-error' if the call is unbalanced, or an argument
is anything else."
  (pcase-let* ((`(,call . ,end)
                (condition-case nil
                    (read-from-string text pos)
                  ((end-of-file invalid-read-syntax)
                   (user-error "Unbalanced or invalid call in %s: %s" where (substring text pos)))))
               (written (substring text pos end)))
    (unless (and (proper-list-p call) (car call) (symbolp (car call)))
      (user-error "Not a function call, (FN ARG ...), in %s: %s" where written))
    (cons (cons (car call)
                (mapcar (lambda (arg)
                          (let ((name (and (symbolp arg) (symbol-name arg))))
                            (cond ((and name (string-match (concat "\\`" devtools-calls-reference-regexp "\\'")
                                                           name))
                                   (if-let* ((cell (assoc-string (match-string 1 name) values t)))
                                       (cdr cell)
                                     (push (match-string 1 name) devtools-calls-missing)
                                     arg))
                                  ((and name (string-match-p "{{\\|}}" name))
                                   (user-error "Write {{name}} without spaces in a call, in %s: %s"
                                               where written))
                                  ((or (stringp arg) (numberp arg) (symbolp arg)) arg)
                                  (t (user-error "Arguments are strings, numbers, symbols or {{name}}, in %s: %s"
                                                 where written)))))
                        (cdr call)))
          end)))

(defun devtools-calls-at (text pos)
  "Return (START . END) of the {{(...)}} call of TEXT around POS, or nil.
POS is an index of TEXT, from the call's first brace to its last.  A
call that does not read is none."
  (let ((from 0)
        found)
    (while (and (not found)
                (string-match "{{(" text from)
                (<= (match-beginning 0) pos))
      (let* ((start (match-beginning 0))
             (end (ignore-errors
                    (let ((devtools-calls-missing nil))
                      (devtools-calls-end text start (cdr (devtools-calls-read text (+ start 2) nil ""))
                                          "")))))
        (if (and end (< pos end))
            (setq found (cons start end))
          (setq from (or end (1+ start))))))
    found))

;;; Making calls

(defun devtools-calls-function (name where)
  "Return the function a call of NAME in WHERE calls.
That is NAME's in `devtools-http-functions', else the Elisp function
NAME, the functions file loaded first (see `devtools-http-functions-file');
signal a `user-error' if there is neither."
  (devtools-http--load-functions)
  (or (alist-get name devtools-http-functions)
      (and (fboundp name) name)
      (user-error "Unknown function `%s' in %s: not in `devtools-http-functions', nor an Elisp function"
                  name where)))

(defun devtools-calls-make (call where)
  "Make the function CALL, (FN ARG ...), written in WHERE; return its text.
A number returned is formatted.  Signal a `user-error' if the function
is unknown, fails or returns anything else than a string or a number."
  (pcase-let* ((`(,name . ,args) call)
               (function (devtools-calls-function name where))
               (value (condition-case err
                          (apply function args)
                        (user-error (signal (car err) (cdr err)))
                        (error (user-error "%s in %s failed: %s"
                                           (devtools-calls-print call) where
                                           (error-message-string err))))))
    (cond ((stringp value) value)
          ((numberp value) (number-to-string value))
          (t (user-error "`%s' returned %S in %s, not a string" name value where)))))

(defun devtools-calls-evaluate (text values where missing)
  "Return TEXT with its {{(FN ARG ...)}} calls made.
Each call is read, see `devtools-calls-read', its {{name}} arguments
taking their values in VALUES, then made and replaced by what it
returns, see `devtools-calls-make'; the rest of TEXT stays as it is.
MISSING is called with the names of the parameters a call refers to
without a value, newest first, before it is made: it signals an error.
WHERE names where TEXT is written, for errors."
  (let ((devtools-calls-missing nil)
        (pos 0)
        parts)
    (while (string-match "{{(" text pos)
      (let ((start (match-beginning 0)))
        (push (substring text pos start) parts)
        (pcase-let ((`(,call . ,end) (devtools-calls-read text (+ start 2) values where)))
          (when devtools-calls-missing
            (funcall missing devtools-calls-missing))
          (setq pos (devtools-calls-end text start end where))
          (push (devtools-calls-make call where) parts))))
    (push (substring text pos) parts)
    (apply #'concat (nreverse parts))))

(provide 'devtools-calls)
;;; devtools-calls.el ends here
