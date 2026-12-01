# devtools.el

Databases, clusters and APIs for the current environment, inside Emacs.
This first slice covers **environment profiles**, a **menu**, **Postgres** and
**HTTP** requests.

## Setup

Add to `config.org` *after* the magit section (it needs `transient`):

```elisp
(use-package devtools
  :ensure nil
  :load-path "~/code/poc/devtools"
  :demand t
  :bind ("C-c d" . devtools-menu)
  :config
  (load "~/code/poc/devtools/examples/profiles.el")  ; or your own profiles
  (devtools-mode 1))
```

The example profiles point every environment at two servers on this machine,
the demo database (below) and an [httpbin](https://github.com/postmanlabs/httpbin)
on `127.0.0.1:8088`, and list the
authinfo lines they need in their first comment; their `sops` environment takes
its secrets from a sops file instead, see
[Secrets in sops files](#secrets-in-sops-files).  They also point
`devtools-http-functions-file` at `examples/functions.el`, the token function
their request files can call.

The psql REPL (`C-c d p p`) needs `psql` where Emacs can find it: add
`postgresql` to your NixOS/home-manager packages, or run commands from a buffer
whose `.envrc` provides it (this repo's `.envrc` loads the flake's dev shell,
after `direnv allow`).  Everything else goes through devtools-server.

Queries run through **devtools-server** (`server/`, Go).  Build it with Go 1.25
or later, with or without Nix (`nix develop` provides Go); Go downloads the
dependencies listed in `server/go.mod`:

```sh
cd server && go build -o ~/.local/bin/devtools-server .
```

Emacs needs to find it on `exec-path`, or set `devtools-server-program` to its
full path.  Emacs starts it on first use.

Passwords live in `~/.authinfo.gpg` (or `~/.authinfo`):

```
machine localhost port 54329 login dev password devpass
```

or in a file encrypted with sops, see [Secrets in sops files](#secrets-in-sops-files).

## Try it with the demo database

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

## Keys

The menu has the environment at the top and a submenu per module.

| Key        | Action                                            |
|------------|---------------------------------------------------|
| `C-c d e`  | Switch environment (menu stays open)              |
| `C-c d -e` | Environment for the next command only             |
| `C-c d p`  | Postgres submenu                                  |
| `C-c d h`  | HTTP submenu                                      |
| `C-c d H`  | History of queries and requests together (see [History](#history)) |

Postgres:

| Key         | Action                                            |
|-------------|---------------------------------------------------|
| `C-c d p p` | psql REPL for a connection                        |
| `C-c d p q` | Default query file of a datasource                |
| `C-c d p n` | Named query file of a datasource (new or existing) |
| `C-c d p f` | Find a query file of the environment by name or description |
| `C-c d p F` | Find a query file of any environment |
| `C-c d p s` | Find a query of the environment by its `--#` description |
| `C-c d p S` | Find a query of any environment by its description |
| `C-c d p h` | History of queries and exports (see [History](#history)) |

HTTP (see [HTTP](#http)):

| Key         | Action                                            |
|-------------|---------------------------------------------------|
| `C-c d h q` | Default request file of an HTTP API               |
| `C-c d h n` | Named request file of an HTTP API (new or existing) |
| `C-c d h f` | Find a request file of the environment by name or description |
| `C-c d h F` | Find a request file of any environment |
| `C-c d h s` | Find a request of the environment by its `##` description |
| `C-c d h S` | Find a request of any environment by its description |
| `C-c d h h` | History of requests (see [History of requests](#history-of-requests)) |

In a query file, a psql REPL or a result buffer, Postgres' `p`, `q`, `n`, `f`
and `s` use that buffer's environment rather than the current one, and `p`,
`q` and `n` offer its datasource as the default (`RET` picks it).  Likewise in
a request file or a response buffer for HTTP's `q`, `n`, `f` and `s`, `q` and
`n` offering its API.

To use another environment for one command without switching, set `-e` in
the menu first, then pick the command in a submenu: `C-c d -e local RET p f`
finds files in `local` (`C-c d -e local RET h s`, requests) while the current
environment stays as it is.  The menu shows which environment applies
(`For this command (default local)`, or `For this command: local` once set), so
does the submenu's heading (`Postgres  environment: local   for this command (-e)`),
and `-e` is unset again the next time the menu opens.

A prefix argument typed before `C-c d` does not reach the command you pick; type
it inside the submenu instead (`C-c d p C-u q` is the same as `C-c d p n`,
`C-c d h C-u f` as `C-c d h F`).

Each datasource (an entry under `:postgres`) has a default query file,
`<environment>/<datasource>.sql`, and as many named ones as you like,
`<environment>/<datasource>/<name>.sql`, all under
`devtools-sql-query-directory`.  Each file has its own session and its own
result buffer (`*SQL Result: prod/app*`, `*SQL Result: prod/app/cleanup*`).

A file's **description** is its first line when that is a comment.  A new named
file (`C-c d p n`) asks for one and writes it there (`-- Monthly revenue by customer`); edit
that line to change it.  `C-c d p f` lists the files with their descriptions,
so any word of either finds a file.  Every datasource's default file is
listed, even before it exists:

```
Query file [prod]:
app          (default file)
app/cleanup  Delete orphaned sessions older than 30 days
app/report   Monthly revenue by customer
```

A **query** gets a description of its own from a comment starting with `--#` on
the line above it:

```sql
--# Unpaid invoices of the month
select * from invoices where paid = false and issued >= date_trunc('month', now());
```

`C-c d p s` lists the described queries of the environment's files (`C-c d p S`: of
every environment) with where they are, so any word of either finds a query,
and goes to it.  Open files are read as they are, unsaved changes included.  A
`--#` first line describes its query, not the file.

```
Query [prod]:
Unpaid invoices of the month  app:12
Orders stuck in pending       app/cleanup:4
```

**The query at point** is what `C-c C-c` runs, `C-c C-e` exports and the bar
below marks, unless a region is active: the text between blank lines.  A query
with blank lines in it ends with a `--!` line; from its `--#` line to there, it
is one query wherever point is in it:

```sql
--# Monthly revenue
with paid as (
  select * from invoices where paid
)

select date_trunc('month', issued), sum(total) from paid group by 1;
--!
```

Without a `--!`, a `--#` query ends at the next blank line, as any other.  A
`--#` line also starts a new query and a `--!` line ends one, so queries written
right next to them don't run together.

**Parameters**: a query refers to them as `:name`, and they are replaced before it
runs (`C-c C-c`, `C-c C-e`).  Lines of their own give them values: DBeaver's
`@set name = value`, or `--@ name = value` (a comment, so the file stays plain
SQL).  Where the values come from:

- **Inside a `--#`…`--!` block**, its lines apply to that block when it runs, and
  to nothing else; nothing is kept.
- **Outside blocks**, a line applies to nothing by itself.  Run it on its own
  (`C-c C-c` with the cursor on it, or on a region holding only such lines) and it
  **binds** the parameter for that query file: nothing is sent, the header line
  shows what is bound (`ida=1 customer='acme'`), and every query referring to it
  uses that value until you change it, `@unset name` (run the same way), unbind
  them all with `C-c C-u`, or close the buffer.
- **A block's own lines win** over what is bound.

```sql
-- C-c C-c on the next line binds customer = 'acme' for this file
@set customer = 'acme'

-- Uses what is bound: 'acme'
select * from invoices where customer = :customer;

--# Last week's invoices of globex (the block's own value wins)
@set customer = 'globex'
select * from invoices where customer = :customer and issued >= now() - interval '7 days';
--!
```

- **The value is pasted as written**, the rest of the line after `=`: a string
  needs its quotes (`'acme'`), and an expression works too.  A trailing
  `-- comment` would be part of the value.  Names ignore case.
- **What is replaced.**  `:name` only in the SQL itself: not in string literals,
  quoted names or comments, and never in a `::` cast or an `a[lo:hi]` slice.
  DBeaver's other form, `${name}`, is not supported: it is sent as written.
- The `--@`, `@set` and `@unset` lines are not sent to Postgres.
- **A parameter without a value stops the run**: nothing is sent, and the
  message names what is missing, and says so when an `@set` for it outside a
  block has not been run yet.  There is no prompt.
- `C-c C-w` copies the text as written: the parameter lines inside what is
  copied go with it.
- The result buffer, the history and re-runs (`g`, the history's `r` and `e`)
  hold the query that ran, values in place, so running again repeats exactly
  that, even after the file changed or a value was unbound.  The history also
  keeps the text as written, for `RET` to find it in the file.

`--@@ name = value` lines are settings of devtools itself, kept apart from
parameters so that a setting and a parameter can share a name.  The one setting
so far is `timeout`, below.

**Timeouts** stop a query that runs too long.  The timeout of a run is, from
the strongest:

1. the one typed for that run with `C-c C-t`, which asks
   `Timeout for this run (default 30s): ` (the default being the one that would
   apply otherwise) and runs the query at point, or the region, once, as
   `C-c C-c` would (`C-u C-c C-t` for the pool);
2. a `--@@ timeout = 10min` line, scoped like a parameter: for the queries below
   it in the file, or for its `--#`…`--!` block only;
3. the connection's `:statement-timeout`, in its plist under `:postgres`;
4. the environment's `:statement-timeout`, in its profile (see
   [Customizing](#customizing));
5. otherwise, no limit.

A value is a duration as Postgres writes them, `500ms`, `30s`, `10min`, `2h`
or `1d`, or a number of seconds (`30`).  `0` or `none` means no limit, at any of
these levels: `--@@ timeout = none` lifts the environment's limit for the
queries below it, as `:statement-timeout "none"` does for one connection.  An
invalid value stops the run before anything is sent (or asked, for an export).

```sql
--@@ timeout = 2min
select * from orders where ...;

--# Yearly report: takes a while
--@@ timeout = 1h
select ...
--!
```

The timeout applies to `C-c C-c`, `C-c C-t`, `C-c C-e`, and to what runs again:
`g` and `e` in a result buffer, and the history's `r` and `e`, repeat the
timeout the run had, even if the file or profile changed since.
`devtools-sql-run-string` uses the connection's or environment's.  The result
buffer's header line shows it (`session  timeout 30s`), and the history keeps
it.

Once the time is up, devtools-server has Postgres cancel the statement, as
`C-c C-k` does, so the connection stays: a session keeps its temp tables and
`SET` changes, and a transaction it was in is left failed, for you to roll back.
The error says it was the timeout: `canceling statement due to statement timeout
(devtools timeout 30s)`.  Nothing is `SET` on the session for this, so its
`statement_timeout` stays as you left it.

A bar beside the lines of the query at point shows what would run, in the
environment's color (red in production unless set otherwise, see `:color`
under [Customizing](#customizing)).  `devtools-block-indicator` says where:
`margin` (a column of its own, the default), `fringe` (beside the line numbers,
shared with diff-hl, flymake and the like; terminals, having none, get the
margin) or nil.  `M-x devtools-block-cycle-indicator` switches every query
file between them, and every request file: they have the same bar (see
[HTTP](#http)).

In a query file (`devtools-sql-query-mode`):

| Key         | Action                                                       |
|-------------|--------------------------------------------------------------|
| `C-c C-c`   | Run the query at point (blank lines or `--#`…`--!`, see above), or the region, on the file's session; on an `@set`/`--@`/`@unset` line (or a region of them), bind or unbind those parameters instead |
| `C-u C-c C-c` | The same, on the connection pool                           |
| `C-c C-e`   | Run the query at point, or the region, and export all its rows to a file (see [Exporting](#exporting-results)); `C-u` for the pool |
| `C-c C-t`   | Run the query at point, or the region, once with a timeout you type (see Timeouts above; `0` or `none`: no limit); `C-u` for the pool |
| `C-c C-k`   | Cancel what this file is running: the query on its session, those it started on the pool, its exports |
| `C-c C-z`   | psql REPL for this file's connection                         |
| `C-c C-d`   | Describe the table at point (or an alias's table); with none there, pick one (see [Describing a table](#describing-a-table)) |
| `C-c C-u`   | Unbind every parameter bound in this file                    |
| `C-c C-w`   | Copy the query at point, or the region, to another query file (see below); `C-u` asks for an environment |
| `M-x devtools-sql-run-string` | Type a query and run it (outside a query file: pick a connection; runs on the pool) |
| `C-M-i`     | Complete table and column names (corfu, company, etc.)       |
| `M-x devtools-sql-refresh-schema` | Reload the names offered for completion |

`C-c C-w` copies the query at point (or the region) to another query file, to
run it in another environment, say.  With a query file shown in another window,
it goes there, after the query at point in it; with several shown, you pick one.
With none, or with `C-u`, you pick an environment and it goes to the same file
there (`local/app/report.sql` → `prod/app/report.sql`, opened or created): after
the query at point if the file was open, else at its end.  You are left on the
copy, highlighted, ready for `C-c C-c`.

Queries run through devtools-server; with several statements, every
statement's result is shown, in order (see the result buffer below).

- **Session** (default): each query file has a connection of its own, opened on
  its first run and closed when the buffer is killed.  `SET`, temp tables and
  transactions carry over between runs, like a psql session; the header lines
  show "in transaction" or "transaction failed", so an open transaction on
  prod is hard to miss.  A session runs one query at a time: while it is busy,
  `C-c C-c` refuses and `C-u C-c C-c` runs on the pool instead, or `C-c C-k`
  cancels it.  If the server
  stops, the session and its state are gone; the next run says so and starts
  a new one.
- **Pool**: each run borrows a connection, which is reset (`DISCARD ALL`)
  before going back, so `SET`, temp tables and read-only changes last for that
  run only, and a transaction left open is rolled back.

`C-c C-k` in a query file, or `k` in its result buffer, cancels a running query:
Postgres stops the statement, which fails with "canceling statement due to user
request".  The connection stays, so a session keeps its temp tables and `SET`
changes; a transaction it was in is left failed, for you to roll back.

### When the profile or password changes

Each run picks up the connection as the profile defines it now.  The server
connection is brought up to date at the start of an interactive run (`C-c C-c`,
`g`, `devtools-sql-refresh-schema`), never by background work such as loading
completion names:

- **Only the password changed** (authinfo): it is checked and used for new
  connections; the pool and sessions stay, with their state.
- **Other settings changed** (host, port, user, database, read-only): this needs
  a new connection, which closes the connection's sessions.  If none holds
  state, that happens without asking.  Otherwise you are asked first, with what
  would be lost (open or failed transaction, temp tables, `SET` changes,
  prepared statements, cursors, `LISTEN` channels, advisory locks, a running
  query):

  ```
  Settings of local/app changed (read-only: off → on).  Reopening loses:
    app.sql: open transaction, temp table notes
  Reopen now? (y or n)
  ```

  Answering no keeps the current connection, with its old settings, and asks
  again on the next run.

With `devtools-mode` on, setting `devtools-profiles` (`C-M-x` on your profiles,
loading them, Customize) reports at once which open connections it changes,
without touching them:

```
devtools: local/app settings changed (read-only: off → on); the next run reopens it, asking first if a session holds state
```

Set `devtools-sql-query-files-use-session` to nil to run on the pool by
default; `C-u` then picks the session.  The result buffer's header line says
which one ran the query.  On a read-only connection, write with
`BEGIN READ WRITE; ...; COMMIT;` in one run (or, in a session, `SET
default_transaction_read_only = off`, which lasts for that session).

Production connections are read-only by default
(`devtools-sql-read-only-in-production`), unless their `:read-only` is nil.  On
one that is not read-only, a query that may write (anything but `SELECT`,
`WITH`, `SHOW`, `EXPLAIN`, `VALUES` or `TABLE` without a write inside, the
reads of `devtools-sql-result-allow-rerun`) asks first, however it runs:
`C-c C-c`, `devtools-sql-run-string`, `g`, an export (before the file is asked
for) or the history's `r` and `e`.  Answering no sends nothing:

```
Run this write on prod/writer: delete from orders where status = 'void' …? (y or n)
```

Read-only connections don't ask, since Postgres refuses the write anyway, and
nor do other environments.  `devtools-sql-confirm-production-writes` turns it
off.

NULL shows as `[NULL]`, distinct from an empty string, and errors show the
failing line with a caret, plus Postgres' detail and hint.

### Completion

Tables and columns load in the background from devtools-server when a query
file opens (cached per environment and connection), and reload after a
successful `CREATE`, `ALTER` or `DROP`.  What is offered depends on what comes
before point:

| Before point      | Candidates                                            |
|-------------------|-------------------------------------------------------|
| `orders.`         | Columns of `orders`                                   |
| `o.`              | Columns of the table aliased `o` in the statement     |
| `sales.`          | Tables of the schema `sales`                          |
| anything else     | Columns of the statement's tables, then all tables    |

Tables outside `public` are offered qualified (`sales.leads`).  Annotations show
the column type, or whether a name is a table or a view.  Only tables your user
can see in `information_schema` are listed.

### Describing a table

`C-c C-d` describes the table whose name is at point: `orders`, `sales.leads`,
`"Mixed Case"`, or an alias (`o` in `from orders o`), which stands for its table
as in completion; on a column (`o.total`), its table.  With no table name at point,
it asks for one, offering the connection's tables.  `*SQL Table: local/app/orders*`
shows its kind and comment, its columns (type, nullable, default, comment), primary
key, indexes, check constraints and the foreign keys going out of it and pointing
at it:

```
public.orders  table
One per checkout

Columns
  Column       Type                      Nullable  Default                             Comment
  id           integer                   not null  nextval('orders_id_seq'::regclass)
  customer_id  integer                                                                 Who ordered

Primary key
  (id)  orders_pkey

Indexes
  CREATE UNIQUE INDEX orders_pkey ON public.orders USING btree (id)

Check constraints
  orders_id_positive  CHECK ((id > 0))

Foreign keys
  orders_customer_id_fkey  (customer_id)  →  customers (id)  ON DELETE CASCADE

Referenced by
  lines_order_id_fkey  lines (order_id)  →  (id)
```

There, `RET` on a foreign key describes the other table in its place, `g` reloads
and `q` closes the window, or goes back to the table shown before.  A view shows
its definition instead of keys and indexes.

### expand-region

With [expand-region](https://github.com/magnars/expand-region.el) installed,
`er/expand-region` knows SQL's structure in every `sql-mode` buffer.  After
words, names, strings and parentheses it selects the **item** (a list element or
condition, between commas, `AND`/`OR`, `ON`/`USING` and clause keywords), the
**clause** (`where ...`, `left join ... on ...`, `group by ...`), the
**statement** (up to its `;`, without the comments above it), then the **block**
`C-c C-c` runs, then the buffer.  From `customer_id`:

```
customer_id → o.customer_id → c.id = o.customer_id
→ left join customers c on c.id = o.customer_id → the statement → the block
```

Items and clauses work inside parentheses too, so a subquery has its own.

`CASE ... END` is a unit too.  Outside, nothing in it splits an item or ends a
clause, like parentheses.  Inside, it has its own steps: the item (between
`CASE`, `WHEN`, `THEN`, `ELSE`, `END`, commas and `AND`/`OR`), the condition or
result, the branch (`WHEN ... THEN ...` or `ELSE ...`), then the whole
`CASE ... END`, then the item around it.  From `'paid'` in
`case when o.status = 'paid' and o.total > 10 then 'ok' else 'no' end as label`:

```
'paid' → o.status = 'paid' → o.status = 'paid' and o.total > 10
→ when o.status = 'paid' and o.total > 10 then 'ok' → case ... end
→ case ... end as label → the clause → the statement → the block
```

A `CASE` nested in another, in parentheses, or holding them works the same; an
`END` closes the last `CASE` still open.

Keywords in strings, comments and `"quoted"` names don't count, nor after a dot
(`t.end`), nor the `AND` of a `BETWEEN` or the `WITH` of
`timestamp with time zone`.  devtools doesn't load expand-region: the steps are
added once it is loaded.

The result buffer starts with the query that ran, collapsed to its first line
and followed by where it is in its file; `TAB` shows the whole query (with SQL
highlighting) or hides it again, and `RET` on it goes to the query in its file:

```
▸ select id, customer, total…   report.sql:12

| id | customer |  total |
|----+----------+--------|
|  1 | acme     | 120.50 |
```

With several statements, every result follows, in order, each under a heading
with its position and how many rows it has; one without rows (an `UPDATE`, a
`CREATE`) has its command tag instead, and is its heading alone.  When a result
holds more than `devtools-sql-result-max-rows` rows (which applies to each
result), its heading says how many show:

```
▸ select count(*) from orders; update orders set status = status; select…

1/3  1 row
| count |
|-------|
|     3 |

2/3  UPDATE 3

3/3  first 1000 of 1500 rows
| id | customer |
...
```

`M-n` and `M-p` move between them.  The table keys (moving, marking, copying) work
on the table at point; point starts on the first row of the first table, so the
results read from the top.  Marks belong to their table: `w` copies the marked
cells of the table at point, and the header line counts them, along with the
rows of the result at point (`result 3/3: first 1000 of 1500 rows`).  If a
statement fails, the run shows only the error, as with one statement.

`M` fetches more rows: each result may then show `devtools-sql-result-max-rows`
rows more (`first 2000 of 2500 rows`), or N times as many with a prefix
argument (`M-3 M`).  The server keeps no cursor, so the query runs again, on
the same session or pool, and only if `g` could run it
(`devtools-sql-result-allow-rerun`; a query that may change data is refused).
As in DBeaver, only the rows after those shown are sent, and added to them; if
the results no longer line up (other statements or columns), the query runs
again for all of them.  Point stays on the same cell; marks are cleared, since
the rows may come back in another order.  `g` keeps the larger limit; a run from the file starts again
from `devtools-sql-result-max-rows`.  When every result shows all its rows, `M`
only says so.

In a result buffer (`devtools-sql-result-mode`):

| Key       | Action                                                        |
|-----------|---------------------------------------------------------------|
| `n` / `p` | Down / up one row, same column                                |
| `f` / `b` | Right / left one column                                       |
| `M-n` / `M-p` | Next / previous result, with several statements: its first row, or its heading if it has no rows |
| `m`       | Toggle the mark on the cell; with a region, mark the block    |
| `C`       | Mark the column (header excluded)                             |
| `U`       | Clear all marks, in every table                               |
| `w`       | Copy the marked cells of the table, or the cell at point; after an error, the error message |
| `W`       | Copy the row                                                  |
| `N`       | Copy NULL as nothing / as `NULL`                              |
| `H`       | Copy column names too                                         |
| `D`       | Choose the delimiter between copied cells                     |
| `e`       | Export the result at point (on the query, the last one with rows) to a file; `C-u e`: only the rows fetched |
| `g`       | Run the query again; by default only queries that read (`devtools-sql-result-allow-rerun`) |
| `M`       | Fetch more rows: run the query again showing `devtools-sql-result-max-rows` more rows of each result (N batches with a prefix argument) |
| `k`       | Cancel the query while it runs (`k` and `?` work before the result arrives) |
| `TAB`     | Show or hide the whole query                                  |
| `RET`     | On the query: go to it in its file                            |
| `q`       | Close the window                                              |
| `?`       | Menu with all of the above (like magit's `?`); what can't work now is faded, such as the table commands while the query runs or after an error |

NULL shows as `[NULL]`, an empty string as an empty cell.  Org tables cannot
hold `|` or newlines, so those show (and copy) as `¦` and `↵`.

### Exporting results

`C-c C-e` in a query file and `e` in a result buffer ask for a format, a file
(`<environment>-<datasource>[-<name>].<format>`, in `devtools-sql-export-directory`
at first, then where the previous export went) and, for SQL, a table:

- **csv**: a header line, then one line per row, quoted as RFC 4180 says.  NULL
  is an empty field, an empty string `""`.
- **sql**: one `INSERT INTO <table> (...) VALUES (...);` per row.  The table
  offered is the one after the query's `FROM`.  Numbers and booleans are left
  unquoted, everything else is a string literal.

Values are written as Postgres sent them, `|` and newlines included.  With
several statements, the rows of the last one that returns rows are exported:
`begin; select ...; commit` exports the `SELECT`.

From a query file, the query runs with no result buffer, and devtools-server
writes the rows to the file as they arrive (`query/export`), so they never pass
through Emacs.  `devtools-sql-result-max-rows` does not apply, a `LIMIT` in the
query does.  The server writes a temporary file next to the target and renames
it once the query succeeded: a failed run, or one with no statement returning
rows, leaves the file as it was; so does cancelling it with `C-c C-k`.

From a result buffer, `e` exports the result at point (on the query, the last
one with rows); with several, each behaves as if it were alone, and the prompts
name it (`all 12 rows of result 2/3`).  When the buffer holds all of its rows,
Emacs writes them as they are.  When it holds only the first ones, the query
runs again through `query/export`, which writes that result's rows, on the same
session or pool, and only if `g` could run it (`devtools-sql-result-allow-rerun`);
`C-u e` writes the rows already fetched instead.

### History

With `devtools-mode` on, every query run (`C-c C-c`, `g`,
`devtools-sql-run-string`) and every export is recorded: when, where (environment,
datasource, query file and line, session or pool), how long, its timeout, how
many rows, the statements' command tags or the error, the query itself, its
description (its `--#` line, if any) and, for exports, the format, file and table.
`C-c d p h` lists them, newest first, in `*SQL History*`, the description in a
column of its own, before the query (which leaves its `--#` and `--!` lines out):

| Key   | Action                                                              |
|-------|---------------------------------------------------------------------|
| `n` / `p` | Next / previous entry; while `v` shows an entry, show this one instead |
| `RET` | Go to the query in its file (found by its text, else its old line)  |
| `v`   | Show the whole entry and query                                      |
| `r`   | Run the query again, on its file's session if it ran on one        |
| `w`   | Copy the query                                                      |
| `o`   | Open the exported file                                              |
| `e`   | Export again, to the same file, format and table                    |
| `s` / `E` / `x` | Filter by text, by environment, exports only              |
| `c`   | Clear the filters                                                   |
| `k`   | Delete the entry                                                    |
| `D`   | Delete the whole history                                            |
| `g`   | Refresh                                                             |
| `?`   | Menu with all of the above                                          |

`r` and `e` run only what `g` would (`devtools-sql-result-allow-rerun`): by
default, not a query that may change data; `RET` takes you to it instead.  They
run with the timeout the entry had, if any (`v` shows it).

In the buffer `v` opens, `RET` goes to the query in its file and `n` / `p` (or `M-n` / `M-p`)
show the next (older) / previous (newer) entry of the list, filters included;
the list follows.

The history is saved in `devtools-sql-history-file`, one entry per line, and
keeps the newest `devtools-sql-history-size` entries (1000; 0 records nothing).
It holds the queries' text, literals included, so the file is created readable
by you only.

HTTP requests have a history of their own, `C-c d h h` (`*HTTP History*`, see
[History of requests](#history-of-requests)), and `C-c d H` lists both
together, newest first, in `*Devtools History*`:

| View                 | Key         | Command                 | Buffer               |
|----------------------|-------------|-------------------------|----------------------|
| Queries and exports  | `C-c d p h` | `devtools-sql-history`  | `*SQL History*`      |
| HTTP requests        | `C-c d h h` | `devtools-http-history` | `*HTTP History*`     |
| Both, merged by time | `C-c d H`   | `devtools-history`      | `*Devtools History*` |

The keys are the same in the three lists, and so is the Description column, empty
for a query or request without one (`s` finds descriptions too).  In the combined
one, a Kind column says `SQL` or `HTTP`, and each key acts on the entry at point as its own list
would: `RET` goes to the query or the request, `r` runs the query or sends the
request again, `w` copies either, `k` deletes it from its own history.  `o`, `e`
(and the `x` filter) are about exports of queries: on a request, `?` shows them
faded and they say so.  `D` there deletes both histories.  `v` shows an entry of
either kind, and `n` / `p` in that buffer go through the combined list.
Deleting or recording an entry refreshes every history list open.

## HTTP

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
  auth-source, see [Secrets in sops files](#secrets-in-sops-files).

`C-c d h q` opens an API's default request file, `<environment>/<api>.http`, and
`C-c d h n` a named one, `<environment>/<api>/<name>.http` (asking for a
description, its first line `# …`, when new), under
`devtools-http-request-directory`.  Each file has its own response buffer
(`*HTTP Response: staging/api*`, `*HTTP Response: staging/api/orders*`).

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

In a request or response buffer they look in that buffer's environment, and
`-e` picks another one for once (`C-c d -e prod RET h f`); a prefix argument
(`C-c d h C-u f`) looks in every environment.

**Parameters** work as in query files, written `{{name}}` (`:name` would clash with
`host:8080` and JSON), in the URL, headers and body:

- `#@ name = value`, the comment form like `--@`, or REST Client's
  `@name = value`.  The value is the rest of the line, as written (no quotes needed).
- **Inside a block**, they apply to that request when it is sent, and nothing is kept.
- **Outside blocks**, a line applies to nothing by itself: `C-c C-c` on it (or on a
  region holding only such lines) **binds** it for the file, shown in the header
  line, until `@unset name` (run the same way), `C-c C-u` or the buffer goes.
  Unlike REST Client, `@id = 42` at the top of the file is not used until you run it.
- A block's own lines win over what is bound; a parameter without a value stops
  the request, naming it.  `{{$guid}}` and other non-names are sent as written.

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

| Key       | Action                                                          |
|-----------|-----------------------------------------------------------------|
| `C-c C-c` | Send the request of the block at point; outside blocks, on a parameter line (or a region of them), bind or unbind those parameters |
| `C-c C-t` | Send it once with a timeout you type (`0` or `none`: no limit)  |
| `C-c C-k` | Cancel what this file is sending                                |
| `C-c C-u` | Unbind every parameter bound in this file                       |

The response buffer shows the status line, the number of headers (`h` shows
them), and the body: JSON indented and highlighted (only whitespace changes, so
`1.10` stays `1.10`), anything else as it came, a binary body by its size.  Its
header line has the request, the status, the time taken, the size and the
timeout.  Redirects are followed; bodies over `devtools-http-max-body-size`
(10 MB) are cut, and say so.

In a response buffer (`devtools-http-response-mode`):

| Key   | Action                                                              |
|-------|---------------------------------------------------------------------|
| `?`   | Menu of these commands; those that would not work now are faded     |
| `RET` | Go to the request's block in its file (its `##` line)               |
| `g`   | Send the same request again, with the same parameter values, its function calls made again |
| `k`   | Cancel it while it runs                                             |
| `h`   | Show or hide the headers                                            |
| `w`   | Copy the body, as shown (JSON indented); the region instead, if active; after an error, the error message |
| `W`   | Copy the whole response: status line, every header (shown or not), a blank line and the body |
| `q`   | Quit                                                                |

`RET` follows the block through the edits made since while its file stays open;
otherwise it goes to the line the block was on, or finds it by its text, saying
so if it moved or changed since it was sent.  A binary body is never copied:
`w` says so, and `W` copies the status line and headers only.

### Functions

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
- `devtools-http-functions` gives some functions a short name, looked up first:
  - `{{(authinfo)}}`: the auth-source secret of the host (and port) the request
    goes to, as `:auth` takes it, in a header or the body;
    `{{(authinfo "HOST")}}` or `{{(authinfo "HOST" "LOGIN")}}` for another one.
    Without one, the error gives the authinfo line to add.  In Elisp,
    `devtools-http-authinfo`.
  - `{{(sops "KEY")}}`: the value at `KEY` in `devtools-sops-file`, or
    `{{(sops "KEY" "FILE")}}` in another sops file, see
    [Secrets in sops files](#secrets-in-sops-files).  In Elisp,
    `devtools-sops-secret`.
  - `{{(setting "base-url")}}`: a setting's value in force, after overrides,
    such as the base URL in a body (`{{base-url}}` would be a parameter).  In
    Elisp, `devtools-http-setting`.
  - `{{(value "client-id")}}`: a value of the API's `:values`, see below;
    `{{(value "client-id" "auth")}}` for another API of the environment.  In
    Elisp, `devtools-http-value`.
- A function sees the request: `(devtools-http-parameter "client")` (the block's
  value, else the bound one, or nil), `(devtools-http-setting "base-url")`, and
  the variable `devtools-http-context`, a plist with `:profile`, `:api`,
  `:method`, `:url`, `:parameters`, `:settings` and `:template` (the request
  before its calls).
- `devtools-http-fetch` sends a request and waits for it, through devtools-server
  like any request (same TLS, timeouts, redirects): `:method` (POST with a body,
  else GET), `:url` (a relative one is joined to the request's base URL, after
  overrides), `:headers` (an alist), `:body`, or `:form` (an alist, sent
  URL-encoded) or `:json-body` (sent as JSON), `:timeout` (seconds or a duration,
  30s by default) and `:insecure`.  It returns `(:status :headers :body :json)`,
  `:json` being the body parsed (hash tables) when it is JSON.  Any status is
  returned; a network error signals one.  `C-g` stops it.

**Where functions live.**  `functions.el` in `devtools-http-request-directory`,
next to the environments' directories, is loaded when a call needs a function:
the first time, and again whenever it changed, so editing it needs no reload
(`devtools-http-functions-file` names another file).  It is shared by every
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

### History of requests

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
in `*HTTP History*` (`C-c d H` with the queries, see [History](#history)), the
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
request's own headers are kept, so not the API's `:headers`, nor the
`Authorization` its `:auth` adds from auth-source.  The URL shown and kept is the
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

## Secrets in sops files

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

## devtools-server

Emacs and the server talk JSON-RPC 2.0 over the server's stdin/stdout, framed
like LSP (`Content-Length` headers).  Methods so far:

| Method             | Purpose                                                    |
|--------------------|------------------------------------------------------------|
| `initialize`       | Server name, version and drivers                           |
| `connection/open`  | Open (or replace) a pool: driver, host, port, user, password, database, readOnly, poolSize; replacing closes its sessions, but when only the password changed, it is checked and used for new connections, and the pool and sessions stay |
| `connection/close` | Close a pool and its sessions                              |
| `session/open`     | Open a session on a connection: a connection of its own, with the pool's settings |
| `session/close`    | Close a session                                            |
| `session/state`    | What a session holds: transaction state, SET changes, temp tables, prepared statements, cursors, LISTEN channels, advisory locks |
| `query/execute`    | Run SQL on the pool, or on a session; every statement's columns, rows (text, NULL as null) or command tag, plus `txStatus` (idle, transaction, failed) for sessions.  At most `maxRows` rows of each, after its first `skipRows` (to fetch the next ones).  An optional `runId`, chosen by the client, lets `query/cancel` stop it.  An optional `timeoutMs` (0: no limit) cancels the statements once they have run that long, the same way, keeping the connection; the error then says `canceling statement due to statement timeout (devtools timeout 30s)` |
| `query/export`     | Run SQL on the pool, or on a session, and write the rows of the last statement that returns rows (or of statement `result`, from 1) to `file` as `csv`, or as `sql` INSERTs into `table`; replies `exported`, `rows`, every statement's command tag and `txStatus`.  Takes a `runId` and a `timeoutMs` too |
| `query/cancel`     | Cancel the run `runId` with a Postgres cancel request, which keeps the connection (and a session's state); the run fails with SQLSTATE 57014.  For `http/send`, the request is abandoned and fails with `request cancelled`.  Replies `cancelled`, false if no such run is going on |
| `http/send`        | Send an HTTP request: `method`, `url`, `headers` (`[name, value]` pairs), `body`, `insecure` (skip TLS checks), `maxBodyBytes`, plus `runId` and `timeoutMs` as for queries.  Follows redirects; replies `status`, `statusText`, `proto`, `headers`, `body` (base64 with `binary` when not UTF-8), `size`, `truncated`, `elapsedMs` and the `url` that answered |
| `schema/describe`  | Tables and views of a connection, with their columns and types, for completion |
| `schema/table`     | One table or view of a connection, by schema (none: the search_path) and name: kind, comment, columns (type, nullable, default, comment), primary key, indexes, check constraints, foreign keys going out and pointing in, a view's definition |

Errors carry Postgres' SQLSTATE, detail, hint and position in `data` (and
`txStatus` for sessions).  A session runs one query at a time (a second one
gets a "busy" error); one whose connection dies is reported lost, never
silently replaced.

| Command                        | What it does                                   |
|--------------------------------|------------------------------------------------|
| `M-x devtools-server-events`   | Show the JSON-RPC messages exchanged           |
| `M-x devtools-server-stop`     | Stop the server, closing every connection; the next query starts it again |

The server's own log is in `*devtools-server stderr*`.

## Customizing

`M-x customize-group RET devtools`. Highlights:

- `devtools-profiles`: environments and their connections.  `:color` gives an
  environment's name its color wherever it shows (mode line, menu, header lines,
  history, the query bar): bold, and as the background in production.  `:face`
  takes a face or attributes instead, for full control:

  ```elisp
  (staging :color "orange" :postgres (...))
  (prod    :production t :color "#d33682" :postgres (...))
  (demo    :face (:foreground "white" :background "purple" :weight bold)
           :postgres (...))
  ```

  Without either, the names use the faces `devtools-profile` and
  `devtools-production`.  Where you pick an environment (`C-c d e`, `-e`,
  `C-u C-c C-w`, the history's `E`), names are underlined in their `:color`, or
  in the background of their `:face` (its foreground if it has none); the others
  stay plain.  Only `:production` makes an environment production
  (read-only sessions, writes confirmed on writable ones, the red `production`
  tag when picking one); colors don't.

  `:statement-timeout` limits how long a query of the environment may run, and
  the same key in a connection plist overrides it for that connection (`0` or
  `"none"` there: no limit); a `--@@ timeout` line or `C-c C-t` overrides both
  (see Timeouts under [Keys](#keys)):

  ```elisp
  (prod :production t :statement-timeout "30s"
        :postgres ((:name "app" ...)
                   (:name "warehouse" :statement-timeout "10min" ...)))
  ```
- `devtools-display-rules`: where devtools buffers open (`display-buffer-alist` format).
- `devtools-sql-read-only-in-production`: production sessions start read-only.
- `devtools-sql-confirm-production-writes`: ask before a query that may write
  runs on a production connection that is not read-only (default t).
- `devtools-sql-query-files-use-session`: query files run on a session (default) or the pool.
- `devtools-sql-query-directory`: where query files are saved.
- `devtools-sql-result-max-rows`: rows shown for each result in a result buffer
  (default 1000), and how many more `M` fetches.
- `devtools-sql-result-query-expanded`: show the whole query at first (default: its first line).
- `devtools-sql-result-allow-rerun`: which queries `g` runs again: `reads` (default:
  SELECT, WITH, SHOW, EXPLAIN, VALUES, TABLE without a write inside), `all`, or nil
  (off).  A function called from a SELECT can still have side effects (`nextval`).
- `devtools-sql-result-copy-delimiter`, `-copy-header`, `-copy-null-as`: copy defaults.
- `devtools-sql-export-directory`: where the first export of a session is offered.
- `devtools-sql-history-file`, `devtools-sql-history-size`: where the history is
  saved and how many entries it keeps.
- `devtools-block-indicator`: where the bar beside the query, or the request,
  at point is drawn (`margin`, `fringe` or nil).
- `devtools-http-request-directory`: where request files are saved.
- `devtools-http-max-body-size`: how much of a response body is read (10 MB).
- `devtools-http-response-show-headers`: show response headers at first (default: hidden).
- `devtools-http-response-format-max-size`: largest JSON body indented and highlighted (1 MB).
- `devtools-http-functions-file`: the functions file for `{{(…)}}` (default
  `functions.el` in `devtools-http-request-directory`).
- `devtools-http-functions`: short names of functions for `{{(…)}}` calls (`authinfo`, `sops`, `setting`, `value`).
- `devtools-sops-file`: the sops file `(sops KEY)` looks in;
  `devtools-sops-try-first`: `gpg` (the default) or `age`, the key tried first for a file encrypted for both;
  `devtools-sops-age-key-file`: the age key file (default: sops's own);
  `devtools-sops-program`: the sops program.
- `devtools-http-history-file`, `devtools-http-history-size`: where the history
  of requests is saved (`devtools/http-history.eld`, next to the history of
  queries) and how many entries it keeps.
- Faces `devtools-profile` / `devtools-production` / `devtools-sql-result-*` /
  `devtools-block` / `devtools-block-production` / `devtools-block-invalid` /
  `devtools-http-status-*`.
- Menu entries: `transient-append-suffix`, `transient-suffix-put`, etc.

## Nix

| Command           | What it does                                              |
|-------------------|-----------------------------------------------------------|
| `nix develop`     | Shell with `psql`, the Postgres server for the demo DB, and Go |
| `nix flake check` | Byte-compiles and runs the Emacs tests against a throwaway DB (tests needing devtools-server are skipped) |
| `nix build`       | Builds the package with the flake's Emacs                 |

To install it through Nix with your own Emacs, add `overlays.default` to your
nixpkgs and use `emacsPackages.devtools` (or `epkgs.devtools` in
`emacsWithPackages`).  `packages.default` is compiled for the flake's Emacs,
which may differ from yours.

## Tests

```sh
nix flake check                                  # Emacs tests, hermetic, without the server
./run-tests.sh                                   # unit tests, using your elpaca packages
nix develop -c bash -c 'scripts/demo-db.sh start && DEVTOOLS_PG_PORT=54329 ./run-tests.sh'
(cd server && DEVTOOLS_PG_PORT=54329 go test ./...)   # server tests
```

`run-tests.sh` builds devtools-server when Go is available, so the Emacs
tests can run queries end to end.  `nix flake check` cannot download Go
modules in its sandbox, so those tests are skipped there.
