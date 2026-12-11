#!/usr/bin/env bash
# Byte-compile and run the tests against the packages in your Emacs config.
# For the Postgres tests, start the demo DB first and set DEVTOOLS_PG_PORT=54329;
# they also need devtools-server, built here when Go is available.
set -euo pipefail
cd "$(dirname "$0")"
builds="${ELPACA_BUILDS:-$HOME/.config/emacs/elpaca/builds}"
load_path=(-L .)
for pkg in transient compat cond-let llama seq expand-region; do
  [ -d "$builds/$pkg" ] && load_path+=(-L "$builds/$pkg")
done
if command -v go >/dev/null; then
  bin="$(mktemp -d)"
  trap 'rm -rf "$bin"' EXIT
  (cd server && go build -o "$bin/devtools-server" .)
  export PATH="$bin:$PATH"
fi
emacs -Q --batch "${load_path[@]}" --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile devtools*.el
rm -f ./*.elc
# test/devtools-test.el first, then test/devtools-http-test.el: the other
# test files use their helpers.
tests=(-l test/devtools-test.el -l test/devtools-http-test.el)
for file in test/*-test.el; do
  case "$file" in
    test/devtools-test.el | test/devtools-http-test.el) ;;
    *) tests+=(-l "$file") ;;
  esac
done
emacs -Q --batch "${load_path[@]}" "${tests[@]}" -f ert-run-tests-batch-and-exit
