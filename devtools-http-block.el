;;; devtools-http-block.el --- Show which request C-c C-c sends  -*- lexical-binding: t; -*-

;;; Commentary:

;; In request files, the bar of query files (devtools-block.el)
;; beside the block at point: the lines from its ## line to its #! line,
;; what C-c C-c would send now.  A ## line without its #! is not a block
;; C-c C-c sends: its lines, up to the next ## line or the end of the
;; file, get a dashed bar instead, in `devtools-block-invalid'.
;; Outside blocks, there is no bar.  `devtools-block-indicator' and
;; M-x devtools-block-cycle-indicator apply here too.

;;; Code:

(require 'devtools-block)
(require 'devtools-http)

(defun devtools-http-block--bounds ()
  "Return what the bar marks in this request file, or nil.
That is (START . END) of the block at point, or (START END . invalid)
for a ## line without its #!, up to the next ## line or the end of the
file; nil outside blocks, or in a buffer linked to no API."
  (when devtools-http-api
    (pcase (devtools-http--block-at (point))
      (`(,start ,end) (cons start end))
      (`(,start)
       (save-excursion
         (goto-char start)
         (forward-line 1)
         (let ((end (if (re-search-forward devtools-http--block-start-regexp nil t)
                        (match-beginning 0)
                      (point-max))))
           (when-let* ((bounds (devtools-block--trim start end)))
             (cons (car bounds) (cons (cdr bounds) 'invalid)))))))))

(defun devtools-http-block--profile ()
  "Return the environment of this request file."
  devtools-http-profile)

(defun devtools-http-block--setup ()
  "Show the bar with `devtools-http-request-mode', or remove it."
  (setq-local devtools-block--bounds-function #'devtools-http-block--bounds
              devtools-block--profile-function #'devtools-http-block--profile
              devtools-block--transaction-function #'ignore)
  (devtools-block--setup))

(add-to-list 'devtools-block--modes '(devtools-http-request-mode . devtools-http-block--setup) t)
(add-hook 'devtools-http-request-mode-hook #'devtools-http-block--setup)

;; Request files opened before this file was loaded.
(devtools-block--setup-all)

(provide 'devtools-http-block)
;;; devtools-http-block.el ends here
