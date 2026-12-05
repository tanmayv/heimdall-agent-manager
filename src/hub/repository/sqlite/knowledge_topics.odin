package sqlite

import "core:encoding/json"
import "core:c"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"

topic_storage_error :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, "failed to access knowledge topics")
}

topic_conflict :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Conflict, "knowledge topics changed; reload and try again")
}

topic_read_columns :: proc(stmt: sqlite3_stmt) -> contracts.Topic_Sealed {
	return {
		topic_id = strings.clone(column_text_unowned(stmt, 0), context.temp_allocator),
		project_id = strings.clone(column_text_unowned(stmt, 1), context.temp_allocator),
		template_id = strings.clone(column_text_unowned(stmt, 2), context.temp_allocator),
		revision = sqlite3_column_int64(stmt, 3),
		header = strings.clone(column_text_unowned(stmt, 4), context.temp_allocator),
		sealed_key = strings.clone(column_text_unowned(stmt, 5), context.temp_allocator),
		freshness = strings.clone(column_text_unowned(stmt, 6), context.temp_allocator),
		sealed_health = strings.clone(column_text_unowned(stmt, 7), context.temp_allocator),
		archived = sqlite3_column_int64(stmt, 8) != 0,
	}
}

content_list_topics_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, project, role, after: string, agent, include_archived: bool) -> (contracts.Topic_Page, domain.Domain_Error) {
	impl := (^Content_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	query :: `SELECT topic_id, project_id, template_id, revision, header, sealed_key, freshness, sealed_health, archived FROM knowledge_topics
		WHERE owner_user_id = ? AND topic_id > ? AND (project_id = '' OR project_id = ?)
		  AND (? = 0 OR template_id = '' OR template_id = ?) AND (? OR archived = 0)
		ORDER BY topic_id LIMIT ?;`
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, query, -1, &stmt, nil) != SQLITE_OK do return {}, topic_storage_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, after)
	bind_text(stmt, 3, project)
	sqlite3_bind_int(stmt, 4, c.int(agent))
	bind_text(stmt, 5, role)
	sqlite3_bind_int(stmt, 6, c.int(include_archived))
	sqlite3_bind_int(stmt, 7, contracts.TOPIC_PAGE_SIZE + 1)
	rows := make([dynamic]contracts.Topic_Sealed, 0, contracts.TOPIC_PAGE_SIZE, context.temp_allocator)
	page: contracts.Topic_Page
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return {}, topic_storage_error()
		if len(rows) == contracts.TOPIC_PAGE_SIZE {
			page.next_id = rows[len(rows)-1].topic_id
			break
		}
		append(&rows, topic_read_columns(stmt))
	}
	page.topics = rows[:]
	return page, {}
}

content_get_topic_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, id: string) -> (contracts.Topic_Sealed, domain.Domain_Error) {
	impl := (^Content_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	query :: `SELECT topic_id, project_id, template_id, revision, header, sealed_key, freshness, sealed_health, archived, sealed_status_reason, sections_json FROM knowledge_topics
		WHERE owner_user_id = ? AND topic_id = ?;`
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, query, -1, &stmt, nil) != SQLITE_OK do return {}, topic_storage_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, id)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE: return {}, domain.domain_error(.Not_Found, "knowledge topic not found")
	case SQLITE_ROW:
		topic := topic_read_columns(stmt)
		topic.sealed_status_reason = strings.clone(column_text_unowned(stmt, 9), context.temp_allocator)
		if json.unmarshal_string(column_text_unowned(stmt, 10), &topic.sections, allocator = context.temp_allocator) != nil do return {}, topic_storage_error()
		return topic, {}
	case: return {}, topic_storage_error()
	}
}

