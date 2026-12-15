;;; devtools-header-time.el --- When a request was sent or a query ran, in header lines  -*- lexical-binding: t; -*-

;;; Commentary:

;; The header lines of response and result buffers say when their
;; request was sent or their query ran, `sent 14:32:05' or `ran
;; 14:32:05', the date first when it was not today, in
;; `devtools-header-time-format'.  While it runs they count the seconds
;; since, `sending… 3s', `running... 3s', which a timer per buffer
;; refreshes each second.  Both buffers share this, so that they read
;; alike and one option sets both.

;;; Code:

(require 'devtools-profiles)

;; The option was the response buffer's own before result buffers
;; showed when their query ran.
(define-obsolete-variable-alias 'devtools-http-response-time-format
  'devtools-header-time-format "0.0.5")

(defcustom devtools-header-time-format "%T"
  "How header lines show when a request was sent or a query ran.
That is the `sent 14:32:05' of response buffers and the `ran 14:32:05'
of result buffers.  A `format-time-string' format; for a request sent,
or a query run, before today, the date comes first, as \"%F \"."
  :type 'string
  :group 'devtools)

(defun devtools-header-time-text (time now)
  "Return TIME as header lines show it, as of NOW, both float times.
See `devtools-header-time-format'."
  (format-time-string (if (equal (format-time-string "%F" time) (format-time-string "%F" now))
                          devtools-header-time-format
                        (concat "%F " devtools-header-time-format))
                      time))

(defun devtools-header-time-running-text (started now)
  "Return how long what started at STARTED has run at NOW: 3s, 2min 05s.
Nil before a second has passed.  Both are float times."
  (let ((seconds (floor (- now started))))
    (cond ((< seconds 1) nil)
          ((< seconds 60) (format "%ds" seconds))
          (t (format "%dmin %02ds" (/ seconds 60) (% seconds 60))))))

(defun devtools-header-time-stop-timer (variable)
  "Stop the timer the buffer-local VARIABLE holds in this buffer, if any.
VARIABLE is then nil."
  (when-let* ((timer (symbol-value variable)))
    (cancel-timer timer)
    (set variable nil)))

(defun devtools-header-time--tick (buffer timer variable running-p)
  "Refresh the header line of BUFFER, if shown, while RUNNING-P says it runs.
RUNNING-P is called in BUFFER with no argument.  Once BUFFER is gone or
no longer runs, cancel TIMER, the one calling this, and clear VARIABLE
there if it still holds it."
  (if (and (buffer-live-p buffer)
           (with-current-buffer buffer (funcall running-p)))
      ;; Hidden, its header line is made anew when it shows.
      (when (get-buffer-window buffer 'visible)
        (with-current-buffer buffer (force-mode-line-update)))
    (cancel-timer timer)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (eq (symbol-value variable) timer)
          (set variable nil))))))

(defun devtools-header-time-start-timer (variable running-p)
  "Refresh this buffer's header line each second while RUNNING-P says it runs.
VARIABLE, buffer-local, holds the timer; one it held is stopped first.
RUNNING-P is called in the buffer with no argument; the timer stops
itself once it returns nil or the buffer is gone, should nothing have
stopped it.  Return the timer."
  (devtools-header-time-stop-timer variable)
  (let ((buffer (current-buffer))
        (timer nil))
    (setq timer (run-at-time 1 1 (lambda ()
                                   (devtools-header-time--tick buffer timer variable running-p))))
    (set variable timer)))

(provide 'devtools-header-time)
;;; devtools-header-time.el ends here
