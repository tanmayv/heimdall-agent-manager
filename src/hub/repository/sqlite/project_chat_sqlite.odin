package sqlite

import domain "odin_test:hub/domain"

// A project's chat is a conversation of its home chain. It also shows what its
// coordinator and other projects' coordinators said to each other, each row
// naming the other project (Chat_Message.peer). A sent message lives in the
// receiving coordinator's conversation, so both directions are read here. All
// other agent-to-agent traffic stays hidden, and unread counts, previews and
// question freshness never look at these rows.

content_is_project_chat_sqlite :: proc(ctx: rawptr, c: domain.Chat_Conversation) -> bool {
	if c.chain_id == "" || c.agent_instance_id == "" do return false
	impl := (^Content_Repo_SQLite)(ctx)
	stmt, err := wd_prepare(impl.conn, "SELECT 1 FROM projects WHERE owner_user_id=?1 AND coordinator_chain_id=?2 LIMIT 1", {string(c.owner_user_id), c.chain_id})
	if err.code != .None do return false
	defer sqlite3_finalize(stmt)
	return sqlite3_step(stmt) == SQLITE_ROW
}

@(private="file")
COORDINATOR_MESSAGES_PEER :: `
JOIN projects p ON p.owner_user_id=m.owner_user_id AND p.coordinator_chain_id=pc.chain_id
WHERE m.owner_user_id=?1 AND m.direction='agent_to_agent' AND pc.chain_id<>'' AND pc.chain_id<>?3
  AND (?5='' OR m.created_at<?5 OR (m.created_at=?5 AND m.message_id<?6)) AND `

@(private="file")
COORDINATOR_MESSAGES_SQL :: "SELECT " + CHAT_MESSAGE_SELECT_M + `, p.project_id, p.name, pc.agent_instance_id, 0
FROM chat_messages m INDEXED BY idx_chat_agent_received
JOIN chat_conversations pc ON pc.owner_user_id=m.owner_user_id AND pc.agent_instance_id=m.sender_agent_instance_id` + COORDINATOR_MESSAGES_PEER + `m.conversation_id=?2
UNION ALL SELECT ` + CHAT_MESSAGE_SELECT_M + `, p.project_id, p.name, pc.agent_instance_id, 1
FROM chat_messages m INDEXED BY idx_chat_agent_sent
JOIN chat_conversations pc ON pc.owner_user_id=m.owner_user_id AND pc.conversation_id=m.conversation_id` + COORDINATOR_MESSAGES_PEER + `m.sender_agent_instance_id=?4
ORDER BY 12 DESC, 1 DESC LIMIT ?7`

// content_list_coordinator_messages_sqlite lists them newest first, paged by the
// same "created_at|message_id" cursor as the visible messages.
content_list_coordinator_messages_sqlite :: proc(ctx: rawptr, c: domain.Chat_Conversation, limit: int, cursor: string) -> ([]domain.Chat_Message, domain.Domain_Error) {
	if !content_is_project_chat_sqlite(ctx, c) do return nil, {}
	impl := (^Content_Repo_SQLite)(ctx)
	at, id := split_message_cursor(cursor)
	stmt, err := wd_prepare(impl.conn, COORDINATOR_MESSAGES_SQL, {string(c.owner_user_id), c.conversation_id, c.chain_id, c.agent_instance_id, at, id, i64(limit)})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	out := make([dynamic]domain.Chat_Message)
	rc := sqlite3_step(stmt)
	for ; rc == SQLITE_ROW; rc = sqlite3_step(stmt) {
		m := message_from_stmt(stmt)
		// An instance with two conversations in one home chain matches twice.
		if len(out) > 0 && out[len(out)-1].message_id == m.message_id do continue
		m.peer = {project_id = column_text(stmt, 15), project_name = column_text(stmt, 16), instance_id = column_text(stmt, 17), sent = sqlite3_column_int64(stmt, 18) != 0}
		append(&out, m)
	}
	if rc != SQLITE_DONE do return nil, domain.domain_error(.Internal_Error, "failed coordinator message list")
	return out[:], {}
}
