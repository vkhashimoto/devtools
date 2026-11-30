package main

// query/cancel stops a query/execute, query/export or http/send run,
// which the client names with a runId of its own.  An http/send request
// is abandoned and fails with "request cancelled", see http.go.  The run's context is
// cancelled, which has pgx send Postgres a cancel request: the statement
// fails with "canceling statement due to user request" (SQLSTATE 57014)
// and the connection stays, and a session's state with it.

import (
	"context"
	"encoding/json"
	"time"

	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgconn/ctxwatch"
)

// cancelGrace is how long Postgres has to stop a cancelled statement
// before the connection is closed after all, in case it does not answer.
const cancelGrace = 15 * time.Second

// cancelRequestHandler makes a cancelled context send Postgres a cancel
// request; pgx's default closes the connection.
func cancelRequestHandler(conn *pgconn.PgConn) ctxwatch.Handler {
	return &pgconn.CancelRequestContextWatcherHandler{Conn: conn, DeadlineDelay: cancelGrace}
}

type run struct {
	cancel context.CancelFunc
}

// startRun returns a context for the run id, which query/cancel
// cancels, and a function to call once the run ends.  A run without an
// id cannot be cancelled.
func (s *server) startRun(ctx context.Context, id string) (context.Context, func()) {
	ctx, cancel := context.WithCancel(ctx)
	if id == "" {
		return ctx, cancel
	}
	r := &run{cancel: cancel}
	s.mu.Lock()
	s.runs[id] = r
	s.mu.Unlock()
	return ctx, func() {
		s.mu.Lock()
		if s.runs[id] == r {
			delete(s.runs, id)
		}
		s.mu.Unlock()
		cancel()
	}
}

// cancelRun cancels the run params.RunID.  Cancelled is false when no
// such run is going on: it has ended, or has not started.
func (s *server) cancelRun(ctx context.Context, raw json.RawMessage) (any, error) {
	var params struct {
		RunID string `json:"runId"`
	}
	if err := decodeParams(raw, &params); err != nil {
		return nil, err
	}
	if params.RunID == "" {
		return nil, &rpcError{Code: codeInvalidParams, Message: "runId is required"}
	}
	s.mu.Lock()
	r := s.runs[params.RunID]
	s.mu.Unlock()
	if r != nil {
		r.cancel()
	}
	return map[string]any{"cancelled": r != nil}, nil
}
