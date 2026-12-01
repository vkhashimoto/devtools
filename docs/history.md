# History

With `devtools-mode` on, every query and export is recorded in the history of
queries (see [History of queries](postgres.md#history-of-queries)), and every
HTTP request in the history of requests (see
[History of requests](http.md#history-of-requests)).  Each has its own list, and
`C-c d H` lists both together, newest first, in `*Devtools History*`:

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
