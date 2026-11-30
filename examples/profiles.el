;;; profiles.el --- Example devtools profiles  -*- lexical-binding: t; -*-

;; "local" points at the demo database (scripts/demo-db.sh).  Its
;; password goes in ~/.authinfo.gpg (or ~/.authinfo):
;;
;;   machine localhost port 54329 login dev password devpass
;;
;; Its "httpbin" API needs no server of your own: httpbin.org echoes
;; requests back.  APIs with :auth bearer take their token from there
;; too, by the host the request goes to:
;;
;;   machine api.staging.internal login token password <token>

(setq devtools-profiles
      '((local
         :postgres ((:name "app" :host "localhost" :port 54329
                     :user "dev" :database "app")
                    (:name "admin" :host "localhost" :port 54329
                     :user "dev" :database "postgres"))
         :http ((:name "api" :base-url "http://localhost:8080")
                (:name "httpbin" :base-url "https://httpbin.org"
                 :headers (("Accept" . "application/json")))))
        (staging
         :color "orange"                ; its name, and the query bar, in orange
         :request-timeout "30s"         ; every HTTP request of the environment
         :postgres ((:name "app" :host "pg.staging.internal"
                     :user "app" :database "app"))
         :http ((:name "api" :base-url "https://api.staging.internal/v1"
                 :headers (("Accept" . "application/json"))
                 :auth bearer)))
        (prod
         :production t
         :postgres ((:name "app" :host "pg.prod.internal"
                     :user "app_ro" :database "app"))
         :http ((:name "api" :base-url "https://api.prod.internal/v1"
                 :headers (("Accept" . "application/json"))
                 :auth bearer
                 :request-timeout "10s")))))
