package main

// query/export writes the rows of a query to a file as they arrive, as
// CSV or as INSERT statements, so they never pass through the client.

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

type exportResult struct {
	// Exported is false when no statement returned rows; the file is
	// then left as it was.
	Exported  bool     `json:"exported"`
	Rows      int      `json:"rows"`
	Commands  []string `json:"commands"`
	ElapsedMs int64    `json:"elapsedMs"`
	TxStatus  string   `json:"txStatus,omitempty"`
}

// export runs every statement of params.SQL and writes the rows of the
// last one that returns rows to params.File, or of statement
// params.Result (from 1) when given: as CSV, or as INSERT statements
// into params.Table.  It writes to a temporary file next to
// it and renames it only once every statement succeeded, so a failed
// run leaves params.File as it was.  It runs on params.Session when
// given, else on a connection from the pool.  query/cancel with
// params.RunID cancels it, and params.TimeoutMs limits it, as for
// query/execute.
func (s *server) export(ctx context.Context, raw json.RawMessage) (any, error) {
	var params struct {
		Connection string `json:"connection"`
		Session    string `json:"session"`
		SQL        string `json:"sql"`
		Format     string `json:"format"`
		File       string `json:"file"`
		Table      string `json:"table"`
		Result     int    `json:"result"`
		RunID      string `json:"runId"`
		TimeoutMs  int64  `json:"timeoutMs"`
	}
	if err := decodeParams(raw, &params); err != nil {
		return nil, err
	}
	if err := checkTimeout(params.TimeoutMs); err != nil {
		return nil, err
	}
	ctx, done := s.startRun(ctx, params.RunID)
	defer done()
	if params.Format != "csv" && params.Format != "sql" {
		return nil, &rpcError{Code: codeInvalidParams, Message: "format must be csv or sql"}
	}
	if params.Result < 0 {
		return nil, &rpcError{Code: codeInvalidParams, Message: "result must be a statement's number, from 1"}
	}
	if !filepath.IsAbs(params.File) {
		return nil, &rpcError{Code: codeInvalidParams, Message: "file must be an absolute path"}
	}
	if params.Format == "sql" && strings.TrimSpace(params.Table) == "" {
		return nil, &rpcError{Code: codeInvalidParams, Message: "table is needed for INSERT statements"}
	}

	if err := os.MkdirAll(filepath.Dir(params.File), 0o755); err != nil {
		return nil, fileError(err)
	}
	tmp, err := os.CreateTemp(filepath.Dir(params.File), "."+filepath.Base(params.File)+".*")
	if err != nil {
		return nil, fileError(err)
	}
	defer func() {
		tmp.Close()
		os.Remove(tmp.Name()) // Gone already once renamed.
	}()

	var result exportResult
	tx, err := s.run(ctx, params.Connection, params.Session, func(conn *pgx.Conn) error {
		ctx, cancel := withTimeout(ctx, params.TimeoutMs)
		defer cancel()
		var err error
		result, err = writeExport(ctx, conn, params.SQL, tmp, params.Format, params.Table, params.Result)
		return timeoutError(ctx, err, params.TimeoutMs)
	})
	if err != nil {
		return nil, err
	}
	result.TxStatus = tx
	if !result.Exported {
		return result, nil
	}
	mode := os.FileMode(0o644)
	if info, err := os.Stat(params.File); err == nil {
		mode = info.Mode().Perm()
	}
	if err := tmp.Chmod(mode); err != nil {
		return nil, fileError(err)
	}
	if err := tmp.Close(); err != nil {
		return nil, fileError(err)
	}
	if err := os.Rename(tmp.Name(), params.File); err != nil {
		return nil, fileError(err)
	}
	return result, nil
}

func fileError(err error) *rpcError {
	return &rpcError{Code: codeFileError, Message: err.Error()}
}

// writeExport runs sql on conn with the simple protocol and writes the
// rows of each statement that returns rows to out, starting it over
// each time, so the last such statement's rows are what remains.  With
// only (from 1), only the rows of that statement are written.
func writeExport(ctx context.Context, conn *pgx.Conn, sql string, out *os.File, format, table string, only int) (exportResult, error) {
	types := conn.TypeMap()
	started := time.Now()
	w := bufio.NewWriterSize(out, 64*1024)
	var result exportResult
	reader := conn.PgConn().Exec(ctx, sql)
	for statement := 1; reader.NextResult(); statement++ {
		rows := reader.ResultReader()
		if fields := rows.FieldDescriptions(); len(fields) > 0 && (only == 0 || only == statement) {
			if err := restart(out, w); err != nil {
				reader.Close()
				return result, fileError(err)
			}
			writeRow := rowWriter(w, format, table, columns(types, fields))
			result.Exported, result.Rows = true, 0
			for rows.NextRow() {
				writeRow(rows.Values())
				result.Rows++
			}
		}
		tag, err := rows.Close()
		if err != nil {
			reader.Close()
			return result, err
		}
		result.Commands = append(result.Commands, tag.String())
		if err := w.Flush(); err != nil {
			reader.Close()
			return result, fileError(err)
		}
	}
	if err := reader.Close(); err != nil {
		return result, err
	}
	result.ElapsedMs = time.Since(started).Milliseconds()
	return result, nil
}

