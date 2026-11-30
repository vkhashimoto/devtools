package main

// The query/export tests need the demo database: they run only when
// DEVTOOLS_PG_PORT is set.

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestCSVField(t *testing.T) {
	for _, c := range []struct {
		value []byte
		want  string
	}{
		{nil, ""},
		{[]byte{}, `""`},
		{[]byte("acme"), "acme"},
		{[]byte("a|b"), "a|b"},
		{[]byte("globex, inc"), `"globex, inc"`},
		{[]byte("said \"hi\"\nbye"), "\"said \"\"hi\"\"\nbye\""},
	} {
		if got := csvField(c.value); got != c.want {
			t.Errorf("csvField(%q) = %q, want %q", c.value, got, c.want)
		}
	}
}

func TestSQLIdentifierAndLiteral(t *testing.T) {
	for name, want := range map[string]string{
		"id": "id", "total_2": "total_2", "order": `"order"`, "Paid": `"Paid"`,
		"2nd": `"2nd"`, `a"b`: `"a""b"`, "": `""`,
	} {
		if got := sqlIdentifier(name); got != want {
			t.Errorf("sqlIdentifier(%q) = %q, want %q", name, got, want)
		}
	}
	for _, c := range []struct {
		value    []byte
		typeName string
		want     string
	}{
		{nil, "int4", "NULL"},
		{[]byte("42"), "int4", "42"},
		{[]byte("-1.5e3"), "numeric", "-1.5e3"},
		{[]byte("NaN"), "float8", "'NaN'"},
		{[]byte("t"), "bool", "TRUE"},
		{[]byte("f"), "bool", "FALSE"},
		{[]byte("it's"), "text", "'it''s'"},
		{[]byte("42"), "text", "'42'"},
	} {
		if got := sqlLiteral(c.value, c.typeName); got != c.want {
			t.Errorf("sqlLiteral(%q, %s) = %q, want %q", c.value, c.typeName, got, c.want)
		}
	}
}

func exportDemo(t *testing.T, c *client, params map[string]any) (exportResult, *rpcError) {
	t.Helper()
	if _, ok := params["connection"]; !ok {
		params["connection"] = "local/app"
	}
	r := c.call("query/export", params)
	var result exportResult
	if r.Error == nil {
		if err := json.Unmarshal(r.Result, &result); err != nil {
			t.Fatal(err)
		}
	}
	return result, r.Error
}

func readFile(t *testing.T, file string) string {
	t.Helper()
	data, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestPostgresExportOneResult(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	file := filepath.Join(t.TempDir(), "first.csv")
	sql := "select id from orders where id < 3 order by id; update orders set status = status; select 'last' as a"

	// The first statement's rows, though a later one returns rows too.
	result, err := exportDemo(t, c, map[string]any{"sql": sql, "format": "csv", "file": file, "result": 1})
	if err != nil || !result.Exported || result.Rows != 2 || len(result.Commands) != 3 {
		t.Fatalf("got %+v, %+v", result, err)
	}
	if got := readFile(t, file); got != "id\n1\n2\n" {
		t.Errorf("file: %q", got)
	}
	// A statement without rows, or past the last one: nothing exported,
	// the file left as it was.
	for _, n := range []int{2, 9} {
		result, err = exportDemo(t, c, map[string]any{"sql": sql, "format": "csv", "file": file, "result": n})
		if err != nil || result.Exported {
			t.Errorf("result %d: got %+v, %+v", n, result, err)
		}
	}
	if got := readFile(t, file); got != "id\n1\n2\n" {
		t.Errorf("file changed: %q", got)
	}
	if _, err := exportDemo(t, c, map[string]any{"sql": sql, "format": "csv", "file": file, "result": -1}); err == nil || err.Code != codeInvalidParams {
		t.Errorf("negative result: %+v", err)
	}
}

func TestPostgresExport(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	file := filepath.Join(t.TempDir(), "sub", "orders.csv")

	// The last statement that returns rows, though a command comes after.
	result, err := exportDemo(t, c, map[string]any{
		"sql":    "begin; select 1 as n; select id, customer, null::text as note, '' as empty from orders order by id; commit",
		"format": "csv", "file": file,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !result.Exported || result.Rows != 3 || !reflect.DeepEqual(result.Commands, []string{"BEGIN", "SELECT 1", "SELECT 3", "COMMIT"}) {
		t.Errorf("got %+v", result)
	}
	want := "id,customer,note,empty\n1,acme,,\"\"\n2,globex,,\"\"\n3,initech,,\"\"\n"
	if got := readFile(t, file); got != want {
		t.Errorf("file:\n%s\nwant:\n%s", got, want)
	}

	// No statement returns rows: the file stays as it was.
	result, err = exportDemo(t, c, map[string]any{
		"sql": "update orders set status = status", "format": "csv", "file": file,
	})
	if err != nil || result.Exported || !reflect.DeepEqual(result.Commands, []string{"UPDATE 3"}) {
		t.Errorf("got %+v, %+v", result, err)
	}
	// A failure too, rows written before it included.
	_, err = exportDemo(t, c, map[string]any{
		"sql": "select id from orders; select nope from orders", "format": "csv", "file": file,
	})
	if err == nil || err.Code != codeDatabaseError {
		t.Errorf("got %+v", err)
	}
	if got := readFile(t, file); got != want {
		t.Errorf("file changed:\n%s", got)
	}
	if entries, _ := os.ReadDir(filepath.Dir(file)); len(entries) != 1 {
		t.Errorf("temporary files left: %v", entries)
	}

	sqlFile := filepath.Join(t.TempDir(), "orders.sql")
	result, err = exportDemo(t, c, map[string]any{
		"sql":    "select id, customer, id > 1 as \"Later\" from orders where id < 3 order by id",
		"format": "sql", "file": sqlFile, "table": "orders_copy",
	})
	if err != nil || result.Rows != 2 {
		t.Fatalf("got %+v, %+v", result, err)
	}
	want = "INSERT INTO orders_copy (id, customer, \"Later\") VALUES (1, 'acme', FALSE);\n" +
		"INSERT INTO orders_copy (id, customer, \"Later\") VALUES (2, 'globex', TRUE);\n"
	if got := readFile(t, sqlFile); got != want {
		t.Errorf("file:\n%s\nwant:\n%s", got, want)
	}
}

func TestPostgresExportOnSession(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	r := c.call("session/open", map[string]any{"connection": "local/app"})
	if r.Error != nil {
		t.Fatal(r.Error)
	}
	var opened struct{ Session string }
	json.Unmarshal(r.Result, &opened)
	file := filepath.Join(t.TempDir(), "temp.csv")

	// The session's temp table and open transaction.
	result, err := exportDemo(t, c, map[string]any{
		"session": opened.Session, "format": "csv", "file": file,
		"sql": "begin; create temp table picked as select customer from orders where id = 2; select * from picked",
	})
	if err != nil || result.TxStatus != "transaction" {
		t.Fatalf("got %+v, %+v", result, err)
	}
	if got := readFile(t, file); got != "customer\nglobex\n" {
		t.Errorf("file: %q", got)
	}
}

func TestExportParams(t *testing.T) {
	c := startServer(t)
	for _, params := range []map[string]any{
		{"sql": "select 1", "format": "json", "file": "/tmp/x"},
		{"sql": "select 1", "format": "csv", "file": "relative.csv"},
		{"sql": "select 1", "format": "sql", "file": "/tmp/x.sql", "table": " "},
	} {
		if _, err := exportDemo(t, c, params); err == nil || err.Code != codeInvalidParams {
			t.Errorf("%v: got %+v", params, err)
		}
	}
}
