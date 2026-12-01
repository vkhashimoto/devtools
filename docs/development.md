# Development

## Nix

| Command           | What it does                                              |
|-------------------|-----------------------------------------------------------|
| `nix develop`     | Shell with `psql`, the Postgres server for the demo DB, Go, and sops, age and gpg for the sops tests |
| `nix flake check` | Byte-compiles and runs the Emacs tests against a throwaway DB (tests needing devtools-server are skipped) |
| `nix build`       | Builds the package with the flake's Emacs                 |

## Tests

```sh
nix flake check                                  # Emacs tests, hermetic, without the server
./run-tests.sh                                   # unit tests, with the Emacs on your PATH
nix develop -c bash -c 'scripts/demo-db.sh start && DEVTOOLS_PG_PORT=54329 ./run-tests.sh'
(cd server && DEVTOOLS_PG_PORT=54329 go test ./...)   # server tests
```

`run-tests.sh` runs `emacs -Q`; if you install packages with elpaca, it adds
`transient` and the other packages from elpaca's builds directory
(`$ELPACA_BUILDS`, by default `~/.config/emacs/elpaca/builds`), when there is one.
It builds devtools-server when Go is available, so the Emacs
tests can run queries end to end.  `nix flake check` cannot download Go
modules in its sandbox, so those tests are skipped there.
