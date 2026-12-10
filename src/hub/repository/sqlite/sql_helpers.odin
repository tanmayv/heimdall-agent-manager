package sqlite

import "core:c"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Small statement helpers shared by the delivery records, chain groups and
// owner actions repositories: bind a list of string/integer arguments, run,
// and copy a text column into the temp allocator.

// new_chain_lists_repository serves the grouped chain lists (sidebar) and the
// owner workflow actions' replay records.
new_chain_lists_repository :: proc(conn: ^Conn) -> iface.Chain_Lists_Repository {
	return {ctx=conn, action_find=wd_action_find, action_reserve=wd_action_reserve, action_finish=wd_action_finish,
		groups=wd_groups, group_page=wd_group_page,
		indicators=wd_chain_indicators, sidebar_agents=wd_chain_sidebar_agents}
}

WD_Arg :: union {string, i64}
wd_error :: proc(message: string) -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, message)
}
wd_missing :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Not_Found, "work delivery scope not found")
}
wd_prepare :: proc(conn: ^Conn, sql: cstring, args: []WD_Arg) -> (sqlite3_stmt, domain.Domain_Error) {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, sql, -1, &stmt, nil) != SQLITE_OK do return nil, wd_error("could not prepare work delivery query")
	for arg, i in args {
		switch v in arg {
		case string: bind_text(stmt, i+1, v)
		case i64: sqlite3_bind_int64(stmt, c.int(i+1), v)
		}
	}
	return stmt, {}
}
wd_exec :: proc(conn: ^Conn, sql: cstring, args: ..WD_Arg) -> (int, domain.Domain_Error) {
	stmt, err := wd_prepare(conn, sql, args)
	if err.code != .None do return 0, err
	defer sqlite3_finalize(stmt)
	rc, changes := step_changes(conn.db, stmt)
	if rc != SQLITE_DONE do return 0, wd_error("could not apply work delivery query")
	return changes, {}
}

wd_column :: proc(stmt: sqlite3_stmt, index: int) -> string {
	return strings.clone(column_text_unowned(stmt,index), context.temp_allocator)
}

