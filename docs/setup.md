# Setup

## Loading devtools

Add to your init file, to install devtools from GitHub and load it:

```elisp
(use-package devtools
  :vc (:url "https://github.com/vkhashimoto/devtools" :rev :newest)
  :demand t
  :bind ("C-c d" . devtools-menu)
  :config
  ;; The example profiles, from the installed package; or your own.
  (load (expand-file-name "examples/profiles.el"
                          (file-name-directory (locate-library "devtools"))))
  (devtools-mode 1))
```

`:vc` in `use-package` needs Emacs 30.  On Emacs 29, install it first with
`M-x package-vc-install RET https://github.com/vkhashimoto/devtools`, and drop the
`:vc` line.  `transient`, which devtools needs, comes with Emacs 30, else it is
installed from GNU ELPA along with devtools.

## The example profiles

The example profiles point every environment at two servers on this machine,
the demo database (below) and an [httpbin](https://github.com/postmanlabs/httpbin)
on `127.0.0.1:8088`, and list the
authinfo lines they need in their first comment; their `sops` environment takes
its secrets from a sops file instead, see
[Secrets in sops files](sops.md).  They also point
`devtools-http-functions-file` at `examples/functions.el`, the token function
their request files can call.

## psql

The psql REPL (`C-c d p p`) needs `psql` where Emacs can find it: add
`postgresql` to your NixOS/home-manager packages, or run commands from a buffer
whose `.envrc` provides it (this repo's `.envrc` loads the flake's dev shell,
after `direnv allow`).  Everything else goes through devtools-server.

## devtools-server

Queries run through **devtools-server** (`server/`, Go).  Build it from a clone
of the repository with Go 1.25 or later, with or without Nix (`nix develop`
provides Go); Go downloads the dependencies listed in `server/go.mod`:

```sh
git clone https://github.com/vkhashimoto/devtools && cd devtools
(cd server && go build -o ~/.local/bin/devtools-server .)
```

Emacs needs to find it on `exec-path`, or set `devtools-server-program` to its
full path.  Emacs starts it on first use.  See [devtools-server](server.md) for what it does.

## Passwords and tokens

Passwords live in `~/.authinfo.gpg` (or `~/.authinfo`):

```
machine localhost port 54329 login dev password devpass
```

or in a file encrypted with sops, see [Secrets in sops files](sops.md).

## With Nix

To install it through Nix with your own Emacs, take the flake
`github:vkhashimoto/devtools` as an input, add its `overlays.default` to your
nixpkgs and use `emacsPackages.devtools` (or `epkgs.devtools` in
`emacsWithPackages`).  `packages.default` is compiled for the flake's Emacs,
which may differ from yours.

## Try it with the demo database

From a clone of the repository:

```sh
nix develop -c scripts/demo-db.sh start   # stop: nix develop -c scripts/demo-db.sh stop
```

Data lives in `~/.local/state/devtools-demo` (override with `DEVTOOLS_DEMO_DIR`).
The `app` database has `orders`, the `customers` they refer to and the
`order_items` that refer to them, so `C-c C-d` on `orders` shows foreign keys
both ways.  Running `start` again adds whatever is missing, so an existing demo
database gets the newer tables too.

Then in Emacs: `C-c d p q`, pick `app`, write a query and press `C-c C-c`.
The rows show up as an aligned table in `*SQL Result: local/app*`.
