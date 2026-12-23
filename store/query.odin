// Small queries: the rows as text, for code where one more prepared statement by hand would say nothing.
package store

import "core:fmt"

import "../sqlite"

// query runs one statement and gives every row's columns as text, NULL as "". A bind is a string, an integer or a
// float; nil binds NULL.
query :: proc(s: ^STORE, sql: string, binds: ..any) -> (rows: [][]string, err: string) {
	stmt, perr := sqlite.prepare(s.db, sql)
	if perr != "" {
		return nil, perr
	}
	defer sqlite.finalize(&stmt)
	for value, i in binds {
		berr: string
		switch v in value {
		case nil:
			berr = sqlite.bind_null(&stmt, i + 1)
		case string:
			berr = sqlite.bind_text(&stmt, i + 1, v)
		case int:
			berr = sqlite.bind_int(&stmt, i + 1, i64(v))
		case i64:
			berr = sqlite.bind_int(&stmt, i + 1, v)
		case bool:
			berr = sqlite.bind_int(&stmt, i + 1, 1 if v else 0)
		case f64:
			berr = sqlite.bind_double(&stmt, i + 1, v)
		case:
			berr = fmt.tprintf("cannot bind a %v", value.id)
		}
		if berr != "" {
			return nil, berr
		}
	}
	out := make([dynamic][]string)
	for {
		has, serr := sqlite.step(&stmt)
		if serr != "" {
			return nil, serr
		}
		if !has {
			return out[:], ""
		}
		row := make([]string, sqlite.column_count(&stmt))
		for &column, i in row {
			column = sqlite.column_text(&stmt, i)
		}
		append(&out, row)
	}
}

// query_int is the first column of the first row as a number, 0 without rows.
query_int :: proc(s: ^STORE, sql: string, binds: ..any) -> (int, string) {
	rows, err := query(s, sql, ..binds)
	if err != "" || len(rows) == 0 {
		return 0, err
	}
	return atoi(rows[0][0]), ""
}

atoi :: proc(text: string) -> int {
	n, negative := 0, false
	for c, i in text {
		if i == 0 && c == '-' {
			negative = true
			continue
		}
		if c < '0' || c > '9' {
			return 0
		}
		n = n * 10 + int(c - '0')
	}
	return -n if negative else n
}

// in_tx runs body between BEGIN IMMEDIATE and COMMIT, or ROLLBACK when it returns an error.
in_tx :: proc(s: ^STORE, data: $T, body: proc(s: ^STORE, data: T) -> string) -> string {
	if err := sqlite.exec(s.db, "BEGIN IMMEDIATE"); err != "" {
		return err
	}
	if err := body(s, data); err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return err
	}
	if err := sqlite.exec(s.db, "COMMIT"); err != "" {
		_ = sqlite.exec(s.db, "ROLLBACK")
		return err
	}
	return ""
}
