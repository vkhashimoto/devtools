;;; devtools-sops.el --- Secrets from sops files  -*- lexical-binding: t; -*-

;;; Commentary:

;; Passwords and tokens can come from files encrypted with sops
;; (https://github.com/getsops/sops) instead of auth-source.  A secret
;; is found by its path in the file, not by host, port and login, so
;; any value fits, and the file can be kept in git next to its
;; profiles.  A Postgres connection's :password and an API's
;; :auth-secret take (sops KEY) or (sops KEY FILE); request files call
;; {{(sops KEY)}}.  KEY is a dotted path, "prod.db.password", a number
;; for an element of a list; FILE defaults to `devtools-sops-file'.
;;
;; sops decrypts with a key the file was encrypted for, GPG or age; for
;; a file encrypted for both, `devtools-sops-try-first' says which it
;; tries first, GPG by default.
;; A file is decrypted once and kept in memory until it changes, or
;; until `devtools-sops-forget'; nothing decrypted is written to disk.

;;; Code:

(require 'seq)
(require 'subr-x)

(defcustom devtools-sops-program "sops"
  "The sops program, a name found on `exec-path' or a full path."
  :type 'string
  :group 'devtools)

(defcustom devtools-sops-file nil
  "The sops file (sops KEY) looks KEY up in, or nil for none.
A relative FILE in (sops KEY FILE) is relative to its directory, or
to your home directory when this is nil."
  :type '(choice (const :tag "None" nil) file)
  :group 'devtools)

(defcustom devtools-sops-try-first 'gpg
  "The key sops tries first for a file encrypted for both GPG and age.
`gpg' or `age'.  This is no choice of key: a file encrypted for one
key only is always decrypted with that key, and one for both falls
back to the other if this one fails.  Only which key comes first
changes, such as `age' to never be asked for a GPG passphrase.
Emacs runs sops without a terminal, so with GPG, gpg-agent needs a
graphical pinentry to ask for a passphrase it has not cached."
  :type '(choice (const :tag "GPG" gpg) (const :tag "age" age))
  :group 'devtools)

(defcustom devtools-sops-age-key-file nil
  "The age key file sops decrypts with, or nil for sops's own.
That is $SOPS_AGE_KEY_FILE, else sops/age/keys.txt in your config
directory (~/.config on Linux)."
  :type '(choice (const :tag "sops's own" nil) file)
  :group 'devtools)

(defvar devtools-sops--files (make-hash-table :test #'equal)
  "Decrypted files, FILE to (MODIFICATION-TIME . DATA), DATA parsed JSON.")

(defconst devtools-sops--errors-buffer "*devtools sops*"
  "Buffer showing what sops said when it last failed.")

(defun devtools-sops-forget ()
  "Forget the decrypted sops files, so that they are decrypted again."
  (interactive)
  (clrhash devtools-sops--files)
  (when (called-interactively-p 'interactive)
    (message "Forgot the decrypted sops files")))

(defun devtools-sops--file (file)
  "Return the absolute name of the sops FILE, or of `devtools-sops-file'.
Signal a `user-error' if there is none or it does not exist."
  (let ((file (cond (file (expand-file-name file (if devtools-sops-file
                                                      (file-name-directory
                                                       (expand-file-name devtools-sops-file))
                                                    "~/")))
                    (devtools-sops-file (expand-file-name devtools-sops-file))
                    (t (user-error "(sops KEY) needs a file: set `devtools-sops-file', or give one, (sops KEY FILE)")))))
    (unless (file-exists-p file)
      (user-error "No sops file %s" (abbreviate-file-name file)))
    file))

(defun devtools-sops--environment ()
  "Return `process-environment' for sops, with the key it tries first.
And with the age key file, if `devtools-sops-age-key-file' is set."
  (append (list (concat "SOPS_DECRYPTION_ORDER="
                        (if (eq devtools-sops-try-first 'age) "age,pgp" "pgp,age")))
          (and devtools-sops-age-key-file
               (list (concat "SOPS_AGE_KEY_FILE=" (expand-file-name devtools-sops-age-key-file))))
          process-environment))

(defun devtools-sops--failed (file errors)
  "Signal a `user-error': sops failed to decrypt FILE, saying ERRORS.
ERRORS, what sops wrote on stderr, is shown in its own buffer, where
it can be read whole."
  (with-current-buffer (get-buffer-create devtools-sops--errors-buffer)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert errors)
      (special-mode)))
  (let ((first (seq-find (lambda (line) (not (string-blank-p line)))
                         (split-string errors "\n"))))
    (user-error "sops could not decrypt %s: %s%s (see %s)"
                (abbreviate-file-name file) (string-trim (or first "it failed"))
                (if (string-match-p "pinentry\\|Inappropriate ioctl" errors)
                    "; gpg-agent's pinentry needs a terminal, use a graphical one"
                  "")
                devtools-sops--errors-buffer)))

