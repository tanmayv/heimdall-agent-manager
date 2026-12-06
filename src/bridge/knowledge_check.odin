package main

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import jsonx "odin_test:lib/jsonx"

// Chain knowledge check (REQ-TOPQ-3). For each completed chain the Hub lists
// as unchecked, rank knowledge topics for every changed done task using the
// task's own text from the local index, keep the topics many tasks share and
// post one result per chain. Task text never leaves the Bridge; the Hub only
// gets topic and task ids and counts. Nothing is kept between passes: a chain
// whose result did not land stays unchecked on the Hub and is redone.

// Tasks scored per pass (each may embed one query). The first chain of a pass
// is always finished, however many tasks it has.
KNOWLEDGE_CHECK_PASS_TASKS :: 200
KNOWLEDGE_CHECK_QUERY_BYTES :: 1500
// Events per POST: keeps the body well under contracts.Bridge_Event_Max_Body.
KNOWLEDGE_CHECK_POST_BATCH :: 8

Knowledge_Check_Vector :: #type proc(state: ^Task_Chain_Search_State, query: string, buffer: []f32) -> Recall_Query_Vector

Knowledge_Check_Env :: struct {
	owner: string,
	generation: i64,
	state: ^Task_Chain_Search_State,       // nil: the Bridge index
	fetch: Bridge_Hub_Fetch,               // nil: bridge_hub_http_send
	vector_for: Knowledge_Check_Vector,    // nil: lexical ranking only
	credential: string,                    // "": the Bridge credential
	cursor: ^i64,                          // nil: this process's cursor
	now: time.Time,
}

Knowledge_Check_Task :: struct {
	id, query: string,
	text: string, // query is a prefix of text; wipe text
}

Knowledge_Check_Topic :: struct {
	id: string,
	task_ids: [dynamic]string,
}

Knowledge_Check_Score :: struct {
	topics: []Knowledge_Check_Topic,
	tasks, decisions, dead_ends: int,
}

knowledge_check_admitted :: proc(state: ^Task_Chain_Search_State, generation: i64) -> bool {
	sync.rw_mutex_shared_lock(&state.mutex)
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	return !state.vault_locked && state.vault_generation == generation && state.index.db != nil && state.index.recall_ready
}

knowledge_check_append :: proc(b: ^strings.Builder, text: string) {
	text := strings.trim_space(text)
	if text == "" || strings.contains(text, "vault:") do return
	if strings.builder_len(b^) > 0 do strings.write_byte(b, '\n')
	strings.write_string(b, text)
}

