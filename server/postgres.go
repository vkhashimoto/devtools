package main

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"strconv"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/pgxpool"
)

const defaultMaxRows = 1000

type openParams struct {
	ID       string `json:"id"`
	Driver   string `json:"driver"`
	Host     string `json:"host"`
	Port     int    `json:"port"`
	User     string `json:"user"`
	Password string `json:"password"`
	Database string `json:"database"`
	ReadOnly bool   `json:"readOnly"`
	PoolSize int    `json:"poolSize"`
}

type pgConnection struct {
	// settings are the parameters the pool was opened with, password
	// excluded: a change to them needs a new pool.
	settings openParams
	pool     *pgxpool.Pool

	mu       sync.Mutex
	password string
}

func (c *pgConnection) close() { c.pool.Close() }

func (c *pgConnection) currentPassword() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.password
}

func (c *pgConnection) setPassword(password string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.password = password
}

// connConfig returns the settings for a new connection outside the pool.
func (c *pgConnection) connConfig() *pgx.ConnConfig {
	config := c.pool.Config().ConnConfig
	config.Password = c.currentPassword()
	return config
}

// openConnection creates a pool for params.ID, replacing any open one
// and closing its sessions.  It connects once so bad credentials are
// reported here.  When only the password differs from the open pool's,
// the pool and its sessions stay; the new password, once checked, is
// used for the connections opened from then on.
func (s *server) openConnection(ctx context.Context, raw json.RawMessage) (any, error) {
	var params openParams
	if err := decodeParams(raw, &params); err != nil {
		return nil, err
	}
	if params.ID == "" {
		return nil, &rpcError{Code: codeInvalidParams, Message: "id is required"}
	}
	if params.Driver != "postgres" {
		return nil, &rpcError{Code: codeInvalidParams, Message: "unsupported driver " + strconv.Quote(params.Driver)}
	}
	settings := params
	settings.Password = ""

	s.mu.Lock()
	existing := s.conns[params.ID]
	s.mu.Unlock()
	if existing != nil && existing.settings == settings {
		config := existing.connConfig()
		config.Password = params.Password
		connectCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
		defer cancel()
		check, err := pgx.ConnectConfig(connectCtx, config)
		if err != nil {
			return nil, databaseError(err)
		}
		check.Close(context.Background())
		existing.setPassword(params.Password)
		return map[string]any{"kept": true}, nil
	}

	config, err := pgxpool.ParseConfig("")
	if err != nil {
		return nil, err
	}
	cc := config.ConnConfig
	if params.Host != "" {
		cc.Host = params.Host
	}
	if params.Port != 0 {
		cc.Port = uint16(params.Port)
	}
	if params.User != "" {
		cc.User = params.User
	}
	if params.Database != "" {
		cc.Database = params.Database
	}
	cc.RuntimeParams["application_name"] = "devtools"
	// Sessions are opened with this config too: query/cancel must not
	// close them.
	cc.BuildContextWatcherHandler = cancelRequestHandler
	if params.ReadOnly {
		cc.RuntimeParams["default_transaction_read_only"] = "on"
	}
	if params.PoolSize > 0 {
		config.MaxConns = int32(params.PoolSize)
	}
	config.AfterRelease = resetConnection
	conn := &pgConnection{settings: settings, password: params.Password}
	config.BeforeConnect = func(ctx context.Context, cc *pgx.ConnConfig) error {
		cc.Password = conn.currentPassword()
		return nil
	}

	pool, err := pgxpool.NewWithConfig(ctx, config)
	if err != nil {
		return nil, databaseError(err)
	}
	pingCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	if err := pool.Ping(pingCtx); err != nil {
		pool.Close()
		return nil, databaseError(err)
	}
	conn.pool = pool

	s.mu.Lock()
	old := s.conns[params.ID]
	s.conns[params.ID] = conn
	// Sessions keep the settings they were opened with; close them.
	s.dropSessions(params.ID)
	s.mu.Unlock()
	if old != nil {
		old.close()
	}
	return map[string]any{"kept": false}, nil
}

// resetConnection clears what a run left on a connection (SET, temp tables,
// prepared statements...) before it goes back to the pool, restoring its
// startup settings, read-only included.  A connection that cannot be
// reset is closed instead.
func resetConnection(conn *pgx.Conn) bool {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := conn.PgConn().Exec(ctx, "DISCARD ALL").ReadAll(); err != nil {
		log.Printf("resetting a connection: %v", err)
		return false
	}
	// The server dropped its prepared statements; drop pgx's cached ones.
	if err := conn.DeallocateAll(ctx); err != nil {
		log.Printf("resetting a connection: %v", err)
		return false
	}
	return true
}

