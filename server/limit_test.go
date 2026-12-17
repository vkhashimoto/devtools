package main

// These tests need the demo database (scripts/demo-db.sh); they run when
// DEVTOOLS_PG_PORT is set.

import (
	"encoding/json"
	"slices"
	"testing"
)

func executeParamsDemo(t *testing.T, c *client, params map[string]any) (executeResult, *rpcError) {
	t.Helper()
	all := map[string]any{"connection": "local/app"}
	for k, v := range params {
		all[k] = v
	}
	r := c.call("query/execute", all)
	var result executeResult
	if r.Error == nil {
		if err := json.Unmarshal(r.Result, &result); err != nil {
			t.Fatal(err)
		}
	}
	return result, r.Error
}

// expectLimited checks the only result of params: the first column of
// its rows, its TotalRows and More.
func expectLimited(t *testing.T, c *client, params map[string]any, want []string, total int, more bool) {
	t.Helper()
	result, err := executeParamsDemo(t, c, params)
	if err != nil {
		t.Fatalf("%v: %+v", params, err)
	}
	if len(result.Results) != 1 {
		t.Fatalf("%v: %d results", params, len(result.Results))
	}
	set := result.Results[0]
	got := []string{}
	for _, row := range set.Rows {
		got = append(got, *row[0])
	}
	if !slices.Equal(got, want) || set.TotalRows != total || set.More != more {
		t.Errorf("%v: rows %v, total %d, more %v; want %v, %d, %v", params, got, set.TotalRows, set.More, want, total, more)
	}
}

func TestLimitStopsAtTheRowsSent(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	sql := "select generate_series(1, 10) as n"
	expectLimited(t, c, map[string]any{"sql": sql, "maxRows": 3, "limit": true}, []string{"1", "2", "3"}, 3, true)
	expectLimited(t, c, map[string]any{"sql": sql, "maxRows": 3, "skipRows": 3, "limit": true}, []string{"4", "5", "6"}, 6, true)
	expectLimited(t, c, map[string]any{"sql": sql, "maxRows": 3, "skipRows": 9, "limit": true}, []string{"10"}, 10, false)
	// Exactly as many as asked for: none left.
	expectLimited(t, c, map[string]any{"sql": sql, "maxRows": 10, "limit": true},
		[]string{"1", "2", "3", "4", "5", "6", "7", "8", "9", "10"}, 10, false)
	// Without limit, every row is read and counted, as before.
	expectLimited(t, c, map[string]any{"sql": sql, "maxRows": 3}, []string{"1", "2", "3"}, 10, false)

	// Postgres made only the rows sent and the one telling there are more.
	if _, err := executeDemo(t, c, "drop sequence if exists devtools_limit_test; create sequence devtools_limit_test", 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { executeDemo(t, c, "drop sequence if exists devtools_limit_test", 0) })
	expectLimited(t, c, map[string]any{"sql": "select nextval('devtools_limit_test') from generate_series(1, 1000);",
		"maxRows": 3, "limit": true}, []string{"1", "2", "3"}, 3, true)
	if got := poolValue(t, c, "select last_value from devtools_limit_test"); got != "4" {
		t.Errorf("the sequence is at %s, want 4", got)
	}
}

func TestTrimStatement(t *testing.T) {
	for sql, want := range map[string]string{
		// A query file's block: its name, then the --! after the semicolon.
		"--# Testing big table\nselect * from big_orders;\n\n--!": "--# Testing big table\nselect * from big_orders",
		"select 1":                               "select 1",
		"select 1;;  \n":                         "select 1",
		"select 1 -- the one":                    "select 1",
		"select 1 /* a; /* nested */ b; */ ;":    "select 1",
		"select ';' -- x;":                       "select ';'",
		"select 'it''s;' ; -- c":                 "select 'it''s;'",
		"select E'\\';' ;":                       "select E'\\';'",
		`select "a;""b" ;`:                       `select "a;""b"`,
		"select $$;--$$ ;":                       "select $$;--$$",
		"select $fn$ ; $$ ; $fn$;":               "select $fn$ ; $$ ; $fn$",
		"select $1::int; -- p":                   "select $1::int",
		"select 1; select 2; -- both":            "select 1; select 2",
		"-- only a comment;":                     "",
		"select 'unterminated":                   "select 'unterminated",
		"select a$b$ from t; -- $b$ not a quote": "select a$b$ from t",
	} {
		if got := trimStatement(sql); got != want {
			t.Errorf("trimStatement(%q) = %q, want %q", sql, got, want)
		}
	}
}

