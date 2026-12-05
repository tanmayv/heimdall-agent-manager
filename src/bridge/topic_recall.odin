package main

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import topicvault "odin_test:lib/topicvault"
import vault "odin_test:lib/vault"

RECALL_PROFILE_BYTES :: 2048
RECALL_TOPIC_INDEX_BYTES :: 1536

Recall_Audience :: struct {
	project_id, template_id, conversation_id, chain_id: string,
}

recall_topic_replace :: proc(index: ^Task_Chain_Search_Index, doc: contracts.Recall_Feed_Document, kr: ^vault.Vault_Keyring) -> bool {
	if !task_chain_search_index_delete(index, doc.id, doc.revision, "topic-section") do return false
	remove: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(index.db, "DELETE FROM recall_topic_headers WHERE topic_id = ?", -1, &remove, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return false
	defer sqlite3_finalize(remove)
	if !task_chain_search_bind_text(remove, 1, doc.id) || sqlite3_step(remove) != TASK_CHAIN_SEARCH_SQLITE_DONE do return false
	if doc.operation == "delete" || doc.topic.archived do return true
	view, ok := topicvault.open(doc.topic, kr)
	if !ok || !contracts.topic_id_valid(doc.id) || view.topic_id != doc.id || !prompt_recall_plain(view.header.title) do return true

	ta := context.temp_allocator
	is_profile := view.header.key == "about-the-user" && view.project_id == "" && view.template_id == ""
	profile := strings.builder_make(ta)
	summary := ""
	for section, i in view.sections {
		if !prompt_recall_plain(section.title) do continue
		body := strings.builder_make(ta)
		for claim in section.claims {
			if !prompt_recall_plain(claim.text) do continue
			if summary == "" do summary = bridge_taskv2_utf8_head(recall_context_line(claim.text), 160)
			if is_profile && len(profile.buf) + 4 < RECALL_PROFILE_BYTES {
				strings.write_string(&profile, "\n- ")
				strings.write_string(&profile, bridge_taskv2_utf8_head(recall_context_line(claim.text), RECALL_PROFILE_BYTES - len(profile.buf)))
			}
			strings.write_string(&body, claim.text)
			strings.write_byte(&body, '\n')
		}
		if len(body.buf) == 0 do continue
		if !task_chain_search_index_upsert(index, {
			kind = "topic-section", id = doc.id, part = i+1, source_revision = doc.revision,
			owner_user_id = doc.owner_user_id, project_id = view.project_id, template_id = view.template_id,
			title = strings.join({view.header.title, section.title}, " — ", ta), description = strings.to_string(body),
			updated_at = section.last_updated if section.last_updated != "" else view.header.last_updated,
		}) { return false }
	}

	insert: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(index.db, "INSERT INTO recall_topic_headers VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", -1, &insert, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return false
	defer sqlite3_finalize(insert)
	for value, i in ([?]string{doc.id, doc.owner_user_id, view.project_id, view.template_id,
		recall_context_line(view.header.title), summary, strings.to_string(profile)}) {
		if !task_chain_search_bind_text(insert, i+1, value) do return false
	}
	return sqlite3_bind_int(insert, 8, 1 if view.header.pinned || is_profile else 0) == TASK_CHAIN_SEARCH_SQLITE_OK &&
		task_chain_search_bind_text(insert, 9, view.header.last_updated) && sqlite3_step(insert) == TASK_CHAIN_SEARCH_SQLITE_DONE
}

recall_context_line :: proc(value: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	space := true
	for c in transmute([]u8)value {
		if c < 32 || c == 127 || c == ' ' {
			if !space do strings.write_byte(&b, ' ')
			space = true
		} else {
			strings.write_byte(&b, c)
			space = false
		}
	}
	return strings.trim_space(strings.to_string(b))
}

recall_topic_citation_id :: proc(citation: string) -> string {
	end := strings.index(citation, ":section:")
	if end <= 0 || !contracts.topic_id_valid(citation[:end]) do return ""
	part := citation[end+len(":section:"):]
	if len(part) == 0 || len(part) > 2 || part[0] == '0' do return ""
	for c in transmute([]u8)part do if c < '0' || c > '9' do return ""
	return citation[:end]
}

recall_topic_record_use :: proc(index: ^Task_Chain_Search_Index, citation: string) {
	id := recall_topic_citation_id(citation)
	if id == "" || index.db == nil do return
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(index.db, `INSERT INTO recall_topic_usage
		SELECT id, 1 FROM task_chain_search_docs
		WHERE kind='topic-section' AND id=? AND (id || ':section:' || part)=?
		ON CONFLICT(topic_id) DO UPDATE SET hits = min(hits + 1, 2147483647)`, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK { return }
	defer sqlite3_finalize(stmt)
	if task_chain_search_bind_text(stmt, 1, id) && task_chain_search_bind_text(stmt, 2, citation) do _ = sqlite3_step(stmt)
}

Recall_Topic_Row :: struct {
	id, title, project, template, summary, updated: string,
	pinned: bool,
	relevance: f64,
	usage: i64,
}

recall_topic_row_less :: proc(a, b: Recall_Topic_Row) -> bool {
	if a.pinned != b.pinned do return a.pinned
	if a.relevance != b.relevance do return a.relevance > b.relevance
	if a.usage != b.usage do return a.usage > b.usage
	if a.updated != b.updated do return a.updated > b.updated
	return a.id < b.id
}

recall_topic_scoped_rows :: proc(index: ^Task_Chain_Search_Index, owner, query: string, audience: Recall_Audience) -> (rows: []Recall_Topic_Row, profile: string) {
	ta := context.temp_allocator
	relevance := make(map[string]f64, ta)
	if recall_query_input_valid(query) {
		// Keep the lexical text score, not the fused rank. FTS score ties
		// must reach usage ordering unchanged, regardless of timestamps.
		hits, ok := recall_index_arm(index, query, {owner=owner, kinds="topic-section",
			viewer_project=audience.project_id, viewer_template=audience.template_id}, max(int), .Lexical)
		defer task_chain_search_hits_destroy(hits)
		if !ok do return
		for hit in hits {
			if end := strings.index(hit.id, ":section:"); end > 0 {
				id := strings.clone(hit.id[:end], ta)
				relevance[id] = max(relevance[id], hit.score)
			}
		}
	}
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(index.db, `SELECT h.topic_id, h.title, h.project, h.template, h.summary, h.updated,
		h.pinned, coalesce(u.hits, 0), h.profile
		FROM recall_topic_headers h LEFT JOIN recall_topic_usage u ON h.topic_id = u.topic_id
		WHERE h.owner = ? AND (h.project = '' OR h.project = ?) AND (h.template = '' OR h.template = ?)
		ORDER BY h.updated DESC, h.topic_id`, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK { return }
	defer sqlite3_finalize(stmt)
	for value, i in ([?]string{owner, audience.project_id, audience.template_id}) {
		if !task_chain_search_bind_text(stmt, i+1, value) do return
	}
	read :: proc(stmt: Task_Chain_Search_Stmt, i: int) -> string {
		value := task_chain_search_column_text(stmt, auto_cast i)
		defer {
			if value != "" do crypto.zero_explicit(raw_data(value), len(value))
			delete(value, runtime.default_allocator())
		}
		return strings.clone(value, context.temp_allocator)
	}
	list := make([dynamic]Recall_Topic_Row, ta)
	for {
		rc := sqlite3_step(stmt)
		if rc == TASK_CHAIN_SEARCH_SQLITE_DONE do break
		if rc != TASK_CHAIN_SEARCH_SQLITE_ROW do return
		row := Recall_Topic_Row{
			id=read(stmt, 0), title=read(stmt, 1), project=read(stmt, 2), template=read(stmt, 3), summary=read(stmt, 4),
			updated=read(stmt, 5), pinned=sqlite3_column_int64(stmt, 6) != 0, usage=sqlite3_column_int64(stmt, 7),
		}
		row.relevance = relevance[row.id]
		if profile == "" do profile = read(stmt, 8)
		append(&list, row)
	}
	slice.sort_by(list[:], recall_topic_row_less)
	return list[:], profile
}

recall_topic_render :: proc(rows: []Recall_Topic_Row, profile: string) -> string {
	b := strings.builder_make()
	if profile != "" {
		start := "\n\n## About the user\n"
		strings.write_string(&b, start)
		strings.write_string(&b, bridge_taskv2_utf8_head(profile, RECALL_PROFILE_BYTES - len(start) - 1))
		strings.write_byte(&b, '\n')
	}
	if len(rows) == 0 do return strings.to_string(b)
	initial := len(b.buf)
	strings.write_string(&b, "\n\n## Knowledge topics\n\n")
	for row, i in rows {
		scope := row.project if row.project != "" else "global"
		if row.template != "" do scope = strings.join({scope, row.template}, " / ", context.temp_allocator)
		line := fmt.tprintf("- %s | %s | %s | %s | `ham-ctl topic show %s`\n",
			bridge_taskv2_utf8_head(row.title, 100), scope, bridge_taskv2_utf8_head(recall_context_line(row.updated), 32),
			row.summary if row.summary != "" else "No section summary", row.id)
		more := fmt.tprintf("+%d more topics: ham-ctl topic list\n", len(rows)-i)
		if len(b.buf) - initial + len(line) + len(more) > RECALL_TOPIC_INDEX_BYTES {
			strings.write_string(&b, more)
			break
		}
		strings.write_string(&b, line)
	}
	return strings.to_string(b)
}

Bridge_Bootstrap_Topic_Load :: #type proc(index: ^Task_Chain_Search_Index, owner, instance: string) -> bool

bridge_bootstrap_topic_load :: proc(index: ^Task_Chain_Search_Index, owner, instance: string) -> bool {
	assertion := bridge_agent_instance_assertion(instance)
	defer delete(assertion)
	if assertion == "" do return false
	kr, unlocked := bridge_read_vault_keyring()
	defer vault.keyring_wipe(&kr)
	if !unlocked do return false
	return bridge_bootstrap_topic_load_via(index, owner, {agent_instance_id=instance, instance_token=assertion}, &kr, bridge_hub_http_send)
}

bridge_bootstrap_topic_load_persisted :: proc(index: ^Task_Chain_Search_Index, owner, instance: string) -> bool {
	kr, unlocked := bridge_read_vault_keyring()
	defer vault.keyring_wipe(&kr)
	if !unlocked do return false
	path := bridge_agent_token_store_path()
	defer delete(path)
	return bridge_bootstrap_topic_load_persisted_via(index, owner, instance, path, &kr, bridge_hub_http_send)
}

bridge_bootstrap_topic_load_persisted_via :: proc(index: ^Task_Chain_Search_Index, owner, instance, path: string,
	kr: ^vault.Vault_Keyring, fetch: Bridge_Hub_Fetch) -> bool {
	assertion := bridge_agent_instance_saved_assertion(path, instance)
	defer recall_feed_destroy_plain(assertion)
	if assertion == "" do return false
	return bridge_bootstrap_topic_load_via(index, owner, {agent_instance_id=instance, instance_token=assertion}, kr, fetch)
}

bridge_bootstrap_topic_load_via :: proc(index: ^Task_Chain_Search_Index, owner: string, rec: Bridge_Local_Agent_Token_Record,
	kr: ^vault.Vault_Keyring, fetch: Bridge_Hub_Fetch) -> bool {
	// Use the existing agent-authenticated topic list, not a whole-feed
	// catch-up that scales with the owner's chat and work history.
	deadline := time.tick_add(time.tick_now(), 5*time.Second)
	after := ""
	for {
		remaining := time.tick_diff(time.tick_now(), deadline)
		if remaining <= 0 do return false
		reply := bridge_topics_fetch(rec, fetch, {{"after_id", after}}, timeout_ms=max(1,int(remaining/time.Millisecond)))
		defer delete(reply.body)
		page: contracts.Topic_Page
		if !reply.ok || reply.status != 200 || !bridge_topic_decode(reply.body, &page) do return false
		// The list projects headers only. Re-read each ID under the same
		// scoped assertion and share the deadline across list and detail.
		for listed in page.topics {
			if !contracts.topic_id_valid(listed.topic_id) do return false
			remaining = time.tick_diff(time.tick_now(), deadline)
			if remaining <= 0 do return false
			detail := bridge_topics_fetch(rec, fetch, {{"topic_id", listed.topic_id}}, timeout_ms=max(1,int(remaining/time.Millisecond)))
			defer delete(detail.body)
			if detail.ok && detail.status == 404 do continue // Removed or no longer visible since listing.
			row: contracts.Topic_Sealed
			if !detail.ok || detail.status != 200 || !bridge_topic_decode(detail.body, &row) || row.topic_id != listed.topic_id do return false
			if !recall_topic_replace(index, {id=row.topic_id, kind="topic", owner_user_id=owner, operation="upsert", topic=row}, kr) do return false
		}
		if page.next_id == "" do return true
		if page.next_id <= after || !contracts.topic_id_valid(page.next_id) do return false
		after = page.next_id
	}
}

recall_bootstrap_topic_suffix :: proc(index: ^Task_Chain_Search_Index, owner, task_query: string, audience: Recall_Audience) -> string {
	recent, ok := recall_index_arm(index, "", {owner=owner, kinds="message", conversation=audience.conversation_id}, 1, .Recent)
	defer task_chain_search_hits_destroy(recent)
	query := task_query
	if ok && len(recent) != 0 do query = strings.join({task_query, recent[0].description_snippet}, " ", context.temp_allocator)
	rows, profile := recall_topic_scoped_rows(index, owner, bridge_taskv2_utf8_head(query, 2048), audience)
	return recall_topic_render(rows, profile)
}

bridge_bootstrap_topics :: proc(content, owner, task_query: string, audience: Recall_Audience, state: ^Task_Chain_Search_State,
	generation: ^i64 = nil, instance := "", load_topics: Bridge_Bootstrap_Topic_Load = bridge_bootstrap_topic_load) -> string {
	if owner == "" do return content
	// Bootstrap may share a ready index with concurrent readers and waits for
	// a writer to finish. Message-time recall only waits within its deadline.
	sync.rw_mutex_shared_lock(&state.mutex)
	if state.vault_locked {
		sync.rw_mutex_shared_unlock(&state.mutex)
		return content
	}
	stamp := state.vault_generation
	warm := !state.stale && state.index.db != nil && state.index.recall_ready
	suffix := recall_bootstrap_topic_suffix(&state.index, owner, task_query, audience) if warm else ""
	sync.rw_mutex_shared_unlock(&state.mutex)
	if !warm && instance != "" {
		scratch, opened := task_chain_search_index_open()
		if !opened do return content
		defer task_chain_search_index_close(&scratch)
		if load_topics(&scratch, owner, instance) do suffix = recall_bootstrap_topic_suffix(&scratch, owner, task_query, audience)
	}
	defer recall_feed_destroy_plain(suffix)
	if suffix == "" do return content
	sync.rw_mutex_shared_lock(&state.mutex)
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	if state.vault_locked || state.vault_generation != stamp do return content
	if generation != nil do generation^ = stamp
	combined := strings.concatenate({content, suffix})
	delete(content)
	return combined
}
