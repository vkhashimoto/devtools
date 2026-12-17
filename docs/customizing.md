# Customizing

`M-x customize-group RET devtools`. Highlights:

## Everywhere

- `devtools-profiles`: environments and their connections, see
  [Environments](environments.md); `devtools-default-profile`: the one used
  until you pick one; `devtools-profile-changed-hook`: run after each switch.
- `devtools-profiles-file`: a file that sets `devtools-profiles`, loaded by
  devtools (`C-c d P` opens it, `C-c d R` reloads it), see
  [The profiles file](setup.md#the-profiles-file).
- `devtools-display-rules`: where devtools buffers open (`display-buffer-alist` format).
- `devtools-switch-split`: how `C-c C-r`, between a query or request file and
  its result or response buffer, splits the selected window when no window
  shows the other one: `stacked` (the default), the file above its result;
  `side-by-side`, the file on the left; nil, where `display-buffer` puts it, so
  `devtools-display-rules` apply.  `C-c d w` goes through the values for the
  session.
- `devtools-block-indicator`: where the bar beside the query, or the request,
  at point is drawn (`margin`, `fringe` or nil).
- `devtools-header-time-format`: when a query ran or a request was sent, in the
  header lines of result and response buffers (`ran 14:32:05`,
  `sent 14:32:05`; a `format-time-string` format, default `%T`); the date comes
  first for one before today.  It was `devtools-http-response-time-format`,
  which still works.
- `devtools-parameter-used-duration`: how long the parameter lines a query or
  request used stay highlighted when it runs from its file: `pulse` (the
  default), as long as the query's or request's own pulse, fading with it; a
  number of seconds, without fading; nil, never.  In the face
  `devtools-parameter-used` (the pulse's colour), see
  [Parameters](postgres.md#parameters).
- Faces `devtools-profile` / `devtools-production` / `devtools-sql-result-*` /
  `devtools-block` / `devtools-block-production` / `devtools-block-invalid` /
  `devtools-block-transaction` / `devtools-block-transaction-failed` (the bar
  while a query file's session is in a transaction, or a failed one) /
  `devtools-parameters-block` (the parameters of the block at point, in the
  header line of query and request files) / `devtools-http-status-*`.
- Menu entries: `transient-append-suffix`, `transient-suffix-put`, etc.

## Postgres

- `devtools-sql-read-only-in-production`: production sessions start read-only.
- `devtools-sql-confirm-production-writes`: ask before a query that may write
  runs on a production connection that is not read-only (default t).
- `devtools-sql-query-files-use-session`: query files run on a session (default) or the pool.
- `devtools-sql-query-directory`: where query files are saved.
- `devtools-sql-result-max-rows`: rows shown for each result in a result buffer
  (default 1000), and how many more `M` fetches.
- `devtools-sql-result-limit-query`: stop a query of one `SELECT` once it has the
  rows shown, rather than read all its rows to count them; `c` counts them
  (default t).
- `devtools-sql-result-query-expanded`: show the whole query at first (default: its first line);
  so too for the statements and queries above results.
- `devtools-sql-result-show-queries`: show each statement of a run of several above its
  result (default on); `v q` in a result buffer switches it there.
- `devtools-sql-result-show-tables`, `-show-conditions`: show the tables a query uses, and
  its `WHERE`/`HAVING`/`ON` conditions, under it (default on); `v t` and `v c` switch them.
- `devtools-sql-result-allow-rerun`: which queries `g` runs again: `reads` (default:
  SELECT, WITH, SHOW, EXPLAIN, VALUES, TABLE without a write inside), `all`, or nil
  (off).  A function called from a SELECT can still have side effects (`nextval`).
- `devtools-sql-result-copy-delimiter`, `-copy-header`, `-copy-null-as`: copy defaults;
  `devtools-sql-result-delimiters`: the delimiters `D` offers.
- `devtools-sql-psql-program`: the psql program for the REPL.
- `devtools-sql-schema-wait`: how long completion waits for names still loading (3 seconds).
- `devtools-sql-export-directory`: where the first export of a session is offered.
- `devtools-sql-history-file`, `devtools-sql-history-size`: where the history is
  saved and how many entries it keeps.

## HTTP

- `devtools-http-request-directory`: where request files are saved.
- `devtools-http-max-body-size`: how much of a response body is read (10 MB).
- `devtools-http-user-agent`: the User-Agent of requests without one, nor in
  their API's `:headers` (default `devtools/VERSION`; nil: none).
- `devtools-http-response-show-headers`: show response headers at first (default: hidden).
- `devtools-http-response-format-max-size`: largest JSON body indented and highlighted (1 MB).
- `devtools-http-functions-file`: the functions file for `{{(…)}}` (default
  `functions.el` in `devtools-http-request-directory`); `C-c d F` opens it.
- `devtools-http-functions`: short names of functions for `{{(…)}}` calls, in request
  files and query parameters (`authinfo`, `sops`, `setting`, `value`,
  `response`, `response-header`, `response-status`, `result`, `response-number`,
  `result-number`, `sql`, `sql-json`).
- `devtools-mappers`: names of mappers, the last argument of `{{(response …)}}`,
  `{{(result …)}}` and `{{(sql …)}}` calls (`json`, `json-string`, `sql`,
  `url`), looked up before Elisp functions, see
  [Saved responses](http.md#saved-responses).
- `devtools-saved-responses-max`, `devtools-saved-results-max`: responses and
  result sets kept per environment for `{{(response …)}}` and `{{(result …)}}`
  (10,000 each, pinned ones included; nil: no limit).
- `devtools-saved-directory`: where they are kept (`devtools/saved/` in your
  Emacs directory), readable by you only.
- `devtools-http-history-file`, `devtools-http-history-size`: where the history
  of requests is saved (`devtools/http-history.eld`, next to the history of
  queries) and how many entries it keeps.

## sops

- `devtools-sops-file`: the sops file `(sops KEY)` looks in.
- `devtools-sops-try-first`: `gpg` (the default) or `age`, the key tried first
  for a file encrypted for both.
- `devtools-sops-age-key-file`: the age key file (default: sops's own).
- `devtools-sops-program`: the sops program.

## devtools-server

- `devtools-server-program`: the devtools-server program, if not on `exec-path`.
