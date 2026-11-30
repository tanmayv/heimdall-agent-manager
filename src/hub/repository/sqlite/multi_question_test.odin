package sqlite

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(test)
test_multi_question_answer_survives_reopen :: proc(t: ^testing.T) {
	conn, path, ok := tmpl_clone_migrated_into_file(t, "mq_durable")
	if !ok do return
	defer tmpl_remove_db(path)
	defer close(&conn)
	impl: Content_Repo_SQLite
	repo := new_content_repository(&impl, &conn)
	_, conv_ok, _ := iface.content_save_conversation(&repo, domain.Chat_Conversation{conversation_id = "chat_mq", owner_user_id = "mq_owner", created_at = "2026-10-22T10:00:00Z", updated_at = "2026-10-22T10:00:00Z"})
	if !testing.expect(t, conv_ok, "conversation saved") do return
	source, source_ok, _ := iface.content_save_message(&repo, domain.Chat_Message{message_id = "msg_source", conversation_id = "chat_mq", owner_user_id = "mq_owner", direction = "agent_to_user", body = "source ciphertext", message_type = "multi_question", metadata_json = "{}", created_at = "2026-10-22T10:00:00Z"})
	if !testing.expect(t, source_ok, "source saved") do return
	answer := domain.Chat_Message{message_id = "msg_answer_msg_source", conversation_id = "chat_mq", owner_user_id = "mq_owner", direction = "user_to_agent", body = "answer ciphertext", message_type = "multi_question_answer", metadata_json = `{"multi_question_answer":{"version":1,"source_message_id":"msg_source","idempotency_key":"key1","answers":[]}}`, created_at = "2026-10-22T10:00:01Z"}
	_, inserted, err := iface.content_answer_question(&repo, source, answer)
	testing.expect(t, inserted, "first answer inserted")
	testing.expect_value(t, err.code, domain.Error_Code.None)
	close(&conn)
	conn, ok, _ = open(path)
	if !testing.expect(t, ok, "database reopens") do return
	// Existing interface points at the reopened connection address.
	reloaded, exists, get_err := iface.content_get_message(&repo, answer.message_id)
	testing.expect(t, exists, "answer durable across process/connection lifetime")
	testing.expect_value(t, get_err.code, domain.Error_Code.None)
	testing.expect_value(t, reloaded.body, answer.body)
	testing.expect_value(t, reloaded.metadata_json, answer.metadata_json)
	_, duplicate, duplicate_err := iface.content_answer_question(&repo, source, answer)
	testing.expect(t, !duplicate, "retry does not insert again")
	testing.expect_value(t, duplicate_err.code, domain.Error_Code.None)
	rows, _ := iface.content_list_messages(&repo, "chat_mq", "mq_owner", 200, "")
	testing.expect_value(t, len(rows), 2)
}

// The rule may skip rows, but it must still find the newest one by index.
@(test)
test_question_freshness_uses_the_visible_conversation_index :: proc(t: ^testing.T) {
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	queries := [?]string{LATEST_VISIBLE_MESSAGE_SQL, ANSWER_QUESTION_SQL, "SELECT m.message_id" + ACTIONABLE_MESSAGE_FROM + " WHERE c.owner_user_id = ?;"}
	for query in queries {
		stmt: sqlite3_stmt
		sql := strings.clone_to_cstring(strings.concatenate({"EXPLAIN QUERY PLAN ", query}, context.temp_allocator), context.temp_allocator)
		if !testing.expect_value(t, sqlite3_prepare_v2(conn.db, sql, -1, &stmt, nil), SQLITE_OK) do continue
		plan := make([dynamic]string, context.temp_allocator)
		for sqlite3_step(stmt) == SQLITE_ROW do append(&plan, strings.clone(column_text_unowned(stmt, 3), context.temp_allocator))
		sqlite3_finalize(stmt)
		text := strings.join(plan[:], "; ", context.temp_allocator)
		testing.expectf(t, strings.contains(text, "idx_chat_visible_conversation (conversation_id=? AND owner_user_id=?)"), "plan: %s", text)
		testing.expectf(t, !strings.contains(text, "TEMP B-TREE"), "no sort: %s", text)
		for scan in ([]string{"SCAN chat_messages", "SCAN r", "SCAN m"}) do testing.expectf(t, !strings.contains(text, scan), "no message scan: %s", text)
	}
}
