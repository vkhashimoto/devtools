;;; devtools-http-block-test.el --- Tests for the bar of request files  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers (`devtools-test--block-lines').

;;; Code:

(require 'ert)
(require 'devtools)

(defconst devtools-http-block-test--text
  (concat "# Orders\n"                         ; 1
          "\n"                                 ; 2
          "## Get\n"                           ; 3
          "GET /x\n"                           ; 4
          "#!\n"                               ; 5
          "\n"                                 ; 6
          "## Broken\n"                        ; 7
          "GET /y\n"                           ; 8
          "\n"                                 ; 9
          "## Last\n"                          ; 10
          "GET /z\n"                           ; 11
          "#!\n")                              ; 12
  "A request file: a block, one without its #!, and another block.")

(defmacro devtools-http-block-test--with-buffer (profile &rest body)
  "Run BODY in a request file of PROFILE holding `devtools-http-block-test--text'."
  (declare (indent 1))
  `(let ((devtools-profiles '((local) (prod :production t)))
         (devtools-sql-block-indicator 'margin))
     (with-temp-buffer
       (insert devtools-http-block-test--text)
       (delay-mode-hooks (devtools-http-mode))
       (setq-local devtools-http-api '(:name "api")
                   devtools-http-profile ,profile)
       (let ((devtools-http-request-mode-hook '(devtools-http-block--setup)))
         (devtools-http-request-mode 1))
       ,@body)))

(defun devtools-http-block-test--at (line)
  "Go to LINE and update the bar; return its lines and display spec."
  (goto-char (point-min))
  (forward-line (1- line))
  (devtools-sql-block-update)
  (devtools-test--block-lines))

(ert-deftest devtools-http-block-test-bar ()
  (devtools-http-block-test--with-buffer 'local
    (should (= left-margin-width 1))
    (should (memq #'devtools-sql-block-update post-command-hook))
    ;; The block at point, from its ## line to its #!, wherever point is in it.
    (dolist (line '(3 4 5))
      (should (equal (devtools-http-block-test--at line)
                     (list '(3 4 5)
                           (list '(margin left-margin) (propertize "▎" 'face 'devtools-sql-block))))))
    ;; Outside blocks, no bar.
    (dolist (line '(1 2 6))
      (should-not (car (devtools-http-block-test--at line))))
    ;; A ## without its #!: dashed, up to the next ## line, blank lines left out.
    (dolist (line '(7 8 9))
      (should (equal (devtools-http-block-test--at line)
                     (list '(7 8)
                           (list '(margin left-margin)
                                 (propertize "┆" 'face 'devtools-sql-block-invalid))))))
    (should (equal (car (devtools-http-block-test--at 11)) '(10 11 12)))
    ;; Edited into a block: the bar is solid again.
    (goto-char (point-min))
    (search-forward "GET /y")
    (insert "\n#!")
    (devtools-sql-block-update)
    (should (equal (devtools-test--block-lines)
                   (list '(7 8 9)
                         (list '(margin left-margin) (propertize "▎" 'face 'devtools-sql-block)))))
    ;; Off: no bar, no margin, in every request file.
    (let ((devtools-sql-block-indicator nil))
      (devtools-sql-block--setup-all)
      (should-not (car (devtools-test--block-lines)))
      (should-not (local-variable-p 'left-margin-width))
      (should-not (memq #'devtools-sql-block-update post-command-hook)))))

(ert-deftest devtools-http-block-test-production-and-fringe ()
  (devtools-http-block-test--with-buffer 'prod
    (should (eq (get-text-property 0 'face (nth 1 (cadr (devtools-http-block-test--at 4))))
                'devtools-sql-block-production))
    (let ((devtools-sql-block-indicator 'fringe))
      ;; A terminal has no fringe: the margin.
      (devtools-sql-block--setup)
      (should (equal (car (cadr (devtools-http-block-test--at 4))) '(margin left-margin)))
      (cl-letf (((symbol-function 'display-graphic-p) #'always))
        (devtools-sql-block--setup)
        (should (equal (cadr (devtools-http-block-test--at 4))
                       '(left-fringe devtools-sql-block devtools-sql-block-production)))
        (should (equal (cadr (devtools-http-block-test--at 8))
                       '(left-fringe devtools-sql-block-invalid devtools-sql-block-invalid)))
        (should-not (local-variable-p 'left-margin-width))))))

(ert-deftest devtools-http-block-test-unlinked ()
  ;; A request buffer linked to no API has no bar.
  (devtools-http-block-test--with-buffer 'local
    (setq-local devtools-http-api nil)
    (should-not (car (devtools-http-block-test--at 4)))))

(provide 'devtools-http-block-test)
;;; devtools-http-block-test.el ends here