(defun devtools-sops--decrypt (file)
  "Return the contents of the sops FILE, decrypted and parsed.
Signal a `user-error' if sops is missing or fails."
  (unless (executable-find devtools-sops-program)
    (user-error "No %s program: install sops, or set `devtools-sops-program'"
                devtools-sops-program))
  (let ((errors (make-temp-file "devtools-sops"))
        (process-environment (devtools-sops--environment)))
    (unwind-protect
        (with-temp-buffer
          (if (eql 0 (call-process devtools-sops-program nil (list t errors) nil
                                   "decrypt" "--output-type" "json" file))
              (progn
                (goto-char (point-min))
                (json-parse-buffer :object-type 'alist :null-object nil :false-object :false))
            (devtools-sops--failed file (with-temp-buffer
                                          (insert-file-contents errors)
                                          (buffer-string)))))
      (delete-file errors))))

(defun devtools-sops--data (file)
  "Return the decrypted contents of the sops FILE, decrypted when it changed."
  (let ((time (file-attribute-modification-time (file-attributes file)))
        (kept (gethash file devtools-sops--files)))
    (if (and kept (equal (car kept) time))
        (cdr kept)
      (let ((data (devtools-sops--decrypt file)))
        (puthash file (cons time data) devtools-sops--files)
        data))))

(defun devtools-sops-secret (key &optional file)
  "Return the value at KEY in the sops FILE, as a string.
KEY is a dotted path, \"prod.db.password\", a number standing for an
element of a list; FILE defaults to `devtools-sops-file'.  Signal a
`user-error' if KEY is not there or not a string or a number."
  (let* ((key (format "%s" key))
         (file (devtools-sops--file (and file (format "%s" file))))
         (value (seq-reduce
                 (lambda (value part)
                   (cond ((and (consp value) (assoc-string part value))
                          (cdr (assoc-string part value)))
                         ((and (vectorp value) (string-match-p "\\`[0-9]+\\'" part)
                               (< (string-to-number part) (length value)))
                          (aref value (string-to-number part)))
                         (t (user-error "No %s in %s" key (abbreviate-file-name file)))))
                 (split-string key "\\.")
                 (devtools-sops--data file))))
    (cond ((stringp value) value)
          ((numberp value) (number-to-string value))
          (t (user-error "%s in %s is not a string or a number" key (abbreviate-file-name file))))))

(defun devtools-sops-value (spec where)
  "Return the secret SPEC stands for, (sops KEY) or (sops KEY FILE).
WHERE says where SPEC was found, such as \":password of local/app\",
for the `user-error' signalled if SPEC is not one of these."
  (pcase spec
    (`(sops ,(and key (or (pred stringp) (and (pred symbolp) (pred identity)))))
     (devtools-sops-secret key))
    (`(sops ,(and key (or (pred stringp) (and (pred symbolp) (pred identity)))) ,(and file (pred stringp)))
     (devtools-sops-secret key file))
    (_ (user-error "%s must be (sops KEY) or (sops KEY FILE), not %S" where spec))))

(provide 'devtools-sops)
;;; devtools-sops.el ends here
