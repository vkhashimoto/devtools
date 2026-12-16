;;; devtools-move-line.el --- Move lines up and down in query and request files  -*- lexical-binding: t; -*-

;;; Commentary:

;; M-S-n (M-N) moves the line at point one line down, M-S-p (M-P) one
;; line up, in query and request files; with a region, every line it
;; touches moves together and the region stays, so it can move again.
;; A numeric prefix moves that many lines.  Point keeps its column.
;; At the top or bottom of the buffer, nothing moves.

;;; Code:

(defun devtools-move-line--bounds ()
  "Return (START . END) of the lines to move: the line at point, or the region's.
START is where the first starts, END where the line after the last
starts, or the end of the buffer.  A region ending at the start of a
line leaves that line out."
  (let* ((region (use-region-p))
         (from (if region (region-beginning) (point)))
         (to (if region (region-end) (point))))
    (save-excursion
      (cons (progn (goto-char from) (line-beginning-position))
            (progn (goto-char to)
                   (if (and region (bolp) (> to from))
                       to
                     (forward-line 1)
                     (point)))))))

(defun devtools-move-line-down (n)
  "Move the line at point N lines down, or the lines of the region.
Interactively, N is the prefix argument, 1 by default; a negative N
moves them up.  Point keeps its place in the moved text, and the
region stays active.  At the end of the buffer they go as far as
there are lines; with none below (or above), nothing moves."
  (interactive "p")
  (pcase-let* ((`(,start . ,end) (devtools-move-line--bounds))
               (room (if (> n 0)
                         (save-excursion (goto-char end) (not (eobp)))
                       (> start (point-min)))))
    (unless room
      (user-error "No line %s to move past" (if (> n 0) "below" "above")))
    (let* ((point-offset (- (point) start))
           (mark-offset (and (use-region-p) (- (mark) start)))
           ;; The last line has no newline yet: one, for the time of the move.
           (added (and (= end (point-max))
                       (/= (char-before end) ?\n)
                       (save-excursion (goto-char end) (insert "\n") t)))
           (text (delete-and-extract-region start (if added (point-max) end))))
      (goto-char start)
      (forward-line n)
      ;; Past the last line, which has no newline: it gets one, and the
      ;; text, last now, none.
      (unless (bolp)
        (insert "\n")
        (setq text (string-remove-suffix "\n" text)))
      (let ((new-start (point)))
        (insert text)
        ;; Moved to the end of the buffer: the newline added is now the
        ;; last character of the text; take the last one away instead.
        (when added
          (goto-char (point-max))
          (when (eq (char-before) ?\n)
            (delete-char -1)))
        (goto-char (min (+ new-start point-offset) (point-max)))
        (when mark-offset
          (set-mark (min (+ new-start mark-offset) (point-max)))
          (setq deactivate-mark nil))))))

(defun devtools-move-line-up (n)
  "Move the line at point N lines up, or the lines of the region.
As `devtools-move-line-down', the other way."
  (interactive "p")
  (devtools-move-line-down (- n)))

(provide 'devtools-move-line)
;;; devtools-move-line.el ends here
