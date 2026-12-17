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

// trimStatement returns sql up to the end of its last token: without the
// semicolons, comments and blanks after it, which would end up inside
// the parentheses wrapping it (a query file's block ends with a --!
// line, after its semicolon).  Strings, quoted identifiers, dollar
// quotes and comments are skipped whole, so a semicolon or -- in them
// stays.  Statements after a semicolon are kept, for Postgres to refuse.
func trimStatement(sql string) string {
	end := 0
	for i := 0; i < len(sql); {
		c := sql[i]
		switch {
		case strings.HasPrefix(sql[i:], "--"):
			if newline := strings.IndexByte(sql[i:], '\n'); newline >= 0 {
				i += newline
			} else {
				i = len(sql)
			}
		case strings.HasPrefix(sql[i:], "/*"):
			depth := 0
			for i < len(sql) {
				if strings.HasPrefix(sql[i:], "/*") {
					depth++
					i += 2
				} else if strings.HasPrefix(sql[i:], "*/") {
					depth--
					i += 2
					if depth == 0 {
						break
					}
				} else {
					i++
				}
			}
		case c == '\'' || c == '"':
			// E'...' takes backslash escapes; others double the quote.
			escapes := c == '\'' && i > 0 && (sql[i-1] == 'E' || sql[i-1] == 'e') &&
				(i < 2 || !isIdentifierByte(sql[i-2]))
			i++
			for i < len(sql) {
				if escapes && sql[i] == '\\' {
					i += 2
				} else if sql[i] == c {
					i++
					if i < len(sql) && sql[i] == c {
						i++
						continue
					}
					break
				} else {
					i++
				}
			}
			end = min(i, len(sql))
		case c == '$':
			// $tag$...$tag$, not $1 nor part of an identifier.
			if tag := dollarTag(sql[i:]); tag != "" && (i == 0 || !isIdentifierByte(sql[i-1])) {
				if close := strings.Index(sql[i+len(tag):], tag); close >= 0 {
					i += len(tag) + close + len(tag)
				} else {
					i = len(sql)
				}
			} else {
				i++
			}
			end = i
		case c == ';' || c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f':
			i++
		default:
			i++
			end = i
		}
	}
	return sql[:end]
}

// dollarTag returns the $tag$ or $$ s starts with, or "".
func dollarTag(s string) string {
	for j := 1; j < len(s); j++ {
		switch b := s[j]; {
		case b == '$':
			return s[:j+1]
		case b == '_' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= 0x80 || j > 1 && b >= '0' && b <= '9':
		default:
			return ""
		}
	}
	return ""
}

func isIdentifierByte(b byte) bool {
	return b == '_' || b == '$' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9' || b >= 0x80
}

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
	sql := trimStatement(params.SQL)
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