// The listed tasks that are done, with their query text: title, then
// decisions and dead ends, then description and goal, so clipping drops the
// longest and least specific text first. Caller holds the index lock; the
// result is in the temp allocator and must be wiped (knowledge_check_wipe).
knowledge_check_tasks :: proc(index: ^Task_Chain_Search_Index, owner, chain: string, task_ids: []string) -> (tasks: []Knowledge_Check_Task, decisions, dead_ends: int, ok: bool) {
	ta := context.temp_allocator
	wanted := make(map[string]bool, len(task_ids), ta)
	for id in task_ids do wanted[id] = true
	Parts :: struct { title, notes, body: strings.Builder, done: bool }
	parts := make(map[string]^Parts, len(task_ids), ta)
	stmt: Task_Chain_Search_Stmt
	// A completed chain's tasks are compacted: their title and goal live in
	// recall_task_text, not in the searchable row.
	sql :: `SELECT kind, CASE kind WHEN 'task' THEN id ELSE task_id END, status, title, description, coalesce(x.text, '')
		FROM task_chain_search_docs d LEFT JOIN recall_task_text x ON x.rowid = d.rowid
		WHERE owner_user_id=? AND chain_id=? AND kind IN ('task','decision','dead_end')
		ORDER BY CASE kind WHEN 'task' THEN 0 WHEN 'decision' THEN 1 ELSE 2 END, attempt_no DESC, part`
	if sqlite3_prepare_v2(index.db, cstring(sql), -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return
	defer sqlite3_finalize(stmt)
	if !task_chain_search_bind_text(stmt, 1, owner) || !task_chain_search_bind_text(stmt, 2, chain) do return
	for {
		rc := sqlite3_step(stmt)
		if rc == TASK_CHAIN_SEARCH_SQLITE_DONE do break
		if rc != TASK_CHAIN_SEARCH_SQLITE_ROW do return
		id := recall_borrow_column(stmt, 1)
		if !wanted[id] do continue
		kind := recall_borrow_column(stmt, 0)
		p := parts[id]
		if p == nil {
			if kind != "task" do continue // decisions of a task the index does not list
			p = new(Parts, ta)
			p.title = strings.builder_make(ta)
			p.notes = strings.builder_make(ta)
			p.body = strings.builder_make(ta)
			parts[strings.clone(id, ta)] = p
		}
		switch kind {
		case "task":
			p.done = recall_borrow_column(stmt, 2) == "done"
			knowledge_check_append(&p.title, recall_borrow_column(stmt, 3))
			knowledge_check_append(&p.title, recall_borrow_column(stmt, 5))
			knowledge_check_append(&p.body, recall_borrow_column(stmt, 4))
		case "decision":
			if p.done do decisions += 1
			knowledge_check_append(&p.notes, recall_borrow_column(stmt, 4))
		case "dead_end":
			if p.done do dead_ends += 1
			knowledge_check_append(&p.notes, recall_borrow_column(stmt, 4))
		}
	}
	out := make([dynamic]Knowledge_Check_Task, 0, len(task_ids), ta)
	for id in task_ids {
		p := parts[id]
		if p == nil || !p.done do continue
		b := strings.builder_make(ta)
		knowledge_check_append(&b, strings.to_string(p.title))
		knowledge_check_append(&b, strings.to_string(p.notes))
		knowledge_check_append(&b, strings.to_string(p.body))
		for s in ([]^strings.Builder{&p.title, &p.notes, &p.body}) do crypto.zero_explicit(raw_data(s.buf), len(s.buf))
		text := strings.to_string(b)
		query := recall_completion_clip(text, min(KNOWLEDGE_CHECK_QUERY_BYTES, contracts.AGENT_RECALL_MAX_QUERY_BYTES))
		append(&out, Knowledge_Check_Task{id, query, text})
	}
	return out[:], decisions, dead_ends, true
}

knowledge_check_wipe :: proc(tasks: []Knowledge_Check_Task) {
	for task in tasks do if task.text != "" do crypto.zero_explicit(raw_data(task.text), len(task.text))
}

// The count rule (REQ-TOPQ-3). tops[i] is task i's best topic ("" = none).
// A topic is kept when it is the top match for at least 2 tasks or 20% of
// them; with fewer than 3 tasks only a topic every task matched counts. At
// most Knowledge_Check_Max_Topics, most matched first.
knowledge_check_pick :: proc(task_ids, tops: []string) -> []Knowledge_Check_Topic {
	ta := context.temp_allocator
	by_topic := make(map[string]int, ta)
	topics := make([dynamic]Knowledge_Check_Topic, ta)
	for top, i in tops {
		if top == "" do continue
		at, seen := by_topic[top]
		if !seen {
			at = len(topics)
			by_topic[top] = at
			append(&topics, Knowledge_Check_Topic{id = top, task_ids = make([dynamic]string, ta)})
		}
		append(&topics[at].task_ids, task_ids[i])
	}
	n := len(tops)
	kept := make([dynamic]Knowledge_Check_Topic, ta)
	for topic in topics {
		count := len(topic.task_ids)
		keep := count == n if n < 3 else (count >= 2 || count * 5 >= n)
		if keep do append(&kept, topic)
	}
	slice.sort_by(kept[:], proc(a, b: Knowledge_Check_Topic) -> bool {
		if len(a.task_ids) != len(b.task_ids) do return len(a.task_ids) > len(b.task_ids)
		return a.id < b.id
	})
	return kept[:min(len(kept), contracts.Knowledge_Check_Max_Topics)]
}

// A task counts toward a topic only on absolute evidence. Within topic
// sections something always ranks first, so the fused (rank-based) score
// cannot tell a real match from the least bad one.
// - With usable vectors: the best section's raw cosine. Calibrated on the
//   production model (bge-small-en-v1.5) against the live topics: related
//   tasks scored 0.71-0.96, unrelated ones 0.55-0.69.
// - Lexical only: whole-term BM25 without stopwords, and the section must
//   share at least KNOWLEDGE_CHECK_MIN_SHARED_TERMS meaningful words with the
//   task (recall_delivery_terms drops short, filler and project-wide words).
KNOWLEDGE_CHECK_MIN_COSINE :: 0.70
KNOWLEDGE_CHECK_MIN_SHARED_TERMS :: 3
KNOWLEDGE_CHECK_LEXICAL_DEPTH :: 5

// Returns the topic id of the best section that clears the floor, or "".
// found=false only when the index could not be read. Caller holds the lock.
knowledge_check_best_topic :: proc(index: ^Task_Chain_Search_Index, query: string, filter: Task_Chain_Search_Filter,
	vector: Recall_Query_Vector) -> (topic: string, found: bool) {
	topic_of :: proc(hit: Task_Chain_Search_Hit) -> string {
		end := strings.index(hit.id, ":section:")
		return hit.id[:end] if end > 0 else ""
	}
	if vector.fingerprint != "" && vector.fingerprint == index.vector_fingerprint {
		hits, ok := recall_index_arm(index, query, filter, 1, .Vector, vector.values)
		defer task_chain_search_hits_destroy(hits)
		if !ok do return "", false
		if len(hits) > 0 && hits[0].score >= KNOWLEDGE_CHECK_MIN_COSINE do topic = strings.clone(topic_of(hits[0]), context.temp_allocator)
		return topic, true
	}
	match := recall_delivery_match(query)
	if match == "" do return "", true
	hits, ok := recall_index_arm(index, query, filter, KNOWLEDGE_CHECK_LEXICAL_DEPTH, .Lexical, delivery_match = match)
	defer task_chain_search_hits_destroy(hits)
	if !ok do return "", false
	terms := recall_delivery_terms(query)
	for hit in hits {
		id := topic_of(hit)
		if id == "" do continue
		text, read := knowledge_check_section_text(index, hit.rowid)
		if !read do return "", false
		shared := knowledge_check_shared_terms(terms, text)
		crypto.zero_explicit(raw_data(text), len(text))
		if shared >= KNOWLEDGE_CHECK_MIN_SHARED_TERMS do return strings.clone(id, context.temp_allocator), true
	}
	return "", true
}

// The section's full title and body (the lexical hit carries only a snippet),
// in the temp allocator.
knowledge_check_section_text :: proc(index: ^Task_Chain_Search_Index, rowid: i64) -> (text: string, ok: bool) {
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(index.db, "SELECT title || ' ' || description FROM task_chain_search_docs WHERE rowid = ? AND kind = 'topic-section'", -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return "", false
	defer sqlite3_finalize(stmt)
	if sqlite3_bind_int64(stmt, 1, rowid) != TASK_CHAIN_SEARCH_SQLITE_OK do return "", false
	switch sqlite3_step(stmt) {
	case TASK_CHAIN_SEARCH_SQLITE_ROW:
		value := task_chain_search_column_text(stmt, 0)
		defer if value != "" {
			crypto.zero_explicit(raw_data(value), len(value))
			delete(value, runtime.default_allocator())
		}
		return strings.clone(value, context.temp_allocator), true
	case TASK_CHAIN_SEARCH_SQLITE_DONE: return "", true
	}
	return "", false
}

// Counts the useful query terms that occur as whole words in text, split as
// prompt_recall_dead_tokens does but over the whole text.
knowledge_check_shared_terms :: proc(terms: map[string]bool, text: string) -> int {
	lower := strings.to_lower(text, context.temp_allocator)
	defer crypto.zero_explicit(raw_data(lower), len(lower))
	words := make(map[string]bool, context.temp_allocator)
	start := 0
	for ch, i in lower {
		if (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_' || ch >= 128 do continue
		if i > start do words[lower[start:i]] = true
		start = i+1
	}
	if start < len(lower) do words[lower[start:]] = true
	shared := 0
	for term, useful in terms do if useful && words[term] do shared += 1
	return shared
}

// Scores one chain. ok=false when the vault locked or the index changed
// generation mid-check: nothing may be posted then.
knowledge_check_score :: proc(env: ^Knowledge_Check_Env, check: contracts.Knowledge_Check_Source) -> (score: Knowledge_Check_Score, ok: bool) {
	ta := context.temp_allocator
	state := env.state
	tasks: []Knowledge_Check_Task
	{
		sync.rw_mutex_shared_lock(&state.mutex)
		defer sync.rw_mutex_shared_unlock(&state.mutex)
		if state.vault_locked || state.vault_generation != env.generation || state.index.db == nil || !state.index.recall_ready do return
		tasks, score.decisions, score.dead_ends, ok = knowledge_check_tasks(&state.index, env.owner, check.chain_id, check.task_ids)
		if !ok do return
		ok = false
	}
	defer knowledge_check_wipe(tasks)
	ids := make([]string, len(tasks), ta)
	tops := make([]string, len(tasks), ta)
	buffer: [1024]f32
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	for task, i in tasks {
		ids[i] = task.id
		if !recall_query_input_valid(task.query) do continue // no readable text: counts, matches nothing
		// Embed outside the lock, then check the index is still the one read.
		vector := env.vector_for(state, task.query, buffer[:]) if env.vector_for != nil else {}
		sync.rw_mutex_shared_lock(&state.mutex)
		if state.vault_locked || state.vault_generation != env.generation || state.index.db == nil {
			sync.rw_mutex_shared_unlock(&state.mutex)
			return
		}
		if vector.fingerprint != state.index.vector_fingerprint || !recall_vectors_usable(&state.index) do vector = {}
		top, found := knowledge_check_best_topic(&state.index, task.query,
			{owner = env.owner, kinds = "topic-section", viewer_project = check.project_id}, vector)
		tops[i] = top // temp allocator, like tops
		sync.rw_mutex_shared_unlock(&state.mutex)
		if !found do return
	}
	score.tasks = len(tasks)
	score.topics = knowledge_check_pick(ids, tops)
	return score, true
}

knowledge_check_event :: proc(check: contracts.Knowledge_Check_Source, score: Knowledge_Check_Score) -> contracts.Bridge_Event {
	ta := context.temp_allocator
	data := make(json.Object, 12, ta)
	if check.project_id != "" do data["project_id"] = json.String(check.project_id)
	data["generation"] = json.Integer(check.generation)
	data["through"] = json.String(check.through)
	data["new_task_count"] = json.Integer(score.tasks)
	data["new_decision_count"] = json.Integer(score.decisions)
	data["new_dead_end_count"] = json.Integer(score.dead_ends)
	type := contracts.Knowledge_Check_Clear_Event_Type
	if len(score.topics) > 0 {
		type = contracts.Knowledge_Check_Event_Type
		topic_ids := make(json.Array, 0, len(score.topics), ta)
		matches := make(json.Array, ta)
		most := 0
		for topic in score.topics {
			append(&topic_ids, json.String(topic.id))
			most = max(most, len(topic.task_ids))
			for task in topic.task_ids[:min(len(topic.task_ids), contracts.Knowledge_Check_Max_Topic_Tasks)] {
				append(&matches, json.String(fmt.tprintf("%s:%s", topic.id, task)))
			}
		}
		data["topic_ids"] = topic_ids
		data["topic_count"] = json.Integer(len(score.topics))
		data["max_task_count"] = json.Integer(most)
		data["matches"] = matches
	}
	return {
		type = type,
		idempotency_key = fmt.tprintf("%s:%d", check.chain_id, check.generation),
		entity = {kind = "chain", id = check.chain_id},
		data = data,
	}
}

// Next cursor: past the last check handled, or back to the start once the Hub
// returns a short page, so checks left unchecked are revisited.
knowledge_check_next_cursor :: proc(checks: []contracts.Knowledge_Check_Source, handled: int) -> i64 {
	if handled > 0 && handled < len(checks) do return checks[handled-1].queue_seq
	return checks[len(checks)-1].queue_seq if len(checks) >= contracts.Knowledge_Check_Batch else 0
}

// Posts one batch. false = retry later (transport failure or a result the Hub
// marks retryable); stale/duplicate/other rejections are final.
knowledge_check_post :: proc(env: ^Knowledge_Check_Env, headers: []httpc.Header, path: []string, batch: []contracts.Bridge_Event) -> bool {
	if !knowledge_check_admitted(env.state, env.generation) do return false
	resp, err := bridge_http_request_retry({method = .POST, url = bridge_hub_url(), path = path, headers = headers,
		body = httpc.json_body(contracts.Bridge_Events_Input{batch})}, fetch = env.fetch)
	defer httpc.response_destroy(&resp)
	if err != .None || resp.status != 200 do return false
	data, found := jsonx.extract_raw_object(httpc.text(resp), "data", true, context.temp_allocator)
	page: struct{results: []contracts.Bridge_Event_Result}
	if !found || json.unmarshal_string(data, &page, allocator = context.temp_allocator) != nil do return false
	for result in page.results do if result.reason == "internal_error" || result.reason == "rate_limited" do return false
	return len(page.results) == len(batch)
}

@(private = "file")
knowledge_check_process_cursor: i64

bridge_knowledge_check_refresh :: proc(owner: string, generation: i64, env_arg := Knowledge_Check_Env{}) {
	env := env_arg
	env.owner, env.generation = owner, generation
	if env.state == nil do env.state = &bridge_task_chain_search_state
	if env.fetch == nil do env.fetch = bridge_hub_http_send
	if env.cursor == nil do env.cursor = &knowledge_check_process_cursor
	if env.now == {} do env.now = time.now()
	if env.vector_for == nil && env.state == &bridge_task_chain_search_state do env.vector_for = bridge_recall_query_vector
	if owner == "" || !knowledge_check_admitted(env.state, generation) do return
	credential := env.credential
	if credential == "" {
		snapshot := bridge_credential_snapshot()
		defer delete(snapshot)
		if snapshot == "" do return
		credential = strings.clone(snapshot, context.temp_allocator)
	}
	headers := [?]httpc.Header{httpc.bearer(credential)}
	path := strings.split(strings.trim_prefix(contracts.Knowledge_Check_Path, "/"), "/", context.temp_allocator)
	events_path := strings.split(strings.trim_prefix(contracts.Bridge_Events_Path, "/"), "/", context.temp_allocator)
	cursor_buf: [32]byte
	resp, err := bridge_http_request_retry({method = .GET, url = bridge_hub_url(), path = path, headers = headers[:],
		query = {{"after", strconv.write_int(cursor_buf[:], env.cursor^, 10)}}}, fetch = env.fetch)
	defer httpc.response_destroy(&resp)
	if err != .None || resp.status != 200 do return
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	data, found := jsonx.extract_raw_object(httpc.text(resp), "data", true, context.temp_allocator)
	if !found do return
	page: struct{checks: []contracts.Knowledge_Check_Source}
	if json.unmarshal_string(data, &page, allocator = context.temp_allocator) != nil do return
	checks := page.checks[:min(len(page.checks), contracts.Knowledge_Check_Batch)]
	events := make([dynamic]contracts.Bridge_Event, context.temp_allocator)
	spent, handled := 0, 0
	for check in checks {
		if handled > 0 && spent >= KNOWLEDGE_CHECK_PASS_TASKS do break
		score, ok := knowledge_check_score(&env, check)
		if !ok do return // locked or reindexed: post nothing, keep the cursor
		append(&events, knowledge_check_event(check, score))
		spent += max(score.tasks, 1)
		handled += 1
	}
	for start := 0; start < len(events); start += KNOWLEDGE_CHECK_POST_BATCH {
		if !knowledge_check_post(&env, headers[:], events_path, events[start:min(start + KNOWLEDGE_CHECK_POST_BATCH, len(events))]) {
			// Earlier batches landed; their chains are no longer unchecked.
			if start > 0 do env.cursor^ = checks[start-1].queue_seq
			return
		}
	}
	env.cursor^ = knowledge_check_next_cursor(checks, handled)
}
