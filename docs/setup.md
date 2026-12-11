# Setup

## Loading devtools

Add to your init file, to install devtools from GitHub and load it:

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

`:vc` in `use-package` needs Emacs 30.  On Emacs 29, install it first with
`M-x package-vc-install RET https://github.com/vkhashimoto/devtools`, and drop the
`:vc` line.  `transient`, which devtools needs, comes with Emacs 30, else it is
installed from GNU ELPA along with devtools.

With a package manager that installs from git, give it the repository and add
`examples` to the files it builds from, so that the example profiles are found
next to `devtools.el`:

```elisp
;; elpaca, with elpaca-use-package
(use-package devtools
  :ensure (:host github :repo "vkhashimoto/devtools" :files (:defaults "examples"))
  :demand t
  :bind ("C-c d" . devtools-menu)
  :custom
  (devtools-profiles-file (expand-file-name "examples/profiles.el"
                                            (file-name-directory (locate-library "devtools"))))
  :config
  (devtools-mode 1))

;; straight.el
(use-package devtools
  :straight (:host github :repo "vkhashimoto/devtools" :files (:defaults "examples"))
  :demand t
  :bind ("C-c d" . devtools-menu)
  :custom
  (devtools-profiles-file (expand-file-name "examples/profiles.el"
                                            (file-name-directory (locate-library "devtools"))))
  :config
  (devtools-mode 1))
```

With your own profiles, leave out `:files` and point `devtools-profiles-file` at
your file.

## The profiles file

`devtools-profiles-file` names a file of Elisp that sets `devtools-profiles`
(see [Environments](environments.md)), and any other option, such as
`devtools-http-functions-file`.  devtools loads it when `devtools-mode` is turned
on, or at first use while there are no profiles yet.  `C-c d P` opens it, and
`C-c d R` loads it again after an edit, with the functions file of request files
(see [the menu](environments.md#the-menu)).  A file that fails to load leaves
`devtools-profiles` as it was, and says which file and why.

```elisp
(setq devtools-profiles-file "~/.config/emacs/devtools-profiles.el")
```

Setting `devtools-profiles` yourself works too, in your init file or by loading
a file of yours in `:config`, before `(devtools-mode 1)`; `C-c d R` then reloads
the functions file only.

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

Queries run through **devtools-server** (`server/`, Go).  Emacs needs to find it
on `exec-path`, or set `devtools-server-program` to its full path.  Emacs starts
it on first use.  See [devtools-server](server.md) for what it does.

**With Nix**, the flake has it as `devtools-server`:

```sh
nix profile install github:vkhashimoto/devtools#devtools-server
nix run github:vkhashimoto/devtools#devtools-server -- --version   # prints its version
```

From another flake, such as your NixOS or home-manager configuration, take
`github:vkhashimoto/devtools` as an input and use its package, or its overlay,
which adds `pkgs.devtools-server`:

```nix
{
  inputs.devtools.url = "github:vkhashimoto/devtools";
  inputs.devtools.inputs.nixpkgs.follows = "nixpkgs";

  outputs = { nixpkgs, devtools, ... }: {
    # NixOS: in a module, its package…
    #   environment.systemPackages = [ devtools.packages.${pkgs.stdenv.hostPlatform.system}.devtools-server ];
    # …or the overlay:
    #   nixpkgs.overlays = [ devtools.overlays.default ];
    #   environment.systemPackages = [ pkgs.devtools-server ];
    # home-manager: home.packages, the same way.
  };
}
```

**Without Nix**, build it from a clone of the repository with Go 1.25 or later;
Go downloads the dependencies listed in `server/go.mod`:

```sh
git clone https://github.com/vkhashimoto/devtools && cd devtools
(cd server && go build -o ~/.local/bin/devtools-server .)
```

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
`emacsWithPackages`), and `pkgs.devtools-server` for the server (see
[devtools-server](#devtools-server)).  `packages.default` is compiled for the
flake's Emacs, which may differ from yours.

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
