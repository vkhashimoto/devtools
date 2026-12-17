;;; devtools-profiles.el --- Environment profiles for devtools  -*- lexical-binding: t; -*-

;;; Commentary:

;; A profile is one environment (local, staging, prod...) holding the
;; connection details for every tool.  Switching profiles points every
;; devtools command at that environment.
;;
;; `devtools-profiles-file' names a file of Elisp setting the profiles,
;; which devtools loads itself: when `devtools-mode' is turned on, or at
;; first use while there are no profiles yet.

;;; Code:

(defgroup devtools nil
  "Postgres databases and HTTP APIs per environment."
  :group 'tools
  :prefix "devtools-")

(defconst devtools-version
  (eval-when-compile
    (require 'lisp-mnt)
    (when-let* ((directory (file-name-directory (or (macroexp-file-name) "")))
                (file (expand-file-name "devtools.el" directory))
                ((file-readable-p file)))
      (lm-version file)))
  "Version of devtools, from the Version header of devtools.el, or nil.
Read from the devtools.el next to this file when it is compiled, or
loaded uncompiled.")

(defcustom devtools-profiles nil
  "Environment profiles.
An alist of (NAME . PLIST) where NAME is a symbol.  Recognized keys:

  :production  non-nil marks the environment as production.
  :color       colour of its name wherever it shows (a colour name or
               \"#rrggbb\"): bold, and as the background in production.
  :face        a face, or face attributes such as (:foreground \"white\"
               :background \"purple\"), for its name instead of :color.
  :postgres    list of connection plists, see `devtools-sql-connect'
               and devtools-sql.el; :password (sops KEY) takes the
               password from a sops file instead of auth-source.
  :http        list of API plists, see devtools-http.el:
               (:name \"api\" :base-url \"https://...\"), plus optional
               :headers ((\"Accept\" . \"application/json\")),
               :auth bearer or basic (credentials from auth-source,
               by the URL's host), :auth-login (the login of the
               auth-source entry to use, else the first for the
               host), :auth-secret (sops KEY) or (sops KEY FILE)
               (the secret from a sops file instead, see
               devtools-sops.el, :auth-login being basic's login),
               :insecure (skip TLS checks),
               :request-timeout, and :values, a plist of what the
               functions of request files read per environment, see
               `devtools-http-value'.  #@@ base-url, auth,
               auth-login, insecure and timeout lines in a request
               file override them.
  :request-timeout
               how long an HTTP request may take, as :statement-timeout
               below; an API's own :request-timeout overrides it, and a
               #@@ timeout line in a request file both.
  :statement-timeout
               how long a query may run before it is cancelled: a
               duration such as \"500ms\", \"30s\", \"10min\" or \"2h\",
               or a number of seconds.  A connection plist's own
               :statement-timeout overrides it (0 or \"none\" there for
               no limit), and a --@@ timeout line in a query file
               overrides both, see `devtools-sql-query-timeout'.

Without :color or :face, the name uses `devtools-profile', or
`devtools-production' in production."
  :type '(alist :key-type symbol :value-type plist))

(defcustom devtools-profiles-file nil
  "File of Elisp that sets `devtools-profiles', or nil.
It may set other options too, such as `devtools-http-functions-file'.
devtools loads it when `devtools-mode' is turned on, or at first use
while `devtools-profiles' is empty, and again with
`devtools-reload-config'.  If loading it signals, `devtools-profiles'
keeps its previous value.  Nil means devtools loads no file: set
`devtools-profiles' yourself.  It runs as any Elisp you load: only use
one you trust."
  :type '(choice (const :tag "None" nil) file))

(defcustom devtools-default-profile nil
  "Profile used until one is chosen with `devtools-switch-profile'.
When nil, the first entry of `devtools-profiles' is used."
  :type '(choice (const :tag "First profile" nil) symbol))

(defcustom devtools-profile-changed-hook nil
  "Hook run after switching profiles."
  :type 'hook)

(defface devtools-profile '((t :inherit success :weight bold))
  "Face for the profile name.")

(defface devtools-production '((t :inherit error :weight bold :inverse-video t))
  "Face for the profile name when it is a production environment.")

(defvar devtools--current-profile nil
  "Name of the selected profile, or nil to use the default.")

(defvar devtools--profiles-file-loaded nil
  "The profiles file loaded last, expanded, or nil.")

(defun devtools--load-profiles-file ()
  "Load `devtools-profiles-file'; return its name, or nil if it is not set.
If loading it signals, `devtools-profiles' gets its previous value back
and a `user-error' names the file and the error."
  (when devtools-profiles-file
    (let ((file (expand-file-name devtools-profiles-file))
          (profiles devtools-profiles))
      (condition-case err
          (load file nil t t)
        (error (setq devtools-profiles profiles)
               (user-error "Loading %s failed: %s" (abbreviate-file-name file)
                           (error-message-string err))))
      (setq devtools--profiles-file-loaded file))))

(defun devtools--load-profiles-file-once ()
  "Load `devtools-profiles-file' unless it is the one loaded already.
See `devtools--load-profiles-file'."
  (when (and devtools-profiles-file
             (not (equal (expand-file-name devtools-profiles-file)
                         devtools--profiles-file-loaded)))
    (devtools--load-profiles-file)))

(defun devtools--selected-profile ()
  "Return the name of the profile commands use, or nil if there is none.
That is the selected one, if still in `devtools-profiles', else
`devtools-default-profile', else the first."
  (or (and (assq devtools--current-profile devtools-profiles)
           devtools--current-profile)
      devtools-default-profile
      (caar devtools-profiles)))

(defun devtools-current-profile ()
  "Return the name of the selected profile.
A selection that is no longer in `devtools-profiles' (renamed or
removed) is ignored.  Without profiles, `devtools-profiles-file' is
loaded first, if set and not loaded yet."
  (unless devtools-profiles
    (devtools--load-profiles-file-once))
  (or (devtools--selected-profile)
      (if devtools-profiles-file
          (user-error "No profiles defined; set `devtools-profiles' in %s"
                      (abbreviate-file-name devtools-profiles-file))
        (user-error "No profiles defined; set `devtools-profiles' or `devtools-profiles-file'"))))

