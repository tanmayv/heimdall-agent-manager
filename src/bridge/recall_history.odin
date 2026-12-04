package main

import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

recall_history_delete :: proc(index: ^Task_Chain_Search_Index, wire: contracts.Recall_Feed_Document) -> bool {
	sql: cstring = `DELETE FROM task_chain_search_docs WHERE kind = 'hiccup'
		AND task_id = ? AND owner_user_id = ? AND source_revision <= ?;`
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(index.db, sql, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return false
	defer sqlite3_finalize(stmt)
	return task_chain_search_bind_text(stmt, 1, wire.id) &&
		task_chain_search_bind_text(stmt, 2, wire.owner_user_id) &&
		sqlite3_bind_int64(stmt, 3, wire.revision) == TASK_CHAIN_SEARCH_SQLITE_OK &&
		sqlite3_step(stmt) == TASK_CHAIN_SEARCH_SQLITE_DONE
}

// Read structural history only here, after the Bridge has acquired the vault
// key. In particular the Hub neither composes these documents nor ranks them.
recall_history_index :: proc(index: ^Task_Chain_Search_Index, task: Task_Chain_Search_Document,
	sources: []contracts.Recall_Feed_History_Source, attempt_limit: int, kr: ^vault.Vault_Keyring) -> bool {
	resolutions := recall_history_resolutions(sources)
	attempt, counted, review_rounds: int
	oscillating, exhausted, infrastructure_block: bool
	recovering, recovery_in_review: bool
	for source, i in sources {
		if source.kind == "lease_granted" {
			if source.attempt_no <= attempt do continue
			attempt = source.attempt_no
			if source.counts do counted += 1
			if attempt > 1 && !recall_history_write(index, task, source, {}, attempt, "retry", "Repeated attempt", kr) do return false
			continue
		}
		n := source.attempt_no if source.attempt_no > 0 else attempt
		switch source.kind {
		case "migrated":
			// Migration 090 is a baseline snapshot, not a new attempt.
			attempt, counted = source.attempt_no, source.attempt_no
			if recall_history_is_migrated_pause(source) &&
			   !recall_history_write(index, task, source, resolutions[i], n, "blocker", "Task paused before migration", kr) {
				return false
			}
		case "review_posted":
			if !recall_history_write(index, task, source, resolutions[i], n, "review", "Review requested changes", kr) do return false
		case "blocked":
			infrastructure_block = source.block_kind == "agent_not_running"
			if !recall_history_write(index, task, source, resolutions[i], n, "blocker", "Task blocked", kr) do return false
		case "cancelled":
			recovering, recovery_in_review = false, false
			if !recall_history_write(index, task, source, {}, n, "abandoned", "Approach cancelled", kr) do return false
		case "excluded":
			// Scope decisions have no attempt number. Do not label an older
			// exclusion with the attempt from a later reopen.
			if !recall_history_write(index, task, source, {}, 0, "abandoned", "Approach excluded", kr) do return false
		case "merge_conflict":
			if !recall_history_write(index, task, source, {}, n, "merge_conflict", "Merge conflict", kr) do return false
		case "changes_requested":
			review_rounds += 1
			recovery_in_review = false
		case "approved":
			recovery_in_review = false
		case "reopened":
			review_rounds = 0
			recovering, recovery_in_review = false, false
			oscillating, exhausted, infrastructure_block = false, false, false
		case "recovery_opened":
			recovering, recovery_in_review = true, source.in_review
			oscillating, exhausted, infrastructure_block = false, false, false
		case "recovery_resolved":
			if !recovering do continue
			if !recovery_in_review do review_rounds = 0
			recovering, recovery_in_review = false, false
			oscillating, exhausted, infrastructure_block = false, false, false
		case "recovery_escalated":
			recovering, recovery_in_review = false, false
		case "answered":
			if recovering do continue
			if !infrastructure_block do review_rounds = 0
			oscillating, exhausted, infrastructure_block = false, false, false
		}
		if !oscillating && (source.reason_code == "oscillation" || (source.kind == "changes_requested" && review_rounds >= contracts.Task_Oscillation_Rounds)) {
			oscillating = true
			if !recall_history_write(index, task, source, {}, n, "oscillation", "Review oscillation", kr) do return false
		}
		failed := source.kind == "changes_requested" || ((source.kind == "blocked" || source.kind == "lease_expired") && source.counts)
		if !exhausted && (source.reason_code == "budget_exhausted" || (failed && attempt_limit > 0 && counted >= attempt_limit)) {
			exhausted = true
			if !recall_history_write(index, task, source, {}, n, "budget_exhausted", "Attempt budget exhausted", kr) do return false
		}
	}
	return true
}

@(private="file")
recall_history_is_migrated_pause :: proc(source: contracts.Recall_Feed_History_Source) -> bool {
	return source.kind == "migrated" && source.block_kind == "human" && source.reason_code == "paused_before_v2"
}

@(private="file")
recall_history_resolutions :: proc(sources: []contracts.Recall_Feed_History_Source) -> []contracts.Recall_Feed_History_Source {
	resolutions := make([]contracts.Recall_Feed_History_Source, len(sources), context.temp_allocator)
	approved, answered: contracts.Recall_Feed_History_Source
	for i := len(sources) - 1; i >= 0; i -= 1 {
		source := sources[i]
		switch source.kind {
		case "review_posted": resolutions[i] = approved
		case "blocked", "migrated":
			if source.kind == "migrated" && !recall_history_is_migrated_pause(source) do continue
			resolutions[i] = answered
			answered = {}
		case "approved": approved = source
		case "answered": answered = source
		case "lease_granted": answered = {}
		case "reopened", "cancelled": approved, answered = {}, {}
		}
	}
	return resolutions
}

@(private="file")
recall_history_write :: proc(index: ^Task_Chain_Search_Index, task: Task_Chain_Search_Document,
	source, resolution: contracts.Recall_Feed_History_Source, attempt: int, signal, title: string,
	kr: ^vault.Vault_Keyring) -> bool {
	d := task
	d.kind, d.attempt_no, d.title = "hiccup", attempt, title
	d.event_id, d.related_event_id, d.scope_decision_id = source.event_id, resolution.event_id, source.scope_decision_id
	if source.scope_decision_id > 0 {
		d.id = fmt.tprintf("%s:scope:%d:%s", task.id, source.scope_decision_id, signal)
	} else {
		if source.event_id <= 0 do return false
		d.id = fmt.tprintf("%s:event:%d:%s", task.id, source.event_id, signal)
	}
	d.updated_at = resolution.created_at if resolution.created_at != "" else source.created_at
	d.created_at = source.created_at
	plain := make([dynamic]string)
	defer {
		for value in plain do recall_feed_destroy_plain(value)
		delete(plain)
	}
	for field in ([?]string{source.text, resolution.text}) {
		if field == "" do continue
		text, ok := bridge_decrypt_vault_token(field, kr)
		if !ok do return true
		append(&plain, text)
		if strings.contains(text, vault.VAULT_V2_PREFIX) do return true
	}
	for field in source.findings {
		text, ok := bridge_decrypt_vault_token(field, kr)
		if !ok do return true
		append(&plain, text)
		if strings.contains(text, vault.VAULT_V2_PREFIX) do return true
	}
	parts := make([dynamic]string, 0, len(plain) + 3, context.temp_allocator)
	if task.title != "" do append(&parts, task.title)
	if source.block_kind != "" do append(&parts, source.block_kind)
	if resolution.kind == "approved" do append(&parts, "Findings resolved before approval")
	if resolution.kind == "answered" do append(&parts, "Block answered")
	for value in plain do append(&parts, value)
	d.description = strings.join(parts[:], "\n")
	defer recall_feed_destroy_plain(d.description)
	return task_chain_search_index_upsert(index, d)
}
