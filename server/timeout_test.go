package main

// The Postgres tests need the demo database (scripts/demo-db.sh); they
// run when DEVTOOLS_PG_PORT is set.

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestFormatTimeout(t *testing.T) {
	for ms, want := range map[int64]string{
		500: "500ms", 1500: "1500ms", 1000: "1s", 30000: "30s", 90000: "90s",
		60000: "1min", 600000: "10min", 3600000: "1h", 7200000: "2h", 5400000: "90min",
	} {
		if got := formatTimeout(ms); got != want {
			t.Errorf("formatTimeout(%d) = %q, want %q", ms, got, want)
		}
	}
}

// timedOutError checks that r is the error of a run stopped by its
// timeout, given as text, and returns its data.
func timedOutError(t *testing.T, r reply, timeout string) map[string]any {
	t.Helper()
	data := cancelledError(t, r)
	want := "canceling statement due to statement timeout (devtools timeout " + timeout + ")"
	if r.Error.Message != want {
		t.Errorf("message %q, want %q", r.Error.Message, want)
	}
	return data
}

// timedCall sends method with params and checks it took less than limit.
func timedCall(t *testing.T, c *client, method string, params map[string]any, limit time.Duration) reply {
	t.Helper()
	started := time.Now()
	r := c.call(method, params)
	if elapsed := time.Since(started); elapsed > limit {
		t.Errorf("%s took %v", method, elapsed)
	}
	return r
}

func TestTimeoutPoolRun(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	r := timedCall(t, c, "query/execute", map[string]any{"connection": "local/app",
		"sql": "select 1; select pg_sleep(30)", "timeoutMs": 300}, 5*time.Second)
	if data := timedOutError(t, r, "300ms"); data["txStatus"] != nil {
		t.Errorf("a pool run has no txStatus: %+v", data)
	}
	if got := poolValue(t, c, "select 2"); got != "2" {
		t.Errorf("pool after a timeout: %s", got)
	}
}

// The timeout cancels the statement, not the connection: the session
// keeps its state, and a transaction is left failed.
func TestTimeoutKeepsTheSession(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	s := openSession(t, c)
	pid := sessionValue(t, c, s, "select pg_backend_pid()")
	if _, err := executeSession(t, c, s, "create temp table timeout_kept (x int); insert into timeout_kept values (1)"); err != nil {
		t.Fatal(err)
	}

	r := timedCall(t, c, "query/execute", map[string]any{"connection": "local/app", "session": s,
		"sql": "select pg_sleep(30)", "timeoutMs": 1000}, 5*time.Second)
	if data := timedOutError(t, r, "1s"); data["txStatus"] != "idle" {
		t.Errorf("after a timeout outside a transaction: %+v", data)
	}
	if got := sessionValue(t, c, s, "select pg_backend_pid()"); got != pid {
		t.Errorf("the session's connection changed: %s, was %s", got, pid)
	}
	if got := sessionValue(t, c, s, "select count(*) from timeout_kept"); got != "1" {
		t.Errorf("temp table holds %s rows", got)
	}
	// Nothing was SET on the session for the timeout.
	if state := sessionStateOf(t, c, s); len(state.Settings) != 0 {
		t.Errorf("session settings after a timeout: %v", state.Settings)
	}

	if _, err := executeSession(t, c, s, "begin"); err != nil {
		t.Fatal(err)
	}
	r = c.call("query/execute", map[string]any{"connection": "local/app", "session": s,
		"sql": "select pg_sleep(30)", "timeoutMs": 300})
	if data := timedOutError(t, r, "300ms"); data["txStatus"] != "failed" {
		t.Errorf("after a timeout in a transaction: %+v", data)
	}
	if result, err := executeSession(t, c, s, "rollback"); err != nil || result.TxStatus != "idle" {
		t.Fatalf("rollback: %+v, %+v", result, err)
	}
}

func TestTimeoutNotReached(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	s := openSession(t, c)
	for _, session := range []string{"", s} {
		params := map[string]any{"connection": "local/app", "sql": "select pg_sleep(0.1); select 42", "timeoutMs": 5000}
		if session != "" {
			params["session"] = session
		}
		r := c.call("query/execute", params)
		if r.Error != nil {
			t.Fatalf("session %q: %+v", session, r.Error)
		}
		if !strings.Contains(string(r.Result), `"42"`) {
			t.Errorf("session %q: %s", session, r.Result)
		}
	}
	// A later run on the session is not cut short by the earlier timeout.
	if got := sessionValue(t, c, s, "select pg_sleep(0.5)::text || 'ok'"); got != "ok" {
		t.Errorf("run after a timed run: %s", got)
	}
}

// Postgres' own statement_timeout keeps its message: only devtools'
// timeout says so.
func TestTimeoutOfPostgresItself(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	r := c.call("query/execute", map[string]any{"connection": "local/app",
		"sql": "set statement_timeout = 200; select pg_sleep(30)", "timeoutMs": 10000})
	cancelledError(t, r)
	if r.Error.Message != "canceling statement due to statement timeout" {
		t.Errorf("message %q", r.Error.Message)
	}
}

// A run cancelled by the user before its timeout says so.
func TestTimeoutThenUserCancel(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	run, _ := runAndCancel(t, c, "query/execute",
		map[string]any{"connection": "local/app", "sql": "select pg_sleep(30)", "timeoutMs": 20000})
	cancelledError(t, run)
	if run.Error.Message != "canceling statement due to user request" {
		t.Errorf("message %q", run.Error.Message)
	}
}

func TestTimeoutExport(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	file := filepath.Join(t.TempDir(), "out.csv")
	r := timedCall(t, c, "query/export", map[string]any{"connection": "local/app",
		"sql": "select pg_sleep(30)", "format": "csv", "file": file, "timeoutMs": 300}, 5*time.Second)
	timedOutError(t, r, "300ms")
	if entries, _ := os.ReadDir(filepath.Dir(file)); len(entries) != 0 {
		t.Errorf("a timed out export left %v", entries)
	}
	if _, err := exportDemo(t, c, map[string]any{"sql": "select 1 as n", "format": "csv",
		"file": file, "timeoutMs": 5000}); err != nil {
		t.Fatal(err)
	}
	if got := readFile(t, file); got != "n\n1\n" {
		t.Errorf("export under its timeout: %q", got)
	}
}

func TestTimeoutParams(t *testing.T) {
	c := startServer(t)
	for _, method := range []string{"query/execute", "query/export"} {
		r := c.call(method, map[string]any{"connection": "local/app", "sql": "select 1",
			"format": "csv", "file": "/tmp/x.csv", "timeoutMs": -1})
		if r.Error == nil || r.Error.Code != codeInvalidParams {
			t.Errorf("%s with a negative timeout: %s %+v", method, r.Result, r.Error)
		}
	}
}
