;;; functions.el --- Example functions for request files  -*- lexical-binding: t; -*-

;; Loaded by devtools when a request calls a function, the example
;; profiles pointing `devtools-http-functions-file' here.  One function
;; for every environment: what differs per environment comes from the
;; API's :values, and the client secret from authinfo.
;;
;;   ## Who am I
;;   GET /bearer
;;   Authorization: Bearer {{(my-token)}}
;;   #!

(defun my-token ()
  "An OAuth2 client-credentials token for the request's environment.
It is fetched from the API's :token-url with its :client-id and the
client secret authinfo has for that host and login, and kept until it
expires or a response drops it (#@@ invalidate-on).  With the example
profiles, httpbin's /post stands for the token endpoint: the \"token\"
is CLIENT-ID:SECRET, as /post echoed them."
  (devtools-http-cached 'my-token :ttl 3300
    (let* ((url (or (devtools-http-value :token-url)
                    (user-error "No :token-url in this API's :values")))
           (client (or (devtools-http-value :client-id)
                       (user-error "No :client-id in this API's :values")))
           (reply (devtools-http-fetch
                   :method "POST" :url url
                   :form `(("grant_type" . "client_credentials")
                           ("client_id" . ,client)
                           ("client_secret" . ,(devtools-http-authinfo
                                                (url-host (url-generic-parse-url url)) client)))))
           (json (plist-get reply :json)))
      (or (and json (gethash "access_token" json))
          ;; httpbin's /post: the form it was sent.
          (let ((form (gethash "form" json)))
            (format "%s:%s" (gethash "client_id" form) (gethash "client_secret" form)))))))

;;; functions.el ends here
