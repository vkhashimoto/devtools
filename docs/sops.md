# Secrets in sops files

auth-source finds a secret by host, port and login, which doesn't fit every
secret: two databases with the same user on one server, a token that isn't
tied to the host it is sent to.  A file encrypted with
[sops](https://github.com/getsops/sops) finds it by its path instead, and
can be kept in git, next to the profiles.  `examples/secrets.yaml` holds the
secrets of the example profiles this way; before it is encrypted:

```yaml
local:
  db: devpass
prod:
  httpbin:
    token: any-token
    password: pass
```

The `sops` environment of `examples/profiles.el` takes its secrets from it, by
their path:

```elisp
(setq devtools-sops-file "~/secrets/devtools.yaml")   ; the encrypted copy, below

(setq devtools-profiles
      '((sops
         :postgres ((:name "app" :host "localhost" :port 54329
                     :user "dev" :database "app"
                     :password (sops "local.db")))
         :http ((:name "httpbin" :base-url "http://127.0.0.1:8088"
                 :headers (("Accept" . "application/json"))
                 :auth bearer :auth-secret (sops "prod.httpbin.token"))
                (:name "httpbin-basic" :base-url "http://127.0.0.1:8088"
                 :auth basic :auth-login "user"
                 :auth-secret (sops "prod.httpbin.password"))))))
```

`(sops …)` is not a function: it is data inside the quoted profiles, which
devtools reads.  Evaluated on its own, it fails with `void-function sops`.

`examples/sops.yaml` is a `.sops.yaml` saying which key to encrypt for.  To use
both, copy them and put your GPG fingerprint (or age public key) in the
`.sops.yaml`:

```sh
mkdir -p ~/secrets
cp examples/secrets.yaml ~/secrets/devtools.yaml
cp examples/sops.yaml ~/secrets/.sops.yaml     # then edit its key
cd ~/secrets && sops encrypt -i devtools.yaml  # sops reads .sops.yaml from here
```

`sops edit ~/secrets/devtools.yaml` changes the file later, decrypted in your
editor, from any directory.

With `devtools-sops-file` set and the demo database and httpbin running, switch
to the `sops` environment: `app` logs in with `local.db`, `GET /bearer` on
`httpbin` answers with the token `any-token`, and `GET /basic-auth/user/pass` on
`httpbin-basic` with 200.  `(devtools-sops-secret "local.db")` returns a value
on its own.

- `(sops KEY)` is the value at `KEY` in `devtools-sops-file`, a dotted path;
  a number stands for an element of a list (`servers.0.password`).
  `(sops KEY FILE)` looks in another file, a relative one being relative to
  the directory of `devtools-sops-file` (or to your home without one).  The value
  must be a string or a number.
- `:password` on a Postgres connection replaces auth-source; without it, the
  password still comes from auth-source.
- `:auth-secret` on an API is the secret its `:auth` sends, instead of
  auth-source's: the bearer token, or with `:auth basic` the password,
  `:auth-login` being the login.  `#@@ auth` and `#@@ auth-login` still
  override `:auth` and `:auth-login`.
- In request files, `{{(sops "prod.api-token")}}` or
  `{{(sops "client-secret" "~/secrets/keys.yaml")}}` puts a value in the URL, a
  header, the body or a setting, as `{{(authinfo)}}` does.  In Elisp,
  `devtools-sops-secret`.  The history keeps the call, not the value.
- A file is decrypted once (by `sops decrypt`, its output parsed in memory,
  nothing written to disk) and kept until it changes.
  `M-x devtools-sops-forget` forgets them all.
- When sops fails, the minibuffer says so with its first line, and the buffer
  `*devtools sops*` shows everything sops said.

**GPG or age.**  sops decrypts a file with a key it was encrypted for, a GPG
key or an [age](https://age-encryption.org) key, as `.sops.yaml` or `sops
encrypt --pgp FINGERPRINT` / `--age age1…` chose: the file decides, not
devtools.  A file encrypted for one key only is always decrypted with it.  For a
file encrypted for both, `devtools-sops-try-first` says which one sops tries
first, `gpg` (the default) or `age`, falling back to the other: `age` never asks
for a passphrase, `gpg` does when gpg-agent's cache has expired.

- **GPG**: gpg-agent asks for the passphrase, unless it has it cached
  (`default-cache-ttl` in `~/.gnupg/gpg-agent.conf`).  Emacs runs sops without a
  terminal, so the pinentry must be a graphical one (`pinentry-qt`,
  `pinentry-gnome3`…): with `pinentry-curses` or `pinentry-tty`, decrypting
  fails.  Emacs waits while the pinentry is open.
- **age**: a key file, by default sops's own (`$SOPS_AGE_KEY_FILE`, else
  `~/.config/sops/age/keys.txt`), or `devtools-sops-age-key-file`.  Without a
  passphrase on it, nothing is asked.

`sops` needs to be on `exec-path`, or set `devtools-sops-program` to its full
path; the flake's dev shell has it, with `age` and `gpg`.
