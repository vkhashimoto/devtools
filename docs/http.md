# HTTP

An environment lists its APIs under `:http`, next to `:postgres`:

```elisp
(staging
 :request-timeout "30s"                   ; every API of the environment
 :http ((:name "api" :base-url "https://api.staging.internal/v1"
         :headers (("Accept" . "application/json"))
         :auth bearer)
        (:name "local-dev" :base-url "https://localhost:8443"
         :insecure t                      ; self-signed certificate
         :request-timeout "none")))       ; overrides the environment's
```

- `:base-url` is put in front of relative URLs (`GET /orders` →
  `https://api.staging.internal/v1/orders`).
- `:headers` go with every request; a header of the same name in a request
  replaces one of these.
- Requests send `User-Agent: devtools/VERSION` (devtools' version), or
  `devtools-http-user-agent` (nil: none), unless a request or its API's
  `:headers` has a `User-Agent`; an empty one (`User-Agent:`) sends none.
- `:auth bearer` sends the auth-source secret of the host the request goes to as
  `Authorization: Bearer …`; `:auth basic` sends login and secret.  Nothing is
  sent without `:auth`, and a request with its own `Authorization` keeps it:

  ```
  machine api.staging.internal login token password eyJhbGciOi…
  ```

- `:auth-login` picks the auth-source entry by its login, for a host with
  several (a bearer token and a basic login, say); without it, the first entry
  for the host and port is used, whatever its login.
- `:auth-secret (sops "KEY")` takes the secret from a sops file instead of
  auth-source, see [Secrets in sops files](sops.md).
- `:insecure t` skips TLS checks; `:request-timeout` limits how long a request
  may take, the environment's own applying to every API without one.
- `:values` holds what the functions of request files read per environment,
  see [Functions](#functions).

A request file's `#@@` settings override these keys, see [Settings](#settings).

## Keys

| Key         | Action                                            |
|-------------|---------------------------------------------------|
| `C-c d h q` | Default request file of an HTTP API               |
| `C-c d h n` | Named request file of an HTTP API (new or existing) |
| `C-c d h f` | Find a request file of the environment by name or description |
| `C-c d h F` | Find a request file of any environment |
| `C-c d h s` | Find a request of the environment by its `##` description |
| `C-c d h S` | Find a request of any environment by its description |
| `C-c d h o` | Go to another open request file, of any environment (see [Open files](environments.md#open-files)) |
| `C-c d h h` | History of requests (see [History of requests](#history-of-requests)) |

## Request files

`C-c d h q` opens an API's default request file, `<environment>/<api>.http`, and
`C-c d h n` a named one, `<environment>/<api>/<name>.http` (asking for a
description, its first line `# …`, when new), under
`devtools-http-request-directory`.  Each file has its own response buffer
(`*HTTP Response: staging/api*`, `*HTTP Response: staging/api/orders*`), which
every send from the file reuses; `C-u C-u C-c C-c` sends into a new one instead
(see [Temporary response buffers](#temporary-response-buffers)).

## Requests

**A request is a block**, from a `##` line, its description, to a `#!` line, as
`--#`…`--!` is a query.  An HTTP request has a blank line between its headers and
its body, so blank lines can't end one: there is no request outside a block,
and a `##` without its `#!` is an invalid block, which `C-c C-c` refuses.  The
bar of query files marks the block at point, what `C-c C-c` would send, in the
environment's color, and nothing outside blocks; an invalid block gets a dashed
bar (`devtools-block-invalid`), up to the next `##` line, so a missing `#!`
shows before you send.

```
# Orders API
@id = 42

## Get an order
GET /orders/{{id}}
#!

## Create an order
#@ customer = acme
#@@ timeout = 5s
POST /orders
Content-Type: application/json

{
  "customer": "{{customer}}"
}
#!
```

In a block, in this order:

1. parameter (`#@`, `@`), setting (`#@@`) and comment (`#`) lines;
2. the request line, `METHOD URL` (an `HTTP/1.1` after it is ignored), or the
   URL alone for a `GET`;
3. headers, `Name: value`, with `#` comment lines among them if you like;
4. a blank line and the body, everything up to the `#!`, sent as written
   (`#` lines in it included); trailing blank lines are dropped.

## Finding requests

**Finding** works as for query files, with the same letters in the HTTP
submenu.  A request file's description is its first line when that is a `#`
comment (not `##`, `#@` or `#!`); a request's is the rest of its `##` line.

- `C-c d h f` (`devtools-http-find-file`) lists the environment's request files
  with their descriptions, so any word of either finds a file; every API's
  default file is listed, even before it exists.  `C-c d h F`
  (`devtools-http-find-file-everywhere`) lists those of every environment, each
  prefixed with its name.
- `C-c d h s` (`devtools-http-find-request`) lists the described requests of the
  environment's files with where they are, so any word of either finds a
  request, and goes to its `##` line.  Open files are read as they are, unsaved
  changes included.  `C-c d h S` (`devtools-http-find-request-everywhere`) looks
  in every environment.

```
Request [staging]:
Get an order     api:4
Create an order  api/orders:8
```

In a request file, `C-S-o` (`devtools-imenu`) goes to a request of that file:
its `##` descriptions, in order; requests without one aren't listed.  It is
`consult-imenu` with consult, else `imenu`; unsaved changes count.

In a request or response buffer they look in that buffer's environment, and
`-e` picks another one for once (`C-c d -e prod RET h f`); a prefix argument
(`C-c d h C-u f`) looks in every environment.

To go back to a file already open, `C-c d E` (`C-c C-o` in a request file) lists
the other open files of the environment, request and query files, and `C-c d h o`
(`C-u C-c C-o`) the open request files of every environment, with their
descriptions too; `C-c d o` goes back to the file shown before.  See
[Open files](environments.md#open-files).

## Parameters

**Parameters** work as in query files, written `{{name}}` (`:name` would clash with
`host:8080` and JSON), in the URL, headers and body:

- `#@ name = value`, the comment form like `--@`, or REST Client's
  `@name = value`.  The value is the rest of the line, as written (no quotes needed).
- **Inside a block**, they apply to that request when it is sent, and nothing is kept.
- **Outside blocks**, a line applies to nothing by itself: `C-c C-c` on it (or on a
  region holding only such lines) **binds** it for the file, shown in the header
  line, until `@unset name` (run the same way), `C-c C-u` or the buffer goes.
  `C-c C-u` on a parameter line (or a region of them) unbinds only those,
  anywhere else all of them; `C-u C-c C-u` asks which bound one to unbind.
  Unlike REST Client, `@id = 42` at the top of the file is not used until you run it.
- A block's own lines win over what is bound; a parameter without a value stops
  the request, naming it.  `{{$guid}}` and other non-names are sent as written.
- **The header line shows the values that apply at point**, as in query files
  (see [Parameters](postgres.md#parameters)): the bound ones, and, with the
  cursor in a `##`…`#!` block that has parameter lines, the values that block
  would use after `block:` (`id=42  block: customer=globex`), a bound value it
  sets too left out.  Only the lines before the request line count, as when it
  is sent; `#@@` settings are not shown, nor anything for a `##` without its `#!`.
- When a request is sent from the file (`C-c C-c`, `C-c C-t`), the lines that gave
  the values of the parameters it used are highlighted for a moment, wherever they
  are, as in [query files](postgres.md#parameters): those in its URL, headers,
  body and settings, as arguments of calls, and those its functions read with
  `devtools-http-parameter`.  Sending again from the response buffer or the
  history highlights nothing.

## Settings

**Settings**, `#@@ name = value`, override the API's keys for the requests below
them outside blocks, or for their block only.  From the strongest: the block's
`#@@` line, the latest one outside blocks above the block, the API's key, then
(for `timeout`) the environment's:

| Setting    | Overrides                   | Value                                                        |
|------------|-----------------------------|--------------------------------------------------------------|
| `base-url` | `:base-url`                 | an `http://` or `https://` URL; credentials are looked up for the host it points at |
| `timeout`  | `:request-timeout`, else the environment's | a duration as for queries (`500ms`, `30s`, `10min`), `0` or `none` |
| `auth`     | `:auth`                     | `bearer`, `basic`, or `none` to send no `Authorization` of the API's |
| `auth-login` | `:auth-login`             | the login of the auth-source entry to use; without, the first for the host and port |
| `insecure` | `:insecure`                 | `true` or `false` (`yes` or `no`): skip TLS checks or not   |
| `invalidate-on` | —                      | statuses (`401`), classes (`5xx`) and function calls (`(token-expired-p)`), or `none`: when to drop the cached values the request used, see [Functions](#functions) |
| `resend`   | —                           | `true` or `false` (the default): send once more after `invalidate-on` dropped cached values |

```
#@@ base-url = https://localhost:8443/v1
#@@ insecure = yes

## Health, without a token
#@@ auth = none
GET /health
#!
```

- Values may hold parameters: `#@@ base-url = https://{{host}}/v1`, a parameter
  without a value stopping the request as in the request itself, and function
  calls, `{{(…)}}` (see [Functions](#functions)).
- **Only settings override the API's keys, never parameters**: `@base-url = …`
  is a parameter like any other, and `{{base-url}}` means only that parameter.
- Names and booleans are case-insensitive.  An unknown setting, or an invalid
  value (a boolean other than true, false, yes or no, a URL without `http://`
  or `https://`…), stops the request.

## Keys in a request file

| Key       | Action                                                          |
|-----------|-----------------------------------------------------------------|
| `C-c C-c` | Send the request of the block at point; outside blocks, on a parameter line (or a region of them), bind or unbind those parameters |
| `C-u C-u C-c C-c` | Send it into a new response buffer of its own, which later sends leave alone (see [Temporary response buffers](#temporary-response-buffers)); `C-u` alone changes nothing |
| `C-c C-t` | Send it once with a timeout you type (`0` or `none`: no limit); `C-u C-u` into a new response buffer |
| `C-c C-k` | Cancel what this file is sending                                |
| `C-c C-u` | Unbind every parameter bound in this file; on a parameter line (or a region of them), only those; `C-u` asks which one |
| `C-c C-r` | Go to this file's response buffer: its window if it shows, else the window is split for it, the response below (`devtools-switch-split`, `C-c d w`: side by side, or where `display-buffer` puts it); `C-c C-r` there comes back.  `C-u C-c C-r` shows it full size instead: in this window, the other windows closed |
| `C-c C-v` | Show the request at point as it would be sent, without sending it; on a parameter or setting line, its value; on a `{{(…)}}` call, what it returns (see [Seeing a value](#seeing-a-value)) |
| `C-c C-y` | Insert the number of a response or result set kept, picked by its alias (`last`, `previous`…) or what it was (see [Saved responses](#saved-responses)) |
| `M-n` / `M-p` | Next / previous request, at its `##` line (a block without its `#!` too); `M-p` in a block goes to its own first; a count repeats |
| `M-S-n` / `M-S-p` | Move the line at point down / up (`M-N` / `M-P`); with a region, all its lines, and the region stays to move again; a count moves that many lines |
| `C-S-o`   | Go to a request of this file, by its `##` description (`consult-imenu`, else `imenu`) |
| `C-c C-o` | Go to another open file of the environment; `C-u` for the open request files of every environment (see [Open files](environments.md#open-files)) |

## Seeing a value

`C-c C-v` shows what point is on as it would be used, sending nothing:

- **on a `{{(…)}}` call**, anywhere in it: what it returns, its mapper applied
  (`"acme"` for `{{(response last "name" json)}}`);
- **on a parameter line** (`#@`, `@`) or a setting line (`#@@`): its value,
  parameters replaced and calls made;
- **elsewhere in a block**: the request as it would be sent, method, URL,
  headers (the API's, `User-Agent` and `Authorization` too, secret and all) and
  body, its calls made.

A short value of one line shows in the echo area, anything else in the
`*devtools value*` buffer (`q` closes it): JSON indented and highlighted, a
request as an HTTP message.  Query files have it too, see
[Postgres](postgres.md#parameters).

- **The calls are made**, in the file's environment, as when sending: a
  function with an effect, one fetching a token say, runs, unless
  `devtools-http-cached` keeps its value.  Nothing is sent, kept or recorded.
- A call failing, or a parameter without a value, says why, as sending would.

## expand-region

With [expand-region](https://github.com/magnars/expand-region.el) installed,
`er/expand-region` knows JSON in the body of a request: after the word at point
in a string and the string's contents, it selects the **value** (string, number,
literal, object or array), the **pair** (`"key": value`, without its comma, from
the key too), the inside of the **object or array** around it, then the object
or array itself, and on outwards, then the **body** and the **block** `C-c C-c`
sends, `##` to `#!`.  From `acme` in
`{"customer": {"name": "acme corp", "tags": ["a"]}}`:

```
acme → acme corp → "acme corp" → "name": "acme corp"
→ "name": "acme corp", "tags": ["a"] → {"name": …} → "customer": {…}
→ the body → the block
```

`{{name}}` and `{{(fn …)}}` are one value, unquoted (`"id": {{id}}`) or in a
string, quotes in their calls included; braces, commas and colons in strings
don't count.  Malformed JSON is read as far as it goes: an object or array not
closed ends after its last member, a string at its line's end.  A body is JSON
when the block's `Content-Type` says so (`application/json`, `…+json`) or, with
none, when it starts with `{` or `[`.  Outside JSON bodies, expand-region's own
steps apply, with the header value, the header, the body and the block added.
devtools doesn't load expand-region: the steps are added once it is loaded.

## The response buffer

The response buffer shows the status line, the number of headers (`h` shows
them), and the body: JSON indented and highlighted (only whitespace changes, so
`1.10` stays `1.10`), anything else as it came, a binary body by its size.  Its
header line has the request, the status, the time taken, the size, the response's
number (see [Saved responses](#saved-responses)), when it was sent and the timeout
(`200 OK  132 ms  1.2 kB  #3  sent 14:32:05`); while it runs, the seconds since,
counting (`sending… 3s  sent 14:32:05`).  Redirects are followed; bodies over
`devtools-http-max-body-size` (10 MB) are cut, and say so.

**Sent** is when the request went to devtools-server, after its function calls,
the time the history of requests records: the time taken and the count start
there.  A resend after invalidation, or `g`, sends it anew, so changes it.  The
format is `devtools-header-time-format` (`%T`), which result buffers share (see
[The result buffer](postgres.md#the-result-buffer)); a request sent before today
shows its date first (`2026-12-10 14:32:05`).

In a response buffer (`devtools-http-response-mode`):

| Key   | Action                                                              |
|-------|---------------------------------------------------------------------|
| `?`   | Menu of these commands; those that would not work now are faded     |
| `RET` | Go to the request's block in its file (its `##` line)               |
| `C-c C-r` | Go back to the request file, point where you left it (its window if it shows, else the window is split as from the file, the file above or on the left; the file visited again if it was closed); `C-u C-c C-r` shows the file full size, the other windows closed |
| `g`   | Send the same request again, with the same parameter values, its function calls made again |
| `k`   | Cancel it while it runs                                             |
| `h`   | Show or hide the headers                                            |
| `w`   | Copy the JSON value at point (see below), else the body, as shown (JSON indented); the region instead, if active; after an error, the error message |
| `W`   | Copy the whole response: status line, every header (shown or not), a blank line and the body |
| `t`   | Pin or unpin the response, kept until deleted (see [Saved responses](#saved-responses)) |
| `q`   | Quit; in a temporary response buffer, kill it too                   |

`RET` follows the block through the edits made since while its file stays open;
otherwise it goes to the line the block was on, or finds it by its text, saying
so if it moved or changed since it was sent.  A binary body is never copied:
`w` says so, and `W` copies the status line and headers only.

**Copying a JSON value.**  With point in a JSON body (its `Content-Type` says
JSON and it parses, or it was cut), `w` copies the value at point and says
where it is, by its path, keys and indexes from 0:

```
Copied data.items.0.name (string, 12 chars)
```

- A string: its contents, unquoted, escapes undone (`"a\"b\n"` copies `a"b`
  and a newline).  A number, `true`, `false`, `null`: as written.  An object or
  array: as shown, less the indentation of its line.
- On a key, its colon or the blank after it: the pair's value.  On an object's
  braces or an array's brackets: that object or array.
- On a comma or the blanks between members: the member on that line, the one
  before point first, so `C-e w` copies the line's value, `C-a w` too; with
  none, as on the line of an opening brace, the object or array around.
- On the outermost braces or brackets, or outside them: the body, as before
  (`Copied the body`).
- A key holding a dot, or empty, which a dotted path can't say, shows every
  segment quoted: `Copied "data" "a.b" 0 (number)`.
- A cut body is read as far as it goes: a value running into the cut says
  `(truncated body)`.

## Temporary response buffers

`C-u C-u C-c C-c` sends the request at point as `C-c C-c` does, but shows the
response in a new response buffer of its own, to keep it in view while you go
on sending from the file: `*HTTP Response: staging/api (temp 1)*`, then
`(temp 2)` and so on, the smallest number free.  Its header line says `[temp]`
after the file's name (` staging  api [temp]  GET https://…  200 OK …`).

- Later sends from the file go to the file's response buffer as before, and
  never to a temporary one; a temporary send leaves the file's response buffer
  as it was.
- Everything works in it as in the file's: `g` sends the request again **into
  that buffer** (so does a resend after `invalidate-on`), and `k`, `h`, `w`,
  `W`, `t`, `RET` and `?` work the same.  Its responses are kept and numbered
  like any other (see [Saved responses](#saved-responses)).
- Its window is **selected** as the request is sent; the response arrives
  there later as usual.  Only a new temporary buffer takes the focus: `g` in it
  sends there and leaves it selected, and a resend after `invalidate-on` that
  comes after you went elsewhere only updates it, never moving the focus.  The
  file's own response buffer is shown without being selected, as before.
- `q` kills it and puts the windows back as they were: its window goes away if
  it was made for it, or shows again what it showed before, and the window you
  sent from is selected again.  Killing it with `C-x k` does the same; killed
  from another window, the focus stays there.  Killing it while the request
  runs does not cancel the request.
- `C-c C-k` in the file cancels its sends, those into temporary buffers too.
- `C-u C-u C-c C-t` does the same with a timeout you type.

## Functions

`{{(fn arg …)}}` in the URL, a header, the body or a setting's value calls an
Elisp function when the request is sent, and puts what it returns there: a
string, or a number, formatted.  Nothing to declare, any function will do:

```
## Orders of a client
#@ client = acme corp
GET /orders?since={{(format-time-string "%F")}}
X-Client-Key: {{(authinfo "keys.internal" {{client}})}}
#!
```

- Arguments are strings, numbers, symbols and parameters, `{{name}}`, each
  one string, spaces and all: `{{(my-oauth-token "staging" {{client}})}}`.
  Anything else (a call in a call), an unbalanced call, an unknown function, one
  failing or returning anything but a string or a number: nothing is sent, and
  the minibuffer says why.
- The calls are made each time the request is sent, so `g` in the response buffer
  makes them again.
- Query files have them too, in the values of their parameters (`--@ id =
  {{(result last 0 "id")}}`), see [Postgres](postgres.md#parameters).
- `devtools-http-functions` gives some functions a short name, looked up first:
  - `{{(authinfo)}}`: the auth-source secret of the host (and port) the request
    goes to, as `:auth` takes it, in a header or the body;
    `{{(authinfo "HOST")}}` or `{{(authinfo "HOST" "LOGIN")}}` for another one.
    Without one, the error gives the authinfo line to add.  In Elisp,
    `devtools-http-authinfo`.
  - `{{(sops "KEY")}}`: the value at `KEY` in `devtools-sops-file`, or
    `{{(sops "KEY" "FILE")}}` in another sops file, see
    [Secrets in sops files](sops.md).  In Elisp,
    `devtools-sops-secret`.
  - `{{(setting "base-url")}}`: a setting's value in force, after overrides,
    such as the base URL in a body (`{{base-url}}` would be a parameter).  In
    Elisp, `devtools-http-setting`.
  - `{{(value "client-id")}}`: a value of the API's `:values`, see below;
    `{{(value "client-id" "auth")}}` for another API of the environment.  In
    Elisp, `devtools-http-value`.
  - `{{(response last "id")}}`, `{{(response-header …)}}`,
    `{{(response-status …)}}`, `{{(result …)}}`, `{{(response-number …)}}`
    and `{{(result-number …)}}`: earlier responses and
    result sets, see [Saved responses](#saved-responses).
  - `{{(sql "DATASOURCE" "SQL")}}`: the first column of the first row of a query
    on a datasource of the environment (the request's, or the query file's),
    as Postgres writes it (`42`, `t`, `2024-01-31`); no row, or NULL, is an
    error.  A last bare word is a [mapper](#saved-responses), given the value
    by its column's type as `result` does: `json` makes an `int4` `42`, a
    `text` `"acme corp"` (quoted, escaped), a `numeric` `120.50` (its digits
    kept) and NULL `null`; `sql` an SQL literal; `url` percent-encodes.  With
    a mapper, NULL is no error: it goes to the mapper.  In Elisp,
    `devtools-sql-fetch-value` (`:mapper 'json`).
  - `{{(sql-json "DATASOURCE" "SQL")}}`: its rows as a JSON array of objects,
    column → value: numbers, booleans and `json` as such, NULL as `null`, the
    rest as strings; `[]` for no rows, an error for more than
    `devtools-sql-result-max-rows`.  It takes no mapper, its rows being JSON
    already: a last bare word is an error.  In Elisp, `devtools-sql-fetch-json`.

  Values after the SQL are its `$1`, `$2`…, strings, numbers or `{{name}}`,
  sent apart from it, so a parameter never becomes SQL (a `{{name}}` inside the
  SQL's string is not replaced); the SQL is then one statement.  The query runs
  on the pool, read-only connections stay read-only, writes on writable
  production ones ask first, the `:statement-timeout` applies, and it is not
  recorded in the history of queries (see
  [Queries from Elisp](postgres.md#queries-from-elisp)):

  ```
  ## Create an order for the newest customer
  #@ region = eu
  POST /orders
  Content-Type: application/json

  {"customer": {{(sql "app" "select name from customers where region = $1 order by created_at desc limit 1" {{region}} json)}},
   "items": {{(sql-json "app" "select sku, quantity from cart_items where region = $1" {{region}})}}}
  #!
  ```

  `{"customer": {{(sql "app" "select name from customers limit 1" json)}}}`
  sends `{"customer": "acme"}`; without `json`, `{"customer": acme}`.
  In a query file's parameter, `sql` makes the value an SQL literal:
  `--@ customer = {{(sql "app" "select name from customers limit 1" sql)}}`.
- A function sees the request: `(devtools-http-parameter "client")` (the block's
  value, else the bound one, or nil), `(devtools-http-setting "base-url")`, and
  the variable `devtools-http-context`, a plist with `:profile`, `:api`,
  `:method`, `:url`, `:parameters`, `:settings` and `:template` (the request
  before its calls); in a query file, only `:profile`, and the other two give nil.
- `devtools-http-fetch` sends a request and waits for it, through devtools-server
  like any request (same TLS, timeouts, redirects): `:method` (POST with a body,
  else GET), `:url` (a relative one is joined to the request's base URL, after
  overrides), `:headers` (an alist; `devtools-http-user-agent` unless it has a
  `User-Agent`), `:body`, or `:form` (an alist, sent
  URL-encoded) or `:json-body` (sent as JSON), `:timeout` (seconds or a duration,
  30s by default) and `:insecure`.  It returns `(:status :headers :body :json)`,
  `:json` being the body parsed (hash tables) when it is JSON.  Any status is
  returned; a network error signals one.  `C-g` stops it.  It is not recorded
  in the history of requests.
- `devtools-sql-fetch` runs a query and waits for its rows, in the request's
  (or query file's) environment, see [Queries from Elisp](postgres.md#queries-from-elisp).

**Where functions live.**  `functions.el` in `devtools-http-request-directory`,
next to the environments' directories, is loaded when a call needs a function:
the first time, and again whenever it changed, so editing it needs no reload
(`devtools-http-functions-file` names another file).  `C-c d F` opens it, making
its directory and its `lexical-binding` line for a new one, and `C-c d R` loads
it again at once, with the profiles file (see
[the menu](environments.md#the-menu)).  It is shared by every
environment; what differs per environment goes in the profiles, in an API's
`:values`, which functions read with `devtools-http-value`:

```elisp
(staging
 :http ((:name "api" :base-url "https://api.staging.internal/v1"
         :values (:token-url "https://auth.staging.internal/oauth/token"
                  :client-id "devtools-staging"))))
(prod
 :http ((:name "api" :base-url "https://api.prod.internal/v1"
         :values (:token-url "https://auth.prod.internal/oauth/token"
                  :client-id "devtools-prod"))))
```

```elisp
;; functions.el: one function, every environment.
(defun my-oauth-token ()
  (devtools-http-cached 'my-oauth-token :ttl 3300
    (let* ((url (devtools-http-value :token-url))
           (client (devtools-http-value :client-id))
           (reply (devtools-http-fetch
                   :method "POST" :url url
                   :form `(("grant_type" . "client_credentials")
                           ("client_id" . ,client)
                           ("client_secret" . ,(devtools-http-authinfo
                                                (url-host (url-generic-parse-url url))
                                                client))))))
      (gethash "access_token" (plist-get reply :json)))))
```

- `(devtools-http-value :token-url)` reads the `:values` of the request's own
  API, in its environment; `(devtools-http-value :token-url "auth")` those of the
  environment's API named `auth`, for a token every API of the environment shares.
  The name is a keyword, a symbol or a string; nil when there is no such value,
  an unknown API stopping the request.
- The client secret stays in authinfo, one line per environment
  (`machine auth.staging.internal login devtools-staging password …`).

**Caching.**  A function fetching a token would fetch one for every request;
`devtools-http-cached` keeps its value.  An OAuth2 client-credentials token:

```elisp
(defun my-oauth-token ()
  (devtools-http-cached 'my-oauth-token :ttl 3500
    (gethash "access_token"
             (plist-get (devtools-http-fetch
                         :method "POST" :url "https://auth.example.com/oauth/token"
                         :form `(("grant_type" . "client_credentials")
                                 ("client_id" . ,(devtools-http-parameter "client"))
                                 ("client_secret" . ,(devtools-http-authinfo
                                                      "auth.example.com"
                                                      (devtools-http-parameter "client")))))
                        :json))))
```

```
#@@ invalidate-on = 401
#@@ resend = true

## Orders of a client
#@ client = acme
GET /orders
Authorization: Bearer {{(my-oauth-token)}}
#!
```

- `(devtools-http-cached KEY :ttl SECONDS BODY…)` keeps BODY's value per KEY,
  environment and arguments (those the function named KEY was called with), for
  SECONDS (without `:ttl`, until dropped).
- A value is reused only while the parameters, settings and `:values` BODY read
  (`devtools-http-parameter`, `devtools-http-setting`, `devtools-http-value`, or
  a relative `devtools-http-fetch` URL, which reads `base-url`) have the same
  values, so editing a profile's `:values` fetches a new token:
  another client gets another token, and going back to the first reuses its
  own.  A cached function calling another depends on what that one read too.
- Nothing is kept for a nil value, nor outside a request.  `M-x
  devtools-http-clear-cache` drops every value.

**Invalidation.**  The function says how long a value lasts; the request says
when it is no longer good:

- `#@@ invalidate-on = 401 403 5xx (token-expired-p)` lists statuses, classes
  (`4xx`, `5xx`) and function calls, mixed.  A function gets the response, a
  plist `(:status :headers :body :json)`, the request, and the call's arguments;
  non-nil is a match.
- When the response matches, every cached value the request used, directly or
  through nested functions, is dropped; the header line says `1 cached value
  dropped`.
- `#@@ resend = true` then makes the calls again and sends the request once
  more; the header line says `resent after 401`, and a call failing then shows in
  the response buffer.  By default (`false`, which also turns off a `true` above
  the block), a match only drops the values: the next send gets new ones.

**Trust.**  `{{(…)}}` runs Elisp from request files, as a file-local `eval:`
does, and `functions.el` is loaded as any Elisp: only use request files and a
functions file you trust.

## Saved responses

Every response a response buffer shows (`C-c C-c`, `C-c C-t`, `g`, the
history's `r`, the last one of a `#@@ resend`) is kept on disk, from one Emacs
session to the next, **numbered per environment from 0**: `#0` is the first
response in staging, `#1` the next, and the header line shows it
(`200 OK  12 ms  1.2 kB  #3`).  So is every result set a result buffer shows,
numbered apart, from `#0` too (see [Postgres](postgres.md#the-result-buffer)).
Numbers are never reused, even after clearing or deleting.  Any status is
kept; a request ending without a response (network error, timeout,
cancelled) keeps nothing, nor do `devtools-http-fetch` calls.  A binary body
is not kept, its status and headers are.

Requests read them, in their own environment:

| Call | Returns |
|------|---------|
| `{{(response N)}}` | the body of response #N, as received (cut over `devtools-http-max-body-size`) |
| `{{(response N "data.items.0.id")}}` | a field of its JSON body, by a dotted path; a number indexes an array |
| `{{(response N "data" "a.b")}}` | the same, each segment an argument of its own, for a key holding a dot |
| `{{(response-header N "Location")}}` | a header, its name ignoring case (the first of several) |
| `{{(response-status N)}}` | the status |
| `{{(result N ROW COLUMN)}}` | the value at ROW (from 0) and COLUMN (a name, or an index from 0) of result set #N, among the rows fetched; both default to 0 |
| `{{(response-number N)}}`, `{{(result-number N)}}` | the number N stands for now: `7` for `last` when #7 is the newest |

```
## Order what the cart returned, for the customer the query found
POST /orders
Content-Type: application/json

{"customer_id": {{(result last 0 "id")}}, "items": {{(response last "cart.items")}}}
#!
```

- N is a number, `first` (the oldest kept), `last`, `previous` (the one before
  last) or `last-2` (two before last), as written or from a parameter:
  `{{(response {{n}} "id")}}`.
- A string field comes as is, a number formatted, `true`, `false` and `null` as
  such, an object or an array as compact JSON, to paste in a JSON body; a
  string there needs quotes: a mapper, below.
- A number not kept, a missing field, a body that is not JSON (or binary), a row
  or column out of range, a NULL (without a mapper): nothing is sent, and the
  minibuffer says what there is: `No response #7 in staging (#0–#5)`,
  `Response #5 in staging has no data.id: data has the keys items, total`.
- In Elisp, anywhere: `(devtools-saved-response N PATH PROFILE MAPPER)`, PATH
  dotted or a list of segments, `(devtools-saved-response-header N NAME PROFILE
  MAPPER)`, `(devtools-saved-response-status N PROFILE MAPPER)`,
  `(devtools-saved-result N ROW COLUMN PROFILE MAPPER)`,
  `(devtools-saved-response-number N PROFILE MAPPER)` and
  `(devtools-saved-result-number N PROFILE MAPPER)`; without PROFILE, the
  request's environment, else the command's; MAPPER a symbol, or nil for the
  text.

**Inserting a number.**  `C-c C-y` in a request or query file (`M-x
devtools-saved-insert-number` anywhere) picks one the file's environment keeps
and inserts its number at point: `7` for #7.  They are listed newest first,
responses and result sets apart, the file's own kind first, each with its
alias, number and what it was, so typing `previous`, `#5`, `orders` or a
description finds it:

```
Responses
last      #7         200  GET /orders/7  Get an order
previous  #6 pinned  201  POST /orders   last-1
first     #5         200  GET /health    Health  last-2
Result sets
last      #3  12 rows  local/app  Orders of acme  select * from orders where customer = 'acme'
previous  #2  1 row    local/app  select count(*) from orders  last-1 first
```

Both list the same columns in the same order: alias, number, status or rows,
the request or datasource, the `##` or `--#` description, then, in shadow, a
query's SQL and the other aliases: `first` is also `last-2` here.  Pinned ones
say so.

**Mappers.**  A value comes as text, as is: `{"customer": {{(response last
"headers.Accept")}}}` sends `{"customer": application/json}`, not JSON.  A
last argument written as a bare word is a **mapper**, making the value the
text its place needs:

| Mapper | Returns | Example → sent |
|--------|---------|----------------|
| `json` | the value as JSON, compact: a string quoted and escaped, non-ASCII as is | `{"customer": {{(response last "headers.Accept" json)}}}` → `{"customer": "application/json"}` |
| `json-string` | the value escaped for inside a JSON string, without the quotes (not a string: its JSON, escaped) | `{"note": "for {{(response last "name" json-string)}}"}` → `{"note": "for it's \"x\""}` |
| `sql` | an SQL literal: `'it''s'`, `120.50`, `NULL`, `TRUE` / `FALSE`, an object or an array as its JSON, quoted | `{{(result last 0 "email" sql)}}` → `'a@x'` |
| `url` | percent-encoded for a URL or a query string, a space as `%20` (not a string: its JSON) | `GET /orders?customer={{(response last "customer.name" url)}}` → `acme%20corp` |

```
## Order for the customer the query found
POST /orders
Content-Type: application/json

{"total": {{(result last 0 "total" json)}}, "customer": {{(response last "customer.name" json)}}}
#!
```

- It comes last, after the path, the header's name or ROW and COLUMN, which are
  strings or numbers: `{{(response last "data" "a.b" json)}}`,
  `{{(response-header last "Location" url)}}`, `{{(response-status last
  json)}}`, `{{(result last 0 "total" json)}}`, `{{(result last json)}}`,
  `{{(result-number last json)}}`, and after the values of `sql`:
  `{{(sql "app" "select total from orders where id = $1" {{id}} json)}}`.  A
  column named by a bare word would be taken for a mapper: write `"id"`.
- A mapper gets the value with its type, as `json-parse-string` reads JSON: a
  string, a number, `t` (true), `:false`, `:null`, a hash table (an object) or
  a vector (an array).  `response`: the value at the path, or without one the
  body parsed if it is JSON, else the body; `response-header`: a string;
  `response-status`, `response-number` and `result-number`: a number;
  `result` and `sql`: the cell by its column's type, integers and floats as
  numbers (`numeric` too), `bool` as `t` or `:false`, `json` and `jsonb`
  parsed, NULL as `:null`, any other type a string.
- A `numeric` keeps its digits: `120.50` stays `120.50`, and a big one all of
  them, through `json`, `json-string`, `sql` and `url`.  Other mappers get the
  Emacs number (120.5), and the text Postgres sent in `devtools-mapper-text`
  while they run.
- Your own: any function of one argument returning a string or a number,
  in the [functions file](#functions) like the others, named by the word:

  ```elisp
  (defun my-tags (tags)
    "TAGS, an array of strings, joined by commas."
    (mapconcat #'identity tags ","))
  ```

  `{"tags": "{{(response last "tags" my-tags)}}"}`.  `devtools-mappers` gives
  mappers a name, looked up first (the four above).
- An unknown mapper, one failing or returning anything else than a string or a
  number: nothing is sent, and the minibuffer says why (`Unknown mapper
  ‘jsno’`).
- In Elisp, `(devtools-mapper-apply MAPPER VALUE)` applies one, and
  `(devtools-mapper-apply-cell MAPPER TEXT TYPE)` to a value of a Postgres
  type.

**Pinning.**  `t` in a response buffer, or in a result buffer on the result at
point, pins it: the header line says `#3 pinned`, and it is kept until you
delete it.  `t` again unpins it.

**How many.**  Each environment keeps its newest `devtools-saved-responses-max`
responses and `devtools-saved-results-max` result sets (10,000 each; nil for
no limit, 0 for none), pinned ones included.  At 95% a warning says so, once
a session; at the limit the oldest one not pinned is dropped for each new
one, with a warning the first time; if all are pinned, new ones are not kept,
and a warning says that too.  A number dropped is no longer found.

`M-x devtools-saved-clear` drops what the environment keeps but the pinned
ones (`C-u`: every environment's).  `M-x devtools-saved-list` lists them,
newest first, pinned ones marked:

| Key   | Action                                                    |
|-------|-----------------------------------------------------------|
| `n` / `p` | Next / previous line                                  |
| `t`   | Pin or unpin the one at point                             |
| `d`   | Delete it, asking first if it is pinned                   |
| `g`   | Refresh                                                   |

**On disk.**  `devtools-saved-directory` (`devtools/saved/` in your Emacs
directory) has a directory per environment, `responses/` and `results/` in
it: an `index.eld` (number, time, request or query, status or row count, pin)
read when needed, and one file per response (headers and body) or result set
(columns and rows fetched), read when a call needs it.  They may hold tokens
and production rows, so the directories are created readable by you only, as
are the files.  Files are written whole (a temporary file renamed); an index
another Emacs changed is read again before it is used or written, but two
Emacs adding at the same instant may still lose one entry.  To drop
everything by hand, delete the directory (numbers then start again from 0).

## History of requests

With `devtools-mode` on, every request sent (`C-c C-c`, `C-c C-t`, `g` in a
response buffer, `r` in the history) is recorded when it ends, answered or
failed: when, where (environment, API, request file, the line of its `##` and its
block as written), its description (the text of its `##` line), the method and
URL, the status, size and time taken or the error, its timeout, and the request
itself as a **template**: parameters
replaced by the values they had, function calls kept as written,
`{{(my-oauth-token "acme")}}`.  A request that `#@@ resend = true` sends once
more is an entry of its own, saying `Resent after 401` in `v`.  A request whose
calls fail is not sent, so not recorded.  `C-c d h h` lists them, newest first,
in `*HTTP History*` (`C-c d H` with the queries, see [History](history.md)), the
description in a column of its own, before the request:

| Key   | Action                                                              |
|-------|---------------------------------------------------------------------|
| `n` / `p` | Next / previous entry; while `v` shows an entry, show this one instead |
| `RET` | Go to the request in its file (its block found by its text, else its old line) |
| `v`   | Show the whole entry and request                                    |
| `r`   | Send the request again, its function calls made anew               |
| `w`   | Copy the request, as a block                                        |
| `s` / `E` | Filter by text, by environment                                  |
| `c`   | Clear the filters                                                   |
| `k`   | Delete the entry                                                    |
| `D`   | Delete the whole history of requests                                |
| `g`   | Refresh                                                             |
| `?`   | Menu with all of the above, those that would not work faded         |

**No secrets in the history.**  Nothing a function returned is kept: headers,
URL parts, bodies and settings made by calls stay as written.  Only the
request's own headers are kept, so not the API's `:headers`, the User-Agent of
`devtools-http-user-agent`, nor the `Authorization` its `:auth` adds from
auth-source.  The URL shown and kept is the
template's, joined to the base URL as written (`#@@ base-url`, else `:base-url`),
its calls unevaluated.  (A secret you write in a request file as is, outside a
function, is kept like the rest of the file's text.)

- `r` sends the template again to the API of that name in the environment, as
  the profiles define it now (an error if it is gone): its calls are made again
  (the cache keeps that cheap), its settings apply again, and `:auth` adds its
  `Authorization` again.  The response goes to the request file's response buffer
  when the file is still there, and `RET` there goes to the request.
- `w` copies the request as it was sent, as a block from `##` to `#!`: its
  settings (a timeout typed with `C-c C-t` as `#@@ timeout`), the request line
  with the URL as written, its own headers and its body, parameters replaced and
  calls as written.  Pasted in a request file of the API, it sends the same
  request.
- In the buffer `v` opens, `RET` goes to the request in its file and `n` / `p`
  (or `M-n` / `M-p`) show the next / previous entry of the list.

The history is saved in `devtools-http-history-file`, one entry per line (a
damaged line is skipped), and keeps the newest `devtools-http-history-size`
entries (1000; 0 records nothing).  It holds the requests as written, so the
file is created readable by you only.
