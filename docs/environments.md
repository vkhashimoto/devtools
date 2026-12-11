# Environments and the menu

## Profiles

An environment (local, staging, prod…) is a profile in `devtools-profiles`: its
name and a plist holding its connections for every module.  Switching
environments points every devtools command at it.

```elisp
(setq devtools-profiles
      '((local
         :postgres ((:name "app" :host "localhost" :port 5432
                     :user "dev" :database "app"))
         :http ((:name "api" :base-url "http://localhost:8080")))
        (prod
         :production t
         :color "#d33682"
         :statement-timeout "30s"
         :postgres ((:name "app" :host "pg.prod.internal" :user "app_ro"
                     :database "app")))))
```

- `:postgres` lists connections, see [Postgres](postgres.md); `:http` lists
  APIs, see [HTTP](http.md).
- `devtools-default-profile` is the environment used until you pick one (by
  default, the first); `C-c d e` in the menu, or `M-x devtools-switch-profile`,
  switches, and the mode line shows the current one with `devtools-mode` on.
  `devtools-profile-changed-hook` runs after each switch.

**Colors.**  `:color` gives an environment's name its color wherever it shows
(mode line, menu, header lines, history, the query bar): bold, and as the
background in production.  `:face` takes a face or attributes instead, for full
control:

```elisp
(staging :color "orange" :postgres (...))
(prod    :production t :color "#d33682" :postgres (...))
(demo    :face (:foreground "white" :background "purple" :weight bold)
         :postgres (...))
```

Without either, the names use the faces `devtools-profile` and
`devtools-production`.  Where you pick an environment (`C-c d e`, `-e`,
`C-u C-c C-w`, the history's `E`), names are underlined in their `:color`, or in
the background of their `:face` (its foreground if it has none); the others stay
plain.

**Production.**  Only `:production` makes an environment production (read-only
sessions, writes confirmed on writable ones, the red `production` tag when
picking one); colors don't.

**Timeouts.**  `:statement-timeout` limits how long a query of the environment
may run, and the same key in a connection plist overrides it for that connection
(`0` or `"none"` there: no limit); a `--@@ timeout` line or `C-c C-t` overrides
both (see [Timeouts](postgres.md#timeouts)).  `:request-timeout` does the same
for HTTP requests (see [HTTP](http.md)).

```elisp
(prod :production t :statement-timeout "30s"
      :postgres ((:name "app" ...)
                 (:name "warehouse" :statement-timeout "10min" ...)))
```

## The menu

`devtools-menu` (bound to `C-c d` in [Setup](setup.md)) has the environment at
the top and a submenu per module.

| Key        | Action                                            |
|------------|---------------------------------------------------|
| `C-c d e`  | Switch environment (menu stays open)              |
| `C-c d -e` | Environment for the next command only             |
| `C-c d p`  | Postgres submenu, see [Postgres](postgres.md#keys) |
| `C-c d h`  | HTTP submenu, see [HTTP](http.md#keys)            |
| `C-c d H`  | History of queries and requests together (see [History](history.md)) |
| `C-c d L`  | Reload devtools; shown only when loaded from its git checkout, see [Development](development.md#reloading) |

In a query file, a psql REPL or a result buffer, Postgres' `p`, `q`, `n`, `f`
and `s` use that buffer's environment rather than the current one, and `p`,
`q` and `n` offer its datasource as the default (`RET` picks it).  Likewise in
a request file or a response buffer for HTTP's `q`, `n`, `f` and `s`, `q` and
`n` offering its API.

To use another environment for one command without switching, set `-e` in
the menu first, then pick the command in a submenu: `C-c d -e local RET p f`
finds files in `local` (`C-c d -e local RET h s`, requests) while the current
environment stays as it is.  The menu shows which environment applies
(`For this command (default local)`, or `For this command: local` once set), so
does the submenu's heading (`Postgres  environment: local   for this command (-e)`),
and `-e` is unset again the next time the menu opens.

A prefix argument typed before `C-c d` does not reach the command you pick; type
it inside the submenu instead (`C-c d p C-u q` is the same as `C-c d p n`,
`C-c d h C-u f` as `C-c d h F`).
