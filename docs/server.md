# devtools-server

Emacs and the server talk JSON-RPC 2.0 over the server's stdin/stdout, framed
like LSP (`Content-Length` headers).  Its methods:

| Method             | Purpose                                                    |
|--------------------|------------------------------------------------------------|
| `initialize`       | Server name, version and drivers                           |
| `connection/open`  | Open (or replace) a pool: driver, host, port, user, password, database, readOnly, poolSize; replacing closes its sessions, but when only the password changed, it is checked and used for new connections, and the pool and sessions stay |
| `connection/close` | Close a pool and its sessions                              |
| `session/open`     | Open a session on a connection: a connection of its own, with the pool's settings |
| `session/close`    | Close a session                                            |
| `session/state`    | What a session holds: transaction state, SET changes, temp tables, prepared statements, cursors, LISTEN channels, advisory locks |
| `query/execute`    | Run SQL on the pool, or on a session; every statement's columns, rows (text, NULL as null) or command tag, plus `txStatus` (idle, transaction, failed) for sessions.  At most `maxRows` rows of each, after its first `skipRows` (to fetch the next ones).  An optional `runId`, chosen by the client, lets `query/cancel` stop it.  An optional `timeoutMs` (0: no limit) cancels the statements once they have run that long, the same way, keeping the connection; the error then says `canceling statement due to statement timeout (devtools timeout 30s)`.  With `params` (strings, null for NULL), the SQL is one statement whose `$1`, `$2`… take them, sent apart from it.  With `limit`, a query of one `SELECT` runs as `select * from (<sql>) as devtools_rows limit maxRows+1 offset skipRows`, stopping once it has those rows; its result says `more` when rows follow, `totalRows` then counting only those up to the ones sent.  Queries Postgres refuses wrapped (several statements, writes, `SHOW`), and those locking rows, run as without `limit`; in a session's transaction, under a savepoint.  With `countRows`, the query runs as `select count(*)` over it instead |
| `query/export`     | Run SQL on the pool, or on a session, and write the rows of the last statement that returns rows (or of statement `result`, from 1) to `file` as `csv`, or as `sql` INSERTs into `table`; replies `exported`, `rows`, every statement's command tag and `txStatus`.  Takes a `runId` and a `timeoutMs` too |
| `query/cancel`     | Cancel the run `runId` with a Postgres cancel request, which keeps the connection (and a session's state); the run fails with SQLSTATE 57014.  For `http/send`, the request is abandoned and fails with `request cancelled`.  Replies `cancelled`, false if no such run is going on |
| `http/send`        | Send an HTTP request: `method`, `url`, `headers` (`[name, value]` pairs), `body`, `insecure` (skip TLS checks), `maxBodyBytes`, `userAgent` (the User-Agent when `headers` has none, `""` for none; without it, Go's `Go-http-client/…`; Emacs sends its User-Agent in `headers`, and `""`), plus `runId` and `timeoutMs` as for queries.  Follows redirects; replies `status`, `statusText`, `proto`, `headers`, `body` (base64 with `binary` when not UTF-8), `size`, `truncated`, `elapsedMs` and the `url` that answered |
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
