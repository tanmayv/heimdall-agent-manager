package sqlite

import domain "odin_test:hub/domain"

content_set_transcription_generation :: proc(ctx: rawptr, id: string, generation: i64) -> domain.Domain_Error {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	conn := ((^Content_Repo_SQLite)(ctx)).conn
	stmt: sqlite3_stmt
	q := "UPDATE chat_messages SET transcription_generation=? WHERE message_id=? AND message_status='transcribing' AND transcription_generation=0;"
	if sqlite3_prepare_v2(conn.db,cstring(raw_data(q)),-1,&stmt,nil)!=SQLITE_OK do return domain.domain_error(.Internal_Error,"could not prepare transcription generation")
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt,1,generation)
	bind_text(stmt,2,id)
	if sqlite3_step(stmt)!=SQLITE_DONE || sqlite3_changes(conn.db)!=1 do return domain.domain_error(.Conflict,"could not store transcription generation")
	return {}
}

content_transcription_generation :: proc(ctx: rawptr, id: string) -> (i64,domain.Domain_Error) {
	conn := ((^Content_Repo_SQLite)(ctx)).conn
	stmt: sqlite3_stmt
	q := "SELECT transcription_generation FROM chat_messages WHERE message_id=? AND message_status='transcribing';"
	if sqlite3_prepare_v2(conn.db,cstring(raw_data(q)),-1,&stmt,nil)!=SQLITE_OK do return 0,domain.domain_error(.Internal_Error,"could not prepare transcription generation")
	defer sqlite3_finalize(stmt)
	bind_text(stmt,1,id)
	if sqlite3_step(stmt)!=SQLITE_ROW do return 0,domain.domain_error(.Internal_Error,"could not read transcription generation")
	return sqlite3_column_int64(stmt,0),{}
}
