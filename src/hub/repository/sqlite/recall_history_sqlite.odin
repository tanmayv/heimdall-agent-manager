package sqlite

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"

RECALL_HISTORY_EVENTS :: `
SELECT e.event_id, e.kind, e.payload_json,
       strftime('%Y-%m-%dT%H:%M:%SZ', e.ts_ms / 1000, 'unixepoch'),
       coalesce(a.counts_toward_budget, -1)
FROM task_events e
LEFT JOIN task_attempts a ON a.task_id = e.task_id AND a.owner_user_id = e.owner_user_id
  AND a.chain_id = e.chain_id AND e.kind = 'lease_granted'
  AND a.attempt_no = CASE WHEN json_valid(e.payload_json) THEN json_extract(e.payload_json, '$.attempt_no') END
WHERE e.task_id = ? AND e.owner_user_id = ? AND e.chain_id = ?
  AND e.kind IN ('review_posted', 'changes_requested', 'approved', 'blocked',
               'answered', 'cancelled', 'reopened', 'merge_conflict',
               'lease_granted', 'lease_expired', 'migrated', 'recovery_opened',
               'recovery_resolved', 'recovery_escalated')
ORDER BY event_id;
`

RECALL_HISTORY_SCOPE :: `
SELECT decision_id, reason, created_at FROM work_scope_decisions
WHERE item_id = ? AND owner_user_id = ? AND chain_id = ?
  AND item_kind = 'task' AND action = 'exclude'
ORDER BY decision_id;
`

// Do not send arbitrary event keys or text. The Bridge gets just structural
// inputs and complete envelopes, never blocked_on or raw event payloads.
recall_feed_task_history :: proc(db: sqlite3, doc: contracts.Recall_Feed_Document) -> ([]contracts.Recall_Feed_History_Source, bool) {
	sources := make([dynamic]contracts.Recall_Feed_History_Source, context.temp_allocator)
	for scope in ([?]bool{false, true}) {
		stmt: sqlite3_stmt
		sql := cstring(RECALL_HISTORY_SCOPE) if scope else cstring(RECALL_HISTORY_EVENTS)
		if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK do return nil, false
		defer sqlite3_finalize(stmt)
		bind_text(stmt, 1, doc.task_id)
		bind_text(stmt, 2, doc.owner_user_id)
		bind_text(stmt, 3, doc.chain_id)
		for {
			rc := sqlite3_step(stmt)
			if rc == SQLITE_DONE do break
			if rc != SQLITE_ROW do return nil, false
			id := sqlite3_column_int64(stmt, 0)
			if scope {
				malformed := false
				append(&sources, contracts.Recall_Feed_History_Source{
					kind = "excluded", scope_decision_id = id,
					created_at = strings.clone(column_text_unowned(stmt, 2), context.temp_allocator),
					text = recall_feed_envelope(column_text_unowned(stmt, 1), &malformed),
				})
			} else {
				event, relevant := recall_feed_history_event(id, column_text_unowned(stmt, 1),
					column_text_unowned(stmt, 2), column_text_unowned(stmt, 3))
				if !relevant do continue
				if counts := sqlite3_column_int64(stmt, 4); event.kind == "lease_granted" && counts >= 0 {
					event.counts = counts != 0
				}
				append(&sources, event)
			}
		}
	}
	return sources[:], true
}

@(private="file")
recall_feed_history_event :: proc(id: i64, kind, payload, timestamp: string) -> (contracts.Recall_Feed_History_Source, bool) {
	event := contracts.Recall_Feed_History_Source{
		event_id = id, kind = strings.clone(kind, context.temp_allocator),
		created_at = strings.clone(timestamp, context.temp_allocator),
	}
	obj := recall_feed_object(payload)
	if n, ok := obj["attempt_no"].(json.Integer); ok do event.attempt_no = int(n)
	if n, ok := obj["attempt_no"].(json.Float); ok do event.attempt_no = int(n)
	read :: proc(obj: json.Object, key: string) -> string {
		return string(obj[key].(json.String) or_else "")
	}
	malformed := false
	switch kind {
	case "review_posted":
		if read(obj, "verdict") != "request_changes" do return {}, false
		event.text = recall_feed_string(obj, "summary", &malformed)
		findings := make([dynamic]string, context.temp_allocator)
		if items, ok := obj["findings"].(json.Array); ok {
			for item in items {
				if finding, typed := item.(json.Object); typed {
					if text := recall_feed_string(finding, "text", &malformed); text != "" do append(&findings, text)
				}
			}
		}
		event.findings = findings[:]
	case "blocked":
		if waiting, ok := obj["waiting_on"].(json.Object); ok {
			event.text = recall_feed_string(waiting, "reason", &malformed)
			switch block_kind := read(waiting, "kind"); block_kind {
			case "human", "user", "task", "coordinator", "external", "agent_not_running", "dispatch", "bridge_offline":
				event.block_kind = strings.clone(block_kind, context.temp_allocator)
			}
			switch read(waiting, "reason") {
			case "budget_exhausted": event.reason_code = "budget_exhausted"
			case "oscillation": event.reason_code = "oscillation"
			}
		}
		event.counts = !bool(obj["dispatch_failed"].(json.Boolean) or_else false) &&
			!bool(obj["infrastructure"].(json.Boolean) or_else false)
	case "answered":
		event.text = recall_feed_string(obj, "note", &malformed)
	case "cancelled":
		event.text = recall_feed_string(obj, "reason", &malformed)
	case "merge_conflict":
		event.text = recall_feed_string(obj, "detail", &malformed)
	case "lease_granted", "lease_expired":
		if read(obj, "kind") == "review" do return {}, false
		event.counts = bool(obj["counting"].(json.Boolean) or_else true)
		switch read(obj, "reason") {
		case "replaced", "dep_added", "user_stopped": event.counts = false
		}
	case "recovery_opened":
		event.in_review = bool(obj["in_review"].(json.Boolean) or_else false)
	case "migrated":
		// Migration 090 is the only recognized producer of this block.
		// Do not copy the legacy blocked_on object or any arbitrary reason.
		if waiting, ok := obj["blocked_on"].(json.Object); ok &&
		   read(waiting, "kind") == "human" && read(waiting, "reason") == "paused_before_v2" {
			event.block_kind = "human"
			event.reason_code = "paused_before_v2"
		}
	case "changes_requested", "approved", "reopened", "recovery_resolved", "recovery_escalated":
	case: return {}, false
	}
	if malformed do event.text, event.findings = "", nil
	return event, true
}
