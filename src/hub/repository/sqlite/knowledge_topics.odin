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
	}
}

content_list_topics_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, project, role, after: string, agent: bool) -> (contracts.Topic_Page, domain.Domain_Error) {
	impl := (^Content_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	query :: `SELECT topic_id, project_id, template_id, revision, header, sealed_key, freshness FROM knowledge_topics
		WHERE owner_user_id = ? AND topic_id > ? AND (project_id = '' OR project_id = ?)
		  AND (? = 0 OR template_id = '' OR template_id = ?)
		ORDER BY topic_id LIMIT ?;`
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, query, -1, &stmt, nil) != SQLITE_OK do return {}, topic_storage_error()
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, after)
	bind_text(stmt, 3, project)
	sqlite3_bind_int(stmt, 4, c.int(agent))
	bind_text(stmt, 5, role)
	sqlite3_bind_int(stmt, 6, contracts.TOPIC_PAGE_SIZE + 1)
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
	query :: `SELECT topic_id, project_id, template_id, revision, header, sealed_key, freshness, sections_json FROM knowledge_topics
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
		if json.unmarshal_string(column_text_unowned(stmt, 7), &topic.sections, allocator = context.temp_allocator) != nil do return {}, topic_storage_error()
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
		WHERE owner_user_id=? AND topic_id=? AND revision=?;`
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
