;;; devtools-open-race-test.el --- Opening a connection once  -*- lexical-binding: t; -*-

;; Two callers opening the same connection at once must share one
;; connection/open: a second one would replace the pool on the server,
;; closing a session opened in between.

;;; Code:

(require 'ert)
(require 'devtools)

(defmacro devtools-open-race-test--with-fake-server (&rest body)
  "Run BODY with requests captured in `sent' instead of reaching a server.
Each element of `sent' is (METHOD PARAMS CALLBACK), newest first."
  (declare (indent 0))
  `(let ((devtools-server--opened (make-hash-table :test #'equal))
         (devtools-server--opening (make-hash-table :test #'equal))
         (sent nil))
     (cl-letf (((symbol-function 'devtools-server) #'ignore)
               ((symbol-function 'devtools-server-request)
                (lambda (method params callback) (push (list method params callback) sent))))
       ,@body)))

(ert-deftest devtools-open-race-test-one-open-at-a-time ()
  (devtools-open-race-test--with-fake-server
    (let (calls)
      (devtools-server-ensure-open "local/app" '(:port 1) (lambda (error) (push (list 'a error) calls)))
      (devtools-server-ensure-open "local/app" '(:port 1) (lambda (error) (push (list 'b error) calls)))
      ;; One request, both waiting for it.
      (should (= (length sent) 1))
      (should (equal (car (car sent)) "connection/open"))
      (should-not calls)
      (funcall (nth 2 (car sent)) '(:ok t) nil)
      (should (equal (reverse calls) '((a nil) (b nil))))
      (should (equal (gethash "local/app" devtools-server--opened) '(:port 1)))
      ;; Open now: used as it is.
      (devtools-server-ensure-open "local/app" '(:port 1) (lambda (error) (push (list 'c error) calls)))
      (should (= (length sent) 1))
      (should (equal (car calls) '(c nil))))))

(ert-deftest devtools-open-race-test-failed-open ()
  (devtools-open-race-test--with-fake-server
    (let (calls)
      (devtools-server-ensure-open "local/app" nil (lambda (error) (push error calls)))
      (devtools-server-ensure-open "local/app" nil (lambda (error) (push error calls)))
      (funcall (nth 2 (car sent)) nil '(:code -32001 :message "no"))
      ;; Both told, nothing recorded, so the next caller tries again.
      (should (equal calls '((:code -32001 :message "no") (:code -32001 :message "no"))))
      (should-not (gethash "local/app" devtools-server--opened))
      (devtools-server-ensure-open "local/app" nil #'ignore)
      (should (= (length sent) 2)))))

(ert-deftest devtools-open-race-test-other-connections-apart ()
  (devtools-open-race-test--with-fake-server
    (devtools-server-ensure-open "local/app" nil #'ignore)
    (devtools-server-ensure-open "prod/app" nil #'ignore)
    (should (= (length sent) 2))))

(ert-deftest devtools-open-race-test-server-stopped-meanwhile ()
  (devtools-open-race-test--with-fake-server
    (let (calls)
      (devtools-server-ensure-open "local/app" nil (lambda (error) (push error calls)))
      ;; The server stops before replying: the caller hears of it once.
      (devtools-server--abandon-opening)
      (should (equal (plist-get (car calls) :message)
                     "devtools-server stopped before the connection opened"))
      (should-not (gethash "local/app" devtools-server--opening))
      ;; A late reply changes nothing.
      (funcall (nth 2 (car sent)) '(:ok t) nil)
      (should (= (length calls) 1))
      (should-not (gethash "local/app" devtools-server--opened)))))

(ert-deftest devtools-open-race-test-postgres ()
  (skip-unless (devtools-test--server-p))
  ;; As when a query file's schema load and its first run both open the
  ;; connection: the second caller asks before the first reply is read.
  (devtools-test--with-profiles
    (devtools-server-stop)
    (let* ((conn (devtools-test--conn 'local "app"))
           (id (devtools-sql--server-id conn 'local))
           (params (devtools-sql--server-params conn 'local))
           (opens 0)
           replies)
      (cl-letf* ((request (symbol-function 'devtools-server-request))
                 ((symbol-function 'devtools-server-request)
                  (lambda (method params callback)
                    (when (equal method "connection/open")
                      (setq opens (1+ opens)))
                    (funcall request method params callback))))
        (devtools-server-ensure-open id params (lambda (error) (push (list 'first error) replies)))
        (devtools-server-ensure-open id params (lambda (error) (push (list 'second error) replies)))
        (let ((deadline (+ (float-time) 10)))
          (while (and (< (length replies) 2) (< (float-time) deadline))
            (accept-process-output nil 0.05))))
      (should (= opens 1))
      (should (equal (reverse replies) '((first nil) (second nil))))
      ;; A session opened now stays: no second open closes it.
      (let* ((session (plist-get (car (devtools-test--server-call
                                       "session/open" (list :connection id)))
                                 :session))
             (reply (devtools-test--server-call
                     "query/execute" (list :connection id :session session
                                           :sql "select 'kept'" :maxRows 10))))
        (should session)
        (should-not (cdr reply))
        (devtools-test--server-call "session/close" (list :session session))))))

;;; devtools-open-race-test.el ends here
