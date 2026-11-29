package main

// These tests need the demo database (scripts/demo-db.sh); they run when
// DEVTOOLS_PG_PORT is set.

import (
	"encoding/json"
	"fmt"
	"reflect"
	"testing"
	"time"
)

func describeTableDemo(t *testing.T, c *client, schema, name string) (tableDetails, *rpcError) {
	t.Helper()
	r := c.call("schema/table", map[string]any{"connection": "local/app", "schema": schema, "name": name})
	var details tableDetails
	if r.Error == nil {
		if err := json.Unmarshal(r.Result, &details); err != nil {
			t.Fatal(err)
		}
	}
	return details, r.Error
}

func TestDescribeTableOrders(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	// Unqualified, it is found through the search_path.
	for _, schema := range []string{"", "public"} {
		orders, err := describeTableDemo(t, c, schema, "orders")
		if err != nil {
			t.Fatalf("schema %q: %+v", schema, err)
		}
		if orders.Schema != "public" || orders.Name != "orders" || orders.Kind != "table" || orders.Definition != nil {
			t.Errorf("orders: %+v", orders)
		}
		names := []string{}
		for _, column := range orders.Columns {
			names = append(names, column.Name)
		}
		if !reflect.DeepEqual(names, []string{"id", "customer", "total", "status", "created_at"}) {
			t.Errorf("columns: %+v", orders.Columns)
		}
		id, total, created := orders.Columns[0], orders.Columns[2], orders.Columns[4]
		if id.Type != "integer" || id.Nullable || id.Default == nil || *id.Default != "nextval('orders_id_seq'::regclass)" {
			t.Errorf("id: %+v", id)
		}
		if total.Type != "numeric(10,2)" || total.Nullable || total.Default != nil {
			t.Errorf("total: %+v", total)
		}
		if created.Type != "timestamp with time zone" || !created.Nullable || created.Default == nil || *created.Default != "now()" {
			t.Errorf("created_at: %+v", created)
		}
		if !reflect.DeepEqual(orders.PrimaryKey, &tableKey{Name: "orders_pkey", Columns: []string{"id"}}) {
			t.Errorf("primary key: %+v", orders.PrimaryKey)
		}
		if len(orders.Indexes) == 0 || orders.Indexes[0].Name != "orders_pkey" || !orders.Indexes[0].Primary ||
			orders.Indexes[0].Definition != "CREATE UNIQUE INDEX orders_pkey ON public.orders USING btree (id)" {
			t.Errorf("indexes: %+v", orders.Indexes)
		}
	}
}

