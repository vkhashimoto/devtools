;;; devtools-sql-transaction-test.el --- Tests for beginning transactions  -*- lexical-binding: t; -*-

;; Run with run-tests.sh, which loads test/devtools-test.el first for its
;; helpers.  With DEVTOOLS_PG_PORT set (demo database running), the
;; integration tests begin transactions on Postgres.

;;; Code:

(require 'ert)
(require 'devtools)

(defmacro devtools-sql-transaction-test--with-stub (profile name &rest body)
  "Run BODY in the query file of PROFILE/NAME, with the server stubbed.
Every run gets the reply of a session whose transaction state is then
`tx-after', \"transaction\" unless BODY sets it.  `sent' is the SQL
that reached the server, `targets' where each went (`session' or
`pool'), `prompts' the questions asked (answered yes), `entries' the
runs recorded, `messages' what was shown, newest first."
  (declare (indent 2))
  `(devtools-test--with-profiles
     (let* ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
            (devtools-sql-confirm-production-writes t)
            (devtools-sql-query-files-use-session t)
            (tx-after "transaction")
            (sent nil) (targets nil) (prompts nil) (entries nil) (messages nil)
            (devtools-sql-run-functions (list (lambda (entry) (push entry entries))))
            (query-buf (save-window-excursion
                         (devtools-sql-query (devtools-test--conn ,profile ,name) nil nil ,profile))))
       (cl-letf (((symbol-function 'y-or-n-p)
                  (lambda (prompt) (push prompt prompts) t))
                 ((symbol-function 'message)
                  (lambda (format &rest args)
                    (when format (push (apply #'format-message format args) messages))))
                 ((symbol-function 'devtools-server) #'ignore)
                 ((symbol-function 'devtools-sql-server-run)
                  (lambda (_conn _profile _method params callback &optional session-buffer)
                    (push (plist-get params :sql) sent)
                    (push (if session-buffer 'session 'pool) targets)
                    (let ((response (list :results (vector (list :command "BEGIN"))
                                          :txStatus (and session-buffer tx-after))))
                      (when session-buffer
                        (devtools-sql--note-session-run session-buffer "s1" response nil))
                      (funcall callback response nil)))))
         (unwind-protect
             (with-current-buffer query-buf ,@body)
           (with-current-buffer query-buf
             (set-buffer-modified-p nil)
             (remove-hook 'kill-buffer-query-functions #'devtools-sql--confirm-kill t))
           (kill-buffer query-buf)
           (delete-directory devtools-sql-query-directory t))))))

(ert-deftest devtools-sql-transaction-test-key ()
  (with-temp-buffer
    (devtools-sql-query-mode 1)
    (should (eq (key-binding (kbd "C-c C-b")) #'devtools-sql-begin))))

(ert-deftest devtools-sql-transaction-test-begin-sends-begin ()
  ;; prod/writer is a writable production connection: BEGIN does not ask.
  (devtools-sql-transaction-test--with-stub 'prod "writer"
    (devtools-sql-begin)
    (should (equal sent '("BEGIN")))
    (should-not prompts)
    (should (equal devtools-sql--tx-status "transaction"))
    (should-not devtools-sql--session-busy)
    (should (equal messages '("Transaction started on prod/writer; COMMIT or ROLLBACK to end it")))
    ;; Recorded as a run on the session; the result buffer is left alone.
    (should (length= entries 1))
    (should (equal (plist-get (car entries) :sql) "BEGIN"))
    (should (eq (plist-get (car entries) :target) 'session))
    (should (equal (plist-get (car entries) :commands) '("BEGIN")))
    (should-not (get-buffer "*SQL Result: prod/writer*"))))

(ert-deftest devtools-sql-transaction-test-begin-refuses ()
  (devtools-sql-transaction-test--with-stub 'local "app"
    ;; Already in a transaction, or a failed one: nothing is sent.
    (devtools-sql--set-tx-status "transaction")
    (should (string-match-p "Already in a transaction on local/app; COMMIT or ROLLBACK"
                            (cadr (should-error (devtools-sql-begin) :type 'user-error))))
    (devtools-sql--set-tx-status "failed")
    (should (string-match-p "failed; ROLLBACK to end it"
                            (cadr (should-error (devtools-sql-begin) :type 'user-error))))
    ;; On the pool, a transaction ends with its run.
    (devtools-sql--set-tx-status nil)
    (let ((devtools-sql-query-files-use-session nil))
      (should (string-match-p "devtools-sql-query-files-use-session"
                              (cadr (should-error (devtools-sql-begin) :type 'user-error)))))
    ;; The session runs a query.
    (setq devtools-sql--session-busy t)
    (should-error (devtools-sql-begin) :type 'user-error)
    (setq devtools-sql--session-busy nil)
    (should-not sent)
    (should-not entries))
  (with-temp-buffer
    (should-error (devtools-sql-begin) :type 'user-error)))

(ert-deftest devtools-sql-transaction-test-lighter ()
  (with-temp-buffer
    (devtools-sql-query-mode 1)
    ;; (`format-mode-line' gives "" for :eval in batch.)
    (should (equal (cadr (assq 'devtools-sql-query-mode minor-mode-alist))
                   '(:eval (devtools-sql--lighter))))
    (should (equal (devtools-sql--lighter) " DevSQL"))
    (setq devtools-sql--tx-status "idle")
    (should (equal (devtools-sql--lighter) " DevSQL"))
    (setq devtools-sql--tx-status "transaction")
    (should (equal (substring-no-properties (devtools-sql--lighter)) " DevSQL[TX]"))
    (should (eq (get-text-property 1 'face (devtools-sql--lighter)) 'warning))
    (setq devtools-sql--tx-status "failed")
    (should (equal (substring-no-properties (devtools-sql--lighter)) " DevSQL[TX!]"))
    (should (eq (get-text-property 1 'face (devtools-sql--lighter)) 'error))))

(ert-deftest devtools-sql-transaction-test-set-tx-status-runs-hook ()
  (with-temp-buffer
    (let* ((changes nil)
           (devtools-sql-transaction-changed-hook
            (list (lambda () (push devtools-sql--tx-status changes)))))
      (devtools-sql--set-tx-status "idle")
      (devtools-sql--set-tx-status "transaction")
      ;; Unchanged: not run again.
      (devtools-sql--set-tx-status "transaction")
      (devtools-sql--set-tx-status nil)
      (should (equal (reverse changes) '("idle" "transaction" nil))))))

(ert-deftest devtools-sql-transaction-test-bar ()
  (devtools-test--with-block-buffer 'prod
    (goto-char (point-min))
    (devtools-block-update)
    (should (equal (cadr (devtools-test--block-lines))
                   (list '(margin left-margin) (propertize "▎" 'face 'devtools-block-production))))
    ;; Redrawn as soon as the state changes, thicker, whatever the environment.
    (devtools-sql--set-tx-status "transaction")
    (should (equal (devtools-test--block-lines)
                   (list '(1) (list '(margin left-margin)
                                    (propertize "▌" 'face 'devtools-block-transaction)))))
    (devtools-sql--set-tx-status "failed")
    (should (equal (cadr (devtools-test--block-lines))
                   (list '(margin left-margin)
                         (propertize "▌" 'face 'devtools-block-transaction-failed))))
    (cl-letf (((symbol-function 'display-graphic-p) #'always))
      (let ((devtools-block-indicator 'fringe))
        (devtools-block--setup)
        (should (equal (cadr (devtools-test--block-lines))
                       '(left-fringe devtools-block-transaction devtools-block-transaction-failed)))
        (devtools-sql--set-tx-status "transaction")
        (should (equal (cadr (devtools-test--block-lines))
                       '(left-fringe devtools-block-transaction devtools-block-transaction)))
        (devtools-sql--set-tx-status "idle")
        (should (equal (cadr (devtools-test--block-lines))
                       '(left-fringe devtools-block devtools-block-production)))))))

(ert-deftest devtools-sql-transaction-test-bar-off ()
  ;; No bar: a change of state draws none.
  (devtools-test--with-block-buffer 'local
    (let ((devtools-block-indicator nil))
      (devtools-block--setup)
      (devtools-sql--set-tx-status "transaction")
      (should-not (car (devtools-test--block-lines))))))

(ert-deftest devtools-sql-transaction-test-kill-asks ()
  (devtools-test--with-profiles
    (cl-letf (((symbol-function 'devtools-server-running-p) #'always)
              ((symbol-function 'devtools-server-request) #'ignore))
      (let ((buffer (generate-new-buffer "app.sql")))
        (unwind-protect
            (with-current-buffer buffer
              (devtools-sql--mark-buffer (devtools-test--conn 'local "app") 'local)
              (add-hook 'kill-buffer-query-functions #'devtools-sql--confirm-kill nil t)
              (add-hook 'kill-buffer-hook #'devtools-sql--close-session nil t)
              (setq devtools-sql--session (cons (devtools-server-generation) "s1"))
              ;; Idle or failed: nothing to lose.
              (dolist (status '("idle" "failed"))
                (setq devtools-sql--tx-status status)
                (should-not (devtools-test--answering nil
                              (should (devtools-sql--confirm-kill)))))
              ;; Open: asked, and no keeps the buffer.
              (setq devtools-sql--tx-status "transaction")
              (let ((prompts (devtools-test--answering nil
                               (should-not (kill-buffer buffer)))))
                (should (equal prompts
                               '("Kill app.sql and roll back its open transaction on local/app? "))))
              (should (buffer-live-p buffer))
              ;; A session of a server that stopped is gone already.
              (setq devtools-sql--session (cons (1- (devtools-server-generation)) "s1"))
              (should-not (devtools-test--answering nil
                            (should (devtools-sql--confirm-kill))))
              (setq devtools-sql--session (cons (devtools-server-generation) "s1"))
              (should (length= (devtools-test--answering t (should (kill-buffer buffer))) 1))
              (should-not (buffer-live-p buffer)))
          (when (buffer-live-p buffer)
            (with-current-buffer buffer
              (remove-hook 'kill-buffer-query-functions #'devtools-sql--confirm-kill t))
            (kill-buffer buffer)))))))

(ert-deftest devtools-sql-transaction-test-quit-asks ()
  (devtools-test--with-profiles
    (cl-letf (((symbol-function 'devtools-server-running-p) #'always))
      (let ((app (generate-new-buffer "app.sql"))
            (report (generate-new-buffer "report.sql")))
        (unwind-protect
            (progn
              (with-current-buffer app
                (devtools-sql--mark-buffer (devtools-test--conn 'local "app") 'local)
                (setq devtools-sql--session (cons (devtools-server-generation) "s1")
                      devtools-sql--tx-status "transaction"))
              (with-current-buffer report
                (devtools-sql--mark-buffer (devtools-test--conn 'local "app") 'local)
                (setq devtools-sql-query-name "report"
                      devtools-sql--session (cons (devtools-server-generation) "s2")
                      devtools-sql--tx-status "idle"))
              (should (memq #'devtools-sql--confirm-quit kill-emacs-query-functions))
              ;; One open: asked, naming it; no keeps Emacs.
              (should (equal (devtools-test--answering nil
                               (should-not (devtools-sql--confirm-quit)))
                             '("1 open transaction (local/app); quit and roll it back? ")))
              (should (length= (devtools-test--answering t (should (devtools-sql--confirm-quit))) 1))
              ;; Two: one question for both.
              (with-current-buffer report (setq devtools-sql--tx-status "transaction"))
              ;; In buffer order, whichever comes first.
              (should (member (car (devtools-test--answering nil (devtools-sql--confirm-quit)))
                              '("2 open transactions (local/app, local/app/report); quit and roll them back? "
                                "2 open transactions (local/app/report, local/app); quit and roll them back? ")))
              ;; Failed, or of a server that stopped: nothing to lose.
              (with-current-buffer app (setq devtools-sql--tx-status "failed"))
              (with-current-buffer report
                (setq devtools-sql--session (cons (1- (devtools-server-generation)) "s2")))
              (should-not (devtools-test--answering nil (should (devtools-sql--confirm-quit)))))
          (kill-buffer app)
          (kill-buffer report))))))

(ert-deftest devtools-sql-transaction-test-server-stopped ()
  (let ((stale (generate-new-buffer "stale.sql"))
        (live (generate-new-buffer "live.sql"))
        (changed nil))
    (unwind-protect
        (let ((devtools-sql-transaction-changed-hook
               (list (lambda () (push (buffer-name) changed)))))
          (with-current-buffer stale
            (setq devtools-sql--session (cons (1- (devtools-server-generation)) "s1")
                  devtools-sql--tx-status "transaction"))
          (with-current-buffer live
            (setq devtools-sql--session (cons (devtools-server-generation) "s2")
                  devtools-sql--tx-status "failed"))
          (cl-letf (((symbol-function 'devtools-server-running-p) #'always))
            (run-hooks 'devtools-server-stopped-hook))
          ;; Only the session of the server that stopped is forgotten.
          (should-not (buffer-local-value 'devtools-sql--tx-status stale))
          (should (equal (buffer-local-value 'devtools-sql--tx-status live) "failed"))
          (should (member "stale.sql" changed))
          (should-not (member "live.sql" changed)))
      (kill-buffer stale)
      (kill-buffer live))))

(ert-deftest devtools-sql-transaction-test-stopped-hook-once ()
  ;; `devtools-server-stop' and the sentinel both report the same server.
  (let* ((devtools-server--stopped-generation 2)
         (count 0)
         (devtools-server-stopped-hook (list (lambda () (cl-incf count)))))
    (devtools-server--note-stopped 3)
    (devtools-server--note-stopped 3)
    (devtools-server--note-stopped 2)
    (should (= count 1))
    (devtools-server--note-stopped 4)
    (should (= count 2))))

;;; Ending the transaction

(ert-deftest devtools-sql-transaction-test-statement-kinds ()
  (dolist (case '(("commit" . act) ("COMMIT;" . act) ("commit work" . act)
                  ("commit and chain" . act) ("end" . act) ("end transaction;" . act)
                  ("rollback" . act) ("Rollback;" . act) ("abort" . act)
                  ("rollback to savepoint a" . act) ("rollback to a" . act)
                  ("savepoint a" . act) ("release savepoint a" . act) ("release a" . act)
                  ("prepare transaction 'x'" . act)
                  ("begin" . begin) ("begin isolation level serializable" . begin)
                  ("start transaction read write" . begin)
                  ;; Two-phase commits run outside of a transaction.
                  ("commit prepared 'x'") ("rollback prepared 'x'")
                  ("prepare q as select 1") ("select 1") ("update t set a = 1")
                  ("-- commit\nselect 'commit'") ("do $$ begin end $$") ("")
                  ;; The first that acts on a transaction or begins one decides.
                  ("update t set a = 1;\ncommit;" . act)
                  ("begin;\nupdate t set a = 1;\ncommit;" . begin)
                  ("-- end it\n/* now */ rollback;\nbegin;" . act)))
    (should (eq (devtools-sql--transaction-statement (car case)) (cdr case)))))

(defun devtools-sql-transaction-test--run-at (text &optional prefix command)
  "Run COMMAND (`devtools-sql-run') at TEXT with the prefix argument PREFIX.
Wait for the session to be free again."
  (goto-char (point-min))
  (search-forward text)
  (let ((current-prefix-arg prefix))
    (save-window-excursion (call-interactively (or command #'devtools-sql-run))))
  (devtools-test--wait-for (lambda () (not devtools-sql--session-busy))))

(defun devtools-sql-transaction-test--kill-results ()
  "Kill the result buffers of local/app, temporary ones too."
  (dolist (buffer (buffer-list))
    (when (string-prefix-p "*SQL Result: local/app" (buffer-name buffer))
      (kill-buffer buffer))))

(ert-deftest devtools-sql-transaction-test-end-runs-on-session ()
  (devtools-sql-transaction-test--with-stub 'local "app"
    (unwind-protect
        (progn
          (insert "select 1;\n\ncommit;\n\nrollback to savepoint a;\n\n"
                  "begin; update t set a = 1; commit;\n")
          ;; Idle: C-u runs it on the pool, as asked.
          (devtools-sql--set-tx-status "idle")
          (setq tx-after "idle")
          (devtools-sql-transaction-test--run-at "commit" '(4))
          (should (equal targets '(pool)))
          ;; In a transaction, or a failed one: on the session holding
          ;; it, which C-u, C-u C-u and the pool setting do not change.
          (dolist (status '("transaction" "failed"))
            (dolist (prefix '((4) (16)))
              (devtools-sql--set-tx-status status)
              (setq targets nil messages nil)
              (devtools-sql-transaction-test--run-at "commit" prefix)
              (should (equal targets '(session)))
              (should (equal devtools-sql--tx-status "idle"))
              (should (eq (plist-get (car entries) :target) 'session))
              (when (equal prefix '(4))
                (should (member "devtools: run on the session of app.sql, which holds the transaction"
                                messages)))))
          (devtools-sql--set-tx-status "transaction")
          (setq targets nil)
          (let ((devtools-sql-query-files-use-session nil))
            (devtools-sql-transaction-test--run-at "commit"))
          (should (equal targets '(session)))
          ;; ROLLBACK TO a savepoint goes there too, the transaction open.
          (devtools-sql--set-tx-status "transaction")
          (setq tx-after "transaction" targets nil)
          (devtools-sql-transaction-test--run-at "savepoint a" '(4))
          (should (equal targets '(session)))
          (should (equal devtools-sql--tx-status "transaction"))
          ;; Other queries, and a transaction of its own, go to the pool.
          (setq targets nil)
          (devtools-sql-transaction-test--run-at "select 1" '(4))
          (devtools-sql-transaction-test--run-at "begin;" '(4))
          (should (equal targets '(pool pool)))
          ;; Rerun (g) where it ran: the session.
          (setq tx-after "idle" targets nil)
          (devtools-sql-transaction-test--run-at "commit" '(4))
          (devtools-sql--set-tx-status "transaction")
          (with-current-buffer "*SQL Result: local/app*"
            (let ((devtools-sql-result-allow-rerun 'all))
              (devtools-sql-result-rerun)))
          (should (equal targets '(session session))))
      (devtools-sql-transaction-test--kill-results))))

(ert-deftest devtools-sql-transaction-test-end-runs-on-session-of-several ()
  ;; A region of several queries: COMMIT goes to the session, the
  ;; others where C-u says.
  (devtools-sql-transaction-test--with-stub 'local "app"
    (unwind-protect
        (progn
          (insert "--# one\nselect 1;\n--!\n\ncommit;\n")
          (devtools-sql--set-tx-status "transaction")
          (setq tx-after "idle")
          (let ((current-prefix-arg '(4)))
            (set-mark (point-min))
            (goto-char (point-max))
            (activate-mark)
            (save-window-excursion (call-interactively #'devtools-sql-run)))
          (devtools-test--wait-for (lambda () (length= sent 2)))
          (should (equal (reverse sent) '("--# one\nselect 1;\n--!" "commit;")))
          (should (equal (reverse targets) '(pool session)))
          (should (equal devtools-sql--tx-status "idle")))
      (devtools-sql-transaction-test--kill-results))))

(ert-deftest devtools-sql-transaction-test-end-other-datasource ()
  ;; A query run on another datasource is on its pool: the file's
  ;; session is on its own.
  (devtools-sql-transaction-test--with-stub 'prod "writer"
    (unwind-protect
        (progn
          (insert "--# other\n--@@ datasource = app\ncommit;\n--!\n")
          (devtools-sql--set-tx-status "transaction")
          (devtools-sql-transaction-test--run-at "commit")
          (should (equal targets '(pool)))
          (should (equal devtools-sql--tx-status "transaction")))
      (dolist (buffer (buffer-list))
        (when (string-prefix-p "*SQL Result: prod/" (buffer-name buffer))
          (kill-buffer buffer))))))

(ert-deftest devtools-sql-transaction-test-results-follow-the-end ()
  ;; The result buffers of runs in the transaction stop saying so once
  ;; it ends; those of runs outside it are left as they are.
  (devtools-sql-transaction-test--with-stub 'local "app"
    (let ((other (generate-new-buffer "other.sql")))
      (unwind-protect
          (progn
            (insert "select 1;\n\nselect 2;\n\nselect 3;\n\nselect 4;\n")
              (devtools-sql--set-tx-status "idle")
            (setq tx-after "idle")
            ;; Before the transaction, and on the pool.
            (devtools-sql-transaction-test--run-at "select 1" '(16))
            (devtools-sql-transaction-test--run-at "select 2" '(4))
            ;; In it: the file's result buffer and a temporary one.
            (devtools-sql--set-tx-status "transaction")
            (setq tx-after "transaction")
            (devtools-sql-transaction-test--run-at "select 3" '(16))
            (devtools-sql-transaction-test--run-at "select 4")
            (let ((before (get-buffer "*SQL Result: local/app (temp 1)*"))
                  (pool (get-buffer "*SQL Result: local/app*"))
                  (temporary (get-buffer "*SQL Result: local/app (temp 2)*"))
                  (header (lambda (buffer)
                            (with-current-buffer buffer
                              (substring-no-properties (devtools-sql-result--header-line))))))
              (should (string-match-p "session · in transaction" (funcall header temporary)))
              (should (string-match-p "session · in transaction" (funcall header pool)))
              ;; Another file's result, in a transaction of its own session.
              (with-current-buffer before
                (setq devtools-sql-result--info
                      (plist-put (copy-sequence devtools-sql-result--info) :tx "idle")))
              (with-current-buffer (get-buffer-create "*SQL Result: local/app/other*")
                (setq devtools-sql-result--info
                      (list :source other :target 'session :tx "transaction")))
              ;; Failed, then ended.
              (devtools-sql--set-tx-status "failed")
              (should (string-match-p "session · transaction failed" (funcall header temporary)))
              (should (string-match-p "session · transaction failed" (funcall header pool)))
              (devtools-sql--set-tx-status "idle")
              (dolist (buffer (list before pool temporary))
                (should (string-match-p "session" (funcall header buffer)))
                (should-not (string-match-p "transaction" (funcall header buffer))))
              (should (equal (plist-get (buffer-local-value 'devtools-sql-result--info
                                                            (get-buffer "*SQL Result: local/app/other*"))
                                        :tx)
                             "transaction"))
              ;; A transaction begun later leaves them as they are.
              (devtools-sql--set-tx-status "transaction")
              (should-not (string-match-p "transaction" (funcall header pool)))))
        (kill-buffer other)
        (devtools-sql-transaction-test--kill-results)))))

;;; Against a running Postgres (DEVTOOLS_PG_PORT)

(defun devtools-sql-transaction-test--begin ()
  "Press C-c C-b in the current query file and wait for the reply.
Return the messages shown meanwhile."
  (let (messages)
    (cl-letf (((symbol-function 'message)
               (lambda (format &rest args)
                 (when format (push (apply #'format-message format args) messages)))))
      (call-interactively (key-binding (kbd "C-c C-b")))
      (devtools-test--wait-for (lambda () (not devtools-sql--session-busy))))
    (nreverse messages)))

(ert-deftest devtools-sql-transaction-test-postgres-begin ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-history
    (devtools-test--with-query-file
      (insert "select 1;\n")
      (goto-char (point-min))
      (devtools-block-update)
      (should (member "Transaction started on local/app; COMMIT or ROLLBACK to end it"
                      (devtools-sql-transaction-test--begin)))
      (should (equal devtools-sql--tx-status "transaction"))
      ;; Every indicator says so, without a command to redraw them.
      (should (string-match-p "in transaction" (devtools-sql--header-line)))
      (should (equal (substring-no-properties (devtools-sql--lighter)) " DevSQL[TX]"))
      (should (equal (devtools-test--block-lines)
                     (list '(1) (list '(margin left-margin)
                                      (propertize "▌" 'face 'devtools-block-transaction)))))
      (should-not (get-buffer "*SQL Result: local/app*"))
      (should (equal (plist-get (car devtools-sql-history--entries) :sql) "BEGIN"))
      (should (eq (plist-get (car devtools-sql-history--entries) :target) 'session))
      ;; Asking again sends nothing.
      (should-error (devtools-sql-begin) :type 'user-error)
      (should (length= devtools-sql-history--entries 1))
      ;; The next runs are in the transaction; an error fails it.
      (should (string-match-p "session · in transaction"
                              (devtools-test--result-header (devtools-test--run "select 1"))))
      (devtools-test--run "select nope")
      (should (equal devtools-sql--tx-status "failed"))
      (should (equal (substring-no-properties (devtools-sql--lighter)) " DevSQL[TX!]"))
      (should (equal (cadr (devtools-test--block-lines))
                     (list '(margin left-margin)
                           (propertize "▌" 'face 'devtools-block-transaction-failed))))
      (should (string-match-p "ROLLBACK" (cadr (should-error (devtools-sql-begin) :type 'user-error))))
      (devtools-test--run "rollback")
      (should (equal devtools-sql--tx-status "idle"))
      (should (equal (devtools-sql--lighter) " DevSQL"))
      (should (equal (cadr (devtools-test--block-lines))
                     (list '(margin left-margin) (propertize "▎" 'face 'devtools-block)))))))

(ert-deftest devtools-sql-transaction-test-postgres-read-only ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (devtools-test--change-local-app :read-only t)
    ;; A read-only connection gives a read-only transaction.
    (devtools-sql-transaction-test--begin)
    (should (equal devtools-sql--tx-status "transaction"))
    (should (string-match-p "read-only transaction"
                            (devtools-test--result-text
                             (devtools-test--run "create temp table devtools_tx (x int); insert into devtools_tx values (1)"))))
    (should (equal devtools-sql--tx-status "failed"))
    (devtools-test--run "rollback")
    (should (equal devtools-sql--tx-status "idle"))))

(ert-deftest devtools-sql-transaction-test-postgres-server-stop ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (insert "select 1;\n")
    (goto-char (point-min))
    (devtools-sql-transaction-test--begin)
    (should (equal devtools-sql--tx-status "transaction"))
    ;; The server took the transaction with it: the indicators go.
    (devtools-server-stop)
    (should-not devtools-sql--tx-status)
    (should-not (string-match-p "transaction" (devtools-sql--header-line)))
    (should (equal (devtools-sql--lighter) " DevSQL"))
    (should (equal (cadr (devtools-test--block-lines))
                   (list '(margin left-margin) (propertize "▎" 'face 'devtools-block))))
    (should-not (devtools-test--answering nil (should (devtools-sql--confirm-kill))))
    ;; A new session for the next one.
    (should (member "Transaction started on local/app; COMMIT or ROLLBACK to end it"
                    (devtools-sql-transaction-test--begin)))
    (should (equal devtools-sql--tx-status "transaction"))
    (devtools-test--run "rollback")))

(ert-deftest devtools-sql-transaction-test-postgres-kill-rolls-back ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-profiles
    (let* ((devtools-sql-query-directory (make-temp-file "devtools-sql" t))
           (query-buf (save-window-excursion (devtools-sql-query (devtools-test--conn 'local "app"))))
           session)
      (unwind-protect
          (progn
            (with-current-buffer query-buf
              (should (memq #'devtools-sql--confirm-kill kill-buffer-query-functions))
              (devtools-sql-transaction-test--begin)
              (should (equal devtools-sql--tx-status "transaction"))
              (setq session (cdr devtools-sql--session)))
            ;; No: the buffer and its transaction stay.
            (let ((prompts (devtools-test--answering nil (kill-buffer query-buf))))
              (should (equal prompts
                             '("Kill app.sql and roll back its open transaction on local/app? "))))
            (should (buffer-live-p query-buf))
            (should (equal (plist-get (car (devtools-test--server-call "session/state"
                                                                       (list :session session)))
                                      :transaction)
                           "transaction"))
            ;; Yes: the session is closed, its transaction rolled back.
            (devtools-test--answering t (kill-buffer query-buf))
            (should-not (buffer-live-p query-buf))
            (devtools-test--wait-for
             (lambda () (eql (plist-get (cdr (devtools-test--server-call "session/state"
                                                                         (list :session session)))
                                        :code)
                             -32003)))
            (should (eql (plist-get (cdr (devtools-test--server-call "session/state"
                                                                     (list :session session)))
                                    :code)
                         -32003)))
        (when (buffer-live-p query-buf)
          (with-current-buffer query-buf
            (set-buffer-modified-p nil)
            (remove-hook 'kill-buffer-query-functions #'devtools-sql--confirm-kill t))
          (kill-buffer query-buf))
        (when-let* ((result (get-buffer "*SQL Result: local/app*")))
          (kill-buffer result))
        (delete-directory devtools-sql-query-directory t)))))

(ert-deftest devtools-sql-transaction-test-postgres-end ()
  (skip-unless (devtools-test--server-p))
  (devtools-test--with-query-file
    (unwind-protect
        (let ((header (lambda (buffer)
                        (with-current-buffer buffer
                          (substring-no-properties (devtools-sql-result--header-line)))))
              (state (lambda ()
                       (plist-get (car (devtools-test--server-call
                                        "session/state" (list :session (cdr devtools-sql--session))))
                                  :transaction))))
          (insert "select 1;\n\ncommit;\n\nrollback;\n\nend;\n\nabort;\n\n"
                  "savepoint a;\n\nrollback to savepoint a;\n")
          (goto-char (point-min))
          ;; COMMIT, run with C-u (the pool), ends the transaction of the
          ;; session; the file's result buffer and a temporary one stop
          ;; saying it is open.
          (devtools-sql-transaction-test--begin)
          (devtools-sql-transaction-test--run-at "select 1" '(16))
          (devtools-sql-transaction-test--run-at "select 1")
          (let ((file (get-buffer "*SQL Result: local/app*"))
                (temporary (get-buffer "*SQL Result: local/app (temp 1)*")))
            (devtools-test--wait-for-result temporary)
            (devtools-test--wait-for-result file)
            (should (string-match-p "in transaction" (funcall header file)))
            (should (string-match-p "in transaction" (funcall header temporary)))
            (devtools-sql-transaction-test--run-at "commit" '(4))
            (devtools-test--wait-for-result file)
            (should (equal devtools-sql--tx-status "idle"))
            (should (equal (funcall state) "idle"))
            (should (string-match-p "COMMIT" (devtools-test--result-text file)))
            (should (string-match-p "session" (funcall header file)))
            (should-not (string-match-p "transaction" (funcall header file)))
            (should-not (string-match-p "transaction" (funcall header temporary))))
          ;; Into a temporary result buffer: the same session.
          (dolist (end '("rollback" "end" "abort"))
            (devtools-sql-transaction-test--begin)
            (should (equal devtools-sql--tx-status "transaction"))
            (devtools-sql-transaction-test--run-at (concat "\n" end ";") '(16))
            (should (equal devtools-sql--tx-status "idle"))
            (should (equal (funcall state) "idle"))
            (should (equal (devtools-sql--lighter) " DevSQL"))
            (should-not (string-match-p "transaction" (devtools-sql--header-line))))
          ;; ROLLBACK TO a savepoint leaves it open.
          (devtools-sql-transaction-test--begin)
          (devtools-sql-transaction-test--run-at "savepoint a;" '(4))
          (devtools-sql-transaction-test--run-at "rollback to savepoint a" '(4))
          (should (equal devtools-sql--tx-status "transaction"))
          (should (equal (funcall state) "transaction"))
          (devtools-test--run "rollback")
          (should (equal devtools-sql--tx-status "idle")))
      (devtools-sql-transaction-test--kill-results))))

;;; devtools-sql-transaction-test.el ends here
