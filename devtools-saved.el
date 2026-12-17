;;; devtools-saved.el --- Responses and result sets kept for later requests  -*- lexical-binding: t; -*-

;;; Commentary:

;; Every response a response buffer shows, and every result set (a
;; statement's rows, with its columns) a result buffer shows, is kept
;; on disk, numbered per environment from 0: responses #0, #1... and
;; result sets #0, #1..., each their own count.  Numbers are never
;; reused, across sessions too; the header lines show them.
;;
;; They live under `devtools-saved-directory', ENV/responses/ and
;; ENV/results/: an index.eld per directory, with the number, time,
;; request or query, status or row count and pin of each, and N.eld
;; with the headers and body, or the columns and rows, read when a call
;; needs them (the last ones read stay in memory).  Files are written
;; to a temporary file then renamed, readable by you only.  An index
;; changed on disk, by another Emacs, is read again before it is used.
;;
;; Each environment keeps the newest `devtools-saved-responses-max'
;; responses and `devtools-saved-results-max' result sets, warning at
;; 95%; at the limit the oldest one not pinned is dropped.  t in a
;; response or result buffer, or in M-x devtools-saved-list, pins one:
;; never dropped, nor cleared by M-x devtools-saved-clear; d in the list
;; deletes one.
;;
;; Request templates and the parameter values of query files read them
;; by number, or first, last, previous and last-N, in their environment
;; (see `devtools-http-functions'):
;;
;;   {{(response last "data.items.0.id")}}   a JSON field, or the body
;;   {{(response-header 3 "Location")}}      a header
;;   {{(response-status previous)}}          the status
;;   {{(result last 0 "id")}}                a cell, ROW from 0, COLUMN
;;                                           a name or an index from 0
;;   {{(response-number last)}}              the number last stands for,
;;                                           and result-number
;;
;; A last argument, a bare word, is a mapper making the value JSON, SQL
;; or URL text, see devtools-mappers.el:
;;
;;   {{(response last "customer.name" json)}}   "acme corp", quoted
;;
;; In Elisp: `devtools-saved-response', `devtools-saved-response-header',
;; `devtools-saved-response-status', `devtools-saved-result',
;; `devtools-saved-response-number' and `devtools-saved-result-number'.
;;
;; C-c C-y in a query or request file, `devtools-saved-insert-number',
;; inserts the number of one the environment keeps, picked by its alias
;; or what it was:
;;
;;   Responses
;;   last      #7         200  GET /orders/7  Get an order
;;   previous  #6 pinned  201  POST /orders   last-1
;;   Result sets
;;   last  #3  12 rows  local/app  select * from orders…

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'devtools-profiles)
(require 'devtools-mappers)

(defvar devtools-http-context)
(declare-function devtools-http-command-profile "devtools-http" ())
(declare-function devtools-sql-command-profile "devtools-sql" ())

(defcustom devtools-saved-directory (locate-user-emacs-file "devtools/saved/")
  "Directory of the responses and result sets kept, one per environment.
They may hold tokens and production rows: it is created readable by you
only.  Deleting it by hand drops them all, and numbers start again."
  :type 'directory
  :group 'devtools)

(defcustom devtools-saved-responses-max 10000
  "Responses kept per environment for {{(response ...)}}; nil for no limit.
At the limit, the oldest one not pinned goes; 0 keeps none."
  :type '(choice (const :tag "No limit" nil) natnum)
  :group 'devtools)

(defcustom devtools-saved-results-max 10000
  "Result sets kept per environment for {{(result ...)}}; nil for no limit.
At the limit, the oldest one not pinned goes; 0 keeps none."
  :type '(choice (const :tag "No limit" nil) natnum)
  :group 'devtools)

(cl-defstruct (devtools-saved--store (:constructor devtools-saved--make-store)
                                     (:copier nil))
  "The index of what an environment keeps of one kind, as read."
  file
  (stamp nil :documentation "FILE's modification time and size when read or written.")
  (next 0 :documentation "The number the next entry gets.")
  (entries nil :documentation "Entries, newest first: plists, see `devtools-saved--add'.")
  (table nil :documentation "ENTRIES by number."))

