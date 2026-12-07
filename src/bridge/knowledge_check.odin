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

// Chain knowledge check (REQ-TOPQ-3, REQ-KCFIX-1/3). For each completed chain
// the Hub lists as unchecked, every changed done task gives several items
// (title and goal, each decision, each dead end) from the local index; each
// item votes for its best knowledge topic, and the topics with enough votes
// are posted as one result per chain. Task text never leaves the Bridge; the Hub only
// gets topic and task ids and counts. Nothing is kept between passes: a chain
// whose result did not land stays unchecked on the Hub and is redone.

// Items scored per pass (each may embed one query). The first chain of a pass
// is always finished, however many items it has.
KNOWLEDGE_CHECK_PASS_ITEMS :: 200
KNOWLEDGE_CHECK_QUERY_BYTES :: 1500
// A POST stays under this many encoded bytes (and Bridge_Event_Batch_Max
// events); the margin covers the {"events":[...]} envelope.
KNOWLEDGE_CHECK_POST_BYTES :: contracts.Bridge_Event_Max_Body - 1024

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

// One query of a done task: its title and goal, one decision or one dead end.
Knowledge_Check_Item :: struct {
	task_id, query: string,
	text: string, // query is a prefix of text; wipe text
}

Knowledge_Check_Topic :: struct {
	id: string,
	votes: int,
	task_ids: [dynamic]string, // distinct, first vote first
}

Knowledge_Check_Score :: struct {
	topics: []Knowledge_Check_Topic,
	tasks, items, decisions, dead_ends: int,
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

// The items of the listed tasks that are done: one for title and goal (and
// description), one per decision and one per dead end, deduplicated across
// attempts and each clipped to KNOWLEDGE_CHECK_QUERY_BYTES. Separate items
// keep long decisions from crowding dead ends out of a single clipped query.
// The submit summary is not used: it repeats the dead ends and is dropped
// when a chain is compacted. Caller holds the index lock; the result is in the
// temp allocator and must be wiped (knowledge_check_wipe).
knowledge_check_items :: proc(index: ^Task_Chain_Search_Index, owner, chain: string, task_ids: []string) -> (items: []Knowledge_Check_Item, tasks, decisions, dead_ends: int, ok: bool) {
	ta := context.temp_allocator
	wanted := make(map[string]bool, len(task_ids), ta)
	for id in task_ids do wanted[id] = true
	Parts :: struct { head: strings.Builder, notes: [dynamic]string, seen: map[string]bool, done: bool }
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
			p.head = strings.builder_make(ta)
			p.notes = make([dynamic]string, ta)
			p.seen = make(map[string]bool, ta)
			parts[strings.clone(id, ta)] = p
		}
		switch kind {
		case "task":
			p.done = recall_borrow_column(stmt, 2) == "done"
			knowledge_check_append(&p.head, recall_borrow_column(stmt, 3))
			knowledge_check_append(&p.head, recall_borrow_column(stmt, 5))
			knowledge_check_append(&p.head, recall_borrow_column(stmt, 4))
		case "decision", "dead_end":
			if p.done && kind == "decision" do decisions += 1
			if p.done && kind == "dead_end" do dead_ends += 1
			note := strings.trim_space(recall_borrow_column(stmt, 4))
			if note == "" || strings.contains(note, "vault:") || p.seen[note] do continue
			note = strings.clone(note, ta)
			p.seen[note] = true // a later attempt often repeats an earlier one
			append(&p.notes, note)
		}
	}
	out := make([dynamic]Knowledge_Check_Item, 0, len(task_ids), ta)
	add :: proc(out: ^[dynamic]Knowledge_Check_Item, id, text: string) {
		query := recall_completion_clip(text, min(KNOWLEDGE_CHECK_QUERY_BYTES, contracts.AGENT_RECALL_MAX_QUERY_BYTES))
		append(out, Knowledge_Check_Item{id, query, text})
	}
	for id in task_ids {
		p := parts[id]
		if p == nil do continue
		if !p.done {
			crypto.zero_explicit(raw_data(p.head.buf), len(p.head.buf))
			for note in p.notes do crypto.zero_explicit(raw_data(note), len(note))
			continue
		}
		tasks += 1
		add(&out, id, strings.to_string(p.head))
		for note in p.notes do add(&out, id, note)
	}
	return out[:], tasks, decisions, dead_ends, true
}

knowledge_check_wipe :: proc(items: []Knowledge_Check_Item) {
	for item in items do if item.text != "" do crypto.zero_explicit(raw_data(item.text), len(item.text))
}

// Topics kept for a chain of done_tasks tasks (REQ-KCFIX-3): one per 10
// tasks, at least 1 and at most Knowledge_Check_Max_Topics.
knowledge_check_cap :: proc(done_tasks: int) -> int {
	return clamp((done_tasks + 9) / 10, 1, contracts.Knowledge_Check_Max_Topics)
}