func TestLimitQueryFileBlock(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	sql := "--# Numbers\nselect generate_series(1, 10) as n;\n\n--!"
	expectLimited(t, c, map[string]any{"sql": sql, "maxRows": 3, "limit": true}, []string{"1", "2", "3"}, 3, true)
	expectLimited(t, c, map[string]any{"sql": sql, "countRows": true}, []string{"10"}, 1, false)
}

func TestLimitKeepsTheQuery(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	// Its order, its own LIMIT, a comment at its end, its parameters.
	expectLimited(t, c, map[string]any{"sql": "select n from generate_series(1, 10) n order by n desc", "maxRows": 3,
		"skipRows": 3, "limit": true}, []string{"7", "6", "5"}, 6, true)
	sql := "select generate_series(1, 10) limit 5 -- the first five"
	expectLimited(t, c, map[string]any{"sql": sql, "maxRows": 3, "limit": true}, []string{"1", "2", "3"}, 3, true)
	expectLimited(t, c, map[string]any{"sql": sql, "maxRows": 3, "skipRows": 3, "limit": true}, []string{"4", "5"}, 5, false)
	expectLimited(t, c, map[string]any{"sql": "select $1::int + n from generate_series(1, 5) n", "params": []any{"10"},
		"maxRows": 2, "limit": true}, []string{"11", "12"}, 2, true)
	// Columns of the same name, and the types of the query's.
	result, err := executeParamsDemo(t, c, map[string]any{"sql": "select 1 as a, 'x' as a, now()::date as d", "limit": true})
	if err != nil {
		t.Fatal(err)
	}
	if set := result.Results[0]; len(set.Columns) != 3 || set.Columns[1].Type != "text" || set.Columns[2].Type != "date" || set.Command != "SELECT 1" {
		t.Errorf("columns: %+v", set)
	}
}

func TestLimitRefusedRunsAsBefore(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	if _, err := executeDemo(t, c, "drop table if exists devtools_limit_writes; create table devtools_limit_writes (n int)", 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { executeDemo(t, c, "drop table if exists devtools_limit_writes", 0) })
	// Several statements: each runs, once, all rows read.
	result, err := executeParamsDemo(t, c, map[string]any{"limit": true, "maxRows": 2,
		"sql": "insert into devtools_limit_writes select generate_series(1, 5); select n from devtools_limit_writes order by n"})
	if err != nil {
		t.Fatal(err)
	}
	if len(result.Results) != 2 || result.Results[1].TotalRows != 5 || len(result.Results[1].Rows) != 2 || result.Results[1].More {
		t.Errorf("several statements: %+v", result.Results)
	}
	result, err = executeParamsDemo(t, c, map[string]any{"limit": true, "sql": "insert into devtools_limit_writes values (6) returning n"})
	if err != nil || result.Results[0].Command != "INSERT 0 1" {
		t.Errorf("insert returning: %+v %+v", result, err)
	}
	if got := poolValue(t, c, "select count(*) from devtools_limit_writes"); got != "6" {
		t.Errorf("%s rows written, want 6", got)
	}
	result, err = executeParamsDemo(t, c, map[string]any{"limit": true, "sql": "show server_version"})
	if err != nil || len(result.Results[0].Rows) != 1 {
		t.Errorf("show: %+v %+v", result, err)
	}
	// Locking rows: all of them, so not limited.
	expectLimited(t, c, map[string]any{"limit": true, "maxRows": 2, "sql": "select n from devtools_limit_writes order by n for update"},
		[]string{"1", "2"}, 6, false)
}

