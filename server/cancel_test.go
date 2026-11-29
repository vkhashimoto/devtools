package main

// These tests need the demo database (scripts/demo-db.sh); they run when
// DEVTOOLS_PG_PORT is set.

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// runAndCancel sends method with params, a run that takes a while,
// cancels it once it has started and returns the replies to both.
func runAndCancel(t *testing.T, c *client, method string, params map[string]any) (run, cancel reply) {
	t.Helper()
	params["runId"] = "cancel-test"
	send := func(method string, params any) int {
		c.nextID++
		body, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": c.nextID, "method": method, "params": params})
		if err != nil {
			t.Fatal(err)
		}
		c.send(string(body))
		return c.nextID
	}
	started := time.Now()
	runID := send(method, params)
	time.Sleep(300 * time.Millisecond)
	cancelID := send("query/cancel", map[string]any{"runId": "cancel-test"})
	replies := map[int]reply{}
	for range 2 {
		r := c.receive()
		replies[r.ID] = r
	}
	if elapsed := time.Since(started); elapsed > 5*time.Second {
		t.Errorf("the cancelled run took %v", elapsed)
	}
	if string(replies[cancelID].Result) != `{"cancelled":true}` {
		t.Errorf("query/cancel: %s %+v", replies[cancelID].Result, replies[cancelID].Error)
	}
	return replies[runID], replies[cancelID]
}

// cancelledError checks that r is Postgres' error for a cancelled
// statement and returns its data.
func cancelledError(t *testing.T, r reply) map[string]any {
	t.Helper()
	if r.Error == nil || r.Error.Code != codeDatabaseError {
		t.Fatalf("cancelled run: %s %+v", r.Result, r.Error)
	}
	data, _ := r.Error.Data.(map[string]any)
	if data["sqlstate"] != "57014" {
		t.Fatalf("cancelled run: %+v", r.Error)
	}
	return data
}

// A cancel request stops the statement, not the connection: the
// session keeps its state, and a transaction is left failed.
func TestCancelKeepsTheSession(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	s := openSession(t, c)
	pid := sessionValue(t, c, s, "select pg_backend_pid()")
	if _, err := executeSession(t, c, s, "create temp table cancel_kept (x int); insert into cancel_kept values (1)"); err != nil {
		t.Fatal(err)
	}

	run, _ := runAndCancel(t, c, "query/execute",
		map[string]any{"connection": "local/app", "session": s, "sql": "select pg_sleep(30)"})
	if data := cancelledError(t, run); data["txStatus"] != "idle" {
		t.Errorf("after a cancel outside a transaction: %+v", data)
	}
	if got := sessionValue(t, c, s, "select pg_backend_pid()"); got != pid {
		t.Errorf("the session's connection changed: %s, was %s", got, pid)
	}
	if got := sessionValue(t, c, s, "select count(*) from cancel_kept"); got != "1" {
		t.Errorf("temp table holds %s rows", got)
	}

	if _, err := executeSession(t, c, s, "begin; insert into cancel_kept values (2)"); err != nil {
		t.Fatal(err)
	}
	run, _ = runAndCancel(t, c, "query/execute",
		map[string]any{"connection": "local/app", "session": s, "sql": "select pg_sleep(30)"})
	if data := cancelledError(t, run); data["txStatus"] != "failed" {
		t.Errorf("after a cancel in a transaction: %+v", data)
	}
	if result, err := executeSession(t, c, s, "rollback"); err != nil || result.TxStatus != "idle" {
		t.Fatalf("rollback: %+v, %+v", result, err)
	}
	if got := sessionValue(t, c, s, "select count(*) from cancel_kept"); got != "1" {
		t.Errorf("temp table holds %s rows after the rollback", got)
	}
}

func TestCancelPoolRun(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	run, _ := runAndCancel(t, c, "query/execute",
		map[string]any{"connection": "local/app", "sql": "select 1; select pg_sleep(30)"})
	cancelledError(t, run)
	if got := poolValue(t, c, "select 2"); got != "2" {
		t.Errorf("pool after a cancel: %s", got)
	}
}

func TestCancelExport(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	file := filepath.Join(t.TempDir(), "out.csv")
	run, _ := runAndCancel(t, c, "query/export", map[string]any{"connection": "local/app",
		"sql": "select pg_sleep(30)", "format": "csv", "file": file})
	cancelledError(t, run)
	if entries, _ := os.ReadDir(filepath.Dir(file)); len(entries) != 0 {
		t.Errorf("a cancelled export left %v", entries)
	}
}

func TestCancelEndedOrUnknownRun(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	r := c.call("query/execute", map[string]any{"connection": "local/app", "sql": "select 1", "runId": "cancel-ended"})
	if r.Error != nil {
		t.Fatal(r.Error)
	}
	for _, id := range []string{"cancel-ended", "cancel-unknown"} {
		r := c.call("query/cancel", map[string]any{"runId": id})
		if r.Error != nil || string(r.Result) != `{"cancelled":false}` {
			t.Errorf("%s: %s %+v", id, r.Result, r.Error)
		}
	}
	if r := c.call("query/cancel", map[string]any{}); r.Error == nil || r.Error.Code != codeInvalidParams {
		t.Errorf("no runId: %+v", r.Error)
	}
}
