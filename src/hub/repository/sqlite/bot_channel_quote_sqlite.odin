package sqlite

import "core:strings"
import domain "odin_test:hub/domain"

// The caller is in the admission UOW and has checked the live binding and grant.
// Reject ambiguity instead of resolving a provider ID to whichever row comes first.
bot_channel_quote_target_sqlite :: proc(ctx: rawptr, provider, account, binding, owner, conversation, external_id: string) -> (string,domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	conn := bot_repo_conn(ctx)
	prefix := strings.concatenate({provider,":",account,":"},context.temp_allocator)
	stmt, err := bot_repo_prepare(conn, `WITH candidates(message_id) AS (
		SELECT inbound_message_id FROM bot_channel_conversion_origins
		WHERE binding_id=?1 AND external_message_id=?2 AND external_message_id<>''
		  AND substr(provider_update_key,1,length(?3))=?3
		UNION
		SELECT p.reply_message_id FROM bot_channel_reply_parts p
		JOIN bot_channel_reply_outbox o USING(reply_message_id)
		WHERE p.provider_message_id=?2 AND p.provider_message_id<>'' AND p.status='sent' AND p.provider_account_id=?4
		  AND o.binding_id=?1 AND o.owner_user_id=?5 AND o.provider=?6
	)
	SELECT m.message_id FROM chat_messages m JOIN candidates c USING(message_id)
	WHERE m.owner_user_id=?5 AND m.conversation_id=?7 AND (SELECT count(*) FROM candidates)=1;`,
		{binding,external_id,prefix,account,owner,provider,conversation})
	if err.code!=.None do return "",err
	defer sqlite3_finalize(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE: return "",{}
	case SQLITE_ROW: return column_text(stmt,0),{}
	}
	return "",bot_repo_error(conn)
}

bot_channel_quote_insert_sqlite :: proc(ctx: rawptr, id, target: string) -> domain.Domain_Error {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	_, err := bot_repo_write(bot_repo_conn(ctx),"INSERT INTO bot_channel_quote_refs(message_id,target_message_id) VALUES (?,?);",{id,target})
	return err
}

bot_channel_quote_get_sqlite :: proc(ctx: rawptr, owner, conversation, id: string) -> (domain.Bot_Channel_Quote,bool,domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	conn := bot_repo_conn(ctx)
	// Revalidate the same live scope at read time. A removed original, old
	// activation, different conversation, or revoked binding yields no content.
	stmt, err := bot_repo_prepare(conn, `SELECT COALESCE(m.message_id,''),COALESCE(m.body,'') FROM bot_channel_quote_refs q
		JOIN chat_messages source ON source.message_id=q.message_id AND source.owner_user_id=?1 AND source.conversation_id=?2
		JOIN bot_channel_conversion_origins o ON o.inbound_message_id=q.message_id
		JOIN channel_bindings b ON b.binding_id=o.binding_id AND b.owner_user_id=?1
		JOIN bot_channel_conversion_bindings g ON g.binding_id=b.binding_id
		LEFT JOIN bot_web_activations a ON a.owner_user_id=?1 AND a.conversation_id=?2 AND a.bot_id=b.bot_id
			AND a.enabled=1 AND a.generation=g.activation_generation
		LEFT JOIN chat_messages m ON b.state='active' AND a.owner_user_id IS NOT NULL
			AND m.message_id=q.target_message_id AND m.owner_user_id=?1 AND m.conversation_id=?2
		WHERE q.message_id=?3;`,{owner,conversation,id})
	if err.code!=.None do return {},false,err
	defer sqlite3_finalize(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE: return {},false,{}
	case SQLITE_ROW: return {column_text(stmt,0),column_text(stmt,1)},true,{}
	}
	return {},false,bot_repo_error(conn)
}
