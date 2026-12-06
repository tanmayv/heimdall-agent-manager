package sqlite

import "core:encoding/json"
import "core:strings"
import jsonx "odin_test:lib/jsonx"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import vault "odin_test:lib/vault"

// Read the page and hydrate its canonical documents in the same SQLite
// statement. Revisions are invalidations, not historical content versions.
RECALL_FEED_QUERY :: `
WITH page AS (
  SELECT revision, owner_user_id, kind, entity_id, attempt_no, operation
  FROM recall_search_changes
  WHERE owner_user_id = ?1 AND revision > ?2
    AND (?4 <> 0 OR kind NOT IN ('message', 'topic'))
  ORDER BY revision LIMIT ?3
)
SELECT p.revision, p.operation, p.kind, p.entity_id, p.attempt_no,
       COALESCE(t.task_id, h.task_id, c.comment_id, m.memory_id, room.conversation_id, topic.topic_id),
       COALESCE(t.task_id, h.task_id, c.task_id),
       COALESCE(t.chain_id, h.chain_id, c.chain_id, room.chain_id),
       COALESCE(t.updated_at, h.written_at, c.updated_at, m.updated_at, msg.created_at),
       COALESCE(t.title, m.title), t.brief_json, h.body_json, m.description,
       COALESCE(c.body, m.body, msg.body), p.owner_user_id,
       COALESCE(room.project_id, topic.project_id, chain.work_project_id), m.project_ids,
       COALESCE(author.agent_id, t.assignee_agent_id, parent.assignee_agent_id),
       COALESCE(t.state, parent.state, m.status),
       COALESCE(t.created_at, h.written_at, c.created_at, m.created_at, msg.created_at), m.agent_ids, t.description,
       room.conversation_id, topic.template_id, topic.header, topic.sections_json, topic.freshness, topic.sealed_key,
       chain.status = 'archived' OR (chain.status = 'completed' AND EXISTS (
         SELECT 1 FROM recall_chain_digests d WHERE d.completion_id = (
           SELECT w.completion_id FROM work_chain_completions w
           WHERE w.owner_user_id=p.owner_user_id AND w.chain_id=chain.chain_id
             AND w.completed_at=chain.completed_at ORDER BY w.completion_id DESC LIMIT 1
         )
       )), chain.status
FROM page p
LEFT JOIN tasks t ON p.kind = 'task' AND t.task_id = p.entity_id AND t.owner_user_id = p.owner_user_id AND p.operation = 'upsert'
LEFT JOIN task_attempt_facets h ON p.kind = 'handoff' AND h.kind = 'handoff' AND h.task_id = p.entity_id AND h.attempt_no = p.attempt_no AND h.owner_user_id = p.owner_user_id AND p.operation = 'upsert'
LEFT JOIN task_comments c ON p.kind = 'comment' AND c.comment_id = p.entity_id AND c.owner_user_id = p.owner_user_id AND p.operation = 'upsert'
LEFT JOIN memories m ON p.kind = 'memory' AND m.memory_id = p.entity_id AND m.owner_user_id = p.owner_user_id AND m.status = 'active' AND p.operation = 'upsert'
LEFT JOIN chat_messages msg ON p.kind = 'message' AND msg.message_id = p.entity_id
  AND msg.owner_user_id = p.owner_user_id AND msg.message_status = 'complete'
  AND msg.direction IN ('user_to_agent', 'agent_to_user') AND p.operation = 'upsert'
LEFT JOIN chat_conversations room ON room.conversation_id = msg.conversation_id AND room.owner_user_id = p.owner_user_id
LEFT JOIN knowledge_topics topic ON p.kind = 'topic' AND topic.topic_id = p.entity_id
  AND topic.owner_user_id = p.owner_user_id AND topic.archived = 0 AND p.operation = 'upsert'
LEFT JOIN tasks parent ON parent.task_id = COALESCE(h.task_id, c.task_id) AND parent.owner_user_id = p.owner_user_id
LEFT JOIN agent_instances author ON author.agent_instance_id = c.author_agent_instance_id AND author.owner_user_id = p.owner_user_id
LEFT JOIN task_chains chain ON chain.chain_id = COALESCE(t.chain_id, h.chain_id, c.chain_id) AND chain.owner_user_id = p.owner_user_id
ORDER BY p.revision;
`