(defvar devtools-saved--stores (make-hash-table :test #'equal)
  "Indexes read, a `devtools-saved--store' by index file.")

(defvar devtools-saved--cache nil
  "Data files read last, ((FILE . DATA) ...), newest first.")

(defconst devtools-saved--cache-size 20
  "How many data files `devtools-saved--cache' keeps.")

(defvar devtools-saved--warned nil
  "Warnings given this session, (KIND PROFILE WHAT).")

;;; Kinds

(defun devtools-saved--kind-name (kind)
  "Return the name of KIND, `response' or `result', in messages."
  (if (eq kind 'response) "response" "result set"))

(defun devtools-saved--kind-names (kind count)
  "Return COUNT entries of KIND as text: 1 response, 2 result sets."
  (format "%d %s%s" count (devtools-saved--kind-name kind) (if (= count 1) "" "s")))

(defun devtools-saved--max-variable (kind)
  "Return the option limiting how many entries of KIND are kept."
  (if (eq kind 'response) 'devtools-saved-responses-max 'devtools-saved-results-max))

(defun devtools-saved--label (kind profile number)
  "Return \"Response #NUMBER in PROFILE\", or \"Result set ...\" for KIND."
  (let ((name (devtools-saved--kind-name kind)))
    (format "%s%s #%d in %s" (upcase (substring name 0 1)) (substring name 1) number profile)))

;;; Files

(defun devtools-saved--directory (kind profile)
  "Return the directory of the entries of KIND for PROFILE."
  (file-name-as-directory
   (expand-file-name (concat (symbol-name profile) (if (eq kind 'response) "/responses" "/results"))
                     devtools-saved-directory)))

(defun devtools-saved--data-file (kind profile number)
  "Return the file holding the data of the entry NUMBER of KIND for PROFILE."
  (expand-file-name (format "%d.eld" number) (devtools-saved--directory kind profile)))

(defun devtools-saved--read-file (file)
  "Return the form FILE holds, nil if there is no FILE."
  (when (file-exists-p file)
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8-emacs-unix))
        (insert-file-contents file))
      (read (current-buffer)))))

(defun devtools-saved--write-file (file form)
  "Write FORM to FILE, readable by you only, in its directory made so.
It goes to a temporary file first, renamed FILE once written."
  (let ((directory (file-name-directory file)))
    (with-file-modes #o700
      (make-directory directory t))
    (with-file-modes #o600
      (let ((temp (make-temp-file (expand-file-name ".tmp-" directory))))
        (unwind-protect
            (let ((coding-system-for-write 'utf-8-emacs-unix)
                  (print-length nil)
                  (print-level nil))
              (with-temp-buffer
                (prin1 form (current-buffer))
                (insert "\n")
                (write-region nil nil temp nil 'silent))
              (rename-file temp file t))
          (when (file-exists-p temp)
            (delete-file temp)))))))

(defun devtools-saved--stamp (file)
  "Return the modification time and size of FILE, nil if there is none.
Its size too, as two writes may share a modification time."
  (when-let* ((attributes (file-attributes file)))
    (cons (file-attribute-modification-time attributes) (file-attribute-size attributes))))

(defun devtools-saved--warn (kind profile what text)
  "Warn with TEXT, once a session for KIND, PROFILE and WHAT."
  (let ((key (list kind profile what)))
    (unless (member key devtools-saved--warned)
      (push key devtools-saved--warned)
      (display-warning '(devtools saved) text :warning))))

(defun devtools-saved--rebuild (kind profile)
  "Return the index of KIND for PROFILE made again from its data files.
For an index damaged: the entries come from their files, unpinned, and
the next number after the highest there."
  (let* ((directory (devtools-saved--directory kind profile))
         (entries (delq nil (mapcar (lambda (file)
                                      (plist-get (ignore-errors (devtools-saved--read-file file)) :entry))
                                    (directory-files directory t "\\`[0-9]+\\.eld\\'"))))
         (entries (sort entries (lambda (a b) (> (plist-get a :number) (plist-get b :number))))))
    (devtools-saved--warn kind profile 'damaged
                          (format-message "The index of the %ss kept for %s in %s was damaged; %s found again from their files, unpinned"
                                          (devtools-saved--kind-name kind) profile
                                          (abbreviate-file-name directory)
                                          (devtools-saved--kind-names kind (length entries))))
    (list :next (if entries (1+ (plist-get (car entries) :number)) 0)
          :entries (mapcar (lambda (entry) (plist-put entry :pinned nil)) entries))))

(defun devtools-saved--store (kind profile)
  "Return the index of KIND for PROFILE, read again if its file changed."
  (let* ((file (expand-file-name "index.eld" (devtools-saved--directory kind profile)))
         (store (gethash file devtools-saved--stores))
         (stamp (devtools-saved--stamp file)))
    (unless (and store (equal (devtools-saved--store-stamp store) stamp))
      (let ((index (condition-case nil
                       (devtools-saved--read-file file)
                     (error (devtools-saved--rebuild kind profile))))
            (table (make-hash-table)))
        (dolist (entry (plist-get index :entries))
          (puthash (plist-get entry :number) entry table))
        (setq store (devtools-saved--make-store :file file :stamp stamp
                                                :next (or (plist-get index :next) 0)
                                                :entries (plist-get index :entries)
                                                :table table))
        (puthash file store devtools-saved--stores)))
    store))

(defun devtools-saved--save (store)
  "Write the index STORE to its file."
  (let ((file (devtools-saved--store-file store)))
    (devtools-saved--write-file file (list :next (devtools-saved--store-next store)
                                           :entries (devtools-saved--store-entries store)))
    (setf (devtools-saved--store-stamp store) (devtools-saved--stamp file))))

(defun devtools-saved--remove (store kind profile entry)
  "Remove ENTRY of KIND for PROFILE from STORE, and delete its data file.
STORE is not written."
  (let ((number (plist-get entry :number)))
    (setf (devtools-saved--store-entries store) (delq entry (devtools-saved--store-entries store)))
    (remhash number (devtools-saved--store-table store))
    (let ((file (devtools-saved--data-file kind profile number)))
      (setq devtools-saved--cache (assoc-delete-all file devtools-saved--cache))
      (when (file-exists-p file)
        (delete-file file)))))

(defun devtools-saved--data (kind profile entry)
  "Return the data of ENTRY of KIND for PROFILE, read from its file.
That is a plist (:entry :headers :body) for a response, (:entry
:columns :types :rows) for a result set (without :types if kept before
they were); the last ones read are kept in memory.  Signal a
`user-error' if its file is missing or damaged."
  (let* ((file (devtools-saved--data-file kind profile (plist-get entry :number)))
         (cell (assoc file devtools-saved--cache)))
    (if cell
        (setq devtools-saved--cache (cons cell (delq cell devtools-saved--cache)))
      (setq cell (cons file (or (ignore-errors (devtools-saved--read-file file))
                                (user-error "%s: its file %s is missing or damaged"
                                            (devtools-saved--label kind profile (plist-get entry :number))
                                            (abbreviate-file-name file))))
            devtools-saved--cache (take devtools-saved--cache-size (cons cell devtools-saved--cache))))
    (cdr cell)))

;;; Keeping

(defun devtools-saved--make-room (store kind profile max)
  "Drop the oldest entries not pinned of STORE until one more fits under MAX.
Return nil, warning, if the entries left are all pinned."
  (let ((entries (devtools-saved--store-entries store))
        (name (devtools-saved--kind-name kind))
        (variable (devtools-saved--max-variable kind)))
    (while (and entries (>= (length entries) max)
                (when-let* ((oldest (seq-find (lambda (entry) (not (plist-get entry :pinned)))
                                              (reverse entries))))
                  (devtools-saved--warn
                   kind profile 'dropped
                   (format-message "%s keeps %d %ss, the most `%s' allows: the oldest one not pinned is dropped for each new one, #%d first.  Pin those to keep with t in their buffer or in M-x devtools-saved-list"
                                   profile max name variable (plist-get oldest :number)))
                  (devtools-saved--remove store kind profile oldest)
                  (setq entries (devtools-saved--store-entries store)))))
    (if (< (length entries) max)
        t
      (devtools-saved--warn
       kind profile 'full
       (format-message "%s keeps %d %ss, all pinned, the most `%s' allows: new ones are not kept.  Unpin or delete some with M-x devtools-saved-list, or raise the limit"
                       profile max name variable))
      nil)))

(defun devtools-saved--add (kind profile entry data)
  "Keep a new entry of KIND for PROFILE; return its number, nil if not kept.
ENTRY is its index plist, without :number, :time and :pinned; DATA the
rest of its data file's plist.  Nothing is kept if the limit is 0, or
every entry kept is pinned."
  (let ((max (symbol-value (devtools-saved--max-variable kind))))
    (unless (eql max 0)
      (let ((store (devtools-saved--store kind profile)))
        (when (or (null max) (devtools-saved--make-room store kind profile max))
          (let* ((number (devtools-saved--store-next store))
                 (entry (append (list :number number :time (float-time)) entry (list :pinned nil))))
            (devtools-saved--write-file (devtools-saved--data-file kind profile number)
                                        (append (list :entry entry) data))
            (setf (devtools-saved--store-next store) (1+ number))
            (push entry (devtools-saved--store-entries store))
            (puthash number entry (devtools-saved--store-table store))
            (devtools-saved--save store)
            (let ((count (length (devtools-saved--store-entries store))))
              (when (and max (>= (* 100 count) (* 95 max)))
                (devtools-saved--warn
                 kind profile 'near
                 (format-message "%s keeps %s of at most %d (`%s'); at the limit the oldest one not pinned is dropped for each new one.  M-x devtools-saved-clear drops those not pinned, d in M-x devtools-saved-list one; pinned ones are kept"
                                 profile (devtools-saved--kind-names kind count) max
                                 (devtools-saved--max-variable kind)))))
            number))))))

(defun devtools-saved-add-response (profile reply &rest props)
  "Keep REPLY, the server's reply to http/send, as a response of PROFILE.
PROPS describe its request: :api (its name) :method :url and
:description.  A binary body is not kept, its status and headers are.
Return its number, nil if it is not kept."
  (let ((binary (eq (plist-get reply :binary) t)))
    (devtools-saved--add
     'response profile
     (list :api (plist-get props :api) :method (plist-get props :method)
           :url (plist-get props :url) :description (plist-get props :description)
           :status (plist-get reply :status) :size (plist-get reply :size)
           :binary binary :truncated (eq (plist-get reply :truncated) t))
     (list :headers (mapcar (lambda (header) (cons (aref header 0) (aref header 1)))
                            (plist-get reply :headers))
           :body (and (not binary) (plist-get reply :body))))))

(defun devtools-saved-add-results (profile connection sql response &optional description)
  "Keep the result sets of RESPONSE, a reply to query/execute, for PROFILE.
CONNECTION is the connection's name, SQL the query that ran, and
DESCRIPTION its --# description, if any.  Only sets with columns are
kept, a SELECT's, not an UPDATE's, with the rows fetched.  Return
RESPONSE with the number of each set kept as its :saved, in a copy."
  (let* ((summary (truncate-string-to-width
                   (replace-regexp-in-string "[ \t\n]+" " " (string-trim sql)) 200 nil nil "…"))
         (sets (mapcar (lambda (set)
                         (if-let* (((plist-get set :columns))
                                   (number (devtools-saved--add
                                            'result profile
                                            (append (list :connection connection :sql summary
                                                          :rows (length (plist-get set :rows))
                                                          ;; Not counted: unknown.
                                                          :total (and (not (plist-get set :more))
                                                                      (plist-get set :totalRows)))
                                                    (and description
                                                         (list :description description)))
                                            (list :columns (mapcar (lambda (column) (plist-get column :name))
                                                                   (plist-get set :columns))
                                                  :types (mapcar (lambda (column) (plist-get column :type))
                                                                 (plist-get set :columns))
                                                  :rows (plist-get set :rows)))))
                             (plist-put (copy-sequence set) :saved number)
                           set))
                       (plist-get response :results))))
    (plist-put (copy-sequence response) :results (vconcat sets))))

;;; Pinning and deleting

(defun devtools-saved--entry (kind profile number)
  "Return the index of KIND for PROFILE and its entry NUMBER, as (STORE . ENTRY).
Signal a `user-error' if it is no longer kept."
  (let ((store (devtools-saved--store kind profile)))
    (cons store (or (gethash number (devtools-saved--store-table store))
                    (user-error "%s is no longer kept" (devtools-saved--label kind profile number))))))

(defun devtools-saved-pinned-p (kind profile number)
  "Return non-nil if the entry NUMBER of KIND for PROFILE is pinned.
KIND is `response' or `result'.  For header lines: the index as last
read, not the file."
  (when-let* ((store (gethash (expand-file-name "index.eld" (devtools-saved--directory kind profile))
                              devtools-saved--stores))
              (entry (gethash number (devtools-saved--store-table store))))
    (plist-get entry :pinned)))

(defun devtools-saved-number-text (kind profile number)
  "Return the entry NUMBER of KIND for PROFILE as header lines show it.
That is #NUMBER, and pinned if it is."
  (concat (format "#%d" number)
          (and (devtools-saved-pinned-p kind profile number)
               (propertize " pinned" 'face 'bold))))

(defun devtools-saved-toggle-pin (kind profile number)
  "Pin the entry NUMBER of KIND for PROFILE, or unpin it; return non-nil if pinned.
KIND is `response' or `result'.  A pinned entry is kept until deleted:
the limit never drops it, nor does `devtools-saved-clear'."
  (pcase-let* ((`(,store . ,entry) (devtools-saved--entry kind profile number))
               (pinned (not (plist-get entry :pinned))))
    (setf (plist-get entry :pinned) pinned)
    (devtools-saved--save store)
    (force-mode-line-update t)
    (message "%s %s" (devtools-saved--label kind profile number)
             (if pinned "pinned: kept until deleted" "unpinned"))
    pinned))

(defun devtools-saved-delete (kind profile number)
  "Delete the entry NUMBER of KIND for PROFILE, pinned or not, and its file."
  (pcase-let ((`(,store . ,entry) (devtools-saved--entry kind profile number)))
    (devtools-saved--remove store kind profile entry)
    (devtools-saved--save store)
    (force-mode-line-update t)))

(defun devtools-saved--profiles ()
  "Return the environments with a directory in `devtools-saved-directory'."
  (when (file-directory-p devtools-saved-directory)
    (mapcar #'intern
            (seq-filter (lambda (name) (file-directory-p (expand-file-name name devtools-saved-directory)))
                        (directory-files devtools-saved-directory nil "\\`[^.]")))))

(defun devtools-saved-clear (&optional all)
  "Drop the responses and result sets kept for the environment, but pinned ones.
With ALL (interactively, a prefix argument), those of every
environment.  Numbers go on from where they were."
  (interactive "P")
  (let ((profiles (if all (devtools-saved--profiles) (list (devtools-saved--profile nil))))
        (dropped (list (cons 'response 0) (cons 'result 0)))
        (pinned 0))
    (dolist (profile profiles)
      (dolist (kind '(response result))
        (let ((store (devtools-saved--store kind profile)))
          (dolist (entry (devtools-saved--store-entries store))
            (if (plist-get entry :pinned)
                (cl-incf pinned)
              (devtools-saved--remove store kind profile entry)
              (cl-incf (alist-get kind dropped))))
          (when (file-exists-p (devtools-saved--store-file store))
            (devtools-saved--save store)))))
    (force-mode-line-update t)
    (message "Dropped %s and %s%s%s"
             (devtools-saved--kind-names 'response (alist-get 'response dropped))
             (devtools-saved--kind-names 'result (alist-get 'result dropped))
             (if all "" (format " of %s" (car profiles)))
             (if (> pinned 0) (format "; %d pinned kept" pinned) ""))))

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
first, last, previous or last-N, symbols or strings.  KIND is
`response' or `result', for errors."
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
                    (devtools-saved--kind-name kind) which))))

(defun devtools-saved--range (entries)
  "Return the numbers of ENTRIES, newest first, as text: (#0–#5)."
  (let ((newest (plist-get (car entries) :number))
        (oldest (plist-get (car (last entries)) :number)))
    (if (= newest oldest) (format "(#%d)" newest) (format "(#%d–#%d)" oldest newest))))

(defun devtools-saved--find (kind which profile)
  "Return the entry WHICH of KIND for PROFILE, see `devtools-saved--which'.
Signal a `user-error' naming what is kept if there is no such entry."
  (let* ((store (devtools-saved--store kind profile))
         (entries (devtools-saved--store-entries store))
         (place (devtools-saved--which which kind)))
    (or (pcase place
          ('first (car (last entries)))
          (`(back ,count) (nth count entries))
          (`(number ,number) (gethash number (devtools-saved--store-table store))))
        (let ((name (devtools-saved--kind-name kind))
              (label (if (eq (car-safe place) 'number) (format "#%d" (cadr place)) (format "%s" which))))
          (cond (entries (user-error "No %s %s in %s %s" name label profile (devtools-saved--range entries)))
                ((> (devtools-saved--store-next store) 0)
                 (user-error "No %s %s in %s: none is kept now" name label profile))
                (t (user-error "No %s %s in %s: none yet" name label profile)))))))

(defun devtools-saved--names (names)
  "Return NAMES joined by commas, the first 10 only."
  (concat (string-join (take 10 names) ", ") (if (length> names 10) "…" "")))

;;; Responses

(defun devtools-saved--path (path)
  "Return PATH as a list of segments, strings or numbers.
PATH is a string, dotted (\"data.items.0.id\"), a number, or a list of
segments, taken as they are (for a key holding a dot)."
  (cond ((null path) nil)
        ((stringp path) (split-string path "\\." t))
        ((numberp path) (list path))
        ((proper-list-p path) path)
        (t (user-error "A path is a dotted string or a list, not %S" path))))

(defun devtools-saved--parse (data)
  "Return the body in DATA parsed as JSON, or `invalid'; parsing it once."
  (or (plist-get data :json)
      (let ((json (condition-case nil
                      (json-parse-string (plist-get data :body)
                                         :null-object :null :false-object :false)
                    (json-error 'invalid))))
        ;; DATA stays in `devtools-saved--cache': parsed once.
        (plist-put data :json json)
        json)))

(defun devtools-saved--json (entry data label)
  "Return the body in DATA, of ENTRY, parsed as JSON, parsing it once.
LABEL names ENTRY, for errors: signal a `user-error' if it is not JSON."
  (let ((json (devtools-saved--parse data)))
    (if (eq json 'invalid)
        (if (plist-get entry :truncated)
            (user-error "%s is not JSON (its body was cut, see `devtools-http-max-body-size'), so it has no fields"
                        label)
          (user-error "%s is not JSON, so it has no fields" label))
      json)))

(defun devtools-saved--json-text (value)
  "Return the JSON VALUE as text: a string as it is, anything else as JSON."
  (if (stringp value) value (devtools-mapper-json value)))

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
  "Return the response WHICH of PROFILE, as (ENTRY LABEL PROFILE)."
  (let* ((profile (devtools-saved--profile profile))
         (entry (devtools-saved--find 'response which profile)))
    (list entry (devtools-saved--label 'response profile (plist-get entry :number)) profile)))

(defun devtools-saved-response (which &optional path profile mapper)
  "Return the body of the response WHICH kept for PROFILE, or a field of it.
WHICH is its number, or first, last, previous (the one before last) or
last-N (N before last); see `devtools-saved-responses-max'.  PROFILE
defaults to the environment of the request being made, else the
command's (see `devtools-http-command-profile').

With PATH, the body is JSON and the value at PATH is returned: a
dotted string, \"data.items.0.id\", a number segment indexing an
array, or a list of segments, (\"a.b\" 0), for a key holding a dot.  A
string is returned as it is, anything else as JSON: a number, true,
false, null, an object or an array, compact.

With MAPPER, the value goes through it, see `devtools-mapper-apply':
the value at PATH as parsed, or without PATH the body parsed if it is
JSON, else the body.  Signal a `user-error' saying what is kept, or
what there is, if WHICH, a segment of PATH or a JSON body is missing,
or the body is binary."
  (pcase-let* ((`(,entry ,label ,profile) (devtools-saved--response which profile))
               (segments (devtools-saved--path path)))
    (when (plist-get entry :binary)
      (user-error "%s has a binary body, not kept" label))
    (let ((data (devtools-saved--data 'response profile entry)))
      (cond (segments
             (let ((value (devtools-saved--walk (devtools-saved--json entry data label) segments label)))
               (if mapper
                   (devtools-mapper-apply mapper value)
                 (devtools-saved--json-text value))))
            (mapper
             (let ((json (devtools-saved--parse data)))
               (devtools-mapper-apply mapper (if (eq json 'invalid) (plist-get data :body) json))))
            (t (plist-get data :body))))))

(defun devtools-saved--mapper (args)
  "Return ARGS, the arguments of a {{(...)}} call, as (ARGS . MAPPER).
The last of ARGS is MAPPER if it is a symbol, a bare word: a path, a
row or a column is a string or a number.  Else MAPPER is nil."
  (let ((last (car (last args))))
    (if (and last (symbolp last))
        (cons (butlast args) last)
      (cons args nil))))

(defun devtools-saved--with-mapper (args count mapper)
  "Return ARGS, then nil up to COUNT arguments, then MAPPER if non-nil."
  (if mapper
      (append args (make-list (max 0 (- count (length args))) nil) (list mapper))
    args))

(defun devtools-saved--response-function (which &rest args)
  "Return the body of the response WHICH, or the value at PATH in it.
{{(response WHICH [PATH ...] [MAPPER])}}: one PATH argument is dotted,
several are the segments as they are; MAPPER is a bare word, see
`devtools-saved-response'."
  (pcase-let ((`(,path . ,mapper) (devtools-saved--mapper args)))
    (devtools-saved-response which
                             (if (and path (null (cdr path)) (stringp (car path)))
                                 (car path)
                               path)
                             nil mapper)))

(defun devtools-saved-response-header (which name &optional profile mapper)
  "Return the header NAME of the response WHICH kept for PROFILE.
NAME ignores case; the first of several is returned.  See
`devtools-saved-response' for WHICH and PROFILE, and
`devtools-mapper-apply' for MAPPER, given the header as a string.
Signal a `user-error' naming the headers it has if it has no NAME."
  (pcase-let* ((`(,entry ,label ,profile) (devtools-saved--response which profile))
               (headers (plist-get (devtools-saved--data 'response profile entry) :headers))
               (name (format "%s" name))
               (value (or (cdr (assoc-string name headers t))
                          (user-error "%s has no header %s; it has %s" label name
                                      (devtools-saved--names (mapcar #'car headers))))))
    (if mapper (devtools-mapper-apply mapper value) value)))

(defun devtools-saved--response-header-function (which name &rest args)
  "Return the header NAME of the response WHICH.
{{(response-header WHICH NAME [MAPPER])}}, see
`devtools-saved-response-header'."
  (pcase-let ((`(,args . ,mapper) (devtools-saved--mapper args)))
    (apply #'devtools-saved-response-header which name (devtools-saved--with-mapper args 1 mapper))))

(defun devtools-saved-response-status (which &optional profile mapper)
  "Return the status of the response WHICH kept for PROFILE, a number.
See `devtools-saved-response' for WHICH and PROFILE, and
`devtools-mapper-apply' for MAPPER, given the status."
  (let ((status (plist-get (car (devtools-saved--response which profile)) :status)))
    (if mapper (devtools-mapper-apply mapper status) status)))

(defun devtools-saved--response-status-function (which &rest args)
  "Return the status of the response WHICH.
{{(response-status WHICH [MAPPER])}}, see `devtools-saved-response-status'."
  (pcase-let ((`(,args . ,mapper) (devtools-saved--mapper args)))
    (apply #'devtools-saved-response-status which (devtools-saved--with-mapper args 1 mapper))))

(defun devtools-saved-response-number (which &optional profile mapper)
  "Return the number of the response WHICH kept for PROFILE.
WHICH is a number, or first, last, previous or last-N: the number it
stands for now, 7 say.  See `devtools-saved-response' for WHICH and
PROFILE, and `devtools-mapper-apply' for MAPPER, given the number."
  (let ((number (plist-get (car (devtools-saved--response which profile)) :number)))
    (if mapper (devtools-mapper-apply mapper number) number)))

(defun devtools-saved--response-number-function (which &rest args)
  "Return the number of the response WHICH.
{{(response-number WHICH [MAPPER])}}, see `devtools-saved-response-number'."
  (pcase-let ((`(,args . ,mapper) (devtools-saved--mapper args)))
    (apply #'devtools-saved-response-number which (devtools-saved--with-mapper args 1 mapper))))

;;; Result sets

(defun devtools-saved--index (value what label)
  "Return VALUE, a number from 0 or a string of one, as a number.
WHAT and LABEL name it, for errors."
  (cond ((natnump value) value)
        ((and (stringp value) (string-match-p "\\`[ \t]*[0-9]+[ \t]*\\'" value))
         (string-to-number value))
        (t (user-error "%s: the %s is a number from 0, not %S" label what value))))

(defun devtools-saved--column (columns column label)
  "Return the index of COLUMN among COLUMNS, the names of a result set.
COLUMN is a name, compared exactly then ignoring case, or an index from
0, a number or a string of digits.  LABEL names the set, for errors."
  (let* ((name (and (or (stringp column) (and column (symbolp column))) (format "%s" column)))
         (index (cond (name (or (seq-position columns name)
                                (seq-position columns name #'string-equal-ignore-case)
                                (and (string-match-p "\\`[0-9]+\\'" name) (string-to-number name))))
                      ((natnump column) column))))
    (if (and index (< index (length columns)))
        index
      (user-error "%s has no column %s; its columns are %s" label
                  (or name column)
                  (devtools-saved--names columns)))))

(defun devtools-saved-result (which &optional row column profile mapper)
  "Return the value at ROW and COLUMN of the result set WHICH kept for PROFILE.
WHICH is its number, or first, last, previous (the one before last) or
last-N (N before last); see `devtools-saved-results-max'.  ROW is from
0, among the rows fetched; COLUMN a name or an index from 0; both
default to 0.  PROFILE defaults to the environment of the request being
made, else the command's (see `devtools-http-command-profile').  The
value is text, as Postgres sends it.

With MAPPER, the value goes through it, converted by its column's type
(a NULL is :null): see `devtools-mapper-apply-cell'.  Signal a
`user-error' saying what is kept, or what there is, if WHICH, ROW or
COLUMN is missing, or the value is NULL without MAPPER."
  (let* ((profile (devtools-saved--profile profile))
         (entry (devtools-saved--find 'result which profile))
         (label (devtools-saved--label 'result profile (plist-get entry :number)))
         (row (devtools-saved--index (or row 0) "row" label))
         (count (plist-get entry :rows)))
    (when (>= row count)
      (user-error "%s has no row %d: %s%s" label row
                  (pcase count
                    (0 "it has no rows")
                    (1 "it has 1 row, row 0")
                    (_ (format "it has %d rows, 0 to %d" count (1- count))))
                  (let ((total (plist-get entry :total)))
                    (if (and total (> total count)) (format " fetched, of %d" total) ""))))
    (let* ((data (devtools-saved--data 'result profile entry))
           (columns (plist-get data :columns))
           (index (devtools-saved--column columns (or column 0) label))
           (value (elt (elt (plist-get data :rows) row) index)))
      (cond (mapper (devtools-mapper-apply-cell mapper value (nth index (plist-get data :types))))
            (value)
            (t (user-error "%s is NULL at row %d, column %s" label row (nth index columns)))))))

(defun devtools-saved--result-function (which &rest args)
  "Return the value at ROW and COLUMN of the result set WHICH.
{{(result WHICH [ROW [COLUMN]] [MAPPER])}}, see `devtools-saved-result'."
  (pcase-let ((`(,args . ,mapper) (devtools-saved--mapper args)))
    (apply #'devtools-saved-result which (devtools-saved--with-mapper args 3 mapper))))

(defun devtools-saved-result-number (which &optional profile mapper)
  "Return the number of the result set WHICH kept for PROFILE.
WHICH is a number, or first, last, previous or last-N: the number it
stands for now.  See `devtools-saved-result' for WHICH and PROFILE, and
`devtools-mapper-apply' for MAPPER, given the number."
  (let* ((profile (devtools-saved--profile profile))
         (number (plist-get (devtools-saved--find 'result which profile) :number)))
    (if mapper (devtools-mapper-apply mapper number) number)))

(defun devtools-saved--result-number-function (which &rest args)
  "Return the number of the result set WHICH.
{{(result-number WHICH [MAPPER])}}, see `devtools-saved-result-number'."
  (pcase-let ((`(,args . ,mapper) (devtools-saved--mapper args)))
    (apply #'devtools-saved-result-number which (devtools-saved--with-mapper args 1 mapper))))

;;; Listing

(defvar-local devtools-saved-list--profile nil
  "The environment whose responses and result sets this list shows.")

(defun devtools-saved--list-insert (profile)
  "Insert what PROFILE keeps, newest first, each line knowing its entry."
  (dolist (kind '(response result))
    (let ((entries (devtools-saved--store-entries (devtools-saved--store kind profile))))
      (unless (eq kind 'response) (insert "\n"))
      (insert (propertize (if (eq kind 'response) "Responses" "Result sets") 'font-lock-face 'bold) "\n")
      (unless entries (insert (propertize "  none\n" 'font-lock-face 'shadow)))
      (dolist (entry entries)
        (insert
         (propertize
          (concat
           (format "  #%-5d %-6s  %s  " (plist-get entry :number)
                   (if (plist-get entry :pinned) "pinned" "")
                   (format-time-string "%F %T" (plist-get entry :time)))
           (if (eq kind 'response)
               (concat (format "%d  %s %s/%s %s" (plist-get entry :status) (plist-get entry :method)
                               profile (plist-get entry :api) (plist-get entry :url))
                       (if-let* ((description (plist-get entry :description)))
                           (propertize (concat "  " description) 'font-lock-face 'shadow)
                         ""))
             (concat (format "%s/%s  %d row%s  " profile (plist-get entry :connection)
                             (plist-get entry :rows) (if (= (plist-get entry :rows) 1) "" "s"))
                     (if-let* ((description (plist-get entry :description)))
                         (concat description "  ")
                       "")
                     (propertize (truncate-string-to-width (plist-get entry :sql) 60 nil nil "…")
                                 'font-lock-face 'shadow)))
           "\n")
          'devtools-saved-entry (cons kind (plist-get entry :number))))))))

(defun devtools-saved-list--refresh (&rest _)
  "Show again what the environment keeps, staying on the same line."
  (let ((inhibit-read-only t)
        (line (line-number-at-pos)))
    (erase-buffer)
    (devtools-saved--list-insert devtools-saved-list--profile)
    (goto-char (point-min))
    (forward-line (1- line))))

(defun devtools-saved-list--entry ()
  "Return the entry of the line at point, (KIND . NUMBER)."
  (or (get-text-property (line-beginning-position) 'devtools-saved-entry)
      (user-error "No response or result set on this line")))

(defun devtools-saved-list-toggle-pin ()
  "Pin the response or result set at point, or unpin it."
  (interactive)
  (pcase-let ((`(,kind . ,number) (devtools-saved-list--entry)))
    (devtools-saved-toggle-pin kind devtools-saved-list--profile number)
    (devtools-saved-list--refresh)))

(defun devtools-saved-list-delete ()
  "Delete the response or result set at point, asking first if it is pinned."
  (interactive)
  (pcase-let* ((`(,kind . ,number) (devtools-saved-list--entry))
               (profile devtools-saved-list--profile)
               (label (devtools-saved--label kind profile number)))
    (when (or (not (devtools-saved-pinned-p kind profile number))
              (y-or-n-p (format "%s is pinned; delete it? " label)))
      (devtools-saved-delete kind profile number)
      (devtools-saved-list--refresh)
      (message "Deleted %s" label))))

(defvar-keymap devtools-saved-list-mode-map
  :parent special-mode-map
  "n" #'next-line
  "p" #'previous-line
  "t" #'devtools-saved-list-toggle-pin
  "d" #'devtools-saved-list-delete)

(define-derived-mode devtools-saved-list-mode special-mode "Devtools Saved"
  "The responses and result sets an environment keeps, newest first.
\\{devtools-saved-list-mode-map}"
  (setq-local revert-buffer-function #'devtools-saved-list--refresh))

(defun devtools-saved-list (&optional profile)
  "Show the responses and result sets kept for PROFILE, newest first.
Interactively, the command's environment (see
`devtools-http-command-profile').  There, t pins or unpins the one at
point, d deletes it and g refreshes."
  (interactive)
  (let ((profile (devtools-saved--profile profile)))
    (with-current-buffer (get-buffer-create (format "*Saved: %s*" profile))
      (devtools-saved-list-mode)
      (setq devtools-saved-list--profile profile)
      (devtools-saved-list--refresh)
      (goto-char (point-min))
      (pop-to-buffer (current-buffer)))))

;;; Inserting a number

(defun devtools-saved--aliases (index count)
  "Return the names of the entry at INDEX of COUNT kept, newest first.
The one to show first: last, previous, first (the oldest) or last-N;
then the others it answers to, see `devtools-saved--which'."
  (let ((names (pcase index
                 (0 (list "last"))
                 (1 (list "previous" "last-1"))
                 (_ (list (format "last-%d" index))))))
    (cond ((< index (1- count)) names)
          ((> index 1) (cons "first" names))
          (t (append names (list "first"))))))

(defun devtools-saved--url-path (url)
  "Return URL without its scheme and host, / at least."
  (let ((path (replace-regexp-in-string "\\`[a-zA-Z]+://[^/?#]*" "" (or url ""))))
    (if (string-empty-p path) "/" path)))

(defun devtools-saved--number-rows (kind profile)
  "Return the columns of each entry of KIND kept for PROFILE, newest first.
Each is (ALIAS NUMBER STATUS-OR-ROWS REQUEST-OR-DATASOURCE DESCRIPTION
REST ENTRY KIND), see `devtools-saved--number-candidates'."
  (let* ((entries (devtools-saved--store-entries (devtools-saved--store kind profile)))
         (count (length entries)))
    (seq-map-indexed
     (lambda (entry index)
       (let ((aliases (devtools-saved--aliases index count)))
         (list (car aliases)
               (concat (format "#%d" (plist-get entry :number))
                       (and (plist-get entry :pinned) " pinned"))
               (if (eq kind 'response)
                   (format "%s" (plist-get entry :status))
                 (let ((rows (plist-get entry :rows)))
                   (format "%d row%s" rows (if (= rows 1) "" "s"))))
               (if (eq kind 'response)
                   (truncate-string-to-width
                    (format "%s %s" (plist-get entry :method)
                            (devtools-saved--url-path (plist-get entry :url)))
                    60 nil nil "…")
                 (format "%s/%s" profile (plist-get entry :connection)))
               (or (plist-get entry :description) "")
               ;; A query's SQL comes after its description, still matched.
               (string-join
                (delete "" (list (if (eq kind 'result)
                                     (truncate-string-to-width (plist-get entry :sql)
                                                               60 nil nil "…")
                                   "")
                                 (string-join (cdr aliases) " ")))
                "  ")
               entry kind)))
     entries)))

(defun devtools-saved--number-candidates (kinds profile)
  "Return completion candidates for the entries of KINDS kept for PROFILE.
They are (CANDIDATE . (KIND . NUMBER)) pairs, KINDS in order, each
newest first.  A candidate is the entry's alias, number, status or rows,
request or datasource, and description, then the rest: a query's SQL,
the other aliases; so any of them can be matched.  The columns come in
that order for every kind, lined up up to the description within each."
  (mapcan
   (lambda (kind)
     (let* ((rows (devtools-saved--number-rows kind profile))
            (widths (mapcar (lambda (column)
                              (apply #'max 0 (mapcar (lambda (row) (string-width (nth column row)))
                                                     rows)))
                            '(0 1 2 3))))
       (mapcar (lambda (row)
                 (cons (string-trim-right
                        (string-join
                         (delete ""
                                 (list (mapconcat (lambda (column)
                                                    (let ((text (nth column row)))
                                                      (concat text
                                                              (make-string (- (nth column widths)
                                                                              (string-width text))
                                                                           ?\s))))
                                                  '(0 1 2 3) "  ")
                                       (propertize (nth 4 row) 'face 'completions-annotations)
                                       (propertize (nth 5 row) 'face 'shadow)))
                         "  "))
                       (cons kind (plist-get (nth 6 row) :number))))
               rows)))
   kinds))

(defun devtools-saved-insert-number ()
  "Insert at point the number of a response or result set kept, as digits.
Pick it among those of the environment of `devtools-http-command-profile',
newest first, responses and result sets apart, those of the current
file's kind first (result sets in a query file).  Each shows its alias
\(last, previous, last-N, first), its number, pinned if it is, and what
it was: status, request and ## description, or rows, datasource, --#
description and SQL, in that order for both; typing any of them finds
it.  #7 inserts 7, for a call such as {{(response 7 ...)}}."
  (interactive)
  (barf-if-buffer-read-only)
  (let* ((profile (devtools-saved--profile nil))
         (kinds (if (bound-and-true-p devtools-sql-query-mode) '(result response) '(response result)))
         (candidates (devtools-saved--number-candidates kinds profile))
         (table (lambda (string predicate action)
                  (if (eq action 'metadata)
                      `(metadata
                        (group-function
                         . ,(lambda (candidate transform)
                              (cond (transform candidate)
                                    ((eq (cadr (assoc candidate candidates)) 'response) "Responses")
                                    (t "Result sets"))))
                        (display-sort-function . identity)
                        (cycle-sort-function . identity))
                    (complete-with-action action candidates string predicate)))))
    (unless candidates
      (user-error "No response or result set is kept in %s" profile))
    (insert (number-to-string
             (cddr (assoc (completing-read (format "Number of [%s]: " profile) table nil t)
                          candidates))))))

(provide 'devtools-saved)
;;; devtools-saved.el ends here
