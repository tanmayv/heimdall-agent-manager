package sqlite

import "core:fmt"
import domain "odin_test:hub/domain"

bot_restart_claim_event_sqlite :: proc(ctx: rawptr, key: string, now_ms: i64) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	conn := bot_repo_conn(ctx)
	// Intake ignores commands more than two minutes old. Keep this ledger
	// longer than that window, including ordinary provider retries.
	if _, err := bot_repo_write(conn, "DELETE FROM bot_whatsapp_restart_events WHERE received_ms < ?;", {fmt.tprintf("%d", now_ms-86_400_000)}); err.code != .None do return false,err
	n, err := bot_repo_write(conn, "INSERT OR IGNORE INTO bot_whatsapp_restart_events VALUES (?,?);", {key,fmt.tprintf("%d",now_ms)})
	return n==1,err
}

bot_restart_menu_save_sqlite :: proc(ctx: rawptr, m: domain.Bot_Restart_Menu) -> domain.Domain_Error {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	_, err := bot_repo_write(bot_repo_conn(ctx), `INSERT INTO bot_whatsapp_restart_menus(binding_id,code,scope,choices_json)
		VALUES (?,?,?,?) ON CONFLICT(binding_id) DO UPDATE SET code=excluded.code,scope=excluded.scope,
		choices_json=excluded.choices_json,provider_message_id='',expires_at_ms=0,consumed=0;`,
		{m.binding_id,m.code,m.scope,m.choices_json})
	return err
}

bot_restart_menu_get_sqlite :: proc(ctx: rawptr, binding_id: string) -> (domain.Bot_Restart_Menu, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	conn := bot_repo_conn(ctx)
	stmt, err := bot_repo_prepare(conn, `SELECT code,scope,choices_json,provider_message_id,expires_at_ms,consumed
		FROM bot_whatsapp_restart_menus WHERE binding_id=?;`, {binding_id})
	if err.code != .None do return {},false,err
	defer sqlite3_finalize(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE: return {},false,{}
	case SQLITE_ROW: return {binding_id,column_text(stmt,0),column_text(stmt,1),column_text(stmt,2),
		column_text(stmt,3),i64(sqlite3_column_int64(stmt,4)),sqlite3_column_int64(stmt,5)==1},true,{}
	}
	return {},false,bot_repo_error(conn)
}

bot_restart_menu_sent_sqlite :: proc(ctx: rawptr, binding_id, code, message_id: string, expires_at_ms: i64) -> domain.Domain_Error {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	_, err := bot_repo_write(bot_repo_conn(ctx), `UPDATE bot_whatsapp_restart_menus SET provider_message_id=?,expires_at_ms=?
		WHERE binding_id=? AND code=? AND provider_message_id='';`, {message_id,fmt.tprintf("%d",expires_at_ms),binding_id,code})
	return err
}

bot_restart_menu_consume_sqlite :: proc(ctx: rawptr, binding_id, code: string, now_ms: i64) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	n, err := bot_repo_write(bot_repo_conn(ctx), `UPDATE bot_whatsapp_restart_menus SET consumed=1
		WHERE binding_id=? AND code=? AND consumed=0 AND provider_message_id<>'' AND expires_at_ms>?;`,
		{binding_id,code,fmt.tprintf("%d",now_ms)})
	return n==1,err
}