recall_feed_page_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, after_revision: i64, limit: int, extended: bool) -> (contracts.Recall_Feed_Page, domain.Domain_Error) {
	if owner == "" do return {}, domain.domain_error(.Unauthenticated, "authenticated owner is required")
	if after_revision < 0 do return {}, domain.domain_error(.Validation_Failed, "after_revision must be non-negative")
	bounded := clamp(limit, 1, contracts.Recall_Feed_Max_Limit)
	impl := (^Taskchain_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, cstring(RECALL_FEED_QUERY), -1, &stmt, nil) != SQLITE_OK {
		return {}, domain.domain_error(.Internal_Error, "failed to prepare recall feed")
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	sqlite3_bind_int64(stmt, 2, after_revision)
	sqlite3_bind_int64(stmt, 3, i64(bounded + 1))
	sqlite3_bind_int64(stmt, 4, 1 if extended else 0)

	documents := make([dynamic]contracts.Recall_Feed_Document, 0, bounded, context.temp_allocator)
	page := contracts.Recall_Feed_Page{next_revision = after_revision}
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return {}, domain.domain_error(.Internal_Error, "failed to read recall feed")
		if len(documents) == bounded {
			page.has_more = true
			break
		}
		document := recall_feed_document(stmt)
		page.next_revision = document.revision
		append(&documents, document)
	}
	// Invalidations in the same page may repeat a task. Hydrate its full
	// history only once, on the final revision for that task in this page.
	seen := make(map[string]bool, context.temp_allocator)
	for i := len(documents) - 1; i >= 0; i -= 1 {
		doc := &documents[i]
		if doc.kind != "task" || seen[doc.id] do continue
		seen[doc.id] = true
		if doc.operation != "upsert" do continue
		history, ok := recall_feed_task_history(impl.conn.db, doc^)
		if !ok do return {}, domain.domain_error(.Internal_Error, "failed to read task recall history")
		doc.history, doc.history_complete = history, true
	}
	page.documents = documents[:]
	return page, {}
}