func TestDescribeTableKeysIndexesAndComments(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	schema := fmt.Sprintf("describe_table_%d", time.Now().UnixNano())
	setup := fmt.Sprintf(`create schema %[1]s;
create table %[1]s.customers (
  region text,
  code int,
  name text not null,
  primary key (region, code),
  constraint customers_code_key unique (code, region)
);
comment on table %[1]s.customers is 'People who buy';
comment on column %[1]s.customers.name is 'Full name';
create table %[1]s."Lines" (
  id int generated always as identity primary key,
  region text,
  code int,
  qty int default 1,
  double_qty int generated always as (qty * 2) stored,
  constraint lines_customer foreign key (code, region) references %[1]s.customers (code, region),
  constraint lines_qty_positive check (qty > 0)
);
create index lines_qty on %[1]s."Lines" (qty) where qty > 1;
create view %[1]s.big_lines as select id, qty from %[1]s."Lines" where qty > 10;`, schema)
	if _, err := executeDemo(t, c, setup, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { executeDemo(t, c, "drop schema "+schema+" cascade", 0) })

	customers, err := describeTableDemo(t, c, schema, "customers")
	if err != nil {
		t.Fatal(err)
	}
	if customers.Comment == nil || *customers.Comment != "People who buy" {
		t.Errorf("comment: %v", customers.Comment)
	}
	if name := customers.Columns[2]; name.Comment == nil || *name.Comment != "Full name" || name.Nullable {
		t.Errorf("name: %+v", name)
	}
	if !reflect.DeepEqual(customers.PrimaryKey, &tableKey{Name: "customers_pkey", Columns: []string{"region", "code"}}) {
		t.Errorf("primary key: %+v", customers.PrimaryKey)
	}
	if len(customers.Indexes) != 2 || customers.Indexes[1].Name != "customers_code_key" || !customers.Indexes[1].Unique {
		t.Errorf("indexes: %+v", customers.Indexes)
	}
	wantIn := []tableForeignKey{{Name: "lines_customer", Schema: schema, Table: "Lines",
		Columns: []string{"code", "region"}, RefColumns: []string{"code", "region"},
		Definition: fmt.Sprintf("FOREIGN KEY (code, region) REFERENCES %s.customers(code, region)", schema)}}
	if !reflect.DeepEqual(customers.ReferencedBy, wantIn) || len(customers.ForeignKeys) != 0 {
		t.Errorf("referenced by: %+v, foreign keys %+v", customers.ReferencedBy, customers.ForeignKeys)
	}

	// Names are exact: a quoted, mixed-case one included.
	lines, err := describeTableDemo(t, c, schema, "Lines")
	if err != nil {
		t.Fatal(err)
	}
	wantOut := []tableForeignKey{{Name: "lines_customer", Columns: []string{"code", "region"},
		RefSchema: schema, RefTable: "customers", RefColumns: []string{"code", "region"},
		Definition: wantIn[0].Definition}}
	if !reflect.DeepEqual(lines.ForeignKeys, wantOut) || len(lines.ReferencedBy) != 0 {
		t.Errorf("foreign keys: %+v, referenced by %+v", lines.ForeignKeys, lines.ReferencedBy)
	}
	// Check constraints, NOT NULL aside; none is an empty list.
	if want := []tableCheck{{Name: "lines_qty_positive", Definition: "CHECK ((qty > 0))"}}; !reflect.DeepEqual(lines.Checks, want) {
		t.Errorf("checks: %+v", lines.Checks)
	}
	if customers.Checks == nil || len(customers.Checks) != 0 {
		t.Errorf("customers checks: %#v", customers.Checks)
	}
	if id := lines.Columns[0]; id.Default == nil || *id.Default != "generated always as identity" {
		t.Errorf("identity: %+v", id)
	}
	if double := lines.Columns[4]; double.Default == nil || *double.Default != "generated always as ((qty * 2)) stored" {
		t.Errorf("generated: %+v", double)
	}
	if qty := lines.Columns[3]; qty.Default == nil || *qty.Default != "1" || !qty.Nullable {
		t.Errorf("qty: %+v", qty)
	}
	var partial *tableIndex
	for i := range lines.Indexes {
		if lines.Indexes[i].Name == "lines_qty" {
			partial = &lines.Indexes[i]
		}
	}
	if partial == nil || partial.Definition != fmt.Sprintf(`CREATE INDEX lines_qty ON %s."Lines" USING btree (qty) WHERE (qty > 1)`, schema) {
		t.Errorf("indexes: %+v", lines.Indexes)
	}
	if _, err := describeTableDemo(t, c, schema, "lines"); err == nil {
		t.Error("lines found, though only \"Lines\" exists")
	}

	view, err := describeTableDemo(t, c, schema, "big_lines")
	if err != nil {
		t.Fatal(err)
	}
	if view.Kind != "view" || view.Definition == nil || len(view.Columns) != 2 ||
		view.PrimaryKey != nil || len(view.Indexes) != 0 {
		t.Errorf("view: %+v", view)
	}
}

func TestDescribeTableMissing(t *testing.T) {
	c := startServer(t)
	openDemo(t, c, nil)
	for _, tc := range []struct{ schema, name, message string }{
		{"", "no_such_table", `relation "no_such_table" does not exist`},
		{"public", "no_such_table", `relation "public.no_such_table" does not exist`},
		{"no_such_schema", "orders", `relation "no_such_schema.orders" does not exist`},
	} {
		_, err := describeTableDemo(t, c, tc.schema, tc.name)
		if err == nil || err.Code != codeDatabaseError || err.Message != tc.message ||
			err.Data.(map[string]any)["sqlstate"] != "42P01" {
			t.Errorf("%s.%s: got %+v", tc.schema, tc.name, err)
		}
	}
	if _, err := describeTableDemo(t, c, "", ""); err == nil || err.Code != codeInvalidParams {
		t.Errorf("no name: got %+v", err)
	}
}

func TestDescribeTableUnknownConnection(t *testing.T) {
	c := startServer(t)
	r := c.call("schema/table", map[string]any{"connection": "missing", "name": "orders"})
	if r.Error == nil || r.Error.Code != codeConnectionNotFound {
		t.Fatalf("got %+v", r.Error)
	}
}