func (s *server) closeConnection(ctx context.Context, raw json.RawMessage) (any, error) {
	var params struct {
		ID string `json:"id"`
	}
	if err := decodeParams(raw, &params); err != nil {
		return nil, err
	}
	s.mu.Lock()
	conn := s.conns[params.ID]
	delete(s.conns, params.ID)
	s.dropSessions(params.ID)
	s.mu.Unlock()
	if conn != nil {
		conn.close()
	}
	return nil, nil
}

func (s *server) connection(id string) (*pgConnection, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	conn := s.conns[id]
	if conn == nil {
		return nil, &rpcError{Code: codeConnectionNotFound, Message: "connection " + strconv.Quote(id) + " is not open"}
	}
	return conn, nil
}

type column struct {
	Name string `json:"name"`
	Type string `json:"type"`
}

// resultSet is one statement's result: rows (columns set) or a command tag.
// Values are Postgres' text format; NULL is nil.
type resultSet struct {
	Columns   []column    `json:"columns,omitempty"`
	Rows      [][]*string `json:"rows,omitempty"`
	TotalRows int         `json:"totalRows"`
	Command   string      `json:"command"`
	// More says a query run with limit has rows after these, which were
	// not read: TotalRows counts those up to these only.
	More bool `json:"more,omitempty"`
}

type executeResult struct {
	ElapsedMs int64       `json:"elapsedMs"`
	Results   []resultSet `json:"results"`
	// TxStatus is set for runs on a session: idle, transaction or failed.
	TxStatus string `json:"txStatus,omitempty"`
}

// executeParams are query/execute's.
type executeParams struct {
	Connection string    `json:"connection"`
	Session    string    `json:"session"`
	SQL        string    `json:"sql"`
	Params     []*string `json:"params"`
	MaxRows    int       `json:"maxRows"`
	SkipRows   int       `json:"skipRows"`
	RunID      string    `json:"runId"`
	TimeoutMs  int64     `json:"timeoutMs"`
	Limit      bool      `json:"limit"`
	CountRows  bool      `json:"countRows"`
}

// execute runs every statement of params.SQL and returns all results,
// each limited to maxRows rows (TotalRows counts all of them), after
// skipping the first skipRows of each: a client showing those already
// asks only for the next ones.  It runs on params.Session when given,
// else on a connection from the pool.  query/cancel with params.RunID
// cancels it.  With params.TimeoutMs, the statements are cancelled once
// they have run that long.  With params.Params, params.SQL is one
// statement whose $1, $2... take those values (null: NULL).  With
// params.Limit, a query of one SELECT stops once it has the rows sent;
// with params.CountRows, its rows are counted instead, see limit.go.
func (s *server) execute(ctx context.Context, raw json.RawMessage) (any, error) {
	var params executeParams
	if err := decodeParams(raw, &params); err != nil {
		return nil, err
	}
	if err := checkTimeout(params.TimeoutMs); err != nil {
		return nil, err
	}
	ctx, done := s.startRun(ctx, params.RunID)
	defer done()
	if params.MaxRows <= 0 {
		params.MaxRows = defaultMaxRows
	}
	if params.SkipRows < 0 {
		return nil, &rpcError{Code: codeInvalidParams, Message: "skipRows must not be negative"}
	}
	var result executeResult
	tx, err := s.run(ctx, params.Connection, params.Session, func(conn *pgx.Conn) error {
		// The timeout counts from here, not while waiting for a connection.
		ctx, cancel := withTimeout(ctx, params.TimeoutMs)
		defer cancel()
		var err error
		if params.Limit || params.CountRows {
			result, err = runLimited(ctx, conn, params)
		} else {
			result, err = runQuery(ctx, conn, params.SQL, params.Params, params.MaxRows, params.SkipRows)
		}
		return timeoutError(ctx, err, params.TimeoutMs)
	})
	if err != nil {
		return nil, err
	}
	result.TxStatus = tx
	return result, nil
}

