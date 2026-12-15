;;; devtools-param-highlight-test.el --- Tests for highlighting the parameter lines a run used  -*- lexical-binding: t; -*-

;; Run with the other tests: ./run-tests.sh (test/devtools-test.el and
;; test/devtools-http-test.el are loaded first, for their helpers).

;;; Code:

(require 'ert)
(require 'devtools)

(defun devtools-param-highlight-test--lines ()
  "Return the lines highlighted as used parameters, in order."
  (mapcar (lambda (overlay)
            (buffer-substring-no-properties
             (overlay-start overlay)
             (save-excursion (goto-char (overlay-start overlay)) (line-end-position))))
          (sort (seq-filter (lambda (overlay) (overlay-get overlay 'devtools-parameter-used))
                            (overlays-in (point-min) (point-max)))
                (lambda (a b) (< (overlay-start a) (overlay-start b))))))

(defun devtools-param-highlight-test--goto (text)
  "Put point at the start of the line holding TEXT."
  (goto-char (point-min))
  (search-forward text)
  (forward-line 0))

;;; Query files

(defmacro devtools-param-highlight-test--in-query-buffer (text &rest body)
  "Run BODY in a query buffer of local/app holding TEXT, runs recorded in `calls'.
`devtools-sql-execute' and `devtools-sql-export--run' only record."
  (declare (indent 1))
  `(devtools-test--with-profiles
     (with-temp-buffer
       (sql-mode)
       (setq-local devtools-sql-connection (devtools-test--conn 'local "app")
                   devtools-sql-profile 'local)
       (insert ,text)
       (goto-char (point-min))
       (let ((calls nil))
         (cl-letf (((symbol-function 'devtools-sql-execute)
                    (lambda (&rest args) (push args calls)))
                   ((symbol-function 'devtools-sql-export--run)
                    (lambda (&rest args) (push args calls))))
           ,@body)))))

(defun devtools-param-highlight-test--run (text)
  "Run the query on the line holding TEXT, as \\[devtools-sql-run] does."
  (devtools-param-highlight-test--goto text)
  (call-interactively #'devtools-sql-run))

(defconst devtools-param-highlight-test--queries
  "@set id = 2
--@ name = 'acme'
@set unused = 1

select 1;

select 2;

select * from orders where id = :id;

select * from orders where id = :id and customer = :name;
")

(ert-deftest devtools-param-highlight-test-sql-bound-line ()
  (devtools-param-highlight-test--in-query-buffer devtools-param-highlight-test--queries
    ;; Bound one at a time, and as a region.
    (devtools-param-highlight-test--run "@set id")
    (transient-mark-mode 1)
    (devtools-param-highlight-test--goto "--@ name")
    (set-mark (point))
    (forward-line 2)
    (activate-mark)
    (call-interactively #'devtools-sql-run)
    (deactivate-mark)
    (should-not calls)
    (should (equal devtools-sql-parameters-bound '(("unused" . "1") ("name" . "'acme'") ("id" . "2"))))
    ;; Far from the query, only the line of the parameter it uses.
    (devtools-param-highlight-test--run "where id = :id;")
    (should (equal (nth 2 (car calls)) "select * from orders where id = 2;"))
    (should (equal (devtools-param-highlight-test--lines) '("@set id = 2")))
    ;; The next run replaces them.
    (devtools-param-highlight-test--run ":name")
    (should (equal (devtools-param-highlight-test--lines) '("@set id = 2" "--@ name = 'acme'")))
    ;; Nothing for a query without parameters.
    (devtools-param-highlight-test--run "select 1")
    (should-not (devtools-param-highlight-test--lines))))

(ert-deftest devtools-param-highlight-test-sql-edited-or-deleted-line ()
  (devtools-param-highlight-test--in-query-buffer devtools-param-highlight-test--queries
    (devtools-param-highlight-test--run "@set id")
    (devtools-param-highlight-test--run "--@ name")
    ;; Lines inserted above it move it along.
    (goto-char (point-min))
    (insert "-- Parameters\n\n")
    (devtools-param-highlight-test--run ":name")
    (should (equal (devtools-param-highlight-test--lines) '("@set id = 2" "--@ name = 'acme'")))
    ;; Its value edited: the run used the bound one, not this line's.
    (devtools-param-highlight-test--goto "@set id")
    (search-forward "2")
    (replace-match "3")
    (devtools-param-highlight-test--run ":name")
    (should (equal (nth 2 (car calls)) "select * from orders where id = 2 and customer = 'acme';"))
    (should (equal (devtools-param-highlight-test--lines) '("--@ name = 'acme'")))
    ;; Made another parameter's line.
    (devtools-param-highlight-test--goto "--@ name")
    (search-forward "name")
    (replace-match "nom")
    (devtools-param-highlight-test--run ":name")
    (should-not (devtools-param-highlight-test--lines))
    ;; Deleted, the next line taking its place.
    (devtools-param-highlight-test--run "@set id")
    (devtools-param-highlight-test--goto "@set id")
    (delete-region (point) (line-beginning-position 2))
    (devtools-param-highlight-test--run "where id = :id;")
    (should (equal (nth 2 (car calls)) "select * from orders where id = 3;"))
    (should-not (devtools-param-highlight-test--lines))))

(ert-deftest devtools-param-highlight-test-sql-block-line ()
  (devtools-param-highlight-test--in-query-buffer
      (concat "@set id = 1\n"
              "\n"
              "--# Its own id\n"
              "--@ id = 5\n"
              "@set id = 7\n"
              "--@ other = 'x'\n"
              "select * from orders where id = :id\n"
              "--!\n"
              "\n"
              "--# The bound id, its own customer\n"
              "--@ customer = 'acme'\n"
              "select * from orders where id = :id and customer = :customer\n"
              "--!\n")
    (devtools-param-highlight-test--run "@set id = 1")
    ;; The block's line that wins, not the bound one, nor the others.
    (devtools-param-highlight-test--run "select * from orders where id = :id\n")
    (should (equal (nth 2 (car calls)) "--# Its own id\nselect * from orders where id = 7\n--!"))
    (should (equal (devtools-param-highlight-test--lines) '("@set id = 7")))
    ;; The block's own and the bound one together.
    (devtools-param-highlight-test--run "and customer")
    (should (equal (devtools-param-highlight-test--lines) '("@set id = 1" "--@ customer = 'acme'")))))

(ert-deftest devtools-param-highlight-test-sql-call-arguments ()
  (devtools-param-highlight-test--in-query-buffer
      (concat "--@ prefix = ord-\n"
              "--@ unused = 1\n"
              "\n"
              "--# Through a call\n"
              "--@ code = '{{(concat {{prefix}} \"7\")}}'\n"
              "--@ other = 2\n"
              "select * from orders where code = :code\n"
              "--!\n")
    (devtools-param-highlight-test--run "--@ prefix")
    (devtools-param-highlight-test--run "select")
    (should (equal (nth 2 (car calls)) "--# Through a call\nselect * from orders where code = 'ord-7'\n--!"))
    ;; prefix is used through the call of code's value.
    (should (equal (devtools-param-highlight-test--lines)
                   '("--@ prefix = ord-" "--@ code = '{{(concat {{prefix}} \"7\")}}'")))))

(ert-deftest devtools-param-highlight-test-sql-unbinding-forgets-lines ()
  (devtools-param-highlight-test--in-query-buffer
      (concat devtools-param-highlight-test--queries "\n@unset id\n")
    (devtools-param-highlight-test--run "@set id")
    (devtools-param-highlight-test--run "--@ name")
    (should (equal (mapcar #'car devtools-sql--parameters-bound-lines) '("name" "id")))
    ;; @unset forgets its line: bound to the same value otherwise, it is
    ;; not highlighted.
    (devtools-param-highlight-test--run "@unset id")
    (should (equal (mapcar #'car devtools-sql--parameters-bound-lines) '("name")))
    (push '("id" . "2") devtools-sql-parameters-bound)
    (devtools-param-highlight-test--run ":name")
    (should (equal (devtools-param-highlight-test--lines) '("--@ name = 'acme'")))
    ;; C-c C-u forgets them all.
    (devtools-sql-parameters-clear)
    (should-not devtools-sql--parameters-bound-lines)
    (setq devtools-sql-parameters-bound '(("name" . "'acme'") ("id" . "2")))
    (devtools-param-highlight-test--run ":name")
    (should-not (devtools-param-highlight-test--lines))))

(ert-deftest devtools-param-highlight-test-sql-every-run-from-the-file ()
  (devtools-param-highlight-test--in-query-buffer devtools-param-highlight-test--queries
    (devtools-param-highlight-test--run "@set id")
    ;; C-c C-t.
    (devtools-param-highlight-test--goto "where id = :id;")
    (apply #'devtools-sql-run-with-timeout (append (devtools-sql--query-bounds) '(1000)))
    (should (equal (devtools-param-highlight-test--lines) '("@set id = 2")))
    (mapc #'delete-overlay devtools-parameters--used-overlays)
    ;; C-c C-e.
    (apply #'devtools-sql-export-query (append (devtools-sql--query-bounds) '(("csv" "/tmp/x.csv" nil))))
    (should (equal (length calls) 2))
    (should (equal (devtools-param-highlight-test--lines) '("@set id = 2")))
    ;; Gone after a while.
    (let ((devtools-parameter-used-duration 0.01))
      (devtools-param-highlight-test--run "where id = :id;")
      (should (devtools-param-highlight-test--lines))
      (let ((until (+ (float-time) 2)))
        (while (and (devtools-param-highlight-test--lines) (< (float-time) until))
          (accept-process-output nil 0.02)))
      (should-not (devtools-param-highlight-test--lines)))
    ;; Never, with no duration.
    (let ((devtools-parameter-used-duration nil))
      (devtools-param-highlight-test--run "where id = :id;")
      (should-not (devtools-param-highlight-test--lines)))))

(ert-deftest devtools-param-highlight-test-as-long-as-the-pulse ()
  (devtools-param-highlight-test--in-query-buffer devtools-param-highlight-test--queries
    (devtools-param-highlight-test--run "@set id")
    (let ((devtools-parameter-used-duration 'pulse))
      ;; Pulsing: they fade with the query's pulse, from the face's
      ;; background, and go when it ends.
      (let ((faded nil))
       (cl-letf (((symbol-function 'pulse-available-p) #'always)
                ((symbol-function 'face-background)
                 (lambda (face &rest _)
                   (pcase face ('default "#000000") (_ "#ffffff"))))
                ((symbol-function 'set-face-background)
                 (lambda (face color &rest _) (push (cons face color) faded))))
        (let ((pulse-flag t) (pulse-iterations 4) (pulse-delay 0.01))
          (devtools-param-highlight-test--run "where id = :id;")
          (should (equal (devtools-param-highlight-test--lines) '("@set id = 2")))
          (should (eq (overlay-get (car devtools-parameters--used-overlays) 'face)
                      'devtools-parameter-used-fading))
          (let ((until (+ (float-time) 2)))
            (while (and (devtools-param-highlight-test--lines) (< (float-time) until))
              (accept-process-output nil 0.01)))
          (should-not (devtools-param-highlight-test--lines))
          (should-not devtools-parameters--used-timer)
          ;; From white towards black, darker at each step, as the
          ;; query's pulse, colour for colour.
          (cl-flet ((colors (face) (mapcar #'cdr (seq-filter (lambda (set) (eq (car set) face))
                                                             (reverse faded)))))
            (let ((colors (colors 'devtools-parameter-used-fading)))
              (should (equal (car colors) "#ffffff"))
              (should (cdr colors))
              (should (equal colors (sort (copy-sequence colors) #'string>)))
              ;; The pulse may be reset to its first colour more than once.
              (should (equal colors
                             (seq-take (seq-reduce (lambda (seen color)
                                                     (if (equal (car (last seen)) color)
                                                         seen
                                                       (append seen (list color))))
                                                   (colors 'pulse-highlight-face) nil)
                                       (length colors)))))))))
      ;; No pulse: until the next command.
      (cl-letf (((symbol-function 'pulse-available-p) #'ignore))
        (devtools-param-highlight-test--run "where id = :id;")
        (should (equal (devtools-param-highlight-test--lines) '("@set id = 2")))
        (should (eq (overlay-get (car devtools-parameters--used-overlays) 'face)
                    'devtools-parameter-used))
        (run-hooks 'pre-command-hook)
        (should-not (devtools-param-highlight-test--lines)))
      ;; pulse-flag never: no highlight, as no pulse.
      (let ((pulse-flag 'never))
        (devtools-param-highlight-test--run "where id = :id;")
        (should-not (devtools-param-highlight-test--lines))))))

;; A region over several queries runs each on its own (see
;; test/devtools-sql-multi-block-test.el): the lines of each light up.
(ert-deftest devtools-param-highlight-test-sql-several-queries ()
  (devtools-param-highlight-test--in-query-buffer
      (concat "@set id = 2\n@set unused = 1\n\n"
              "--# First\n--@ name = 'acme'\n--@ other = 1\nselect :name;\n--!\n\n"
              "--# Second\nselect :id;\n--!\n")
    (devtools-param-highlight-test--run "@set id")
    (cl-letf (((symbol-function 'devtools-sql--start-queries) #'ignore))
      (transient-mark-mode 1)
      (devtools-param-highlight-test--goto "--# First")
      (set-mark (point))
      (goto-char (point-max))
      (activate-mark)
      (call-interactively #'devtools-sql-run)
      (deactivate-mark))
    (should (equal (devtools-param-highlight-test--lines)
                   '("@set id = 2" "--@ name = 'acme'")))))

;; C-c C-s runs one statement of a block: the block's line still lights
;; up, though outside the statement.
(ert-deftest devtools-param-highlight-test-sql-statement-of-a-block ()
  (devtools-param-highlight-test--in-query-buffer
      (concat "--# ID = 2\n--@ ids = 1\n--@ unused = 3\n\n"
              "-- select *\n-- from orders where id = 2;\n\n"
              "select 1;\nselect * from orders where id = :ids;\n\n--!\n")
    (devtools-param-highlight-test--goto "where id = :ids")
    (call-interactively #'devtools-sql-run-statement)
    (should (equal (nth 2 (car calls)) "select * from orders where id = 1;"))
    (should (equal (devtools-param-highlight-test--lines) '("--@ ids = 1")))))

;;; Request files

(defmacro devtools-param-highlight-test--in-request-file (text &rest body)
  "Run BODY in a request file of local/api holding TEXT.
Nothing is sent: the requests, their calls made, are recorded in `sent'."
  (declare (indent 1))
  `(devtools-http-test--with-profiles '((:name "api" :base-url "http://api.test"))
     (devtools-http-test--with-file ,text
       (let ((sent nil))
         (cl-letf (((symbol-function 'devtools-server) #'ignore)
                   ((symbol-function 'devtools-http--send)
                    (lambda (_api _profile request &rest _) (push request sent))))
           ,@body)))))

(defun devtools-param-highlight-test--send (text)
  "Send the request, or bind the line, on the line holding TEXT."
  (devtools-param-highlight-test--goto text)
  (devtools-http-send))

(defconst devtools-param-highlight-test--requests
  "@id = 42
#@ name = acme
@unused = 1

## Get
GET /orders/{{id}}
#!

## Its own id
@id = 1
#@ id = 2
#@ other = x
GET /orders/{{id}}
#!

## Through a call, a header and the body
#@ prefix = ord-
POST /orders/{{(concat {{prefix}} \"7\")}}
X-Customer: {{name}}

{\"id\": {{id}}}
#!

## Read by a function
GET /orders/{{(read-parameter \"name\")}}
#!

@unset id
")

(ert-deftest devtools-param-highlight-test-http-bound-line ()
  (devtools-param-highlight-test--in-request-file devtools-param-highlight-test--requests
    (devtools-param-highlight-test--send "@id = 42")
    (devtools-param-highlight-test--send "#@ name")
    (devtools-param-highlight-test--send "@unused")
    (should-not sent)
    (devtools-param-highlight-test--send "GET /orders/{{id}}")
    (should (equal (plist-get (car sent) :url) "http://api.test/orders/42"))
    (should (equal (devtools-param-highlight-test--lines) '("@id = 42")))
    ;; Lines inserted above it move it along.
    (goto-char (point-min))
    (insert "# Parameters\n\n")
    (devtools-param-highlight-test--send "GET /orders/{{id}}")
    (should (equal (devtools-param-highlight-test--lines) '("@id = 42")))))

(ert-deftest devtools-param-highlight-test-http-block-line ()
  (devtools-param-highlight-test--in-request-file devtools-param-highlight-test--requests
    (devtools-param-highlight-test--send "@id = 42")
    (devtools-param-highlight-test--send "@id = 1")
    (should (equal (plist-get (car sent) :url) "http://api.test/orders/2"))
    (should (equal (devtools-param-highlight-test--lines) '("#@ id = 2")))))

(ert-deftest devtools-param-highlight-test-http-calls-headers-body ()
  (devtools-param-highlight-test--in-request-file devtools-param-highlight-test--requests
    (devtools-param-highlight-test--send "@id = 42")
    (devtools-param-highlight-test--send "#@ name")
    (devtools-param-highlight-test--send "POST")
    (should (equal (plist-get (car sent) :url) "http://api.test/orders/ord-7"))
    (should (equal (devtools-param-highlight-test--lines) '("@id = 42" "#@ name = acme" "#@ prefix = ord-")))
    ;; Read by a function with `devtools-http-parameter'.
    (let ((devtools-http-functions
           (cons (cons 'read-parameter (lambda (name) (devtools-http-parameter name)))
                 devtools-http-functions)))
      (devtools-param-highlight-test--send "read-parameter")
      (should (equal (plist-get (car sent) :url) "http://api.test/orders/acme"))
      (should (equal (devtools-param-highlight-test--lines) '("#@ name = acme"))))))

(ert-deftest devtools-param-highlight-test-http-edited-or-deleted-line ()
  (devtools-param-highlight-test--in-request-file devtools-param-highlight-test--requests
    (devtools-param-highlight-test--send "@id = 42")
    (devtools-param-highlight-test--send "#@ name")
    (devtools-param-highlight-test--goto "@id = 42")
    (search-forward "42")
    (replace-match "43")
    (devtools-param-highlight-test--send "POST")
    (should (equal (plist-get (car sent) :body) "{\"id\": 42}"))
    (should (equal (devtools-param-highlight-test--lines) '("#@ name = acme" "#@ prefix = ord-")))
    (devtools-param-highlight-test--goto "#@ name")
    (delete-region (point) (line-beginning-position 2))
    (devtools-param-highlight-test--send "POST")
    (should (equal (devtools-param-highlight-test--lines) '("#@ prefix = ord-")))))

(ert-deftest devtools-param-highlight-test-http-unbinding-forgets-lines ()
  (devtools-param-highlight-test--in-request-file devtools-param-highlight-test--requests
    (devtools-param-highlight-test--send "@id = 42")
    (devtools-param-highlight-test--send "#@ name")
    (devtools-param-highlight-test--send "@unset id")
    (should (equal (mapcar #'car devtools-http--parameters-bound-lines) '("name")))
    (push '("id" . "42") devtools-http-parameters-bound)
    (devtools-param-highlight-test--send "POST")
    (should (equal (devtools-param-highlight-test--lines) '("#@ name = acme" "#@ prefix = ord-")))
    (devtools-http-parameters-clear)
    (should-not devtools-http--parameters-bound-lines)
    (setq devtools-http-parameters-bound '(("name" . "acme") ("id" . "42")))
    (devtools-param-highlight-test--send "POST")
    (should (equal (devtools-param-highlight-test--lines) '("#@ prefix = ord-")))))

;;; devtools-param-highlight-test.el ends here
