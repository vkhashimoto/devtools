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
- `devtools-profiles-file` names a file that sets them, which devtools loads,
  see [The profiles file](setup.md#the-profiles-file); `C-c d P` opens it and
  `C-c d R` loads it again.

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
| `C-c d E`  | Go to another open query or request file of the environment (see [Open files](#open-files)) |
| `C-c d o`  | Go back to the open query or request file shown before this one |
| `C-c d H`  | History of queries and requests together (see [History](history.md)) |
| `C-c d w`  | How `C-c C-r` splits the window between a file and its result or response: stacked, side by side, or as display rules say (menu stays open; `devtools-switch-split`) |
| `C-c d P`  | Open the profiles file, `devtools-profiles-file`  |
| `C-c d F`  | Open the functions file of request files, see [Functions](http.md#functions) |
| `C-c d R`  | Load the profiles file and the functions file again |
| `C-c d L`  | Reload devtools; shown only when loaded from its git checkout, see [Development](development.md#reloading) |

`P` without `devtools-profiles-file` says how to set it, and the menu shows
`Profiles file (not set)`.  `F` makes the file's directory if needed, a new file
starting with its `lexical-binding` line.  `R` loads the profiles file, if set,
then the functions file, if it exists, and says in one message what it reloaded,
which open connections have new settings (the next run reopens them, as when
`devtools-profiles` changes), and which environment is now in use if the current
one is gone: the default takes over, and `devtools-profile-changed-hook` runs.
If the profiles file fails to load, `devtools-profiles` stays as it was (what the
file set before the error stays set), the functions file is loaded all the same,
and the message says which file failed and why.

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

## Open files

`C-c d E` (`devtools-find-open-environment`) lists the other open query and
request files of the environment, grouped by module; `C-c d p o` and `C-c d h o`
the open query files, or request files, of every environment, grouped by
environment (`devtools-find-open-module` does the same for the current buffer's
module, and outside one for every module).  Each shows its environment (in its
color), module, datasource or API, name and description, so any word finds it:

```
Open file [staging]:
Postgres
staging  Postgres  app/report  Monthly revenue by customer
HTTP
staging  HTTP      api         (default file)
```

Buffers count as they are, unsaved changes and those visiting no file included.
The environment is the current buffer's, else the current one, and `-e` picks
another (`C-c d -e prod RET E`).  In a query or request file, `C-c C-o` is
`C-c d E`, and `C-u C-c C-o` lists the open files of its module in every
environment.

`C-c d o` (`devtools-find-open-previous`) goes back to the open query or request
file selected before the current buffer, of any module or environment, so that
from a query file, a request file, then the query file again, it goes to the
request file; again, and it goes back and forth between the two.  From another
buffer, it goes to the last one.
