package main

// query/execute and query/export take a timeoutMs: the statements run
// under a context deadline, which, like query/cancel, has pgx send
// Postgres a cancel request, so the connection stays, and a session's
// state with it.  Nothing is SET on the connection.

import (
	"context"
	"errors"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5/pgconn"
)

// checkTimeout reports a negative timeoutMs as invalid params.
func checkTimeout(ms int64) error {
	if ms < 0 {
		return &rpcError{Code: codeInvalidParams, Message: "timeoutMs must be 0 (no limit) or more"}
	}
	return nil
}

// withTimeout returns ctx with a deadline ms milliseconds from now, or
// ctx as it is when ms is 0.
func withTimeout(ctx context.Context, ms int64) (context.Context, context.CancelFunc) {
	if ms <= 0 {
		return context.WithCancel(ctx)
	}
	return context.WithTimeout(ctx, time.Duration(ms)*time.Millisecond)
}

// timeoutError returns err, the error of a run under ctx from
// withTimeout, saying so when the timeout of ms stopped it.  The
// statement then fails with Postgres' "canceling statement due to user
// request", as for query/cancel; the reply says it was the timeout.
func timeoutError(ctx context.Context, err error, ms int64) error {
	if err == nil || ms <= 0 || !errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return err
	}
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) && pgErr.Code != "57014" {
		return err
	}
	if pgErr == nil && !errors.Is(err, context.DeadlineExceeded) {
		return err
	}
	reply := databaseError(err)
	data, _ := reply.Data.(map[string]any)
	if data == nil {
		data = map[string]any{"sqlstate": "57014", "severity": "ERROR"}
	}
	reply.Data = data
	reply.Message = "canceling statement due to statement timeout (devtools timeout " + formatTimeout(ms) + ")"
	return reply
}

// formatTimeout writes ms as Postgres would take it: 500ms, 30s, 10min,
// 2h, in the largest unit that divides it.
func formatTimeout(ms int64) string {
	for _, unit := range []struct {
		name string
		ms   int64
	}{{"h", 3600000}, {"min", 60000}, {"s", 1000}} {
		if ms%unit.ms == 0 {
			return strconv.FormatInt(ms/unit.ms, 10) + unit.name
		}
	}
	return strconv.FormatInt(ms, 10) + "ms"
}
