;;; devtools-table-quit-test.el --- q in table buffers  -*- lexical-binding: t; -*-

;; Following a foreign key replaces the table in its window; q goes back
;; to the table before, and quitting the first table closes the window
;; it opened in.

;;; Code:

(require 'ert)
(require 'devtools)

(defmacro devtools-table-quit-test--with-fake-server (&rest body)
  "Run BODY with schema/table answered at once, with no columns or keys."
  (declare (indent 0))
  `(cl-letf (((symbol-function 'devtools-server) #'ignore)
             ((symbol-function 'devtools-sql--refresh-connection) #'ignore)
             ((symbol-function 'devtools-sql-server-request)
              (lambda (_conn _profile _method params callback)
                (funcall callback
                         (list :schema "public" :name (plist-get params :name) :kind "table"
                               :comment nil :definition nil :columns [] :primaryKey nil
                               :indexes [] :foreignKeys [] :referencedBy [])
                         nil))))
     ,@body))

(ert-deftest devtools-table-quit-test-back-then-close ()
  (devtools-test--with-profiles
    (devtools-table-quit-test--with-fake-server
      (let ((query (get-buffer-create "*devtools-table-quit query*"))
            (conn (devtools-test--conn 'local "app")))
        (unwind-protect
            (save-window-excursion
              (delete-other-windows)
              (switch-to-buffer query)
              ;; Describing from the query buffer opens a window of its own.
              (let ((display-buffer-overriding-action '(display-buffer-pop-up-window)))
                (devtools-sql-describe-table conn 'local "public" "orders"))
              (let ((orders (current-buffer))
                    (table-window (selected-window)))
                (should (= (length (window-list)) 2))
                (should (eq (key-binding "q") #'devtools-sql-table-quit))
                ;; RET on a foreign key: customers replaces orders there.
                (devtools-sql-describe-table conn 'local "public" "customers")
                (should (eq (selected-window) table-window))
                (should-not (eq (current-buffer) orders))
                ;; q: back to orders, in the same window.
                (devtools-sql-table-quit)
                (should (eq (window-buffer table-window) orders))
                (should (= (length (window-list)) 2))
                ;; q again: the window goes, the query buffer stays alone.
                (devtools-sql-table-quit)
                (should (= (length (window-list)) 1))
                (should (eq (window-buffer (selected-window)) query))))
          (kill-buffer query)
          (dolist (name '("*SQL Table: local/app/orders*" "*SQL Table: local/app/customers*"))
            (when (get-buffer name) (kill-buffer name))))))))

(ert-deftest devtools-table-quit-test-same-table ()
  ;; A foreign key to the table itself: nothing to go back to, q quits.
  (devtools-test--with-profiles
    (devtools-table-quit-test--with-fake-server
      (let ((conn (devtools-test--conn 'local "app")))
        (unwind-protect
            (save-window-excursion
              (delete-other-windows)
              (let ((display-buffer-overriding-action '(display-buffer-pop-up-window)))
                (devtools-sql-describe-table conn 'local "public" "orders"))
              (devtools-sql-describe-table conn 'local "public" "orders")
              (should-not devtools-sql-table--return)
              (devtools-sql-table-quit)
              (should (= (length (window-list)) 1)))
          (when (get-buffer "*SQL Table: local/app/orders*")
            (kill-buffer "*SQL Table: local/app/orders*")))))))

;;; devtools-table-quit-test.el ends here
