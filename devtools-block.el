;;; devtools-block.el --- Show which lines C-c C-c runs or sends  -*- lexical-binding: t; -*-

;;; Commentary:

;; A bar beside the lines C-c C-c would act on now, in query files and
;; request files.  It follows point, in the environment's :color (or
;; :face), else in `devtools-block', or `devtools-block-production' in
;; production.
;;
;; In query files, it marks the query at point: the region if active,
;; else the lines from a --# line to a --! line, or the statement at
;; point in the text between blank lines.  Request files have the same
;; bar, see devtools-http-block.el.  A mode registers itself in
;; `devtools-block--modes', and its buffers say what to mark with
;; `devtools-block--bounds-function' and in which environment's colour
;; with `devtools-block--profile-function'.  A block that is not valid,
;; a ## line without its #!, gets a dashed bar, in `devtools-block-invalid'.
;;
;; `devtools-block-indicator' says where it is drawn: in a margin
;; column of its own, or in the fringe beside the line numbers (which
;; diff-hl, flymake and the like use too; terminals have no fringe and
;; get the margin).  M-x devtools-block-cycle-indicator switches
;; between them, and off, in every query and request file.

;;; Code:

(require 'devtools-sql)

(defcustom devtools-block-indicator 'margin
  "Where query and request files show the lines \\[devtools-sql-run] runs or sends.
`margin': a column of its own, left of the fringe.  `fringe': the left
fringe, beside the line numbers; terminals, which have none, use the
margin.  nil: nowhere."
  :type '(choice (const :tag "Margin column" margin)
                 (const :tag "Left fringe" fringe)
                 (const :tag "Off" nil))
  :group 'devtools)