// The tag is an HMAC from the calling device, not a hash of the public slug.
// The unique index enforces retries and races without opening the sealed key.
content_create_topic_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, topic: contracts.Topic_Sealed, key_tag: string) -> domain.Domain_Error {
	impl := (^Content_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	query :: `INSERT INTO knowledge_topics (topic_id, owner_user_id, project_id, template_id, key_tag, sealed_key, header, sections_json)
		VALUES (?,?,?,?,?,?,?,?) ON CONFLICT(owner_user_id, project_id, template_id, key_tag) DO NOTHING;`
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, query, -1, &stmt, nil) != SQLITE_OK do return topic_storage_error()
	defer sqlite3_finalize(stmt)
	sections, err := json.marshal(topic.sections, allocator = context.temp_allocator)
	if err != nil do return topic_storage_error()
	bind_text(stmt, 1, topic.topic_id)
	bind_text(stmt, 2, string(owner))
	bind_text(stmt, 3, topic.project_id)
	bind_text(stmt, 4, topic.template_id)
	bind_text(stmt, 5, key_tag)
	bind_text(stmt, 6, topic.sealed_key)
	bind_text(stmt, 7, topic.header)
	bind_text(stmt, 8, string(sections))
	rc, count := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return topic_storage_error()
	if count != 1 do return domain.domain_error(.Conflict, "a knowledge topic already has that scoped key")
	return {}
}

content_update_topic_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, topic: contracts.Topic_Sealed) -> domain.Domain_Error {
	impl := (^Content_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	query :: `UPDATE knowledge_topics SET header=?, sections_json=?, freshness=?, revision=revision+1
		WHERE owner_user_id=? AND topic_id=? AND revision=? AND archived=0;`
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, query, -1, &stmt, nil) != SQLITE_OK do return topic_storage_error()
	defer sqlite3_finalize(stmt)
	sections, err := json.marshal(topic.sections, allocator = context.temp_allocator)
	if err != nil do return topic_storage_error()
	bind_text(stmt, 1, topic.header)
	bind_text(stmt, 2, string(sections))
	bind_text(stmt, 3, topic.freshness)
	bind_text(stmt, 4, string(owner))
	bind_text(stmt, 5, topic.topic_id)
	sqlite3_bind_int64(stmt, 6, topic.revision)
	rc, count := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return topic_storage_error()
	if count != 1 do return topic_conflict()
	return {}
}

content_set_topic_archived_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, id: string, revision: i64, archived: bool, sealed_reason: string) -> domain.Domain_Error {
	impl := (^Content_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	query :: `UPDATE knowledge_topics SET archived=?1, sealed_status_reason=?2, revision=revision+1
		WHERE owner_user_id=?3 AND topic_id=?4 AND revision=?5 AND archived<>?1;`
	if sqlite3_prepare_v2(impl.conn.db, query, -1, &stmt, nil) != SQLITE_OK do return topic_storage_error()
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int(stmt, 1, c.int(archived))
	bind_text(stmt, 2, sealed_reason)
	bind_text(stmt, 3, string(owner))
	bind_text(stmt, 4, id)
	sqlite3_bind_int64(stmt, 5, revision)
	rc, count := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return topic_storage_error()
	if count != 1 do return topic_conflict()
	return {}
}

content_set_topic_health_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, id: string, revision: i64, sealed_health: string) -> domain.Domain_Error {
	impl := (^Content_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, "UPDATE knowledge_topics SET sealed_health=? WHERE owner_user_id=? AND topic_id=? AND revision=? AND archived=0;", -1, &stmt, nil) != SQLITE_OK do return topic_storage_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, sealed_health)
	bind_text(stmt, 2, string(owner))
	bind_text(stmt, 3, id)
	sqlite3_bind_int64(stmt, 4, revision)
	rc, count := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return topic_storage_error()
	if count != 1 do return topic_conflict()
	return {}
}

