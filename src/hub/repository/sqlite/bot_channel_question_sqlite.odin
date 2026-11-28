package sqlite

import "core:fmt"
import domain "odin_test:hub/domain"

bot_channel_question_insert_sqlite :: proc(ctx: rawptr,id,code: string) -> domain.Domain_Error {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	_, err := bot_repo_write(bot_repo_conn(ctx),"INSERT INTO bot_channel_questions(message_id,code) VALUES (?,?);",{id,code})
	return err
}

bot_channel_question_lookup_sqlite :: proc(ctx: rawptr,id,code: string,delivered: bool) -> (domain.Bot_Channel_Question,bool,domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	conn := bot_repo_conn(ctx)
	stmt, err := bot_repo_prepare(conn,`SELECT q.message_id,q.code,o.owner_user_id,o.provider,o.binding_id,
		COALESCE(p.provider_account_id,''), COALESCE(p.provider_message_id,''), q.expires_at_ms, q.native
		FROM bot_channel_questions q JOIN bot_channel_reply_outbox o ON o.reply_message_id=q.message_id
		LEFT JOIN bot_channel_reply_parts p ON p.reply_message_id=q.message_id AND p.part_index=0 AND p.status='sent'
		WHERE ((?1<>'' AND q.message_id=?1) OR (?2<>'' AND q.code=?2))
		  AND (?3='0' OR (o.status='sent' AND q.expires_at_ms>0 AND p.provider_account_id<>'' AND p.provider_message_id<>''));`,
		{id,code,"1" if delivered else "0"})
	if err.code!=.None do return {},false,err
	defer sqlite3_finalize(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE: return {},false,{}
	case SQLITE_ROW:
		return {column_text(stmt,0),column_text(stmt,1),column_text(stmt,2),column_text(stmt,3),column_text(stmt,4),
			column_text(stmt,5),column_text(stmt,6),i64(sqlite3_column_int64(stmt,7)),sqlite3_column_int64(stmt,8)==1},true,{}
	}
	return {},false,bot_repo_error(conn)
}

bot_channel_question_mark_sent_sqlite :: proc(ctx: rawptr,id: string,expires_at_ms: i64,native: bool) -> domain.Domain_Error {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	_, err := bot_repo_write(bot_repo_conn(ctx),"UPDATE bot_channel_questions SET expires_at_ms=?,native=? WHERE message_id=? AND expires_at_ms=0;",
		{fmt.tprintf("%d",expires_at_ms),"1" if native else "0",id})
	return err
}
