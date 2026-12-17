package main

// A query/execute with limit stops Postgres once it has the rows the
// client shows, rather than reading every row of the query to count
// them.  A query of one SELECT runs as
//
//	select * from (
//	<sql>
//	) as devtools_rows limit <maxRows + 1> offset <skipRows>
//
// which the planner merges into the query itself, so a scan stops after
// those rows (a sort or an aggregate still reads all it needs).  The
// extra row tells whether there are more: the result then says More,
// and its TotalRows counts only the rows up to those sent.  With
// countRows, the query runs as select count(*) over it instead, to
// count its rows when asked.
//
// The SQL is sent alone, with the extended protocol, so a second
// statement is refused rather than run.  When Postgres refuses the query
// wrapped (several statements, a write, SHOW, EXPLAIN, a WITH holding a
// write, or an error in the query itself: SQLSTATE classes 42 and 0A),
// nothing ran, and it runs as it would without limit, all its rows read.
// A query locking rows (FOR UPDATE, FOR SHARE...) is not wrapped either:
// limited, it would lock only the rows read.

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
)

const limitPrefix = "select * from (\n"

const countPrefix = "select count(*) from (\n"

const wrapSuffix = "\n) as devtools_rows"

// lockingClause finds a FOR UPDATE, FOR NO KEY UPDATE, FOR SHARE or FOR
// KEY SHARE, maybe in a string or comment, which only costs the limit.
var lockingClause = regexp.MustCompile(`(?i)\bfor\s+(no\s+key\s+update|update|share|key\s+share)\b`)

// errNotWrapped: Postgres refused the query wrapped, and nothing ran.
var errNotWrapped = errors.New("the query cannot be wrapped")

// wrapSavepoint is set in a session's transaction before the query
// wrapped runs, as Postgres refusing it would abort the transaction.
const wrapSavepoint = "devtools_wrapped"

// runLimited runs params on conn with limit or countRows, see above.  In
// a transaction, the query wrapped runs under a savepoint, rolled back to
// when Postgres refuses it: the transaction is left as the query alone
// leaves it, failed only by an error of its own.  In a failed one, it
// runs as it is, to fail as it would.
func runLimited(ctx context.Context, conn *pgx.Conn, params executeParams) (executeResult, error) {
	status := conn.PgConn().TxStatus()
	if status == 'E' && !params.CountRows {
		return runQuery(ctx, conn, params.SQL, params.Params, params.MaxRows, params.SkipRows)
	}
	if status == 'T' {
		if _, err := conn.PgConn().Exec(ctx, "SAVEPOINT "+wrapSavepoint).ReadAll(); err != nil {
			return executeResult{}, err
		}
	}
	result, err := runWrapped(ctx, conn, params)
	if status == 'T' {
		var end string
		switch {
		case errors.Is(err, errNotWrapped) && conn.PgConn().TxStatus() == 'E':
			end = "ROLLBACK TO SAVEPOINT " + wrapSavepoint + "; RELEASE SAVEPOINT " + wrapSavepoint
		case err == nil || errors.Is(err, errNotWrapped):
			end = "RELEASE SAVEPOINT " + wrapSavepoint
		}
		// After another error the transaction failed, as the query alone
		// would have failed it; its ROLLBACK drops the savepoint.
		if end != "" {
			if _, endErr := conn.PgConn().Exec(ctx, end).ReadAll(); endErr != nil {
				return executeResult{}, endErr
			}
		}
	}
	if errors.Is(err, errNotWrapped) {
		if params.CountRows {
			return executeResult{}, &rpcError{Code: codeInvalidParams,
				Message: "only the rows of a query of one SELECT can be counted"}
		}
		return runQuery(ctx, conn, params.SQL, params.Params, params.MaxRows, params.SkipRows)
	}
	return result, err
}

func runWrapped(ctx context.Context, conn *pgx.Conn, params executeParams) (executeResult, error) {
	started := time.Now()
	sql := strings.TrimRight(params.SQL, " \t\r\n;")
	if sql == "" || lockingClause.MatchString(sql) {
		return executeResult{}, errNotWrapped
	}
	prefix, wrapped := countPrefix, countPrefix+sql+wrapSuffix
	if !params.CountRows {
		prefix = limitPrefix
		wrapped = fmt.Sprintf("%s%s%s limit %d offset %d", limitPrefix, sql, wrapSuffix,
			params.MaxRows+1, params.SkipRows)
	}
	args := make([][]byte, len(params.Params))
	for i, value := range params.Params {
		if value != nil {
			args[i] = append([]byte{}, *value...)
		}
	}
	set, err := collectRows(conn.TypeMap(), conn.PgConn().ExecParams(ctx, wrapped, args, nil, nil, nil),
		params.MaxRows+1, 0)
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		if strings.HasPrefix(pgErr.Code, "42") || strings.HasPrefix(pgErr.Code, "0A") {
			return executeResult{}, errNotWrapped
		}
		// Point into the query, not what wraps it.
		if int(pgErr.Position) > len(prefix) {
			pgErr.Position -= int32(len(prefix))
		} else {
			pgErr.Position = 0
		}
	}
	if err != nil {
		return executeResult{}, err
	}
	if !params.CountRows {
		if len(set.Rows) > params.MaxRows {
			set.Rows = set.Rows[:params.MaxRows]
			set.More = true
		}
		set.TotalRows = params.SkipRows + len(set.Rows)
		set.Command = fmt.Sprintf("SELECT %d", set.TotalRows)
	}
	return executeResult{ElapsedMs: time.Since(started).Milliseconds(), Results: []resultSet{set}}, nil
}
