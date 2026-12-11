# Development

## Nix

| Command           | What it does                                              |
|-------------------|-----------------------------------------------------------|
| `nix develop`     | Shell with `psql`, the Postgres server for the demo DB, Go, and sops, age and gpg for the sops tests |
| `nix flake check` | Every test, against a throwaway demo database: `checks.default` byte-compiles devtools and runs `run-tests.sh` with devtools-server built by Nix; `checks.server` runs the server's Go tests |
| `nix build`       | Builds the package with the flake's Emacs                 |
| `nix build .#devtools-server` | Builds devtools-server, also exported to other flakes, see [Setup](setup.md#devtools-server) |

## Tests

```sh
nix flake check                                  # every test, hermetic
./run-tests.sh                                   # unit tests, with the Emacs on your PATH
nix develop -c bash -c 'scripts/demo-db.sh start && DEVTOOLS_PG_PORT=54329 ./run-tests.sh'
(cd server && DEVTOOLS_PG_PORT=54329 go test ./...)   # server tests
```

`run-tests.sh` runs `emacs -Q`; if you install packages with elpaca, it adds
`transient` and the other packages from elpaca's builds directory
(`$ELPACA_BUILDS`, by default `~/.config/emacs/elpaca/builds`), when there is one.
It builds devtools-server when Go is available, so the Emacs tests can run
queries end to end; without Go, it uses the devtools-server on your PATH, if
any, and skips those tests otherwise.  In `nix flake check`,
the server comes from the flake, built with its Go modules fetched beforehand:
when `server/go.mod` changes, update `vendorHash` in `flake.nix` (a wrong hash
fails the build and prints the right one).

## Reloading

With devtools loaded from its git checkout (`:load-path` to the clone),
`M-x devtools-reload`, or `C-c d L`, loads its `devtools*.el` files again
without restarting Emacs.  Installed any other way (no `.git` beside
`devtools.el`), it refuses.

- **Loaded**: the `.el` files, never the `.elc`, in the order their
  `require`s give; a new file required by one of them is loaded too.
- **Kept**: sessions and their transactions, devtools-server and its
  connections, histories, caches, bound parameters, open buffers, the
  current environment, option values (`defvar`s keep their value).
- **Updated**: keymaps and syntax tables, in place, so open buffers get
  the new bindings; faces; `defconst`s and menus; options whose default
  changed, unless customized or set to another value.  Functions,
  variables and faces a file no longer defines are removed, and taken out
  of hooks, timers and variable watchers.
- **Open buffers** are set up again: query and request files as when
  opened, history, response and table buffers by running their mode again
  (filters and contents stay), result buffers keeping their marks;
  `devtools-mode` is turned off and on.
- **devtools-server** is stopped if its program changed since it started
  (rebuilt, or another one found), so the next query starts the new one.
  With a transaction open in a query file, it asks first; declining keeps
  the server running.

The message says how many files were loaded, and what else happened.

Still needs a restart:

- a module whose state changed shape: the message names it.  Such a
  module declares a `devtools-…--state-version` constant (both histories
  do): increase it when the structure of the state changes.
- changes to the body of `devtools-http-mode`: reopen the request files.
- keys bound in devtools keymaps and menu entries added outside
  `with-eval-after-load` (forms inside it run again).

For reloaded code to take effect, devtools installs only named functions
in hooks, timers, process sentinels, jsonrpc callbacks and variable
watchers (a test checks it), and keeps data that follows the code in
`defconst`s, not `defvar`s.