func TestLimitErrors(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	_, err := executeParamsDemo(t, c, map[string]any{"limit": true, "sql": "select 1,\n  nope"})
	if err == nil || err.Message != `column "nope" does not exist` {
		t.Fatalf("error: %+v", err)
	}
	if data, _ := err.Data.(map[string]any); data["position"] != float64(13) {
		t.Errorf("position: %+v", err.Data)
	}
	_, err = executeParamsDemo(t, c, map[string]any{"limit": true, "sql": "select 1 / (n - 3) from generate_series(1, 5) n"})
	if err == nil || err.Message != "division by zero" {
		t.Errorf("error as it runs: %+v", err)
	}
	_, err = executeParamsDemo(t, c, map[string]any{"limit": true, "sql": "select pg_sleep(5)", "timeoutMs": 200})
	if err == nil || err.Data.(map[string]any)["sqlstate"] != "57014" {
		t.Errorf("timeout: %+v", err)
	}
}

func TestLimitInATransaction(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	session := openSession(t, c)
	on := func(sql string) (executeResult, *rpcError) {
		return executeParamsDemo(t, c, map[string]any{"session": session, "sql": sql, "maxRows": 2, "limit": true})
	}
	if _, err := on("begin; create temp table devtools_limit_tx (n int)"); err != nil {
		t.Fatal(err)
	}
	// Refused wrapped, it runs as it is, in the transaction, still open.
	result, err := on("insert into devtools_limit_tx select generate_series(1, 5); select count(*) from devtools_limit_tx")
	if err != nil || *result.Results[1].Rows[0][0] != "5" || result.TxStatus != "transaction" {
		t.Fatalf("several statements: %+v %+v", result, err)
	}
	result, err = on("select n from devtools_limit_tx order by n")
	if err != nil || len(result.Results[0].Rows) != 2 || !result.Results[0].More || result.TxStatus != "transaction" {
		t.Errorf("limited: %+v %+v", result, err)
	}
	// An error of the query fails the transaction, as it would.
	if _, err := on("select nope from devtools_limit_tx"); err == nil || err.Data.(map[string]any)["txStatus"] != "failed" {
		t.Errorf("error: %+v", err)
	}
	if _, err := on("select 1"); err == nil || err.Data.(map[string]any)["sqlstate"] != "25P02" {
		t.Errorf("in the failed transaction: %+v", err)
	}
	result, err = on("rollback")
	if err != nil || result.TxStatus != "idle" {
		t.Errorf("rollback: %+v %+v", result, err)
	}
	// The savepoint ends with the run: none left in a later transaction.
	on("begin")
	on("select 1")
	if _, err := on("rollback to savepoint devtools_wrapped"); err == nil {
		t.Error("the savepoint is left over")
	}
	on("rollback")
}

func TestCountRows(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	expectLimited(t, c, map[string]any{"countRows": true, "sql": "select generate_series(1, 2500) as n;"}, []string{"2500"}, 1, false)
	expectLimited(t, c, map[string]any{"countRows": true, "sql": "select $1::int from generate_series(1, 7)", "params": []any{"1"}},
		[]string{"7"}, 1, false)
	if _, err := executeParamsDemo(t, c, map[string]any{"countRows": true, "sql": "select 1; select 2"}); err == nil || err.Code != codeInvalidParams {
		t.Errorf("several statements: %+v", err)
	}
	// On a session, in its transaction.
	session := openSession(t, c)
	if _, err := executeSession(t, c, session, "begin; create temp table devtools_count (n int); insert into devtools_count select generate_series(1, 3)"); err != nil {
		t.Fatal(err)
	}
	result, err := executeParamsDemo(t, c, map[string]any{"session": session, "countRows": true, "sql": "select * from devtools_count"})
	if err != nil || *result.Results[0].Rows[0][0] != "3" || result.TxStatus != "transaction" {
		t.Errorf("on the session: %+v %+v", result, err)
	}
	executeSession(t, c, session, "rollback")
}
