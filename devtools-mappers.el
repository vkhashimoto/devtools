;;; devtools-mappers.el --- A call's value as JSON, SQL or URL text  -*- lexical-binding: t; -*-

;;; Commentary:

;; A mapper turns the value a {{(...)}} call reads into the text the
;; request needs.  It is the last argument, a bare word, of response,
;; response-header, response-status, result, response-number and
;; result-number (see devtools-saved.el), and of sql (see
;; `devtools-sql-fetch-value'):
;;
;;   {"customer": {{(response last "customer.name" json)}}}   "acme corp"
;;   GET /orders?customer={{(response last "customer.name" url)}}
;;
;; Its name is looked up in `devtools-mappers', else it is the Elisp
;; function of that name.  It gets the value with its type, as
;; `json-parse-string' makes them: a string, a number, t (true), :false,
;; :null, a hash table (an object) or a vector (an array); a result
;; set's cell, or the value of an sql call, is converted by its
;; column's type, see `devtools-mapper-cell'.  While it runs,
;; `devtools-mapper-text' holds a number as Postgres wrote it.  It
;; returns a string or a number.
;;
;; `devtools-mapper-apply' applies one, for any function reading values.

;;; Code:

(require 'rx)
(require 'subr-x)
(require 'url-util)
(require 'devtools-profiles)

(defcustom devtools-mappers
  '((json . devtools-mapper-json)
    (json-string . devtools-mapper-json-string)
    (sql . devtools-mapper-sql)
    (url . devtools-mapper-url))
  "Mappers by name, an alist (NAME . FUNCTION), looked up first.
A mapper is the last argument, a bare word, of {{(response ...)}},
{{(response-header ...)}}, {{(response-status ...)}}, {{(result ...)}},
{{(response-number ...)}}, {{(result-number ...)}} and {{(sql ...)}}; a
name not here is the Elisp function of that name.
See `devtools-mapper-apply' for what FUNCTION gets and returns."
  :type '(alist :key-type symbol :value-type function)
  :group 'devtools)

(defvar devtools-mapper-text nil
  "The number a mapper is given, as written, while it runs; else nil.
For a number of a result set, the text Postgres sent: a numeric's
digits as they are, 120.50 where the Emacs number is 120.5, and digits
a float would lose.  Nil for a number of a JSON body.")

;;; Applying

(defun devtools-mapper--function (mapper)
  "Return the function of MAPPER, a symbol: see `devtools-mappers'.
Signal a `user-error' if there is none."
  (or (and (symbolp mapper) (alist-get mapper devtools-mappers))
      (and (symbolp mapper) (fboundp mapper) mapper)
      (user-error "Unknown mapper `%s': not in `devtools-mappers', nor an Elisp function"
                  mapper)))

(defun devtools-mapper-apply (mapper value &optional text)
  "Return VALUE as MAPPER makes it, a string or a number.
MAPPER is a name in `devtools-mappers', else an Elisp function's.  VALUE
is a string, a number, t (true), :false, :null, a hash table (an object)
or a vector (an array), as `json-parse-string' makes them; TEXT is a
number VALUE as written, bound to `devtools-mapper-text' while MAPPER
runs.  Signal a `user-error' naming MAPPER if it is unknown, fails or
returns anything else than a string or a number."
  (let* ((function (devtools-mapper--function mapper))
         (result (condition-case err
                     (let ((devtools-mapper-text text))
                       (funcall function value))
                   (user-error (signal (car err) (cdr err)))
                   (error (user-error "Mapper `%s' failed: %s" mapper (error-message-string err))))))
    (if (or (stringp result) (numberp result))
        result
      (user-error "Mapper `%s' returned %s, not a string or a number" mapper
                  (truncate-string-to-width (format "%S" result) 60 nil nil "…")))))

(defconst devtools-mapper--number-types
  '("int2" "int4" "int8" "oid" "float4" "float8" "numeric")
  "Column types whose values mappers get as numbers.")

(defun devtools-mapper-cell (text type)
  "Return TEXT, a value of the Postgres TYPE as sent, as mappers get it.
An integer or float type, numeric too, gives a number (NaN and
Infinity stay strings), bool t or :false, json and jsonb the JSON
parsed, a NULL (TEXT nil) :null, any other type TEXT."
  (cond ((null text) :null)
        ((and (member type devtools-mapper--number-types)
              (string-match-p (rx bos (? (any "+-")) (+ digit) (? "." (* digit))
                                  (? (any "eE") (? (any "+-")) (+ digit)) eos)
                              text))
         (string-to-number text))
        ((equal type "bool") (if (equal text "t") t :false))
        ((member type '("json" "jsonb"))
         (condition-case nil
             (json-parse-string text :null-object :null :false-object :false)
           (json-error text)))
        (t text)))

(defun devtools-mapper-apply-cell (mapper text type)
  "Return TEXT, a value of the Postgres TYPE, as MAPPER makes it.
TEXT is converted by `devtools-mapper-cell'; a number keeps TEXT as
`devtools-mapper-text'.  See `devtools-mapper-apply'."
  (let ((value (devtools-mapper-cell text type)))
    (devtools-mapper-apply mapper value (and (numberp value) text))))

;;; Built-in mappers

(defun devtools-mapper--number (number)
  "Return NUMBER as text: as written, if `devtools-mapper-text' is it."
  (if (and (stringp devtools-mapper-text)
           (= (string-to-number devtools-mapper-text) number))
      devtools-mapper-text
    (number-to-string number)))

(defun devtools-mapper--escape (string)
  "Return STRING escaped for inside a JSON string, without quotes.
Quotes, backslashes and control characters are escaped, nothing else."
  (replace-regexp-in-string
   (rx (any ?\" ?\\ cntrl))
   (lambda (match)
     (pcase (aref match 0)
       (?\" "\\\"")
       (?\\ "\\\\")
       (?\n "\\n")
       (?\t "\\t")
       (?\r "\\r")
       (?\b "\\b")
       (?\f "\\f")
       (char (format "\\u%04x" char))))
   string t t))

(defun devtools-mapper--sql-string (string)
  "Return STRING as an SQL string literal: quoted, its quotes doubled."
  (concat "'" (string-replace "'" "''" string) "'"))

(defun devtools-mapper-json (value)
  "Return VALUE as JSON, compact: a string quoted and escaped.
A number is as written when `devtools-mapper-text' has it; non-ASCII
characters stay as they are."
  (pcase value
    ((pred stringp) (concat "\"" (devtools-mapper--escape value) "\""))
    ((pred numberp) (devtools-mapper--number value))
    ((or 't :true) "true")
    (:false "false")
    (:null "null")
    (_ (let ((json (json-serialize value :null-object :null :false-object :false)))
         (if (multibyte-string-p json) json (decode-coding-string json 'utf-8))))))

(defun devtools-mapper-json-string (value)
  "Return VALUE escaped for inside a JSON string, without the quotes.
A value that is not a string is its JSON, see `devtools-mapper-json'."
  (devtools-mapper--escape (if (stringp value) value (devtools-mapper-json value))))

(defun devtools-mapper-sql (value)
  "Return VALUE as an SQL literal.
A string is quoted, its quotes doubled: \\='it\\='\\='s\\='; a number bare,
as written when `devtools-mapper-text' has it; :null NULL, t TRUE,
:false FALSE; an object or an array its JSON, as a string literal."
  (pcase value
    ((pred stringp) (devtools-mapper--sql-string value))
    ((pred numberp) (devtools-mapper--number value))
    (:null "NULL")
    ((or 't :true) "TRUE")
    (:false "FALSE")
    (_ (devtools-mapper--sql-string (devtools-mapper-json value)))))

(defun devtools-mapper-url (value)
  "Return VALUE percent-encoded for a URL or a query string: a space is %20.
A value that is not a string is its JSON first, see `devtools-mapper-json'."
  (url-hexify-string (if (stringp value) value (devtools-mapper-json value))))

(provide 'devtools-mappers)
;;; devtools-mappers.el ends here
