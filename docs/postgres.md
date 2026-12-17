# Postgres

Each environment lists its Postgres connections, or datasources, under `:postgres`:

```elisp
(:name "app" :host "localhost" :port 5432 :user "dev" :database "app")
```

- `:read-only` overrides `devtools-sql-read-only-in-production` for that
  connection, see [Read-only connections and production](#read-only-connections-and-production).
- `:statement-timeout` overrides the environment's, see [Timeouts](#timeouts).
- The password comes from auth-source (`~/.authinfo.gpg`), matched on host, port
  and user, or from a sops file with `:password (sops "KEY")`, see
  [Secrets in sops files](sops.md).  Without one, psql asks for it.

A query file runs its queries through devtools-server and shows the rows in a
result buffer; `C-c d p p` opens a psql REPL instead.

## Keys

| Key         | Action                                            |
|-------------|---------------------------------------------------|
| `C-c d p p` | psql REPL for a connection                        |
| `C-c d p q` | Default query file of a datasource                |
| `C-c d p n` | Named query file of a datasource (new or existing) |
| `C-c d p f` | Find a query file of the environment by name or description |
| `C-c d p F` | Find a query file of any environment |
| `C-c d p s` | Find a query of the environment by its `--#` description |
| `C-c d p S` | Find a query of any environment by its description |
| `C-c d p o` | Go to another open query file, of any environment (see [Open files](environments.md#open-files)) |
| `C-c d p h` | History of queries and exports (see [History of queries](#history-of-queries)) |

## Query files

Each datasource (an entry under `:postgres`) has a default query file,
`<environment>/<datasource>.sql`, and as many named ones as you like,
`<environment>/<datasource>/<name>.sql`, all under
`devtools-sql-query-directory`.  Each file has its own session and its own
result buffer (`*SQL Result: prod/app*`, `*SQL Result: prod/app/cleanup*`),
which every run from the file reuses; `C-u C-u C-c C-c` runs into a new one
instead (see [Temporary result buffers](#temporary-result-buffers)).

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

In a query file, `C-S-o` (`devtools-imenu`) goes to a query of that file, as to
a symbol elsewhere: its `--#` descriptions, in order, each at its line, whether
SQL follows it or not (a `--#` line alone works as a heading).  Queries without
one aren't listed.  It is `consult-imenu` with consult, else `imenu`; unsaved
changes count.

To go back to a file already open, `C-c d E` (`C-c C-o` in a query file) lists
the other open files of the environment, query and request files, and `C-c d p o`
(`C-u C-c C-o`) the open query files of every environment, with their
descriptions too; `C-c d o` goes back to the file shown before.  See
[Open files](environments.md#open-files).

## The query at point

**The query at point** is what `C-c C-c` runs, `C-c C-e` exports and the bar
below marks, unless a region is active: the text between blank lines, or the
statement at point in it (see below).  A query with blank lines in it ends with
a `--!` line; from its `--#` line to there, it is one query wherever point is in
it.  Once a run from a region starts (`C-c C-c`, `C-c C-s`, `C-c C-t`, `C-c
C-e`, or binding its parameter lines), the region goes, so the next `C-c C-c`
runs the query at point again; a run that stops before it starts (a parameter
without a value, say) leaves it, to fix and run again:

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

Statements written right next to each other are split at their `;`: the query
at point is the statement around point, from the end of the one before to its
own `;`, with the comment lines right above it.  Past the `;` that ends a line
(blanks or a `--` comment) is still that statement:

```sql
select * from a;
-- point anywhere on the next three lines runs only this one
select * from b
 where x = 1;
select 1; select 2;   -- on one line, by column
```

A `;` in a string, a `"quoted"` name, a comment or a `$$`…`$$` body doesn't
count, so a function stays whole.  A query starting with a `--#` line is never
split (but see `C-c C-s` below), nor a region: to run several statements at
once, mark them so.  `@set` and `@unset` lines don't count either, and `C-c C-c`
on one still binds it.

**One statement of a `--#` query.**  `C-c C-s` runs only the statement at
point, even in a query starting with a `--#` line, which `C-c C-c` runs whole:
between its `--#` line and its `--!` line, the statements are split at their
`;` as above.  The query's parameter lines, its `--@@ timeout` and `--@@
datasource`, and the parameters bound in the file apply to the statement as
they do when the whole query runs:

```sql
--# Orders of a customer
--@ customer = 'acme'
--@@ ds = reporting
select * from customers where name = :customer;

-- C-c C-s on this line or the next two runs only this one, on reporting
select * from orders
 where customer = :customer;
--!
```

- Only the statement is highlighted, and the result buffer and the history
  have it at its own line: `RET` there goes to it.
- The comment lines right above the statement go with it, as above.  The
  query's `--#` and `--!` lines, its parameter and `--@@` lines and its blank
  lines belong to no statement: there, or on comments only, `C-c C-s` says
  there is no statement at point.  On a parameter line it binds nothing, inside
  a query or not: that is `C-c C-c`.
- Outside `--#` queries, it runs the statement `C-c C-c` runs; with a region,
  the region, as `C-c C-c` does.  `C-u C-c C-s` runs on the pool, as `C-u C-c
  C-c`.
- The bar still marks what `C-c C-c` runs.

## Several queries in a region

A region holding at least one whole `--#`…`--!` block and another query (a
second block, or a statement outside blocks) runs **each query on its own**,
one after the other, in order, as `C-c C-c` on it would:

```sql
--# Latest order
select id from orders order by id desc limit 1;
--!

--# Its lines, on the reporting datasource
--@@ ds = reporting
--@ id = {{(result last 0 "id")}}
select * from order_lines where order_id = :id;
--!

select count(*) from customers;
```

- Each block is one query; between blocks, the text splits as the query at
  point does (paragraphs, then `;` statements), each statement a query of its
  own.  A block the region cuts is the part of it inside the region.
- Each query has its own parameters (its block's `@set`/`--@` lines, then
  those bound for the file) and its own settings (`--@@ datasource`,
  `--@@ timeout`, its block's or the file's, as for `C-c C-c`).  Parameter
  lines outside blocks are neither run nor bound: bind them first with `C-c C-c`
  on them, as usual.
- The calls in a query's parameters, `{{(…)}}`, are made right before it runs,
  so `{{(result last …)}}` sees the result of the query before it.  Missing
  parameters, unknown datasources and other mistakes found by reading the file
  stop the run before anything runs, and the message gives the query's line.
- Each runs on the file's session, or on the pool with `C-u C-c C-c`, like
  `C-c C-c`; one on another datasource runs on that datasource's pool.
- On production, the writes among them are confirmed once, before anything
  runs: `Run 2 writes on prod/app: delete …; update …?`.
- They stop at the first error: the results so far stay, the error shows under
  the failing query, and the rest show `Not run: query 2 failed`.  `k` in the
  result buffer cancels the query running, and the rest do not run.

The result buffer shows every query, collapsed to its first line with where it
is in its file (`→ reporting` when another datasource ran it), each followed by
its results, as soon as it ends; the header line is about the query at point
(its datasource, its results, number and time, when it ran, session or pool,
timeout), and
`M-n`/`M-p` go through the results of all of them.  `TAB` on a query shows it
whole, `RET` goes to it in its file.  `g` runs them all again, each with the
SQL it ran (its parameters' values as they were), on what it ran on; `M`
fetches more rows of the query at point only, running it alone; `e` exports
the result at point, running its query again on its datasource when it needs
all rows.  Each query is one entry in the history, and each result set gets its
own number.  `C-c C-t` on such a region asks for one timeout for all of them;
left empty, each keeps its own.  `C-c C-e` exports what the region runs as one
text, as before.

A region with no whole block, or with a single block and nothing else, runs as
one text, as it always did.

## Parameters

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
  uses that value until you change it, `@unset name` (run the same way),
  **unbind** it (see below), or close the buffer.
- **Unbinding.**  `C-c C-u` on a parameter line (or a region of them) unbinds
  the parameters it names, whatever value it has, without an `@unset` line;
  anywhere else it unbinds them all.  `C-u C-c C-u` asks which bound parameter
  to unbind, each offered with its value.
- **A block's own lines win** over what is bound.
- **What a run used lights up.**  When a query runs from the file (`C-c C-c`,
  `C-c C-t`, `C-c C-e`), the lines that gave the values of the parameters it
  uses are highlighted for a moment, wherever they are in the file: the block's
  own line (the latest for a name, the one that wins), else the line that bound
  it.  Parameters used through `{{name}}` in the calls of a value count too.  A
  binding line edited or deleted since it was run is not highlighted: the run
  used the value it bound, which the line no longer says.  A region of several
  queries (see [Several queries in a region](#several-queries-in-a-region))
  highlights the lines of each.  Runs from the result buffer (`g`, `M`) and the
  history highlight nothing.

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

**The header line shows the values that apply at point.**  Outside blocks, and
in a block without parameter lines, the bound ones (`ida=1 customer='acme'`).
With the cursor in a `--#`…`--!` block that has parameter lines, the values that
block would use come after `block:`, in their own face
(`devtools-parameters-block`): `ida=1  block: customer='globex'`.  A bound value
the block sets too is left out there, since the block's wins; it shows again
once the cursor leaves the block.  The block's values are shown as written, the
latest line of a name winning, `{{(…)}}` calls not made, and nothing is bound
by showing them.  `--@@` settings are not shown.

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

**Function calls in values.**  A value may hold `{{(fn arg …)}}` calls, as
request files do (see [Functions](http.md#functions)): an earlier result set or
response, a secret, any Elisp function.

```sql
--# The order the last result set names, for the customer of the last response
--@ id = {{(result last 0 "id")}}
--@ customer = {{(response last "customer.name" sql)}}
select * from orders where id = :id and customer = :customer;
--!
```

- What a call returns replaces it **as plain text**: `{{(response last
  "customer.name")}}` gives `acme corp`, unquoted.  A mapper makes it what SQL
  needs: `sql` an SQL literal (`'acme corp'`, `'it''s'`, `120.50`, `NULL`,
  `TRUE`), see [Mappers](http.md#saved-responses).  The rest of the value stays
  as written: `--@ code = 'ord-' || {{(result last 0 "id")}}`.
- Only in the values of `--@` and `@set` lines; `{{(…)}}` elsewhere in the SQL
  is sent as written.
- Arguments as in request files: strings, numbers, bare words and `{{name}}`,
  the value of the parameter `name` (the block's, else the bound one), its own
  calls made, as one string: `{{(result last 0 {{column}})}}`.  No call in a
  call.
- **The calls are made at every run** of a query using the parameter (`C-c
  C-c`, `C-c C-t`, `C-c C-e`), in the query file's environment; those of
  parameters it does not use are not.  An `@set` line binds its value as
  written, and the header line shows it so: each run makes its calls again,
  `last` being the newest result set then.
- `response`, `response-header`, `response-status`, `result`,
  `response-number` and `result-number` (`--@ n = {{(result-number last)}}`, the
  number `last` stands for), `sops`, `authinfo` (with a host: `{{(authinfo
  "HOST")}}`), `sql` and `sql-json` (a query on a datasource of the file's
  environment, on its pool, see [Queries from Elisp](#queries-from-elisp)) and
  your own functions work; `setting` and `value` read a request, so they stop
  the run.
- `C-c C-y` inserts the number of a result set or response kept, picked by
  its alias (`last`, `previous`, `last-2`, `first`) or what it was, result
  sets first: `{{(result 3 0 "id")}}` keeps naming #3 when newer ones come (see
  [Inserting a number](http.md#saved-responses)).
- A call failing (unknown function, nothing kept at that number, a bad
  mapper…) stops the run before anything is sent, the message naming the
  parameter: `Parameter id: No result set #9 in local (#0–#5)`.
- The result buffer, the history and `g` hold the query with the values the
  calls gave: running again repeats that, without making them again.

**Seeing a value.**  `C-c C-v` shows, running nothing: on a `{{(…)}}` call,
anywhere in it, what it returns, its mapper applied; on an `--@` or `@set`
line, the parameter's value, its calls made; elsewhere, the query at point as
it would run, parameters replaced.  A short value of one line shows in the echo
area, anything else in the `*devtools value*` buffer (`q` closes it), JSON
indented, SQL highlighted.  The calls are made, as at a run: a function with
an effect, one fetching a token say, runs.  See also
[Seeing a value](http.md#seeing-a-value) in request files.

`--@@ name = value` lines are settings of devtools itself, kept apart from
parameters so that a setting and a parameter can share a name.  The settings
are `timeout` and `datasource` (or `ds`), below.

## Timeouts

**Timeouts** stop a query that runs too long.  The timeout of a run is, from
the strongest:

1. the one typed for that run with `C-c C-t`, which asks
   `Timeout for this run (default 30s): ` (the default being the one that would
   apply otherwise) and runs the query at point, or the region, once, as
   `C-c C-c` would (`C-u C-c C-t` for the pool);
2. a `--@@ timeout = 10min` line, scoped like a parameter: for the queries below
   it in the file, or for its `--#`…`--!` block only;
3. the `:statement-timeout` of the connection the query runs on (see
   [Another datasource](#another-datasource)), in its plist under `:postgres`;
4. the environment's `:statement-timeout`, in its profile (see
   [Environments](environments.md));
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

## Another datasource

A `--@@ datasource = reporting` line (or `--@@ ds = reporting`) runs queries
of the file on another datasource of the same environment, scoped like
`--@@ timeout`: for the queries below it in the file, or for its `--#`…`--!`
block only.  `--@@ datasource = default`, or the file's own datasource, goes
back to it.

```sql
select * from orders;                -- app, the file's datasource

--# Daily totals, from reporting
--@@ ds = reporting
select * from daily_totals;
--!

--@@ datasource = reporting
select * from monthly_totals;        -- reporting, and so is what follows

--@@ datasource = default
select * from customers;             -- app again
```

- **On the pool**: the file's session is a connection to its own datasource,
  so a query on another one runs on that one's pool, with `C-u` or without.
  `SET`, temp tables and transactions don't carry over between those runs,
  nor to or from the session.
- That datasource's rules apply: read-only in production, the write
  confirmation, its `:statement-timeout` (a `--@@ timeout` still wins).
- A name that is not a datasource of the environment stops the run before
  anything is sent; the message lists the environment's datasources.
- `C-M-i` after `--@@ ds = ` completes the names, see [Completion](#completion).
- The rows show in the file's result buffer, whose header line names the
  datasource that ran them: `prod app → reporting`.  `g`, `M` and `e` there run
  on it again, and so do the history's `r` and `e`; the history shows it as
  `prod/app → reporting`.
- `C-c C-e` exports from it (the default file name names it), and `C-c C-d` and
  completion use its tables, in the queries the line applies to.
- `C-c C-z` and `devtools-sql-run-string` use the file's own datasource.

## The bar

A bar beside the lines of the query at point shows what would run, in the
environment's color (red in production unless set otherwise, see `:color`
under [Environments](environments.md)).  `devtools-block-indicator` says where:
`margin` (a column of its own, the default), `fringe` (beside the line numbers,
shared with diff-hl, flymake and the like; terminals, having none, get the
margin) or nil.  `M-x devtools-block-cycle-indicator` switches every query
file between them, and every request file: they have the same bar (see
[HTTP](http.md)).  While the file's session is in a transaction, the bar is
thicker, orange, or red once the transaction failed (see
[Transactions](#transactions)).

## Keys in a query file

In a query file (`devtools-sql-query-mode`):

| Key         | Action                                                       |
|-------------|--------------------------------------------------------------|
| `C-c C-c`   | Run the query at point (the statement between blank lines, or `--#`…`--!`, see above), or the region, on the file's session; a region with a whole `--#` block and another query runs each on its own (see [Several queries in a region](#several-queries-in-a-region)); on an `@set`/`--@`/`@unset` line (or a region of them), bind or unbind those parameters instead |
| `C-u C-c C-c` | The same, on the connection pool                           |
| `C-u C-u C-c C-c` | The same as `C-c C-c` (on the session), into a new result buffer of its own, which later runs leave alone (see [Temporary result buffers](#temporary-result-buffers)) |
| `C-c C-s`   | Run only the statement at point, split at its `;` even in a `--#`…`--!` query (see [The query at point](#the-query-at-point)); with a region, as `C-c C-c`; never binds a parameter line; `C-u` for the pool, `C-u C-u` into a new result buffer |
| `C-c C-e`   | Run the query at point, or the region, and export all its rows to a file (see [Exporting](#exporting-results)); `C-u` for the pool |
| `C-c C-t`   | Run the query at point, or the region, once with a timeout you type (see Timeouts above; `0` or `none`: no limit); `C-u` for the pool, `C-u C-u` into a new result buffer |
| `C-c C-k`   | Cancel what this file is running: the query on its session, those it started on the pool, its exports |
| `C-c C-b`   | Begin a transaction on the file's session; `COMMIT` or `ROLLBACK` ends it (see [Transactions](#transactions)) |
| `C-c C-z`   | psql REPL for this file's connection                         |
| `C-c C-r`   | Go to this file's result buffer, whichever datasource ran its last query (its window if it shows, else the window is split for it, the result below: `devtools-switch-split`, `C-c d w`, makes it side by side, or where `display-buffer` puts it); `C-c C-r` there comes back.  `C-u C-c C-r` shows it full size instead: in this window, the other windows closed.  It takes the key from `sql-mode`'s `sql-send-region`, still on `M-x` |
| `C-c C-d`   | Describe the table at point (or an alias's table); with none there, pick one (see [Describing a table](#describing-a-table)) |
| `C-c C-u`   | Unbind every parameter bound in this file; on a parameter line (or a region of them), only those; `C-u` asks which one |
| `C-c C-v`   | Show the query at point as it would run, parameters replaced and their calls made; on a parameter line, its value; on a `{{(…)}}` call, what it returns (see [Parameters](#parameters)) |
| `C-c C-y`   | Insert the number of a result set or response kept, picked by its alias (`last`, `previous`…) or what it was (see [Parameters](#parameters)) |
| `C-c C-w`   | Copy the query at point, or the region, to another query file (see below); `C-u` asks for an environment |
| `C-c C-S-c` | Comment out the query at point, or the region's lines; on one commented out, uncomment it (see [Commenting out a query](#commenting-out-a-query)) |
| `M-n` / `M-p` | Next / previous query, at its first line (its `--#` line); `M-p` in a query goes to its start first.  Queries of comments or `--@@` lines only are skipped, not those of parameter lines; a count repeats |
| `M-S-n` / `M-S-p` | Move the line at point down / up (`M-N` / `M-P`); with a region, all its lines, and the region stays to move again; a count moves that many lines |
| `C-S-o`     | Go to a `--#` description of this file (`consult-imenu`, else `imenu`) |
| `C-c C-o`   | Go to another open file of the environment; `C-u` for the open query files of every environment (see [Open files](environments.md#open-files)) |
| `M-x devtools-sql-run-string` | Type a query and run it (outside a query file: pick a connection; runs on the pool) |
| `M-f` `M-b` `M-d` `M-DEL` | Move or kill by words, a run of `*` in the SQL being one: in `select * from`, `M-f` after `select` stops after the `*` (`M-d` kills ` *`); so in `count(*)`, `t.*`, `a*b`, not in strings, comments or `/* */` |
| `C-M-i`     | Complete table and column names, and on `--@@` lines setting and datasource names (corfu, company, etc.) |
| `M-x devtools-sql-refresh-schema` | Reload the names offered for completion |

## Commenting out a query

`C-c C-S-c` (`devtools-sql-comment-statement`) comments out the query at point,
what `C-c C-c` would run there, by putting `-- ` before each of its lines; on a
query commented out, it uncomments it.  Among statements split at their `;`,
only the one at point, in a `--#`…`--!` query too (where `C-c C-c` runs them
all); with a region, the lines of the region.  The comment
lines right above a statement go with it and get one `--` more, so the second
`C-c C-S-c` gives back exactly what was there:

```sql
select 1;               select 1;
-- the second     →     -- -- the second
select 2;               -- select 2;
select 3;               select 3;
```

On comment lines above a statement, it uncomments them when, one `--` off,
they end with a `;`: they are a statement commented out, and only that one
comes back, up to its `;`.  Otherwise they describe the statement below, and
it is commented out with them (a description ending with a `;` is taken for a
statement).  A statement commented out doesn't run with its neighbours: on the
next statement, `C-c C-c` sends it along only as a comment.

The lines that mean something to devtools stay as they are: `--#`, `--!`, `--@`,
`--@@`, `@set` and `@unset`.  A `--#` query commented out is still a query,
with its description and its parameters.  On its `--#` or `--!` line, or a
parameter, setting or blank line of it, `C-c C-S-c` comments out or brings back
all its SQL at once; on one of its statements, that one only.  A statement sharing its line with another isn't commented out
(that would comment out both): mark the line instead.  Point then goes to the
line after the last one changed, as with `C-x C-;`, so pressing it again
goes on with the next statement; on the last line of the file, it stays.  It
is undone in one step.  Terminals can't send `C-S-c`: bind `devtools-sql-comment-statement` to
another key in `devtools-sql-query-mode-map` there.

## Copying a query to another file

`C-c C-w` copies the query at point (or the region) to another query file, to
run it in another environment, say.  With a query file shown in another window,
it goes there, after the paragraph at point in it; with several shown, you pick
one.  With none, or with `C-u`, you pick an environment and it goes to the same
file there (`local/app/report.sql` → `prod/app/report.sql`, opened or created):
after the paragraph at point if the file was open, else at its end.  You are
left on the copy, highlighted, ready for `C-c C-c`.

## Sessions and the pool

Queries run through devtools-server; with several statements, every
statement's result is shown, in order (see the result buffer below).

- **Session** (default): each query file has a connection of its own, opened on
  its first run and closed when the buffer is killed.  `SET`, temp tables and
  transactions carry over between runs, like a psql session; the header lines,
  the mode line and the bar show an open or failed transaction, so one left
  open on prod is hard to miss (see [Transactions](#transactions)).  A session
  runs one query at a time: while it is busy,
  `C-c C-c` refuses and `C-u C-c C-c` runs on the pool instead, or `C-c C-k`
  cancels it.  If the server
  stops, the session and its state are gone; the next run says so and starts
  a new one.
- **Pool**: each run borrows a connection, which is reset (`DISCARD ALL`)
  before going back, so `SET`, temp tables and read-only changes last for that
  run only, and a transaction left open is rolled back.

Set `devtools-sql-query-files-use-session` to nil to run on the pool by
default; `C-u` then picks the session, and `C-u C-u` runs on the pool, as
`C-c C-c` does.  The result buffer's header line says
which one ran the query.

`C-c C-k` in a query file, or `k` in its result buffer, cancels a running query:
Postgres stops the statement, which fails with "canceling statement due to user
request".  The connection stays, so a session keeps its temp tables and `SET`
changes; a transaction it was in is left failed, for you to roll back.

## Transactions

`C-c C-b` begins a transaction on the file's session: it sends `BEGIN`, so the
runs after it are in the transaction until you run `COMMIT` or `ROLLBACK`
yourself.  It says `Transaction started on prod/app; COMMIT or ROLLBACK to end
it`, goes to the history like other runs, and leaves the result buffer as it
is.

- Already in a transaction, it sends nothing; in a failed one, it says to run
  `ROLLBACK`.
- With `devtools-sql-query-files-use-session` nil it refuses: a run on the pool
  ends its transaction.
- On a read-only connection the transaction is read-only too (write with
  `BEGIN READ WRITE`, see below).  On a writable production one, `BEGIN` does
  not ask; the writes in the transaction do.

While the session is in a transaction (begun with `C-c C-b` or a `BEGIN` you
ran), besides "in transaction" in the header lines:

- the lighter says `DevSQL[TX]`, in the `warning` face; `DevSQL[TX!]`, in
  `error`, once the transaction failed;
- the bar is thicker, in `devtools-block-transaction` (orange), or
  `devtools-block-transaction-failed` (red), whatever the environment's color;
- killing the buffer asks first, since closing its session rolls the
  transaction back; quitting Emacs (`C-x C-c`) asks once for all of them,
  naming them (`2 open transactions (local/app, prod/app/cleanup); quit and roll
  them back?`).

They follow each run, and go when the session does: the connection reopened
with new settings, or the server stopped, which rolls the transaction back.

`COMMIT`, `END`, `ROLLBACK` or `ABORT` end the transaction however you run
them from the file: `C-c C-c`, `C-c C-s`, a region, or `C-u C-u` into a
temporary result buffer.  While the session is in a transaction (or a failed
one), a query that acts on it (those, `SAVEPOINT`, `RELEASE`, `ROLLBACK TO`,
`PREPARE TRANSACTION`) runs on the session even when it would go to the pool
(`C-u`, or `devtools-sql-query-files-use-session` nil): the pool has no
transaction to end, so it would stay open.  It says `devtools: run on the
session of app.sql, which holds the transaction`.  A query that begins a
transaction of its own first (`BEGIN; ...; COMMIT;`) goes where you asked, and
so does one run on another datasource (`--@@ datasource`).  Once the
transaction fails or ends, the header lines of the result buffers (the file's
and temporary ones) showing runs made in it say so too, instead of "in
transaction"; `ROLLBACK TO` a savepoint leaves it open.  Another query file
has a session of its own: a `COMMIT` there does not end this one.

## When the profile or password changes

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

## Read-only connections and production

On a read-only connection, write with `BEGIN READ WRITE; ...; COMMIT;` in one run
(or, in a session, `SET default_transaction_read_only = off`, which lasts for
that session).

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

## Completion

Tables and columns load in the background from devtools-server when a query
file opens (cached per environment and connection), and reload after a
successful `CREATE`, `ALTER` or `DROP`.  What is offered depends on what comes
before point:

| Before point      | Candidates                                            |
|-------------------|-------------------------------------------------------|
| `orders.`         | Columns of `orders`                                   |
| `o.`              | Columns of the table aliased `o` in the statement     |
| `sales.`          | Tables of the schema `sales`                          |
| `--@@ `           | Setting names: `timeout`, `datasource`, `ds`          |
| `--@@ ds = `      | Datasources of the environment, and `default`         |
| anything else     | Columns of the statement's tables, then all tables    |

Tables outside `public` are offered qualified (`sales.leads`).  Annotations show
the column type, or whether a name is a table or a view, and a datasource's
`user@host:port/database`, the file's own marked `(this file)`.  Only tables
your user can see in `information_schema` are listed.

Picking a setting name adds ` = ` after it (unless the line has one) and goes to
the value; after `datasource` or `ds`, the datasources are offered right away,
so `--@@ d`, `RET`, `RET` writes `--@@ datasource = default`.

## Describing a table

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

## expand-region

With [expand-region](https://github.com/magnars/expand-region.el) installed,
`er/expand-region` knows SQL's structure in every `sql-mode` buffer.  After
words, names, strings and parentheses it selects the **item** (a list element or
condition, between commas, `AND`/`OR`, `ON`/`USING` and clause keywords), the
**clause** (`where ...`, `left join ... on ...`, `group by ...`), the
**statement** (up to its `;`, without the comments above it), then the **block**
(the text between blank lines, or `--#`…`--!`, when it holds more than the
statement), then the buffer.  From `customer_id`:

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

## The result buffer

The result buffer starts with the query that ran, collapsed to its first line
and followed by where it is in its file; `TAB` shows the whole query (with SQL
highlighting) or hides it again, and `RET` on it goes to the query in its file:

```
▸ select id, customer, total…   report.sql:12

| id | customer |  total |
|----+----------+--------|
|  1 | acme     | 120.50 |
```

Its header line has the environment and the datasource, how many rows the
result has, its number (see Result numbers below), the time taken, when the
query ran, the session or the pool, and the timeout
(`local app  3 rows  #5  0.12s  ran 14:32:05  session`); while it runs, the
seconds since, counting (`running... 3s  ran 14:32:05  session`), and after an
error, `failed  ran 14:32:05`.

**Ran** is when the query went to devtools-server, after its parameters and
calls were replaced, the time the history of queries records: the time taken
and the count start there.  `g` and `M` run it anew, so change it.  In a run of
several queries (see [Several queries in a region](#several-queries-in-a-region)),
each has its own, its calls made when its turn comes.  The format
is `devtools-header-time-format` (`%T`), shared with the response buffers of
HTTP requests; a query run before today shows its date first
(`2026-12-10 14:32:05`).

With several statements, every result follows, in order, each under a heading
with its position and how many rows it has; one without rows (an `UPDATE`, a
`CREATE`) has its command tag instead, and is its heading alone.  When a result
holds more than `devtools-sql-result-max-rows` rows (which applies to each
result), its heading says how many show:

```
▸ select count(*) from orders; update orders set status = status; select…

1/3  1 row  #4
| count |
|-------|
|     3 |

2/3  UPDATE 3

3/3  first 1000 of 1500 rows  #5
| id | customer |
...
```

Each statement shows above its result too, collapsed like the query on top
(`TAB` and `RET` work on it), so a long run reads without scrolling back up.
Under each query or statement, two lines say which tables it uses and with which
conditions:

```
1/2  3 rows  #6
▸ select o.id, c.name from orders o join customers c on c.id = o.customer_id…   report.sql:14
  tables: orders, customers
  conditions: on c.id = o.customer_id  ·  where o.total > 100
| id | name  |
...
```

The tables are those after `FROM`, `JOIN`, `UPDATE`, `INSERT INTO`, `DELETE
FROM` and `MERGE`, subqueries included, each once: a schema stays, an alias
goes, a CTE's name is no table.  The conditions are the `WHERE` and `HAVING`
clauses and the `ON` of joins, on one line.  They are read by a light tokenizer
(strings, quoted names, comments and `$$` bodies are skipped), not a SQL parser:
odd SQL may show fewer of them, never an error; a line with nothing to show is
left out.  `v q`, `v t` and `v c` show or hide, in that buffer, the statements,
the tables and the conditions; `devtools-sql-result-show-queries`,
`devtools-sql-result-show-tables` and `devtools-sql-result-show-conditions` say
what new result buffers show.  The statements are told apart in Emacs, as
`C-c C-c` splits them: should Postgres read them otherwise (a `BEGIN ATOMIC`
body), the results don't match them in number, and none shows.

`M-n` and `M-p` move between them.  The table keys (moving, marking, copying) work
on the table at point; point starts on the first row of the first table, so the
results read from the top.  Marks belong to their table: `w` copies the marked
cells of the table at point, and the header line counts them, along with the
rows of the result at point (`result 3/3: first 1000 of 1500 rows  #5`).  If a
statement fails, the run shows only the error, as with one statement.

**Result numbers.**  Every result set shown with columns (a `SELECT`'s, rows or
not; not an `UPDATE`'s) is kept, with the rows fetched, for HTTP requests to
read, `{{(result last 0 "id")}}`, on disk, numbered per environment from 0,
apart from responses: `#5` after its row count, in its heading and in the
header line.  A failed run keeps nothing; `g` and `M` run the query again, so
their result sets get new numbers.  `t` pins the result at point, kept until
deleted; the header line says `#5 pinned`.  See [Saved responses](http.md#saved-responses), for the
limit and the files.

A query of one `SELECT` (or `VALUES`, `TABLE`, `WITH ... SELECT`) stops once it
has the rows shown: the server runs it as
`select * from (<query>) as devtools_rows limit 1001`, which Postgres merges
into the query itself, so a scan reads 1001 rows rather than the whole table (a
sort on a column without an index, `GROUP BY`, `DISTINCT` still read all they
need, as they would with a `LIMIT` of your own).  The extra row says whether
there are more, so how many there are is not known: `first 1000 rows, more to
fetch`.  `c` counts them, running `select count(*)` over the query on the same
session or pool, and the result says `first 1000 of 2500 rows` from then on.
Several statements, writes, `SHOW`, `EXPLAIN` and queries locking rows
(`FOR UPDATE`, `FOR SHARE`) are not limited: they run as written, every row
read and counted.  In a transaction, the limited query runs under a savepoint,
so a query Postgres refuses to wrap leaves the transaction as it was.
`devtools-sql-result-limit-query` set to nil reads and counts every row of
every query, as before.

`M` fetches more rows: each result may then show `devtools-sql-result-max-rows`
rows more (`first 2000 rows, more to fetch`, or `first 2000 of 2500 rows`), or N
times as many with a prefix argument (`M-3 M`).  A limited query fetches them
with an `OFFSET`.  The server keeps no cursor, so the query runs again, on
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
| `M-n` / `M-p` | Next / previous result, with several statements or queries: its first row, or its heading if it has no rows |
| `m`       | Toggle the mark on the cell; with a region, mark the block    |
| `C`       | Mark the column (header excluded)                             |
| `U`       | Clear all marks, in every table                               |
| `w`       | Copy the marked cells of the table, or the cell at point; after an error, the error message |
| `W`       | Copy the row                                                  |
| `N`       | Copy NULL as nothing / as `NULL`                              |
| `H`       | Copy column names too                                         |
| `D`       | Choose the delimiter between copied cells                     |
| `e`       | Export the result at point (on the query, the last one with rows) to a file; `C-u e`: only the rows fetched |
| `R`       | Copy `UPDATE`s that set the rows of the table back to the values shown, by primary key; with a region, its rows; with marked cells, only the marked columns (see [Restoring rows](#restoring-rows)) |
| `g`       | Run the query again; by default only queries that read (`devtools-sql-result-allow-rerun`) |
| `M`       | Fetch more rows: run the query again showing `devtools-sql-result-max-rows` more rows of each result (N batches with a prefix argument) |
| `c`       | Count all rows of a result whose query stopped at the rows shown (`first 1000 rows, more to fetch`) |
| `k`       | Cancel the query while it runs (`k`, `?` and `C-c C-r` work before the result arrives) |
| `t`       | Pin or unpin the result at point, kept until deleted (see Result numbers above) |
| `TAB`     | Show or hide the whole query at point (the one on top, a statement above its result, or a query of several) |
| `RET`     | On a query: go to it in its file                              |
| `v q`     | Show or hide the statement above each result, in this buffer  |
| `v t`     | Show or hide the tables of each query, in this buffer         |
| `v c`     | Show or hide the conditions of each query, in this buffer     |
| `C-c C-r` | Go back to the query file, point where you left it (its window if it shows, else the window is split as from the file, the file above or on the left; the file visited again if it was closed); `C-u C-c C-r` shows the file full size, the other windows closed |
| `q`       | Close the window; in a temporary result buffer, kill it too    |
| `?`       | Menu with all of the above (like magit's `?`); what can't work now is faded, such as the table commands while the query runs or after an error |

NULL shows as `[NULL]`, an empty string as an empty cell.  Org tables cannot
hold `|` or newlines, so those show (and copy) as `¦` and `↵`.  Errors show the
failing line with a caret, plus Postgres' detail and hint.

## Temporary result buffers

`C-u C-u C-c C-c` runs the query at point (or the region) as `C-c C-c` does,
on the session (on the pool with `devtools-sql-query-files-use-session` nil),
but shows the rows in a new result buffer of its own, to keep them in view
while you go on running queries from the file: `*SQL Result: prod/app (temp
1)*`, then `(temp 2)` and so on, the smallest number free.  Its header line
says `[temp]` after the file's name:

```
 prod  app [temp]  3 rows  #12  0.02s  ran 14:32:05  session
```

`C-u C-u C-c C-s` does the same for the statement at point, and
`C-u C-u C-c C-t` with a timeout you type; on a region of several `--#`
blocks (see [Several queries in a region](#several-queries-in-a-region)),
they all show in the new buffer, and `g` runs them again there.

- Later runs from the file (`C-c C-c`, `C-u C-c C-c`) go to the file's result
  buffer as before, and never to a temporary one; a temporary run leaves the
  file's result buffer as it was.
- Everything works in it as in the file's: `g` and `M` run the query again
  **in that buffer**, and `k`, `e`, `t`, `RET`, `?` and the table keys work
  the same.  Its result sets are kept and numbered like any other (see
  Result numbers above).
- Its window is **selected** as the run starts, so you can read the rows, move
  around them and press `q` without switching windows; the rows arrive there
  later as usual.  Only a new temporary buffer takes the focus: `g` and `M` in
  it run there and leave it selected, and a run again in it that ends after
  you went elsewhere (fetching all the rows again when they changed) only
  updates it, never moving the focus.  The file's own result buffer is shown
  without being selected, as before.
- `q` kills it and puts the windows back as they were: its window goes away if
  it was made for it, or shows again what it showed before, and the window you
  ran the query from is selected again.  Killing it with `C-x k` does the same;
  killed from another window, the focus stays there.  Killing it while the
  query runs does not cancel the query.  `C-c C-r` goes back to the file; from
  the file, `C-c C-r` goes to the file's result buffer, not to a temporary one.
- `C-c C-k` in the file cancels its runs, those in temporary buffers too.
- `C-u C-u C-c C-t` does the same with a timeout you type.

## Exporting results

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

## Restoring rows

`R` in a result buffer copies to the kill ring one `UPDATE` per row of the table
at point (on the query, the first table), setting the row back to the values the
result shows, found by the table's primary key:

```sql
UPDATE orders SET customer = 'acme', total = 120.50, status = 'open' WHERE id = 1;
UPDATE orders SET customer = 'globex', total = 89.90, status = 'shipped' WHERE id = 2;
```

Run a `SELECT` of the rows you are about to change, press `R`, and yank the
statements into the query file when you want them back.

- **Rows**: every row of the table; with an active region, only the rows it
  spans.
- **Columns**: every column; with marked cells in the table (`m`, `C`), only the
  marked ones: each row gets the columns of its own marked cells, and a marked
  cell of the header row stands for its column in every row.  A row with
  nothing marked is left out.  So `C` on a column restores just that column.

The table is the one the result's statement uses (its own statement, in a run of
several): it must use only one, no join or subquery, have a primary key, and the
result must hold the key's columns; otherwise `R` says why and copies nothing.
The key goes in `WHERE`, never in `SET`.  Columns that are not the table's (an
expression, a renamed column) and generated columns are left out, and the
message names them: `Copied 3 UPDATEs of orders (customer, total); left out
shout (not in orders)`.  The key and the columns come from devtools-server
(`schema/table`), on the datasource the query ran on.

Values are written as Postgres sent them, as the SQL export writes them: `NULL`
as `NULL`, numbers and booleans unquoted, the rest as string literals, `|` and
newlines included (not `¦` and `↵`).  Only the rows fetched are there to restore
(`M` fetches more).

## Queries from Elisp

`devtools-sql-fetch` runs a query and waits for its rows, for Elisp of your own
and the calls of request files and of parameters (`{{(sql …)}}` and
`{{(sql-json …)}}` there, see [Functions](http.md#functions)):

```elisp
(devtools-sql-fetch "app" "select id, customer from orders where status = $1"
                    :params '("open"))
;; => (:columns ("id" "customer") :types ("int4" "text")
;;     :rows (("1" "acme") ("3" "initech")) :total-rows 2 :command "SELECT 2")
```

- **The datasource** is one of the environment's: the request's or the query
  file's, for a function their `{{(…)}}` calls call, else the command's
  (chosen with `-e` in the menu, the buffer's, or the current one); `:profile`
  names another.
- **Values** are text as Postgres writes them (`"42"`, `"t"`, `"2024-01-31"`),
  nil for NULL.  With several statements, the result is the last one returning
  rows.  At most `devtools-sql-result-max-rows` rows come back (`:max-rows`
  for another limit); `:total-rows` counts them all.
- **`:params`** gives `$1`, `$2`… their values (strings, numbers, nil for
  NULL), sent apart from the SQL, which is then one statement.
- **On the pool**, never on a query file's session, so never inside a
  transaction left open there.  Read-only connections stay read-only, and a
  write on a writable production connection asks first (see
  [Read-only connections and production](#read-only-connections-and-production)).
  The connection's or environment's `:statement-timeout` applies; `:timeout`
  gives another (`"10s"`, `30`, `"none"`).
- `C-g` cancels the query.  A failing query signals an error with Postgres'
  message.  It is not recorded in the history, as `devtools-http-fetch` is not
  in the history of requests.
- `devtools-sql-fetch-value` returns the first column of the first row (nil for
  no row, or NULL), `devtools-sql-fetch-json` the rows as a JSON array of
  objects, as `{{(sql-json …)}}` does.  Both take the same keywords;
  `devtools-sql-fetch-value` also `:mapper`, a
  [mapper](http.md#saved-responses) the value goes through by its column's
  type, NULL included (still nil for no row), as `{{(sql … json)}}` does:

  ```elisp
  (devtools-sql-fetch-value "app" "select total from orders where id = 1" :mapper 'json)
  ;; => "120.50"
  (devtools-sql-fetch-value "app" "select customer from orders where id = 1" :mapper 'sql)
  ;; => "'acme'"
  ```

- `{{(sql "DATASOURCE" "SQL" VALUE… MAPPER)}}` is `devtools-sql-fetch-value`
  for calls: VALUEs (strings, numbers, `{{name}}`) go to `$1`, `$2`…, and a
  last bare word is the mapper.  Without one, no row or NULL is an error; with
  one, only no row.  In a parameter's value, the `sql` mapper makes it an SQL
  literal, the query file's environment giving the datasource:

  ```sql
  --@ email = billing@acme.example
  --@ customer = {{(sql "app" "select name from customers where email = $1" {{email}} sql)}}
  select * from orders where customer = :customer;
  ```

## History of queries

With `devtools-mode` on, every query run (`C-c C-c`, `g`,
`devtools-sql-run-string`; not `devtools-sql-fetch`) and every export is
recorded: when, where (environment, datasource, query file and line, session or
pool), how long, its timeout, how many rows, the statements' command tags or the
error, the query itself, its description (its `--#` line, if any) and, for
exports, the format, file and table.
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