// The vote rule (REQ-KCFIX-1). tops[i] is item i's best topic ("" = none) and
// item_tasks[i] its task. A topic is kept with at least 2 votes, which may
// come from one task; the most voted knowledge_check_cap(done_tasks) topics
// are returned, ties by id. task_ids lists each voting task once.
knowledge_check_pick :: proc(item_tasks, tops: []string, done_tasks: int) -> []Knowledge_Check_Topic {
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
		topic := &topics[at]
		topic.votes += 1
		if !slice.contains(topic.task_ids[:], item_tasks[i]) do append(&topic.task_ids, item_tasks[i])
	}
	kept := make([dynamic]Knowledge_Check_Topic, ta)
	for topic in topics do if topic.votes >= 2 do append(&kept, topic)
	slice.sort_by(kept[:], proc(a, b: Knowledge_Check_Topic) -> bool {
		if a.votes != b.votes do return a.votes > b.votes
		return a.id < b.id
	})
	return kept[:min(len(kept), knowledge_check_cap(done_tasks))]
}

// An item counts toward a topic only on absolute evidence. Within topic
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
	items: []Knowledge_Check_Item
	{
		sync.rw_mutex_shared_lock(&state.mutex)
		defer sync.rw_mutex_shared_unlock(&state.mutex)
		if state.vault_locked || state.vault_generation != env.generation || state.index.db == nil || !state.index.recall_ready do return
		items, score.tasks, score.decisions, score.dead_ends, ok = knowledge_check_items(&state.index, env.owner, check.chain_id, check.task_ids)
		if !ok do return
		ok = false
	}
	defer knowledge_check_wipe(items)
	ids := make([]string, len(items), ta)
	tops := make([]string, len(items), ta)
	buffer: [1024]f32
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	for item, i in items {
		ids[i] = item.task_id
		if !recall_query_input_valid(item.query) do continue // no readable text: matches nothing
		// Embed outside the lock, then check the index is still the one read.
		vector := env.vector_for(state, item.query, buffer[:]) if env.vector_for != nil else {}
		sync.rw_mutex_shared_lock(&state.mutex)
		if state.vault_locked || state.vault_generation != env.generation || state.index.db == nil {
			sync.rw_mutex_shared_unlock(&state.mutex)
			return
		}
		if vector.fingerprint != state.index.vector_fingerprint || !recall_vectors_usable(&state.index) do vector = {}
		top, found := knowledge_check_best_topic(&state.index, item.query,
			{owner = env.owner, kinds = "topic-section", viewer_project = check.project_id}, vector)
		tops[i] = top // temp allocator, like tops
		sync.rw_mutex_shared_unlock(&state.mutex)
		if !found do return
	}
	score.items = len(items)
	score.topics = knowledge_check_pick(ids, tops, score.tasks)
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

// Splits events into [start, end) runs whose encoded size stays under
// KNOWLEDGE_CHECK_POST_BYTES and count under Bridge_Event_Batch_Max. With up
// to Knowledge_Check_Max_Topics x Knowledge_Check_Max_Topic_Tasks matches an
// event is about 10 KB, so a fixed count could pass the Hub's body limit.
knowledge_check_batches :: proc(events: []contracts.Bridge_Event) -> [][2]int {
	runs := make([dynamic][2]int, context.temp_allocator)
	start, bytes := 0, 0
	for event, i in events {
		body, err := json.marshal(event, allocator = context.temp_allocator)
		size := len(body) + 1 if err == nil else KNOWLEDGE_CHECK_POST_BYTES // unmeasurable: post it alone
		if i > start && (bytes + size > KNOWLEDGE_CHECK_POST_BYTES || i - start >= contracts.Bridge_Event_Batch_Max) {
			append(&runs, [2]int{start, i})
			start, bytes = i, 0
		}
		bytes += size
	}
	if start < len(events) do append(&runs, [2]int{start, len(events)})
	return runs[:]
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
		if handled > 0 && spent >= KNOWLEDGE_CHECK_PASS_ITEMS do break
		score, ok := knowledge_check_score(&env, check)
		if !ok do return // locked or reindexed: post nothing, keep the cursor
		append(&events, knowledge_check_event(check, score))
		spent += max(score.items, 1)
		handled += 1
	}
	for batch in knowledge_check_batches(events[:]) {
		if !knowledge_check_post(&env, headers[:], events_path, events[batch[0]:batch[1]]) {
			// Earlier batches landed; their chains are no longer unchecked.
			if batch[0] > 0 do env.cursor^ = checks[batch[0]-1].queue_seq
			return
		}
	}
	env.cursor^ = knowledge_check_next_cursor(checks, handled)
}
