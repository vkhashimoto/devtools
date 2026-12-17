# devtools.el

Postgres databases and HTTP APIs for the current environment, inside Emacs:
**environment profiles**, a **menu**, **Postgres** queries and **HTTP**
requests, with their **history**, and secrets from auth-source or **sops**
files.

## Features

- **Environments.**  Each environment (local, staging, prod…) is a profile
  holding its connections for every module; switching points every command at
  it.  Production environments are marked in red, their connections read-only
  by default, and writes on writable ones ask first.
  See [Environments and the menu](docs/environments.md).
- **A menu.**  `C-c d` opens a transient menu with the environment at the top
  and a submenu per module; `-e` runs one command in another environment
  without switching, `P`, `F` and `R` open the profiles and functions files
  and reload them, and `w` picks how `C-c C-r`, between a file and its result,
  splits the window (stacked by default, or side by side).
- **Postgres.**  Query files per environment and datasource: `C-c C-c` runs the
  query at point on the file's own session (or the pool) and shows the rows in a
  result buffer to move around, mark, copy and export (`C-u C-u C-c C-c`: in a
  new one of its own, to keep them in view, selected; `q` there kills it and
  goes back to the file's window), where `R` copies `UPDATE`s that put the
  rows back as shown; on a region of several `--#`
  blocks, it runs each on its own, one after the other.  Each result shows its
  statement, the tables it uses and its conditions.  Parameters, timeouts,
  queries on another datasource of the environment, cancelling, completion of
  tables and columns, describing a table, finding files and queries by their
  descriptions, and queries from Elisp.  See [Postgres](docs/postgres.md).
- **HTTP.**  Request files per environment and API: `C-c C-c` sends the request
  at point and shows the response (`C-u C-u C-c C-c`: in a new buffer of its
  own, selected, `q` going back).  Parameters, settings that override the
  API's, bearer and basic auth, and Elisp functions for tokens, values from the
  database and the like, with caching and invalidation; earlier responses and
  query results, by number, in later requests.  See [HTTP](docs/http.md).
- **History.**  Every query, export and request is recorded, to find it again,
  run it again or copy it; both histories also show together.
  See [History](docs/history.md).
- **Secrets.**  Passwords and tokens come from auth-source (`~/.authinfo.gpg`),
  or from a file encrypted with sops, by their path in it, with GPG or age keys.
  See [Secrets in sops files](docs/sops.md).

Queries and requests go through **devtools-server**, a small Go program Emacs
starts on first use (see [devtools-server](docs/server.md)).

## Quick start

```elisp
(use-package devtools
  :vc (:url "https://github.com/vkhashimoto/devtools" :rev :newest)
  :demand t
  :bind ("C-c d" . devtools-menu)
  :custom
  ;; The example profiles, from the installed package; or your own file.
  (devtools-profiles-file (expand-file-name "examples/profiles.el"
                                            (file-name-directory (locate-library "devtools"))))
  :config
  (devtools-mode 1))
```

devtools-server comes from the flake, or is built from a clone of the repository,
where the demo database is too:

```sh
nix profile install github:vkhashimoto/devtools#devtools-server

git clone https://github.com/vkhashimoto/devtools && cd devtools
(cd server && go build -o ~/.local/bin/devtools-server .)   # without Nix
nix develop -c scripts/demo-db.sh start   # a demo database to try it on
```

Then `C-c d p q`, pick `app`, write a query and press `C-c C-c`.
[Setup](docs/setup.md) has the details: elpaca and straight.el, what the example
profiles need, psql, passwords, installing with Nix.

## Documentation

| Document | What it covers |
|----------|----------------|
| [Setup](docs/setup.md) | Loading devtools, the profiles file, the example profiles, devtools-server, psql, passwords, Nix, the demo database |
| [Environments and the menu](docs/environments.md) | Profiles, colors, production, timeouts, the menu and its keys, going to open files |
| [Postgres](docs/postgres.md) | Query files, running queries, parameters, timeouts, sessions, transactions, the result buffer, completion, describing tables, expand-region, exports, queries from Elisp, the history of queries |
| [HTTP](docs/http.md) | APIs, request files, parameters, settings, expand-region, the response buffer, functions (queries among them), saved responses, the history of requests |
| [History](docs/history.md) | The history of queries and requests together |
| [Secrets in sops files](docs/sops.md) | Passwords and tokens from sops files, GPG or age |
| [devtools-server](docs/server.md) | The server's JSON-RPC methods and commands |
| [Customizing](docs/customizing.md) | Options, faces and menu entries |
| [Development](docs/development.md) | The Nix flake, the tests, reloading devtools while developing it |