(defun devtools--profile-plist (&optional profile)
  "Return the plist of PROFILE, defaulting to the selected profile."
  (let ((name (or profile (devtools-current-profile))))
    (cdr (or (assq name devtools-profiles)
             (user-error "Unknown profile `%s'" name)))))

(defun devtools-env (key &optional profile)
  "Return KEY from PROFILE, defaulting to the selected profile."
  (plist-get (devtools--profile-plist profile) key))

(defun devtools-production-p (&optional profile)
  "Return non-nil if PROFILE is a production environment."
  (and (devtools-env :production profile) t))

(defvar devtools--made-faces (make-hash-table :test #'eq)
  "Faces made from attributes, with the attributes they were made from.")

(defun devtools--made-face (face attributes)
  "Return FACE, made with ATTRIBUTES, a plist such as (:foreground \"red\").
It is redefined only when ATTRIBUTES change, so calling this at every
redisplay costs nothing."
  (unless (equal (gethash face devtools--made-faces 'none) attributes)
    (make-face face)
    (face-spec-set face `((t ,@attributes)))
    (puthash face attributes devtools--made-faces))
  face)

(defun devtools-profile-face (&optional profile)
  "Return the face of PROFILE's name: from its :face or :color, else the default.
A profile no longer in `devtools-profiles' gets `devtools-profile'."
  (let* ((name (or profile (devtools-current-profile)))
         (plist (cdr (assq name devtools-profiles)))
         (face (plist-get plist :face))
         (color (plist-get plist :color))
         (production (plist-get plist :production)))
    (cond ((and face (symbolp face)) face)
          (face (devtools--made-face (intern (format "devtools-profile--%s" name)) face))
          (color (devtools--made-face (intern (format "devtools-profile--%s" name))
                                      `(:foreground ,color :weight bold
                                        ,@(and production '(:inverse-video t)))))
          (production 'devtools-production)
          (t 'devtools-profile))))

(defun devtools-profile-label (&optional profile)
  "Return the name of PROFILE propertized with its face."
  (let ((name (or profile (devtools-current-profile))))
    (propertize (format " %s " name) 'face (devtools-profile-face name))))

;;; Temporary result and response buffers

(defun devtools-temporary-buffer-name (name)
  "Return the name of a new temporary buffer for a file whose buffer is NAME.
NAME is the file's result or response buffer, `*SQL Result: prod/app*'
say; the temporary one is `*SQL Result: prod/app (temp 1)*', with the
smallest number from 1 that no live buffer has.  A temporary buffer is
one a run asked for (\\[universal-argument] \\[universal-argument] in the file): later runs from
the file never reuse it, so what it shows stays until it is killed."
  (let* ((starred (string-suffix-p "*" name))
         (base (if starred (substring name 0 -1) name))
         (make (lambda (number)
                 (concat base (format " (temp %d)" number) (if starred "*" ""))))
         (number 1))
    (while (get-buffer (funcall make number))
      (setq number (1+ number)))
    (funcall make number)))

(defun devtools-temporary-label ()
  "Return the marker of a temporary buffer in its header line."
  (propertize "[temp]" 'face 'bold))

(defun devtools-temporary-show (buffer select)
  "Show the temporary BUFFER as a run into it starts.
With SELECT, its window is selected: the run made BUFFER just now, at a
key in the file, so the focus follows the run there.  A run again in
it only shows it, whether from its own \\`g' or from a resend once a
reply arrives, which must not take the focus from where it went since.
Either way the window remembers what it showed and which window was
selected (its `quit-restore' parameter, see `display-buffer'), for
`quit-window' and `devtools-temporary-quit-windows' to go back."
  (if select
      (pop-to-buffer buffer)
    (display-buffer buffer)))

(defun devtools-temporary-quit-windows ()
  "Quit the windows shown for this temporary buffer, as it is killed.
For `kill-buffer-hook', so that killing it does what \\[quit-window] does:
a window made for it goes away, one that showed another buffer shows
that again (see `quit-restore-window'), and the window selected before
it was shown is selected again.  Killed from another window, the focus
stays there.  Windows showing it that were not shown for it are left
to `kill-buffer'."
  (let* ((buffer (current-buffer))
         (selected (selected-window))
         (elsewhere (not (eq (window-buffer selected) buffer))))
    (dolist (window (get-buffer-window-list buffer nil t))
      (when (eq (nth 3 (window-parameter window 'quit-restore)) buffer)
        ;; Never in the way of the kill.
        (with-demoted-errors "Quitting its window: %S"
          (quit-restore-window window))))
    (when (and elsewhere (window-live-p selected))
      (select-window selected 'norecord))))

(defun devtools--profile-underline-color (profile)
  "Return the colour underlining PROFILE's name in completion, or nil.
That is the background of its :face (its foreground if it has none),
else its :color."
  (let* ((plist (cdr (assq profile devtools-profiles)))
         (face (plist-get plist :face)))
    (cond ((and face (symbolp face))
           (or (face-background face nil t) (face-foreground face nil t)))
          (face (or (plist-get face :background) (plist-get face :foreground)))
          (t (plist-get plist :color)))))

(defun devtools-profile-candidate (profile)
  "Return PROFILE's name for completion, underlined in its colour.
See `devtools--profile-underline-color'; with none, the name is plain."
  (let ((name (symbol-name profile))
        (color (devtools--profile-underline-color profile)))
    (if color
        (propertize name 'face `(:underline (:color ,color :style line)))
      name)))

(defun devtools--annotate-profile (name)
  "Completion annotation for profile NAME."
  (when (devtools-production-p (intern name))
    (propertize "  production" 'face 'error)))

(defun devtools-switch-profile (profile)
  "Point all devtools commands at PROFILE."
  (interactive
   (let ((completion-extra-properties
          '(:annotation-function devtools--annotate-profile)))
     (list (intern (completing-read
                    (format "Environment (current %s): " (devtools-current-profile))
                    (mapcar (lambda (p) (devtools-profile-candidate (car p))) devtools-profiles)
                    nil t)))))
  (unless (assq profile devtools-profiles)
    (user-error "Unknown profile `%s'" profile))
  (setq devtools--current-profile profile)
  (force-mode-line-update t)
  (run-hooks 'devtools-profile-changed-hook)
  (message "Devtools environment:%s" (devtools-profile-label profile)))

;;; Going between a file and its result

(defun devtools-switch-to-buffer (buffer)
  "Select the window showing BUFFER in this frame, else show it there.
A buffer not shown goes through `pop-to-buffer', so a result or
response buffer gets the window `devtools-display-rules' give it, as
when it was first shown.  Point in BUFFER stays where it was."
  (if-let* ((window (get-buffer-window buffer)))
      (select-window window)
    (pop-to-buffer buffer)))

(defun devtools-source-buffer (source location none)
  "Return the buffer of the file a result or response came from.
SOURCE is the buffer it was run or sent from, LOCATION a plist (:file
:line :marker) of where it is in its file, either nil.  That is SOURCE
while it is live, else the buffer of LOCATION's :marker, else the one
visiting :file, else :file visited anew: it was closed since.  Signal
a `user-error' with the message NONE when there is neither, or saying
so when the file no longer exists."
  (let ((marker (plist-get location :marker))
        (file (plist-get location :file)))
    (cond
     ((buffer-live-p source) source)
     ((and (markerp marker) (marker-buffer marker)))
     ((null file) (user-error "%s" none))
     ((find-buffer-visiting file))
     ((file-exists-p file) (find-file-noselect file))
     (t (user-error "%s no longer exists" file)))))

(provide 'devtools-profiles)
;;; devtools-profiles.el ends here
