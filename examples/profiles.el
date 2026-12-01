;;; profiles.el --- Example devtools profiles  -*- lexical-binding: t; -*-

;; Every environment points at two servers on this machine, so that
;; each feature can be tried with nothing else:
;;
;; - the demo database, scripts/demo-db.sh start (localhost:54329);
;; - an httpbin (https://github.com/postmanlabs/httpbin) listening on
;;   127.0.0.1:8088: it echoes requests back and answers with any status
;;   asked for (/status/401, /delay/3, /basic-auth/user/pass...).
;;
;; Passwords, tokens and client secrets go in ~/.authinfo.gpg (or
;; ~/.authinfo):
;;
;;   machine localhost port 54329 login dev password devpass
;;   machine 127.0.0.1 port 8088 login token password any-token
;;   machine 127.0.0.1 port 8088 login user password pass
;;   machine 127.0.0.1 login stg password STG-SECRET
;;   machine 127.0.0.1 login prd password PRD-SECRET
;;
;; The first is the demo database's; the next two, prod's httpbin
;; (:auth bearer with the token login, #@@ auth = basic and #@@
;; auth-login = user for /basic-auth/user/pass); the last two, the client
;; secrets the token function of functions.el, next to this file, sends
;; for staging and prod, httpbin's /post standing for a token endpoint.
;;
;; The sops environment takes its secrets from a file encrypted with
;; sops instead: secrets.yaml, next to this file, holds them all.
;; Encrypt a copy and set `devtools-sops-file' to it, see "Secrets in
;; sops files" in docs/sops.md.

;; Functions called by {{(...)}} in request files: my-token.
(setq devtools-http-functions-file
      (expand-file-name "functions.el"
                        (file-name-directory (or load-file-name buffer-file-name))))

(setq devtools-profiles
      '((local
         :postgres ((:name "app" :host "localhost" :port 54329
                     :user "dev" :database "app")
                    (:name "admin" :host "localhost" :port 54329
                     :user "dev" :database "postgres"))
         :http ((:name "httpbin" :base-url "http://127.0.0.1:8088"
                 :headers (("Accept" . "application/json")))))
        (staging
         :color "orange"                ; its name, and the bar, in orange
         :request-timeout "30s"         ; every HTTP request of the environment
         :postgres ((:name "app" :host "localhost" :port 54329
                     :user "dev" :database "app"))
         :http ((:name "httpbin" :base-url "http://127.0.0.1:8088"
                 ;; Read by request functions, see `devtools-http-value'.
                 :values (:token-url "http://127.0.0.1:8088/post" :client-id "stg"))))
        (prod
         :production t                  ; read-only connections, in red
         :statement-timeout "30s"       ; every query of the environment
         :postgres ((:name "app" :host "localhost" :port 54329
                     :user "dev" :database "app")
                    ;; Writable: a query that may write asks first.
                    (:name "writer" :host "localhost" :port 54329
                     :user "dev" :database "app" :read-only nil
                     :statement-timeout "none")) ; no limit on this one
         :http ((:name "httpbin" :base-url "http://127.0.0.1:8088"
                 :auth bearer :auth-login "token"
                 :request-timeout "10s"
                 :values (:token-url "http://127.0.0.1:8088/post" :client-id "prd"))))
        (sandbox
         ;; A face instead of a colour, for its name and bar.
         :face (:foreground "white" :background "purple" :weight bold)
         :postgres ((:name "app" :host "localhost" :port 54329
                     :user "dev" :database "app"))
         :http ((:name "httpbin" :base-url "http://127.0.0.1:8088")))
        (sops
         ;; Every secret from `devtools-sops-file', by its path in it.
         :color "teal"
         :postgres ((:name "app" :host "localhost" :port 54329
                     :user "dev" :database "app"
                     :password (sops "local.db")))
         :http ((:name "httpbin" :base-url "http://127.0.0.1:8088"
                 :headers (("Accept" . "application/json"))
                 :auth bearer :auth-secret (sops "prod.httpbin.token"))
                ;; For /basic-auth/user/pass: login user, its password from sops.
                (:name "httpbin-basic" :base-url "http://127.0.0.1:8088"
                 :auth basic :auth-login "user"
                 :auth-secret (sops "prod.httpbin.password"))))))
