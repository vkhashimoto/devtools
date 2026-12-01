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