@(private="file")
recall_feed_document :: proc(stmt: sqlite3_stmt) -> contracts.Recall_Feed_Document {
	clone :: proc(stmt: sqlite3_stmt, col: int) -> string {
		return strings.clone(column_text_unowned(stmt, col), context.temp_allocator)
	}
	doc := contracts.Recall_Feed_Document{
		revision = sqlite3_column_int64(stmt, 0),
		kind = clone(stmt, 2),
		id = clone(stmt, 3),
		attempt_no = int(sqlite3_column_int64(stmt, 4)),
		operation = "delete",
		owner_user_id = clone(stmt, 14),
	}
	// An upsert whose canonical row is now missing is also a tombstone.
	if column_text_unowned(stmt, 1) != "upsert" || column_text_unowned(stmt, 5) == "" do return doc

	tombstone := doc
	malformed := false
	doc.operation = "upsert"
	doc.task_id = clone(stmt, 6)
	doc.chain_id = clone(stmt, 7)
	doc.updated_at = clone(stmt, 8)
	doc.project_id = clone(stmt, 15)
	doc.project_ids = recall_feed_ids(column_text_unowned(stmt, 16))
	doc.agent_ids = recall_feed_ids(column_text_unowned(stmt, 20))
	doc.agent_id = clone(stmt, 17)
	doc.state = clone(stmt, 18)
	doc.created_at = clone(stmt, 19)
	doc.chain_state = clone(stmt, 29)
	doc.compacted = sqlite3_column_int64(stmt, 28) != 0
	if doc.kind == "comment" && doc.compacted do return tombstone
	switch doc.kind {
	case "task":
		doc.title = recall_feed_envelope(column_text_unowned(stmt, 9), &malformed)
		brief_raw := column_text_unowned(stmt, 10)
		brief := recall_feed_object(brief_raw)
		budget, _ := jsonx.extract_raw_object(brief_raw, "budget", true, context.temp_allocator)
		limit := jsonx.extract_int(budget, "max_attempts", 0, true)
		doc.history_attempt_limit = limit if limit > 0 else domain.TASK_MAX_ATTEMPTS
		// A compacted task keeps its title and goal for the Bridge's chain
		// knowledge check (REQ-TOPQ-3); the Bridge does not make them searchable.
		doc.goal = recall_feed_string(brief, "goal", &malformed)
		if !doc.compacted {
			doc.description = recall_feed_envelope(column_text_unowned(stmt, 21), &malformed)
			doc.acceptance = recall_feed_array(brief, "acceptance", &malformed)
		}
	case "handoff":
		handoff := recall_feed_object(column_text_unowned(stmt, 11))
		if !doc.compacted do doc.summary = recall_feed_string(handoff, "summary", &malformed)
		doc.decisions = recall_feed_array(handoff, "decisions", &malformed)
		doc.dead_ends = recall_feed_array(handoff, "dead_ends", &malformed)
	case "message":
		doc.conversation_id = clone(stmt, 22)
		doc.body = recall_feed_envelope(column_text_unowned(stmt, 13), &malformed)
		if doc.body == "" do return tombstone
	case "topic":
		doc.topic = {
			topic_id = doc.id, project_id = doc.project_id, template_id = clone(stmt, 23),
			header = recall_feed_envelope(column_text_unowned(stmt, 24), &malformed),
			freshness = recall_feed_envelope(column_text_unowned(stmt, 26), &malformed),
			sealed_key = recall_feed_envelope(column_text_unowned(stmt, 27), &malformed),
		}
		sections: []string
		if doc.topic.header == "" || doc.topic.sealed_key == "" || json.unmarshal_string(column_text_unowned(stmt, 25), &sections, allocator = context.temp_allocator) != nil {
			return tombstone
		}
		for &section in sections {
			section = recall_feed_envelope(section, &malformed)
			if section == "" do return tombstone
		}
		doc.topic.sections = sections
	case "comment":
		doc.body = recall_feed_envelope(column_text_unowned(stmt, 13), &malformed)
	case "memory":
		doc.title = recall_feed_envelope(column_text_unowned(stmt, 9), &malformed)
		doc.description = recall_feed_envelope(column_text_unowned(stmt, 12), &malformed)
		doc.body = recall_feed_envelope(column_text_unowned(stmt, 13), &malformed)
	}
	// Do not return a partial document when a present armored field cannot
	// be parsed. The bridge must evict previously indexed terms for this key.
	return tombstone if malformed else doc
}

@(private="file")
recall_feed_ids :: proc(raw: string) -> []string {
	ids: []string
	if raw == "" do return nil
	if json.unmarshal_string(raw, &ids, allocator = context.temp_allocator) != nil do return nil
	return ids
}

recall_feed_object :: proc(raw: string) -> json.Object {
	value, err := json.parse(transmute([]byte)raw, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != nil do return nil
	return value.(json.Object) or_else nil
}

recall_feed_string :: proc(object: json.Object, key: string, malformed: ^bool) -> string {
	value, ok := object[key].(json.String)
	if !ok do return ""
	return recall_feed_envelope(string(value), malformed)
}

@(private="file")
recall_feed_array :: proc(object: json.Object, key: string, malformed: ^bool) -> []string {
	input, ok := object[key].(json.Array)
	if !ok do return nil
	result: [dynamic]string
	result.allocator = context.temp_allocator
	for item in input {
		value, is_string := item.(json.String)
		if !is_string do continue
		if envelope := recall_feed_envelope(string(value), malformed); envelope != "" do append(&result, envelope)
	}
	return result[:]
}

recall_feed_envelope :: proc(value: string, malformed: ^bool) -> string {
	// Validate one complete envelope, not a prefix or embedded token. The
	// parser checks framing only and never needs a key or opens the value.
	_, _, bytes, parsed := vault.envelope_parse(value, context.allocator)
	if parsed != .Ok {
		if vault.is_armored(value) do malformed^ = true
		return ""
	}
	delete(bytes)
	return strings.clone(value, context.temp_allocator)
}