// restart empties out and resets w, which writes to it.
func restart(out *os.File, w *bufio.Writer) error {
	if _, err := out.Seek(0, io.SeekStart); err != nil {
		return err
	}
	if err := out.Truncate(0); err != nil {
		return err
	}
	w.Reset(out)
	return nil
}

// rowWriter writes the header for cols to w, if format has one, and
// returns a function that writes one row of values (nil is NULL).
// Write errors stay in w until it is flushed.
func rowWriter(w *bufio.Writer, format, table string, cols []column) func([][]byte) {
	if format == "csv" {
		for i, col := range cols {
			if i > 0 {
				w.WriteByte(',')
			}
			w.WriteString(csvField([]byte(col.Name)))
		}
		w.WriteByte('\n')
		return func(values [][]byte) {
			for i, value := range values {
				if i > 0 {
					w.WriteByte(',')
				}
				w.WriteString(csvField(value))
			}
			w.WriteByte('\n')
		}
	}
	names := make([]string, len(cols))
	for i, col := range cols {
		names[i] = sqlIdentifier(col.Name)
	}
	prefix := "INSERT INTO " + strings.TrimSpace(table) + " (" + strings.Join(names, ", ") + ") VALUES ("
	return func(values [][]byte) {
		w.WriteString(prefix)
		for i, value := range values {
			if i > 0 {
				w.WriteString(", ")
			}
			w.WriteString(sqlLiteral(value, cols[i].Type))
		}
		w.WriteString(");\n")
	}
}

// csvField returns value as a CSV field, quoted as RFC 4180 says.  NULL
// is an empty field and an empty string "", so the two differ.
func csvField(value []byte) string {
	text := string(value)
	switch {
	case value == nil:
		return ""
	case text == "":
		return `""`
	case strings.ContainsAny(text, ",\"\n\r"):
		return `"` + strings.ReplaceAll(text, `"`, `""`) + `"`
	default:
		return text
	}
}

// Postgres' reserved words, which column names must quote.
var reservedWords = map[string]bool{}

func init() {
	for _, word := range strings.Fields(`all analyse analyze and any array as asc
		asymmetric authorization binary both case cast check collate collation column
		concurrently constraint create cross current_catalog current_date current_role
		current_schema current_time current_timestamp current_user default deferrable
		desc distinct do else end except false fetch for foreign freeze from full grant
		group having ilike in initially inner intersect into is isnull join lateral
		leading left like limit localtime localtimestamp natural not notnull null offset
		on only or order outer overlaps placing primary references returning right select
		session_user similar some symmetric system_user table tablesample then to trailing
		true union unique user using variadic verbose when where window with`) {
		reservedWords[word] = true
	}
}

// sqlIdentifier returns the column name, double-quoted when Postgres
// needs it.
func sqlIdentifier(name string) string {
	plain := name != "" && !reservedWords[name]
	for i, r := range name {
		if !(r == '_' || r >= 'a' && r <= 'z' || i > 0 && (r >= '0' && r <= '9' || r == '$')) {
			plain = false
		}
	}
	if plain {
		return name
	}
	return `"` + strings.ReplaceAll(name, `"`, `""`) + `"`
}

// Column types whose values are written as numbers.
var numberTypes = map[string]bool{
	"int2": true, "int4": true, "int8": true, "float4": true, "float8": true,
	"numeric": true, "oid": true,
}

// sqlLiteral returns value, of the Postgres type typeName, as an SQL
// literal: numbers and booleans as they are, the rest as strings.
func sqlLiteral(value []byte, typeName string) string {
	text := string(value)
	switch {
	case value == nil:
		return "NULL"
	case typeName == "bool":
		if text == "t" {
			return "TRUE"
		}
		return "FALSE"
	// NaN and Infinity are numbers only as strings.
	case numberTypes[typeName] && text != "" && strings.Trim(text, "-+0123456789.eE") == "":
		return text
	default:
		return "'" + strings.ReplaceAll(text, "'", "''") + "'"
	}
}
