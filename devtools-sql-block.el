;;; devtools-sql-block.el --- Show which lines C-c C-c runs  -*- lexical-binding: t; -*-

;;; Commentary:

;; In query files, a bar beside the lines of the query at point: what
;; C-c C-c would run now: the region if active, else the lines from a
;; --# line to a --! line, or the text between blank lines.  It follows
;; point, in the environment's :color (or :face), else in
;; `devtools-sql-block', or `devtools-sql-block-production' in production.
;;
;; `devtools-sql-block-indicator' says where it is drawn: in a margin
;; column of its own, or in the fringe beside the line numbers (which
;; diff-hl, flymake and the like use too; terminals have no fringe and
;; get the margin).  M-x devtools-sql-block-cycle-indicator switches
;; between them, and off, in every query file.

;;; Code:

(require 'devtools-sql)

(defcustom devtools-sql-block-indicator 'margin
  "Where query files show the lines \\[devtools-sql-run] runs.
`margin': a column of its own, left of the fringe.  `fringe': the left
fringe, beside the line numbers; terminals, which have none, use the
margin.  nil: nowhere."
  :type '(choice (const :tag "Margin column" margin)
                 (const :tag "Left fringe" fringe)
                 (const :tag "Off" nil))
  :group 'devtools)

(defface devtools-sql-block
  '((t :inherit font-lock-keyword-face))
  "Face of the bar beside the query that would run."
  :group 'devtools)

(defface devtools-sql-block-production
  '((t :inherit error))
  "Face of the bar beside the query that would run, in production."
  :group 'devtools)

(when (fboundp 'define-fringe-bitmap)
  ;; Three pixels wide, repeated down the whole line.
  (define-fringe-bitmap 'devtools-sql-block [#b11100000] nil 8 '(center t)))

(defvar-local devtools-sql-block--overlays nil
  "Overlays drawing the bar.")

(defvar-local devtools-sql-block--shown nil
  "What the bar shows: (START END TICK STYLE PROFILE), to redraw on change.")

(defun devtools-sql-block--style ()
  "Return where to draw the bar in this buffer: `margin', `fringe' or nil."
  (if (and (eq devtools-sql-block-indicator 'fringe) (not (display-graphic-p)))
      'margin
    devtools-sql-block-indicator))

(defun devtools-sql-block--bounds ()
  "Return (START . END) of the lines \\[devtools-sql-run] would run, or nil.
Blank lines at either end are left out."
  (pcase-let ((`(,start ,end) (devtools-sql--query-bounds)))
    (save-excursion
      (goto-char start)
      (skip-chars-forward " \t\n" end)
      (let ((first (point)))
        (goto-char end)
        (skip-chars-backward " \t\n" first)
        (when (< first (point))
          (cons first (point)))))))

(defun devtools-sql-block--set-margin (style)
  "Give this buffer's windows a margin column if STYLE is `margin'."
  (if (eq style 'margin)
      (setq-local left-margin-width 1)
    (kill-local-variable 'left-margin-width))
  (dolist (window (get-buffer-window-list nil nil t))
    (set-window-margins window left-margin-width right-margin-width)))

(defun devtools-sql-block--clear ()
  "Remove the bar."
  (mapc #'delete-overlay devtools-sql-block--overlays)
  (setq devtools-sql-block--overlays nil
        devtools-sql-block--shown nil))

(defun devtools-sql-block--face ()
  "Return the face of the bar: the environment's :color or :face, else the default."
  (let* ((plist (cdr (assq devtools-sql-profile devtools-profiles)))
         (color (plist-get plist :color)))
    (cond (color (devtools--made-face (intern (format "devtools-sql-block--%s" devtools-sql-profile))
                                      `(:foreground ,color)))
          ((plist-get plist :face) (devtools-profile-face devtools-sql-profile))
          ((plist-get plist :production) 'devtools-sql-block-production)
          (t 'devtools-sql-block))))

(defun devtools-sql-block--draw (start end style)
  "Draw the bar in STYLE beside the lines from START to END."
  (let* ((face (devtools-sql-block--face))
         (mark (propertize " " 'display
                           (if (eq style 'fringe)
                               `(left-fringe devtools-sql-block ,face)
                             `((margin left-margin) ,(propertize "▎" 'face face))))))
    (save-excursion
      (goto-char start)
      (forward-line 0)
      (let (done)
        (while (not done)
          (let ((overlay (make-overlay (point) (point))))
            (overlay-put overlay 'before-string mark)
            (push overlay devtools-sql-block--overlays))
          (setq done (or (>= (line-end-position) end)
                         (/= (forward-line 1) 0))))))))

(defun devtools-sql-block-update ()
  "Move the bar to the query at point, if it changed."
  (let* ((style (devtools-sql-block--style))
         (bounds (and style devtools-sql-connection (devtools-sql-block--bounds)))
         (shown (and bounds (list (car bounds) (cdr bounds) (buffer-chars-modified-tick)
                                  style devtools-sql-profile))))
    (unless (equal shown devtools-sql-block--shown)
      (devtools-sql-block--clear)
      (when shown
        (devtools-sql-block--draw (car bounds) (cdr bounds) style)
        (setq devtools-sql-block--shown shown)))))

(defun devtools-sql-block--setup ()
  "Show the bar with `devtools-sql-query-mode', or remove it."
  (devtools-sql-block--clear)
  (if (and devtools-sql-query-mode devtools-sql-block-indicator)
      (progn
        (devtools-sql-block--set-margin (devtools-sql-block--style))
        (add-hook 'post-command-hook #'devtools-sql-block-update nil t)
        (devtools-sql-block-update))
    (devtools-sql-block--set-margin nil)
    (remove-hook 'post-command-hook #'devtools-sql-block-update t)))

(defun devtools-sql-block--setup-all ()
  "Apply `devtools-sql-block-indicator' to every query file."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when devtools-sql-query-mode
        (devtools-sql-block--setup)))))

(defun devtools-sql-block-cycle-indicator ()
  "Switch the bar between the margin, the fringe and off, in every query file."
  (interactive)
  (setq devtools-sql-block-indicator
        (pcase devtools-sql-block-indicator
          ('margin 'fringe)
          ('fringe nil)
          (_ 'margin)))
  (devtools-sql-block--setup-all)
  (message "Query bar: %s%s"
           (or devtools-sql-block-indicator "off")
           (if (and (eq devtools-sql-block-indicator 'fringe) (not (display-graphic-p)))
               " (no fringe in a terminal: margin)"
             "")))

(add-hook 'devtools-sql-query-mode-hook #'devtools-sql-block--setup)

;; Query files opened before this file was loaded.
(devtools-sql-block--setup-all)

(provide 'devtools-sql-block)
;;; devtools-sql-block.el ends here