(defface devtools-block
  '((t :inherit font-lock-keyword-face))
  "Face of the bar beside the query or request at point."
  :group 'devtools)

(defface devtools-block-production
  '((t :inherit error))
  "Face of the bar beside the query or request at point, in production."
  :group 'devtools)

(defface devtools-block-invalid
  '((t :inherit warning))
  "Face of the dashed bar beside a block that is not valid, a ## without #!."
  :group 'devtools)

(when (fboundp 'define-fringe-bitmap)
  ;; Three pixels wide, repeated down the whole line.
  (define-fringe-bitmap 'devtools-block [#b11100000] nil 8 '(center t))
  ;; The same, dashed.
  (define-fringe-bitmap 'devtools-block-invalid
    [#b11100000 #b11100000 #b11100000 #b00000000 #b00000000] nil 8 '(top t)))

(defconst devtools-block--modes '((devtools-sql-query-mode . devtools-block--setup))
  "Minor modes whose buffers show the bar, each with its setup function.
The function shows the bar, or removes it when the mode is off, see
`devtools-block--setup'.  devtools-http-block.el adds request files
when it loads.")

(defvar-local devtools-block--bounds-function #'devtools-block--sql-bounds
  "Function returning what the bar marks in this buffer, or nil.
That is (START . END), or (START END . invalid) for a block that is not
valid, drawn dashed.")

(defvar-local devtools-block--profile-function #'devtools-block--sql-profile
  "Function returning the environment of this buffer, for the bar's colour.")

(defvar-local devtools-block--overlays nil
  "Overlays drawing the bar.")

(defvar-local devtools-block--shown nil
  "What the bar shows: (BOUNDS TICK STYLE PROFILE), to redraw on change.")

(defun devtools-block--style ()
  "Return where to draw the bar in this buffer: `margin', `fringe' or nil."
  (if (and (eq devtools-block-indicator 'fringe) (not (display-graphic-p)))
      'margin
    devtools-block-indicator))

(defun devtools-block--trim (start end)
  "Return (START . END) without the blank lines at either end, or nil if all blank."
  (save-excursion
    (goto-char start)
    (skip-chars-forward " \t\n" end)
    (let ((first (point)))
      (goto-char end)
      (skip-chars-backward " \t\n" first)
      (when (< first (point))
        (cons first (point))))))

(defun devtools-block--sql-bounds ()
  "Return (START . END) of the lines \\[devtools-sql-run] would run, or nil.
Blank lines at either end are left out; nil in a buffer linked to no
connection."
  (when devtools-sql-connection
    (apply #'devtools-block--trim (devtools-sql--query-bounds))))

(defun devtools-block--sql-profile ()
  "Return the environment of this query file."
  devtools-sql-profile)

(defun devtools-block--set-margin (style)
  "Give this buffer's windows a margin column if STYLE is `margin'."
  (if (eq style 'margin)
      (setq-local left-margin-width 1)
    (kill-local-variable 'left-margin-width))
  (dolist (window (get-buffer-window-list nil nil t))
    (set-window-margins window left-margin-width right-margin-width)))

(defun devtools-block--clear ()
  "Remove the bar."
  (mapc #'delete-overlay devtools-block--overlays)
  (setq devtools-block--overlays nil
        devtools-block--shown nil))

(defun devtools-block--face (profile)
  "Return the face of the bar in PROFILE: its :color or :face, else the default."
  (let* ((plist (cdr (assq profile devtools-profiles)))
         (color (plist-get plist :color)))
    (cond (color (devtools--made-face (intern (format "devtools-block--%s" profile))
                                      `(:foreground ,color)))
          ((plist-get plist :face) (devtools-profile-face profile))
          ((plist-get plist :production) 'devtools-block-production)
          (t 'devtools-block))))

(defun devtools-block--draw (start end style profile &optional invalid)
  "Draw the bar in STYLE beside the lines from START to END, for PROFILE.
INVALID draws it dashed, in `devtools-block-invalid'."
  (let* ((face (if invalid 'devtools-block-invalid (devtools-block--face profile)))
         (mark (propertize " " 'display
                           (if (eq style 'fringe)
                               `(left-fringe ,(if invalid 'devtools-block-invalid 'devtools-block)
                                             ,face)
                             `((margin left-margin) ,(propertize (if invalid "┆" "▎") 'face face))))))
    (save-excursion
      (goto-char start)
      (forward-line 0)
      (let (done)
        (while (not done)
          (let ((overlay (make-overlay (point) (point))))
            (overlay-put overlay 'before-string mark)
            (push overlay devtools-block--overlays))
          (setq done (or (>= (line-end-position) end)
                         (/= (forward-line 1) 0))))))))

(defun devtools-block-update ()
  "Move the bar to the query or request at point, if it changed."
  (let* ((style (devtools-block--style))
         (bounds (and style (funcall devtools-block--bounds-function)))
         (profile (funcall devtools-block--profile-function))
         (shown (and bounds (list bounds (buffer-chars-modified-tick) style profile))))
    (unless (equal shown devtools-block--shown)
      (devtools-block--clear)
      (when shown
        (pcase bounds
          (`(,start ,end . invalid) (devtools-block--draw start end style profile t))
          (`(,start . ,end) (devtools-block--draw start end style profile)))
        (setq devtools-block--shown shown)))))

(defun devtools-block--active-p ()
  "Return non-nil if a mode of `devtools-block--modes' is on here."
  (seq-some (pcase-lambda (`(,mode . ,_)) (and (boundp mode) (symbol-value mode)))
            devtools-block--modes))

(defun devtools-block--setup ()
  "Show the bar in this query or request file, or remove it.
It is shown while a mode of `devtools-block--modes' is on and
`devtools-block-indicator' is not nil."
  (devtools-block--clear)
  (if (and (devtools-block--active-p) devtools-block-indicator)
      (progn
        (devtools-block--set-margin (devtools-block--style))
        (add-hook 'post-command-hook #'devtools-block-update nil t)
        (devtools-block-update))
    (devtools-block--set-margin nil)
    (remove-hook 'post-command-hook #'devtools-block-update t)))

(defun devtools-block--setup-all ()
  "Apply `devtools-block-indicator' to every query and request file."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (pcase-dolist (`(,mode . ,setup) devtools-block--modes)
        (when (and (boundp mode) (symbol-value mode))
          (funcall setup))))))

(defun devtools-block-cycle-indicator ()
  "Switch the bar between the margin, the fringe and off.
In every query file, and every request file."
  (interactive)
  (setq devtools-block-indicator
        (pcase devtools-block-indicator
          ('margin 'fringe)
          ('fringe nil)
          (_ 'margin)))
  (devtools-block--setup-all)
  (message "Bar: %s%s"
           (or devtools-block-indicator "off")
           (if (and (eq devtools-block-indicator 'fringe) (not (display-graphic-p)))
               " (no fringe in a terminal: margin)"
             "")))

(add-hook 'devtools-sql-query-mode-hook #'devtools-block--setup)

;; Query files opened before this file was loaded.
(devtools-block--setup-all)

(provide 'devtools-block)
;;; devtools-block.el ends here