// run calls fn with the connection of session when given, else with
// one from the pool of connection, and returns the session's
// transaction status after it ("" on the pool).  An error is a reply:
// an *rpcError from fn as it is, others as database errors.
func (s *server) run(ctx context.Context, connection, session string, fn func(*pgx.Conn) error) (string, error) {
	if session != "" {
		return s.runOnSession(ctx, session, fn)
	}
	conn, err := s.connection(connection)
	if err != nil {
		return "", err
	}
	pooled, err := conn.pool.Acquire(ctx)
	if err != nil {
		return "", databaseError(err)
	}
	defer pooled.Release()
	if err := fn(pooled.Conn()); err != nil {
		return "", replyError(err)
	}
	return "", nil
}

// replyError returns err as a reply: as it is if it is one already,
// else as a database error.
func replyError(err error) *rpcError {
	var rpcErr *rpcError
	if errors.As(err, &rpcErr) {
		return rpcErr
	}
	return databaseError(err)
}

// columns describes fields, naming their types as Postgres does.
func columns(types *pgtype.Map, fields []pgconn.FieldDescription) []column {
	var cols []column
	for _, field := range fields {
		typeName := strconv.FormatUint(uint64(field.DataTypeOID), 10)
		if t, ok := types.TypeForOID(field.DataTypeOID); ok {
			typeName = t.Name
		}
		cols = append(cols, column{Name: field.Name, Type: typeName})
	}
	return cols
}

// runQuery runs sql on conn and collects every statement's result: up
// to maxRows rows of each, after its first skip rows.  Without values,
// it runs with the simple protocol, so sql may hold several statements;
// with values, with the extended protocol, as one statement whose $1,
// $2... take them, as text whose types Postgres infers (nil: NULL).
func runQuery(ctx context.Context, conn *pgx.Conn, sql string, values []*string, maxRows, skip int) (executeResult, error) {
	types := conn.TypeMap()
	started := time.Now()
	results := []resultSet{}
	if len(values) > 0 {
		args := make([][]byte, len(values))
		for i, value := range values {
			if value != nil {
				// Not nil, even when empty: nil is NULL.
				args[i] = append([]byte{}, *value...)
			}
		}
		set, err := collectRows(types, conn.PgConn().ExecParams(ctx, sql, args, nil, nil, nil), maxRows, skip)
		if err != nil {
			return executeResult{}, err
		}
		results = append(results, set)
	} else {
		reader := conn.PgConn().Exec(ctx, sql)
		for reader.NextResult() {
			set, err := collectRows(types, reader.ResultReader(), maxRows, skip)
			if err != nil {
				reader.Close()
				return executeResult{}, err
			}
			results = append(results, set)
		}
		if err := reader.Close(); err != nil {
			return executeResult{}, err
		}
	}
	return executeResult{ElapsedMs: time.Since(started).Milliseconds(), Results: results}, nil
}

// collectRows reads one statement's result from rows: its columns, up
// to maxRows rows after its first skip rows, and its command tag.
func collectRows(types *pgtype.Map, rows *pgconn.ResultReader, maxRows, skip int) (resultSet, error) {
	set := resultSet{Columns: columns(types, rows.FieldDescriptions())}
	for rows.NextRow() {
		set.TotalRows++
		if set.TotalRows <= skip || len(set.Rows) >= maxRows {
			continue
		}
		values := rows.Values()
		row := make([]*string, len(values))
		for i, value := range values {
			if value != nil {
				text := string(value)
				row[i] = &text
			}
		}
		set.Rows = append(set.Rows, row)
	}
	tag, err := rows.Close()
	if err != nil {
		return resultSet{}, err
	}
	set.Command = tag.String()
	if set.Columns != nil && set.Rows == nil {
		set.Rows = [][]*string{}
	}
	return set, nil
}

// databaseError turns a driver error into a reply carrying Postgres'
// details when there are some.
func databaseError(err error) *rpcError {
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		data := map[string]any{
			"sqlstate": pgErr.Code,
			"severity": pgErr.Severity,
		}
		if pgErr.Detail != "" {
			data["detail"] = pgErr.Detail
		}
		if pgErr.Hint != "" {
			data["hint"] = pgErr.Hint
		}
		if pgErr.Position != 0 {
			data["position"] = pgErr.Position
		}
		return &rpcError{Code: codeDatabaseError, Message: pgErr.Message, Data: data}
	}
	return &rpcError{Code: codeDatabaseError, Message: err.Error()}
}
