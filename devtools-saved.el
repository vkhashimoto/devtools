;;; devtools-saved.el --- Responses and result sets kept for later requests  -*- lexical-binding: t; -*-

;;; Commentary:

;; Every response a response buffer shows, and every result set (a
;; statement's rows, with its columns) a result buffer shows, is kept
;; in memory for the Emacs session, numbered per environment from 0:
;; responses #0, #1... and result sets #0, #1..., each their own count.
;; Numbers are never reused; the header lines show them.  Each
;; environment keeps the newest `devtools-saved-responses-max' responses
;; and `devtools-saved-results-max' result sets; a number dropped, or
;; cleared with M-x devtools-saved-clear, is no longer found.
;;
;; Request templates read them by number, or first, last, previous and
;; last-N, in their environment (see `devtools-http-functions'):
;;
;;   {{(response last "data.items.0.id")}}   a JSON field, or the body
;;   {{(response-header 3 "Location")}}      a header
;;   {{(response-status previous)}}          the status
;;   {{(result last 0 "id")}}                a cell, ROW from 0, COLUMN
;;                                           a name or an index from 0
;;
;; In Elisp: `devtools-saved-response', `devtools-saved-response-header',
;; `devtools-saved-response-status' and `devtools-saved-result'.  M-x
;; devtools-saved-list shows what an environment keeps.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'devtools-profiles)

(defvar devtools-http-context)
(declare-function devtools-http-command-profile "devtools-http" ())
(declare-function devtools-sql-command-profile "devtools-sql" ())

(defcustom devtools-saved-responses-max 100
  "Responses kept per environment for {{(response ...)}}; nil for no limit.
The oldest go first; 0 keeps none."
  :type '(choice (const :tag "No limit" nil) natnum)
  :group 'devtools)

(defcustom devtools-saved-results-max 100
  "Result sets kept per environment for {{(result ...)}}; nil for no limit.
The oldest go first; 0 keeps none."
  :type '(choice (const :tag "No limit" nil) natnum)
  :group 'devtools)

(cl-defstruct (devtools-saved--store (:constructor devtools-saved--make-store)
                                     (:copier nil))
  "What an environment keeps of one kind."
  (next 0 :documentation "The number the next entry gets.")
  (entries nil :documentation "Entries kept, newest first."))

(cl-defstruct (devtools-saved--entry (:constructor nil) (:copier nil))
  "A response or result set kept."
  number time)

(cl-defstruct (devtools-saved--response (:include devtools-saved--entry)
                                        (:constructor devtools-saved--make-response)
                                        (:copier nil))
  "A response kept: as its response buffer shows it, its body maybe cut."
  api method url description status headers body binary truncated
  (json 'unparsed :documentation "The body parsed, `invalid', or `unparsed' yet."))

(cl-defstruct (devtools-saved--result (:include devtools-saved--entry)
                                      (:constructor devtools-saved--make-result)
                                      (:copier nil))
  "A result set kept: the rows fetched, out of TOTAL."
  connection sql columns rows total)

(defvar devtools-saved--responses (make-hash-table :test #'eq)
  "Responses kept, a `devtools-saved--store' per environment.")

(defvar devtools-saved--results (make-hash-table :test #'eq)
  "Result sets kept, a `devtools-saved--store' per environment.")

;;; Keeping

(defun devtools-saved--add (table profile max make)
  "Keep a new entry of PROFILE in TABLE, MAX at most; return its number.
MAKE is called with the number and returns the entry.  Return nil,
keeping nothing, if MAX is 0."
  (unless (eql max 0)
    (let* ((store (or (gethash profile table)
                      (puthash profile (devtools-saved--make-store) table)))
           (number (devtools-saved--store-next store)))
      (cl-incf (devtools-saved--store-next store))
      (push (funcall make number) (devtools-saved--store-entries store))
      (when (and max (length> (devtools-saved--store-entries store) max))
        (setf (devtools-saved--store-entries store) (take max (devtools-saved--store-entries store))))
      number)))

(defun devtools-saved-add-response (profile reply &rest props)
  "Keep REPLY, the server's reply to http/send, as a response of PROFILE.
PROPS describe its request: :api (its name) :method :url and
:description.  Return its number, nil if none is kept."
  (devtools-saved--add
   devtools-saved--responses profile devtools-saved-responses-max
   (lambda (number)
     (let ((binary (eq (plist-get reply :binary) t)))
       (devtools-saved--make-response
        :number number :time (float-time)
        :api (plist-get props :api) :method (plist-get props :method)
        :url (plist-get props :url) :description (plist-get props :description)
        :status (plist-get reply :status)
        :headers (mapcar (lambda (header) (cons (aref header 0) (aref header 1)))
                         (plist-get reply :headers))
        :body (and (not binary) (plist-get reply :body))
        :binary binary
        :truncated (eq (plist-get reply :truncated) t))))))

(defun devtools-saved-add-results (profile connection sql response)
  "Keep the result sets of RESPONSE, a reply to query/execute, for PROFILE.
CONNECTION is the connection's name, SQL the query that ran.  Only sets
with columns are kept, a SELECT's, not an UPDATE's.  Return RESPONSE
with the number of each set kept as its :saved, in a copy."
  (let ((sets (mapcar (lambda (set)
                        (if-let* (((plist-get set :columns))
                                  (number (devtools-saved--add
                                           devtools-saved--results profile devtools-saved-results-max
                                           (lambda (number)
                                             (devtools-saved--make-result
                                              :number number :time (float-time)
                                              :connection connection :sql sql
                                              :columns (mapcar (lambda (column) (plist-get column :name))
                                                               (plist-get set :columns))
                                              :rows (plist-get set :rows)
                                              :total (plist-get set :totalRows))))))
                            (plist-put (copy-sequence set) :saved number)
                          set))
                      (plist-get response :results))))
    (plist-put (copy-sequence response) :results (vconcat sets))))

(defun devtools-saved-clear (&optional all)
  "Drop the responses and result sets kept for the environment.
With ALL (interactively, a prefix argument), those of every
environment.  Numbers go on from where they were."
  (interactive "P")
  (let ((profiles (if all
                      (seq-uniq (append (hash-table-keys devtools-saved--responses)
                                        (hash-table-keys devtools-saved--results)))
                    (list (devtools-saved--profile nil))))
        (responses 0)
        (results 0))
    (dolist (profile profiles)
      (when-let* ((store (gethash profile devtools-saved--responses)))
        (cl-incf responses (length (devtools-saved--store-entries store)))
        (setf (devtools-saved--store-entries store) nil))
      (when-let* ((store (gethash profile devtools-saved--results)))
        (cl-incf results (length (devtools-saved--store-entries store)))
        (setf (devtools-saved--store-entries store) nil)))
    (message "Dropped %d response%s and %d result set%s%s"
             responses (if (= responses 1) "" "s") results (if (= results 1) "" "s")
             (if all "" (format " of %s" (car profiles))))))

;;; Finding

(defun devtools-saved--profile (profile)
  "Return PROFILE, a symbol or a string, or the environment to look in.
Without PROFILE, that of the request whose calls are being made (see
`devtools-http-context'), else `devtools-http-command-profile'."
  (cond ((stringp profile) (intern profile))
        (profile)
        ((plist-get (bound-and-true-p devtools-http-context) :profile))
        ((fboundp 'devtools-http-command-profile) (devtools-http-command-profile))
        (t (devtools-sql-command-profile))))

(defun devtools-saved--which (which kind)
  "Return WHICH as (number N), (back K), K entries before the last, or first.
WHICH is a number from 0, or a string of one (\"3\" or \"#3\"), or
first, last, previous or last-N, symbols or strings.  KIND names what is
looked for, for errors."
  (let ((text (downcase (string-trim (format "%s" which)))))
    (or (cond ((natnump which) (list 'number which))
              ((not (or (stringp which) (and which (symbolp which)))) nil)
              ((string-match "\\`#?\\([0-9]+\\)\\'" text)
               (list 'number (string-to-number (match-string 1 text))))
              ((equal text "first") 'first)
              ((equal text "last") '(back 0))
              ((equal text "previous") '(back 1))
              ((string-match "\\`last-\\([0-9]+\\)\\'" text)
               (list 'back (string-to-number (match-string 1 text)))))
        (user-error "Which %s: %S is not a number from 0, nor first, last, previous or last-N"
                    kind which))))

(defun devtools-saved--range (entries)
  "Return the numbers of ENTRIES, newest first, as text: (#0–#5)."
  (let ((newest (devtools-saved--entry-number (car entries)))
        (oldest (devtools-saved--entry-number (car (last entries)))))
    (if (= newest oldest) (format "(#%d)" newest) (format "(#%d–#%d)" oldest newest))))

(defun devtools-saved--find (table kind which profile)
  "Return the entry WHICH of PROFILE in TABLE, see `devtools-saved--which'.
KIND names what is looked for, for errors: signal a `user-error' naming
what is kept if there is no such entry."
  (let* ((store (gethash profile table))
         (entries (and store (devtools-saved--store-entries store)))
         (place (devtools-saved--which which kind)))
    (or (pcase place
          ('first (car (last entries)))
          (`(back ,count) (nth count entries))
          (`(number ,number) (seq-find (lambda (entry) (= (devtools-saved--entry-number entry) number))
                                       entries)))
        (let ((label (if (eq (car-safe place) 'number) (format "#%d" (cadr place)) (format "%s" which))))
          (cond (entries (user-error "No %s %s in %s %s" kind label profile (devtools-saved--range entries)))
                ((and store (> (devtools-saved--store-next store) 0))
                 (user-error "No %s %s in %s: none is kept now" kind label profile))
                (t (user-error "No %s %s in %s: none yet" kind label profile)))))))

(defun devtools-saved--names (names)
  "Return NAMES joined by commas, the first 10 only."
  (concat (string-join (take 10 names) ", ") (if (length> names 10) "…" "")))

;;; Responses

(defun devtools-saved--label (entry kind profile)
  "Return \"KIND #N in PROFILE\", N being ENTRY's number."
  (format "%s #%d in %s" kind (devtools-saved--entry-number entry) profile))

(defun devtools-saved--path (path)
  "Return PATH as a list of segments, strings or numbers.
PATH is a string, dotted (\"data.items.0.id\"), a number, or a list of
segments, taken as they are (for a key holding a dot)."
  (cond ((null path) nil)
        ((stringp path) (split-string path "\\." t))
        ((numberp path) (list path))
        ((proper-list-p path) path)
        (t (user-error "A path is a dotted string or a list, not %S" path))))

(defun devtools-saved--json (entry label)
  "Return ENTRY's body parsed as JSON, parsing it the first time.
LABEL names ENTRY, for errors: signal a `user-error' if it is not JSON."
  (let ((json (devtools-saved--response-json entry)))
    (when (eq json 'unparsed)
      (setq json (condition-case nil
                     (json-parse-string (devtools-saved--response-body entry)
                                        :null-object :null :false-object :false)
                   (json-error 'invalid)))
      (setf (devtools-saved--response-json entry) json))
    (if (eq json 'invalid)
        (if (devtools-saved--response-truncated entry)
            (user-error "%s is not JSON (its body was cut, see `devtools-http-max-body-size'), so it has no fields"
                        label)
          (user-error "%s is not JSON, so it has no fields" label))
      json)))

(defun devtools-saved--json-text (value)
  "Return the JSON VALUE as text: a string as it is, anything else as JSON."
  (pcase value
    ((pred stringp) value)
    ((pred numberp) (number-to-string value))
    (:true "true")
    (:false "false")
    (:null "null")
    (_ (let ((json (json-serialize value :null-object :null :false-object :false)))
         (if (multibyte-string-p json) json (decode-coding-string json 'utf-8))))))

(defun devtools-saved--walk (json segments label)
  "Return the value at SEGMENTS in JSON, as `json-parse-string' made it.
A segment is an object's key, or an array's index from 0.  LABEL names
where JSON comes from, for errors: signal a `user-error' saying what
there is where a segment is not found."
  (let ((value json)
        (done nil))
    (dolist (segment segments value)
      (let* ((where (if done (string-join (reverse done) ".") "the body"))
             (missing (lambda (fmt &rest args)
                        (user-error "%s has no %s: %s" label
                                    (mapconcat (lambda (s) (format "%s" s)) segments ".")
                                    (apply #'format fmt args)))))
        (setq value
              (cond
               ((hash-table-p value)
                (let ((found (gethash (format "%s" segment) value 'devtools-saved--none)))
                  (if (not (eq found 'devtools-saved--none))
                      found
                    (funcall missing "%s has %s" where
                             (if (zerop (hash-table-count value))
                                 "no keys"
                               (concat "the keys " (devtools-saved--names (sort (hash-table-keys value) #'string<))))))))
               ((vectorp value)
                (let ((index (cond ((natnump segment) segment)
                                   ((and (stringp segment) (string-match-p "\\`[0-9]+\\'" segment))
                                    (string-to-number segment)))))
                  (cond ((null index) (funcall missing "%s is an array, indexed from 0" where))
                        ((>= index (length value))
                         (funcall missing "%s has %d item%s" where (length value)
                                  (if (= (length value) 1) "" "s")))
                        (t (aref value index)))))
               (t (funcall missing "%s is %s, not an object or an array" where
                           (truncate-string-to-width
                            (if (stringp value) (format "%S" value) (devtools-saved--json-text value))
                            40 nil nil "…")))))
        (push (format "%s" segment) done)))))

(defun devtools-saved--response (which profile)
  "Return the response WHICH of PROFILE and its label, as (ENTRY . LABEL)."
  (let* ((profile (devtools-saved--profile profile))
         (entry (devtools-saved--find devtools-saved--responses "response" which profile)))
    (cons entry (devtools-saved--label entry "Response" profile))))

(defun devtools-saved-response (which &optional path profile)
  "Return the body of the response WHICH kept for PROFILE, or a field of it.
WHICH is its number, or first, last, previous (the one before last) or
last-N (N before last); see `devtools-saved-responses-max'.  PROFILE
defaults to the environment of the request being made, else the
command's (see `devtools-http-command-profile').

With PATH, the body is JSON and the value at PATH is returned: a
dotted string, \"data.items.0.id\", a number segment indexing an
array, or a list of segments, (\"a.b\" 0), for a key holding a dot.  A
string is returned as it is, anything else as JSON: a number, true,
false, null, an object or an array, compact.  Signal a `user-error'
saying what is kept, or what there is, if WHICH, a segment of PATH or
a JSON body is missing, or the body is binary."
  (pcase-let* ((`(,entry . ,label) (devtools-saved--response which profile))
               (segments (devtools-saved--path path)))
    (when (devtools-saved--response-binary entry)
      (user-error "%s has a binary body" label))
    (if segments
        (devtools-saved--json-text (devtools-saved--walk (devtools-saved--json entry label) segments label))
      (devtools-saved--response-body entry))))

(defun devtools-saved--response-function (which &rest path)
  "Return the body of the response WHICH, or the value at PATH in it.
{{(response WHICH [PATH ...])}}: one PATH argument is dotted, several
are the segments as they are; see `devtools-saved-response'."
  (devtools-saved-response which (if (and path (null (cdr path)) (stringp (car path)))
                                     (car path)
                                   path)))

(defun devtools-saved-response-header (which name &optional profile)
  "Return the header NAME of the response WHICH kept for PROFILE.
NAME ignores case; the first of several is returned.  See
`devtools-saved-response' for WHICH and PROFILE; signal a `user-error'
naming the headers it has if it has no NAME."
  (pcase-let ((`(,entry . ,label) (devtools-saved--response which profile))
              (name (format "%s" name)))
    (or (cdr (assoc-string name (devtools-saved--response-headers entry) t))
        (user-error "%s has no header %s; it has %s" label name
                    (devtools-saved--names (mapcar #'car (devtools-saved--response-headers entry)))))))

(defun devtools-saved-response-status (which &optional profile)
  "Return the status of the response WHICH kept for PROFILE, a number.
See `devtools-saved-response' for WHICH and PROFILE."
  (devtools-saved--response-status (car (devtools-saved--response which profile))))

;;; Result sets

(defun devtools-saved--index (value what label)
  "Return VALUE, a number from 0 or a string of one, as a number.
WHAT and LABEL name it, for errors."
  (cond ((natnump value) value)
        ((and (stringp value) (string-match-p "\\`[ \t]*[0-9]+[ \t]*\\'" value))
         (string-to-number value))
        (t (user-error "%s: the %s is a number from 0, not %S" label what value))))

(defun devtools-saved--column (entry column label)
  "Return the index of COLUMN in the result set ENTRY.
COLUMN is a name, compared exactly then ignoring case, or an index from
0, a number or a string of digits.  LABEL names ENTRY, for errors."
  (let* ((columns (devtools-saved--result-columns entry))
         (name (and (or (stringp column) (and column (symbolp column))) (format "%s" column)))
         (index (cond (name (or (seq-position columns name)
                                (seq-position columns name #'string-equal-ignore-case)
                                (and (string-match-p "\\`[0-9]+\\'" name) (string-to-number name))))
                      ((natnump column) column))))
    (if (and index (< index (length columns)))
        index
      (user-error "%s has no column %s; its columns are %s" label
                  (or name column)
                  (devtools-saved--names columns)))))

(defun devtools-saved-result (which &optional row column profile)
  "Return the value at ROW and COLUMN of the result set WHICH kept for PROFILE.
WHICH is its number, or first, last, previous (the one before last) or
last-N (N before last); see `devtools-saved-results-max'.  ROW is from
0, among the rows fetched; COLUMN a name or an index from 0; both
default to 0.  PROFILE defaults to the environment of the request being
made, else the command's (see `devtools-http-command-profile').  The
value is text, as Postgres sends it.  Signal a `user-error' saying what
is kept, or what there is, if WHICH, ROW or COLUMN is missing, or the
value is NULL."
  (let* ((profile (devtools-saved--profile profile))
         (entry (devtools-saved--find devtools-saved--results "result set" which profile))
         (label (devtools-saved--label entry "Result set" profile))
         (rows (devtools-saved--result-rows entry))
         (count (length rows))
         (row (devtools-saved--index (or row 0) "row" label))
         (index (devtools-saved--column entry (or column 0) label)))
    (when (>= row count)
      (user-error "%s has no row %d: %s%s" label row
                  (pcase count
                    (0 "it has no rows")
                    (1 "it has 1 row, row 0")
                    (_ (format "it has %d rows, 0 to %d" count (1- count))))
                  (let ((total (devtools-saved--result-total entry)))
                    (if (and total (> total count)) (format " fetched, of %d" total) ""))))
    (or (elt (elt rows row) index)
        (user-error "%s is NULL at row %d, column %s" label row
                    (nth index (devtools-saved--result-columns entry))))))

;;; Listing

(defun devtools-saved--list-insert (profile)
  "Insert what PROFILE keeps, newest first."
  (let ((responses (when-let* ((store (gethash profile devtools-saved--responses)))
                     (devtools-saved--store-entries store)))
        (results (when-let* ((store (gethash profile devtools-saved--results)))
                   (devtools-saved--store-entries store)))
        (time (lambda (entry) (format-time-string "%T" (devtools-saved--entry-time entry)))))
    (insert (propertize "Responses" 'font-lock-face 'bold) "\n")
    (unless responses (insert (propertize "  none\n" 'font-lock-face 'shadow)))
    (dolist (entry responses)
      (insert (format "  #%-4d %s  %d  %s %s/%s %s%s\n"
                      (devtools-saved--entry-number entry) (funcall time entry)
                      (devtools-saved--response-status entry)
                      (devtools-saved--response-method entry)
                      profile (devtools-saved--response-api entry)
                      (devtools-saved--response-url entry)
                      (if-let* ((description (devtools-saved--response-description entry)))
                          (propertize (concat "  " description) 'font-lock-face 'shadow)
                        ""))))
    (insert "\n" (propertize "Result sets" 'font-lock-face 'bold) "\n")
    (unless results (insert (propertize "  none\n" 'font-lock-face 'shadow)))
    (dolist (entry results)
      (let ((count (length (devtools-saved--result-rows entry))))
        (insert (format "  #%-4d %s  %s/%s  %d row%s  %s\n"
                        (devtools-saved--entry-number entry) (funcall time entry)
                        profile (devtools-saved--result-connection entry)
                        count (if (= count 1) "" "s")
                        (propertize (truncate-string-to-width
                                     (replace-regexp-in-string
                                      "[ \t\n]+" " " (string-trim (or (devtools-saved--result-sql entry) "")))
                                     60 nil nil "…")
                                    'font-lock-face 'shadow)))))))

(defun devtools-saved-list (&optional profile)
  "Show the responses and result sets kept for PROFILE, newest first.
Interactively, the command's environment (see
`devtools-http-command-profile'); g there refreshes."
  (interactive)
  (let ((profile (devtools-saved--profile profile)))
    (with-current-buffer (get-buffer-create (format "*Saved: %s*" profile))
      (special-mode)
      (setq-local revert-buffer-function
                  (lambda (&rest _)
                    (let ((inhibit-read-only t))
                      (erase-buffer)
                      (devtools-saved--list-insert profile)
                      (goto-char (point-min)))))
      (revert-buffer)
      (pop-to-buffer (current-buffer)))))

(provide 'devtools-saved)
;;; devtools-saved.el ends here