content_list_topic_digests_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, project: string, after: i64) -> ([]contracts.Topic_Automation_Digest, domain.Domain_Error) {
	impl := (^Content_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	sql :: `SELECT d.completion_id,c.chain_id,c.title,d.digest,c.completed_at
		FROM task_chains c JOIN recall_chain_digests d ON d.completion_id=(` + RECALL_CURRENT_COMPLETION + `)
		WHERE c.owner_user_id=? AND c.work_project_id=? AND c.status IN ('completed','archived')
		AND d.completion_id>? ORDER BY d.completion_id LIMIT 16;`
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, cstring(sql), -1, &stmt, nil) != SQLITE_OK do return nil, topic_storage_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, project)
	sqlite3_bind_int64(stmt, 3, after)
	out := make([dynamic]contracts.Topic_Automation_Digest, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, topic_storage_error()
		malformed := false
		title := recall_feed_envelope(column_text_unowned(stmt,2), &malformed)
		digest := recall_feed_envelope(column_text_unowned(stmt,3), &malformed)
		append(&out, contracts.Topic_Automation_Digest{sqlite3_column_int64(stmt,0),recall_completion_text(stmt,1),title,digest,recall_completion_text(stmt,4)})
	}
	return out[:], {}
}

content_list_topic_chat_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, project, from_time, before_id: string) -> ([]contracts.Topic_Automation_Chat_Row, domain.Domain_Error) {
	impl := (^Content_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	// Ordinary complete user messages only. For example, previous_context is
	// stored inbound for delivery but is authored by the agent, not the owner.
	// The owner binding on every join is mandatory; no caller supplies scope.
	sql :: `WITH chat_page AS (
		SELECT msg.message_id,room.conversation_id,msg.owner_user_id,msg.created_at,msg.body,msg.direction,
			COALESCE(room.project_id,'') room_project,COALESCE(c.work_project_id,'') chain_project,COALESCE(a.project_id,'') instance_project
		FROM chat_messages msg
		JOIN chat_conversations room ON room.conversation_id=msg.conversation_id AND room.owner_user_id=msg.owner_user_id
		LEFT JOIN agent_instances a ON a.agent_instance_id=room.agent_instance_id AND a.owner_user_id=msg.owner_user_id
		LEFT JOIN task_chains c ON c.chain_id=room.chain_id AND c.owner_user_id=msg.owner_user_id
		WHERE msg.owner_user_id=?1 AND msg.direction='user_to_agent' AND msg.message_type='text'
		  AND msg.message_status='complete' AND (julianday(msg.created_at)>=julianday('now','-30 days'))
		  AND (?2='' OR (msg.created_at,msg.message_id)<(?2,?3))
		ORDER BY msg.created_at DESC,msg.message_id DESC LIMIT 64
	), scoped AS (
		SELECT *,COALESCE(NULLIF(room_project,''),NULLIF(chain_project,''),instance_project) AS binding
		FROM chat_page
	)
	SELECT message_id,conversation_id,owner_user_id,binding,created_at,body,direction,
		CASE WHEN COALESCE(NULLIF(room_project,''),binding)<>binding OR
		          COALESCE(NULLIF(chain_project,''),binding)<>binding OR
		          COALESCE(NULLIF(instance_project,''),binding)<>binding THEN 'conflict'
		     WHEN binding='' THEN 'unbound'
		     WHEN binding=?4 THEN 'pilot' ELSE 'foreign' END
	FROM scoped ORDER BY created_at DESC,message_id DESC;`
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, cstring(sql), -1, &stmt, nil) != SQLITE_OK do return nil, topic_storage_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt,1,string(owner))
	bind_text(stmt,2,from_time)
	bind_text(stmt,3,before_id)
	bind_text(stmt,4,project)
	rows := make([dynamic]contracts.Topic_Automation_Chat_Row,context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, topic_storage_error()
		malformed := false
		binding := recall_completion_text(stmt,7)
		sealed := ""
		if binding == "pilot" || binding == "unbound" {
			sealed = recall_feed_envelope(column_text_unowned(stmt,5),&malformed)
		}
		append(&rows,contracts.Topic_Automation_Chat_Row{
			recall_completion_text(stmt,0),recall_completion_text(stmt,1),recall_completion_text(stmt,2),
			recall_completion_text(stmt,3),recall_completion_text(stmt,4),sealed,recall_completion_text(stmt,6),binding,
		})
	}
	return rows[:],{}
}
