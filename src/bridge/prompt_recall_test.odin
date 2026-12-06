package main

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import recall_eval "odin_test:lib/recall_eval"
import vault "odin_test:lib/vault"

PROMPT_TEST_PACK :: `{"task_id":"task_current","task":{"title":"Resolve FTS lock regression"},
"brief":{"goal":"FTS timeout SQLite lock regression"},"chain":{"chain_id":"chain_current",
"summary":"# Chain chain_current: Search\nCurated coordinator note\n## Dead Ends\n- [task_old#1] SQLite FTS lock contention caused timeout on search restart\n- [task_copy#2] SQLite FTS lock contention caused timeout on search restart again\n- [task_hot#4] A CSS button used the wrong cursor\n- [task_hotter#1] Logo padding was wrong\n- [+3 more dead ends not shown; every dead end stays in its task's handoff facet: \u0060ham-ctl task fetch <task-id> facet:<task-id>:<attempt>:handoff\u0060]"}}`

prompt_test_add :: proc(state: ^Task_Chain_Search_State, rows: []Task_Chain_Search_Document) -> bool {
	state.index, state.ready = task_chain_search_index_open()
	if !state.ready do return false
	for row, i in rows {
		d := row
		d.source_revision = i64(i+1)
		if !task_chain_search_index_upsert(&state.index, d) do return false
	}
	state.index.recall_ready = true
	return true
}

prompt_test_now :: proc() -> time.Time {
	now, _ := time.rfc3339_to_time_utc("2026-12-01T00:00:00Z")
	return now
}

prompt_test_seed :: proc(state: ^Task_Chain_Search_State) -> bool {
	return prompt_test_add(state, {
		{kind="task", id="task_18ee000000000001", task_id="task_18ee000000000001", chain_id="chain_previous", owner_user_id="owner",
		 title="FTS timeout SQLite lock regression", description="Use a dedicated handle", updated_at="2026-11-12T00:00:00Z"},
		{kind="task", id="task_18ee000000000002", task_id="task_18ee000000000002", chain_id="chain_previous", owner_user_id="other",
		 title="FTS timeout SQLite lock regression", description="Other account secret"},
		{kind="task", id="task_18ee000000000003", task_id="task_18ee000000000003", chain_id="chain_current", owner_user_id="owner",
		 title="FTS timeout SQLite lock regression", description="Same chain evidence"},
		{kind="dead_end", id="task_old", task_id="task_old", attempt_no=1, part=1, chain_id="chain_current", owner_user_id="owner",
		 description="SQLite FTS lock contention caused timeout on search restart", updated_at="2026-10-01T00:00:00Z"},
		{kind="dead_end", id="task_copy", task_id="task_copy", attempt_no=2, part=1, chain_id="chain_current", owner_user_id="owner",
		 description="SQLite FTS lock contention caused timeout on search restart again", updated_at="2026-10-02T00:00:00Z"},
		{kind="dead_end", id="task_hot", task_id="task_hot", attempt_no=4, part=1, chain_id="chain_current", owner_user_id="owner",
		 description="A CSS button used the wrong cursor", updated_at="2026-11-26T00:00:00Z"},
		{kind="dead_end", id="task_hotter", task_id="task_hotter", attempt_no=1, part=1, chain_id="chain_current", owner_user_id="owner",
		 description="Logo padding was wrong", updated_at="2026-11-29T00:00:00Z"},
		{kind="dead_end", id="task_capped", task_id="task_capped", attempt_no=2, part=1, chain_id="chain_current", owner_user_id="owner",
		 description="A manifest was not in the archive", updated_at="2026-11-30T00:00:00Z"},
		{kind="memory", id="mem_18ee000000000004", owner_user_id="owner", title="FTS timeout SQLite lock regression", description="Older but pertinent"},
		{kind="memory", id="mem_18ee000000000005", owner_user_id="owner", title="FTS timeout SQLite lock regression", description="Unapproved role memory"},
	})
}

// Unavailable cases wait out the whole budget; keep them short here.
PROMPT_TEST_SHORT_BUDGET :: 45 * time.Millisecond

prompt_test_retrieve :: proc(state: ^Task_Chain_Search_State, budget := PROMPT_TEST_SHORT_BUDGET) -> Prompt_Recall {
	return prompt_recall_select(state, "FTS timeout SQLite lock regression", "owner", {chain="chain_current", task="task_current"},
		true, prompt_test_now(), budget)
}

@(test)
prompt_recall_files_share_ranked_scoped_selection :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_index_close(&state.index)
	if !testing.expect(t, prompt_test_seed(&state)) do return
	selection := prompt_test_retrieve(&state, 1*time.Second)
	defer prompt_recall_destroy(&selection)
	if !testing.expect(t, selection.available) do return

	E :: contracts.Bootstrap_Memory_Entry
	long := strings.repeat("é", 4_700, context.temp_allocator)
	entries: []E = {
		{id="mem_habit", title="Habit first", body="Always preserve receipt", habit=true},
		{id="mem_project", title="Project first", body="Private project rule", project=true},
		{id="mem_role", title="Role first", body="Private role rule", template=true},
		{id="mem_newest", title="Newest unrelated", body=long, created_at="2026-11-26T00:00:00Z"},
		{id="mem_18ee000000000004", title="FTS timeout SQLite lock regression", body=long, created_at="2026-08-01T00:00:00Z"},
	}
	wire, err := json.marshal(contracts.Bootstrap_Memory_Blob{entries=entries, agent_id="agt_scope"}, allocator=context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	authorized := make(map[string]bool, context.temp_allocator)
	ids := make([dynamic]string)
	defer {
		for id in ids do delete(id)
		delete(ids)
	}
	mem, ok := bridge_bootstrap_memory_content(`{"entries_hash":"test"}`, strings.clone(string(wire)), &ids, &selection, &authorized)
	defer delete(mem)
	if !testing.expect(t, ok) do return
	testing.expect(t, len(mem) <= contracts.BOOTSTRAP_MEMORY_DEFAULT_BYTES)
	testing.expect(t, strings.index(mem, "Habit first") < strings.index(mem, "Project first"))
	testing.expect(t, strings.index(mem, "Project first") < strings.index(mem, "Role first"))
	testing.expect(t, strings.index(mem, "Role first") < strings.index(mem, "FTS timeout SQLite lock regression"))
	testing.expect(t, !strings.contains(mem, "### Newest unrelated") && !strings.contains(mem, "Unapproved role memory"))
	testing.expect(t, len(ids) == 4 && ids[3] == "mem_18ee000000000004")

	prior := make([dynamic]string)
	defer {
		for id in prior do delete(id)
		delete(prior)
	}
	task := bridge_taskv2_render_task_md(PROMPT_TEST_PACK, recall=&selection, allowed_memory=authorized, delivered=&prior)
	defer delete(task)
	testing.expect(t, strings.contains(task, "## Relevant prior work"))
	testing.expect(t, strings.contains(task, "[task `task_18ee000000000001`]") && strings.contains(task, "Use a dedicated handle"))
	testing.expect(t, strings.contains(task, "[memory `mem_18ee000000000004`]") && !strings.contains(task, "mem_18ee000000000005"))
	// Other owners never leak; a same-chain sibling is prior work now.
	testing.expect(t, !strings.contains(task, "task_18ee000000000002"))
	testing.expect(t, strings.contains(task, "[task `task_18ee000000000003`]") && strings.contains(task, "Same chain evidence"))
	testing.expect(t, len(prior) == 1 && prior[0] == "mem_18ee000000000004")
	testing.expect(t, strings.contains(task, "Curated coordinator note"))
	testing.expect(t, strings.count(task, "SQLite FTS lock contention") == 1)
	testing.expect(t, strings.index(task, "SQLite FTS lock contention") < strings.index(task, "A manifest was not in the archive"))
	testing.expect(t, strings.index(task, "A manifest was not in the archive") < strings.index(task, "Logo padding was wrong"))
	testing.expect(t, strings.contains(task, "facet:<task-id>:<attempt>:handoff"))
	partial :: "# Chain c: Search\nCurated coordinator note\n## Dead Ends\n- [task_pending#1] vault:unopened\n"
	testing.expect_value(t, prompt_recall_dead_summary(&selection, partial), partial)

	without_authority := bridge_taskv2_render_task_md(PROMPT_TEST_PACK, recall=&selection)
	defer delete(without_authority)
	testing.expect(t, !strings.contains(without_authority, "mem_18ee000000000004"))
}

@(test)
prompt_recall_ranked_memory_preserves_exact_fit_overflow_lookup :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_index_close(&state.index)
	if !testing.expect(t, prompt_test_seed(&state)) do return
	recall := prompt_test_retrieve(&state, 1*time.Second)
	defer prompt_recall_destroy(&recall)
	if !testing.expect(t, recall.available) do return
	entry :: "\n\n### FTS rule\nType: fact\n\nOlder but pertinent"
	blob := contracts.Bootstrap_Memory_Blob{
		agent_id="agt_scope", agent_budget_bytes=len(BOOTSTRAP_MEMORY_HEADER)+len(entry),
		entries={
			{id="mem_newest", title="Newer rule", body="Newer", created_at="2026-11-26"},
			{id="mem_18ee000000000004", title="FTS rule", body="Older but pertinent", created_at="2026-08-01"},
		},
	}
	out := bridge_bootstrap_render_memory(blob, recall=&recall)
	defer delete(out)
	testing.expect_value(t, out, BOOTSTRAP_MEMORY_HEADER + entry +
		"\n\nOmitted memories (use ham-ctl memory show <id>): Newer rule (mem_newest)")
}

@(test)
prompt_recall_bootstrap_first_lease_read_keeps_only_same_pack :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_index_close(&state.index)
	if !testing.expect(t, prompt_test_add(&state, {
		{kind="memory", id="mem_18ee000000000004", owner_user_id="owner", title="FTS timeout SQLite lock regression", description="Scoped recovery"},
		{kind="memory", id="mem_18ee000000000005", owner_user_id="owner", title="FTS timeout SQLite lock regression", description="Other role secret"},
	})) { return }
	base_pack :: `{"task_id":"task_current","lease":{"lease_id":"lease_current","placement":{}},"placement":{},"chain":{"chain_id":"chain_current"},
	 "task":{"title":"FTS timeout SQLite lock regression"},"brief":{"goal":"FTS timeout SQLite lock regression"}}`
	registered_pack :: `{"task":{"title":"FTS timeout SQLite lock regression"},"brief":{"goal":"FTS timeout SQLite lock regression"},
	 "task_id":"task_current","placement":{"registered_workdir":"/registered","registered_base_sha":"sha"},
	 "chain":{"chain_id":"chain_current"},"lease":{"placement":{"registered_branch":"heimdall/x"},"lease_id":"lease_current"}}`
	changed_pack :: `{"task_id":"task_current","lease":{"lease_id":"lease_current","placement":{}},"placement":{},"chain":{"chain_id":"chain_current"},
	 "task":{"title":"FTS timeout SQLite lock regression"},"brief":{"goal":"Changed requirements"}}`
	opened := bridge_taskv2_pack_prose(base_pack)
	recall := bridge_prompt_recall_via(base_pack, "proj_1", "owner", opened, true, &state)
	defer prompt_recall_destroy(&recall)
	if !testing.expect(t, recall.available) do return
	stamp :: proc() -> string { return "test-boot:42" }
	new_stamp :: proc() -> string { return "test-boot:43" }
	allowed := make(map[string]bool, context.temp_allocator)
	allowed["mem_18ee000000000004"] = true
	files := make([dynamic]Bridge_Bootstrap_File)
	defer bridge_bootstrap_free_file_set(files)
	append(&files, bridge_bootstrap_task_file(base_pack, &opened, &recall, allowed, stamp))
	f := files[0]
	if !testing.expect(t, len(f.delivered_memories)==1 && f.delivered_memories[0]=="mem_18ee000000000004") do return
	testing.expect(t, strings.contains(f.content, "Scoped recovery") && !strings.contains(f.content, "mem_18ee000000000005"))
	if !testing.expect(t, f.task_pack_marker != "") do return
	// Bootstrap files held locally cannot serve this suffix after vault lock.
	state.vault_generation += 1
	visible := bridge_bootstrap_topic_visible(f, &state)
	testing.expect(t, !strings.contains(visible, "Scoped recovery"))
	testing.expect(t, strings.contains(visible, "## Brief"))
	state.vault_generation -= 1
	parent, perr := os.temp_directory(context.temp_allocator)
	if !testing.expect(t, perr == nil) do return
	dir, derr := os.make_directory_temp(parent, "ham-prompt-lease-*", context.temp_allocator)
	if !testing.expect(t, derr == nil) do return
	defer os.remove_all(dir)
	task_path := fmt.tprintf("%s/TASK.md", dir)

	for mode in 0..<4 {
		if !testing.expect(t, os.write_entire_file_from_string(task_path, f.content) == nil) do return
		bridge_bootstrap_store_task_marker(dir, f)
		params, sent, injected := bridge_taskv2_inject_pack_version("{}", dir)
		testing.expect(t, params == "{}" && sent == "" && !injected, "local marker must not go to Hub")
		pack := changed_pack if mode == 1 else registered_pack
		if mode == 3 do params = `{"pack_version":""}` // explicit refresh
		reply := fmt.tprintf(`{{"data":{{"pack_version":"pv1-from-lease","pack":%s}}}}`, pack)
		code, message := bridge_taskv2_apply_lease_pack("agent.lease.next", params, dir, sent, reply, new_stamp if mode == 2 else stamp)
		if !testing.expect(t, code == "", message) do return
		actual, err := os.read_entire_file(task_path, context.temp_allocator)
		if !testing.expect(t, err == nil) do return
		testing.expect_value(t, strings.contains(string(actual), "Scoped recovery"), mode == 0)
		testing.expect_value(t, bridge_taskv2_stored_pack_version(dir), "pv1-from-lease")
		if mode == 0 do testing.expect_value(t, string(actual), f.content)
		if mode == 1 do testing.expect(t, strings.contains(string(actual), "Changed requirements"))
	}
}

@(test)
prompt_recall_sealed_prose_without_keys_never_opens_twice :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_index_close(&state.index)
	if !testing.expect(t, prompt_test_seed(&state)) do return
	token, sealed := test_encrypt_hex("FTS timeout SQLite lock regression", TEST_VAULT_KEY_HEX, context.temp_allocator)
	if !testing.expect(t, sealed) do return
	pack := fmt.tprintf(`{{"task_id":"task_current","chain":{{"chain_id":"chain_current"}},"task":{{"title":"%s"}},"brief":{{"goal":"%s"}}}}`, token, token)
	calls := 0
	context.user_ptr = &calls
	missing_key :: proc(raw: string, allocator: mem.Allocator) -> string {
		calls := (^int)(context.user_ptr)
		calls^ += 1
		return vault.replace_embedded_tokens(raw, nil, VAULT_LOCKED_MARKER, vault.FAILED_MARKER, allocator)
	}
	opened := bridge_taskv2_pack_prose(pack, missing_key)
	testing.expect_value(t, calls, 3)
	selection := bridge_prompt_recall_via(pack, "", "owner", opened, true, &state)
	defer prompt_recall_destroy(&selection)
	testing.expect(t, !selection.available)
	task := bridge_taskv2_render_task_md(pack, recall=&selection, opened=&opened)
	defer delete(task)
	testing.expect(t, strings.contains(task, VAULT_LOCKED_MARKER))
	testing.expect(t, !strings.contains(task, "## Relevant prior work") && !strings.contains(task, token))
	testing.expect_value(t, calls, 3)
}

@(test)
prompt_recall_prior_respects_item_and_pack_budgets :: proc(t: ^testing.T) {
	hits: [8]Task_Chain_Search_Hit
	for &h, i in hits {
		h = {kind="task", id=fmt.tprintf("task_%016x", i), chain_id="chain_previous",
			score=0.022, title="A complete citation", description_snippet="An intact excerpt"}
	}
	state: Task_Chain_Search_State
	selection := Prompt_Recall{prior=hits[:], state=&state, available=true}
	base := bridge_taskv2_render_task_md(PROMPT_TEST_PACK)
	defer delete(base)
	room := bridge_taskv2_render_task_md(PROMPT_TEST_PACK, recall=&selection)
	defer delete(room)
	testing.expect_value(t, strings.count(room, "[task "), PROMPT_RECALL_PRIOR_LIMIT)
	cap := len(base) + 30 // enough for the heading, but not a complete item
	tight := bridge_taskv2_render_task_md(PROMPT_TEST_PACK, cap, recall=&selection)
	defer delete(tight)
	testing.expect_value(t, tight, base)
}

@(test)
prompt_recall_unavailable_preserves_all_original_sections :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_index_close(&state.index)
	base := bridge_taskv2_render_task_md(PROMPT_TEST_PACK)
	defer delete(base)
	blob := contracts.Bootstrap_Memory_Blob{entries={
		{id="mem_new", title="Unrelated newest", body="new", created_at="2026-10-10"},
		{id="mem_18ee000000000004", title="Relevant older", body="old", created_at="2026-09-09"},
	}}
	mem := bridge_bootstrap_render_memory(blob)
	defer delete(mem)
	// The optional section is replaced by one visible line; every original
	// section and MEMORY.md stay byte-identical.
	not_loaded :: proc(base, reason: string) -> string {
		return fmt.tprintf("%s\n## Relevant prior work\nPrior work not loaded (%s); run `ham-ctl recall \"FTS timeout SQLite lock regression\"`\n", base, reason)
	}
	assert_fallback :: proc(t: ^testing.T, r: Prompt_Recall, task, memory: string, blob: contracts.Bootstrap_Memory_Blob) {
		selection := r
		defer prompt_recall_destroy(&selection)
		if !testing.expect(t, !selection.available) do return
		prior: int
		actual_task := bridge_taskv2_render_task_md(PROMPT_TEST_PACK, recall=&selection, prior_bytes=&prior)
		defer delete(actual_task)
		actual_memory := bridge_bootstrap_render_memory(blob, recall=&selection)
		defer delete(actual_memory)
		testing.expect_value(t, actual_task, task)
		testing.expect_value(t, actual_memory, memory)
		testing.expect_value(t, prior, 0) // never a bootstrap marker or a strippable excerpt
	}
	assert_fallback(t, prompt_test_retrieve(&state), not_loaded(base, "index warming up"), mem, blob) // cold
	if !testing.expect(t, prompt_test_seed(&state)) do return
	sync.rw_mutex_shared_lock(&state.mutex)
	alongside_reader := prompt_test_retrieve(&state, time.Second)
	sync.rw_mutex_shared_unlock(&state.mutex)
	testing.expect(t, alongside_reader.available)
	prompt_recall_destroy(&alongside_reader)
	sync.rw_mutex_lock(&state.mutex)
	assert_fallback(t, prompt_test_retrieve(&state), not_loaded(base, "index busy"), mem, blob) // active writer
	sync.rw_mutex_unlock(&state.mutex)
	state.vault_locked = true
	assert_fallback(t, prompt_test_retrieve(&state), not_loaded(base, "vault locked"), mem, blob)
	state.vault_locked = false
	state.stale = true
	assert_fallback(t, prompt_test_retrieve(&state), not_loaded(base, "index refreshing"), mem, blob)
	state.stale = false
	fenced := prompt_test_retrieve(&state, 1*time.Second)
	defer prompt_recall_destroy(&fenced)
	if !testing.expect(t, fenced.available) do return
	for mode in 0..<2 {
		state.stale = mode == 0
		if mode == 1 do state.vault_generation += 2 // lock/unlock while the pack is being prepared
		fenced_task := bridge_taskv2_render_task_md(PROMPT_TEST_PACK, recall=&fenced)
		defer delete(fenced_task)
		fenced_mem := bridge_bootstrap_render_memory(blob, recall=&fenced)
		defer delete(fenced_mem)
		// The stale excerpts are dropped; only the not-loaded line remains.
		testing.expect_value(t, fenced_task, not_loaded(base, "index changed while rendering"))
		testing.expect(t, !strings.contains(fenced_task, "task_18ee000000000001"))
		testing.expect_value(t, fenced_mem, mem)
	}
	state.stale = false

	assert_fallback(t, prompt_test_retrieve(&state, -1*time.Second), not_loaded(base, "timeout"), mem, blob)
	testing.expect(t, task_chain_search_exec(&state.index, "DROP TABLE task_chain_search_fts"))
	assert_fallback(t, prompt_test_retrieve(&state), not_loaded(base, "query error"), mem, blob) // query error
}

// The selection shares one wall-clock budget with the warm query embedder and
// the lock wait. A slow embedder or a writer holding the index ends it within
// that budget, and TASK.md still says prior work was not loaded.
@(test)
prompt_recall_budget_timeout_renders_not_loaded_line :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_index_close(&state.index)
	if !testing.expect(t, prompt_test_seed(&state)) do return
	query :: "FTS timeout SQLite lock regression"
	scope := Recall_Closeness{chain="chain_current", task="task_current"}
	line :: "\n## Relevant prior work\nPrior work not loaded (timeout); run `ham-ctl recall \"FTS timeout SQLite lock regression\"`\n"

	slow :: proc(_: ^Task_Chain_Search_State, _: string, _: []f32, _: time.Tick) -> Recall_Query_Vector {
		time.sleep(80*time.Millisecond)
		return {}
	}
	started := time.tick_now()
	late := prompt_recall_select(&state, query, "owner", scope, true, prompt_test_now(), 50*time.Millisecond, embed=slow)
	defer prompt_recall_destroy(&late)
	testing.expect(t, time.tick_since(started) < 500*time.Millisecond)
	testing.expect_value(t, late.trace.status, Recall_Delivery_Status.Deadline)
	testing.expect(t, !late.available && len(late.prior) == 0)
	testing.expect(t, late.trace.elapsed >= 50*time.Millisecond)
	task := bridge_taskv2_render_task_md(PROMPT_TEST_PACK, recall=&late)
	defer delete(task)
	testing.expect(t, strings.has_suffix(task, line))
	testing.expect_value(t, strings.count(task, "## Relevant prior work"), 1)

	// The embedder gets only its share of the budget, and a ready index
	// still answers within the same call.
	Seen :: struct { started, deadline: time.Tick }
	seen := Seen{started=time.tick_now()}
	context.user_ptr = &seen
	record :: proc(_: ^Task_Chain_Search_State, _: string, _: []f32, deadline: time.Tick) -> Recall_Query_Vector {
		(^Seen)(context.user_ptr).deadline = deadline
		return {}
	}
	ready := prompt_recall_select(&state, query, "owner", scope, true, prompt_test_now(), embed=record)
	defer prompt_recall_destroy(&ready)
	testing.expect(t, ready.available && len(ready.prior) > 0)
	testing.expect(t, time.tick_diff(seen.started, seen.deadline) <= PROMPT_RECALL_EMBED_BUDGET + 100*time.Millisecond)
	testing.expect(t, time.tick_diff(seen.started, seen.deadline) < PROMPT_RECALL_BUDGET/2)
	testing.expect(t, ready.trace.elapsed > 0 && ready.trace.elapsed < PROMPT_RECALL_BUDGET)

	// A writer holding the index for longer than the budget: the render
	// path gives up at the 1 s budget, not later.
	sync.rw_mutex_lock(&state.mutex)
	started = time.tick_now()
	busy := prompt_recall_select(&state, query, "owner", scope, true, prompt_test_now())
	waited := time.tick_since(started)
	sync.rw_mutex_unlock(&state.mutex)
	defer prompt_recall_destroy(&busy)
	testing.expect_value(t, busy.trace.status, Recall_Delivery_Status.Busy)
	testing.expect(t, waited >= PROMPT_RECALL_BUDGET && waited < PROMPT_RECALL_BUDGET + 250*time.Millisecond)

	// The suggested command pastes safely and never repeats sealed text.
	testing.expect_value(t, prompt_recall_command_query("Fix `rm -rf $HOME` \"now\"\\\nsecond line"), "Fix rm -rf HOME now")
	testing.expect(t, strings.contains(prompt_recall_not_loaded(.Deadline, "vault:v2:abc", 4096), `"<your goal>"`))
	testing.expect_value(t, prompt_recall_not_loaded(.Disabled, query, 4096), "")
	testing.expect_value(t, prompt_recall_not_loaded(.Invalid_Query, query, 4096), "")
	testing.expect_value(t, prompt_recall_not_loaded(.Deadline, query, 40), "")
}

@(test)
prompt_recall_config_switch_defaults_on_and_can_be_disabled :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	parent, perr := os.temp_directory(context.temp_allocator)
	if !testing.expect(t, perr == nil) do return
	dir, derr := os.make_directory_temp(parent, "ham-prompt-config-*", context.temp_allocator)
	if !testing.expect(t, derr == nil) do return
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/config.toml", dir)
	token_path := fmt.tprintf("%s/token", dir)
	if !testing.expect(t, os.write_entire_file_from_string(token_path, "fixture-token") == nil) do return
	args := []string{"ham-bridge", "--config", path, "--data-dir", dir, "--bridge-token-file", token_path}
	for text, i in ([?]string{"[bridge]\n", "[bridge]\nrecall_prompt_context_enabled = false\nrecall_message_context_enabled = false\n", "[bridge]\nrecall_prompt_context_enabled = true\nrecall_message_context_enabled = true\n"}) {
		if !testing.expect(t, os.write_entire_file(path, transmute([]byte)text) == nil) do return
		cfg := bridge_config_from_args(args)
		testing.expect_value(t, cfg.recall_prompt_context_enabled, i != 1)
		testing.expect_value(t, cfg.recall_message_context_enabled, i != 1)
	}
}

// Run the production selector over the same 25 queries used by the recall
// baseline. The prior-work policy intentionally excludes chains and comments.
@(test)
prompt_recall_eval_threshold :: proc(t: ^testing.T) {
	f, ok := recall_eval.fixture_parse(recall_eval.SYNTHETIC_FIXTURE, context.temp_allocator)
	if !testing.expect(t, ok) do return
	state: Task_Chain_Search_State
	defer task_chain_search_index_close(&state.index)
	docs := make([]Task_Chain_Search_Document, len(f.docs), context.temp_allocator)
	eligible := make(map[string]bool, context.temp_allocator)
	ids := make(map[string]string, context.temp_allocator)
	for d, i in f.docs {
		prefix := "mem" if d.kind == "memory" else "task"
		id := fmt.tprintf("%s_%016x", prefix, i)
		docs[i] = {kind=d.kind if d.kind != "chain" else "task-chain", id=id, chain_id=d.chain_id,
			project_id=d.project_id, owner_user_id="synthetic", updated_at=d.updated_at, title=d.title, description=d.body}
		if d.kind == "decision" || d.kind == "dead_end" || d.kind == "handoff" {
			docs[i].attempt_no, docs[i].part = 1, 1
			id = fmt.tprintf("%s:1:%s:1", id, d.kind)
		}
		ids[d.id] = id
		eligible[id] = d.kind != "chain" && d.kind != "comment"
	}
	if !testing.expect(t, prompt_test_add(&state, docs)) do return
	thresholds := []f64{0, PROMPT_RECALL_MIN_SCORE, 0.016, 0.017, 0.0172, 0.0174, 0.0176, 0.018, 0.020}
	Counts :: struct {emitted, relevant, queries_hit: int}
	totals := make([]Counts, len(thresholds), context.temp_allocator)
	expected, queries := 0, 0
	gated := Counts{}
	below_bar := 0
	for q in f.questions {
		r := prompt_recall_select(&state, q.query, "synthetic", {chain="chain_current", task="task_current"},
			true, prompt_test_now(), 1*time.Second, delivery=false)
		defer prompt_recall_destroy(&r)
		if !testing.expect(t, r.available) do return
		want := make(map[string]bool, context.temp_allocator)
		for id in q.expected {
			if eligible[ids[id]] do want[ids[id]] = true
		}
		expected += len(want)
		if len(want) > 0 do queries += 1
		selected := prompt_recall_select(&state, q.query, "synthetic", {chain="chain_current", task="task_current"},
			true, prompt_test_now(), time.Second)
		n, relevant := 0, 0
		for h in selected.prior {
			if !prompt_recall_prior_eligible(h, eligible, PROMPT_RECALL_MIN_SCORE) do continue
			n += 1
			if want[h.id] do relevant += 1
			if n == PROMPT_RECALL_PRIOR_LIMIT do break
		}
		prompt_recall_destroy(&selected)
		if n > 0 {
			gated.queries_hit += 1
			if 3*relevant < 2*n {
				below_bar += 1
				log.infof("Synthetic below relevance target: %s relevant %d/%d", q.id, relevant, n)
			}
		}
		gated.emitted += n
		gated.relevant += relevant
		for score, i in thresholds {
			n, relevant := 0, 0
			for h in r.prior {
				if !prompt_recall_prior_eligible(h, eligible, score) do continue
				n += 1
				if want[h.id] do relevant += 1
				if n == PROMPT_RECALL_PRIOR_LIMIT do break
			}
			totals[i].emitted += n
			totals[i].relevant += relevant
			if relevant > 0 do totals[i].queries_hit += 1
		}
	}
	log.infof("Production relevance bar (synthetic): fire %d/%d, relevant %d/%d, blocks below 2/3 %d",
		gated.queries_hit, len(f.questions), gated.relevant, gated.emitted, below_bar)
	testing.expect_value(t, below_bar, 0)
	testing.expect(t, gated.queries_hit >= 12, "the gate must not pass by suppressing nearly every result")
	for score, i in thresholds {
		c := totals[i]
		log.infof("Prompt prior-work threshold %.4f: precision %d/%d (%.3f), evidence recall %d/%d (%.3f), queries hit %d/%d",
			score, c.relevant, c.emitted, f64(c.relevant)/f64(max(1,c.emitted)), c.relevant, expected, f64(c.relevant)/f64(expected),
			c.queries_hit, queries)
		if score == 0.0174 {
			testing.expect(t, c.relevant * 5 >= expected * 4, "retain at least 80% of labeled evidence")
			testing.expect(t, c.relevant * 2 >= c.emitted, "at least half of insertions should be relevant")
			testing.expect(t, c.emitted - c.relevant < totals[0].emitted - totals[0].relevant)
		}
	}
}

@(test)
prompt_recall_brief_admits_scoped_topics_and_lexical_work :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_index_close(&state.index)
	title :: "Recover the zircon multiplexer after handshake retries"
	goal :: "Diagnose zircon multiplexer handshake recovery on a clean launch."
	pack :: `{"task_id":"task_here","chain":{"chain_id":"chain_here"},"task":{"title":"Recover the zircon multiplexer after handshake retries"},
		"brief":{"goal":"Diagnose zircon multiplexer handshake recovery on a clean launch."}}`
	if !testing.expect(t, prompt_test_add(&state, {
		{kind="topic-section",id="ktop_18ee000000000007",part=1,owner_user_id="owner",project_id="proj_here",template_id="tmpl_here",
		 title="Zircon multiplexer handshake",description="Verify the transport generation before retrying."},
		{kind="topic-section",id="ktop_18ee000000000008",part=1,owner_user_id="owner",project_id="proj_here",template_id="tmpl_other",
		 title="Zircon multiplexer handshake",description="Wrong role."},
		{kind="topic-section",id="ktop_18ee000000000009",part=1,owner_user_id="owner",project_id="proj_other",
		 title="Zircon multiplexer handshake",description="Wrong project."},
		{kind="task",id="task_18ee000000000006",task_id="task_18ee000000000006",owner_user_id="owner",chain_id="chain_previous",
		 title="Zircon multiplexer handshake recovery",description="Retry only after the transport generation advances."},
		{kind="task",id="task_current",task_id="task_here",owner_user_id="owner",chain_id="chain_here",
		 title="Zircon multiplexer handshake"},
		{kind="task",id="task_unrelated",owner_user_id="owner",chain_id="chain_elsewhere",title="Clean launch"},
		{kind="task",id="task_unrelated_2",owner_user_id="owner",chain_id="chain_elsewhere",title="CSS alignment"},
		{kind="task",id="task_unrelated_3",owner_user_id="owner",chain_id="chain_elsewhere",title="Icon themes"},
		{kind="task",id="task_unrelated_4",owner_user_id="owner",chain_id="chain_elsewhere",title="Typeface audit"},
		{kind="task",id="task_unrelated_5",owner_user_id="owner",chain_id="chain_elsewhere",title="Placeholder glyph"},
		{kind="task",id="task_unrelated_6",owner_user_id="owner",chain_id="chain_elsewhere",title="Preview screenshot"},
		{kind="task",id="task_unrelated_7",owner_user_id="owner",chain_id="chain_elsewhere",title="Build web UI"},
		{kind="task",id="task_unrelated_8",owner_user_id="owner",chain_id="chain_elsewhere",title="Update assets"},
	})) { return }
	as_text := proc(t: ^testing.T, state: ^Task_Chain_Search_State, project, template, query: string) -> string {
		r := prompt_recall_select(state, query, "owner", {project=project,chain="chain_here",task="task_here"},
			false, prompt_test_now(), time.Second, template=template)
		defer prompt_recall_destroy(&r)
		testing.expect(t, r.available)
		return bridge_taskv2_render_task_md(pack, recall=&r)
	}
	query :: title + " " + goal
	scoped := as_text(t, &state, "proj_here", "tmpl_here", query)
	defer delete(scoped)
	testing.expect(t, strings.contains(scoped, "\n## Relevant prior work\n"))
	testing.expect(t, strings.contains(scoped, "ktop_18ee000000000007:section:1") && strings.contains(scoped, "task_18ee000000000006"))
	testing.expect(t, !strings.contains(scoped, "Wrong role") && !strings.contains(scoped, "Wrong project") && !strings.contains(scoped, "task_current"))
	unscoped := as_text(t, &state, "", "", query)
	defer delete(unscoped)
	testing.expect(t, strings.contains(unscoped, "task_18ee000000000006") && !strings.contains(unscoped, "ktop_"))
	irrelevant := as_text(t, &state, "proj_here", "tmpl_here", "Please go ahead with the chrysanthemum")
	defer delete(irrelevant)
	testing.expect(t, !strings.contains(irrelevant, "\n## Relevant prior work\n"))
}

@(test)
prompt_recall_preserves_overflow_on_incomplete_dead_end_selection :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_index_close(&state.index)
	if !testing.expect(t, prompt_test_seed(&state)) do return
	full := prompt_test_retrieve(&state, time.Second)
	defer prompt_recall_destroy(&full)
	if !testing.expect(t, full.available && len(full.dead) > 0 && len(full.recent) > 0) do return
	no_recent :: proc(_: ^Task_Chain_Search_Index, _: Task_Chain_Search_Filter) -> ([]Task_Chain_Search_Hit, bool) {
		return nil, false // SQLite can interrupt the second lookup at its deadline.
	}
	partial := prompt_recall_select(&state, "FTS timeout SQLite lock regression", "owner",
		{chain="chain_current", task="task_current"}, false, prompt_test_now(), time.Second, recent_dead=no_recent)
	defer prompt_recall_destroy(&partial)
	if !testing.expect(t, partial.available && len(partial.prior) > 0) do return
	testing.expect(t, len(partial.dead) == 0 && len(partial.recent) == 0)
	base := bridge_taskv2_render_task_md(PROMPT_TEST_PACK)
	defer delete(base)
	rendered := bridge_taskv2_render_task_md(PROMPT_TEST_PACK, recall=&partial)
	defer delete(rendered)
	testing.expect(t, strings.has_prefix(rendered, base))
	testing.expect(t, strings.contains(rendered, "\n## Relevant prior work\n") && strings.contains(rendered, "task_18ee000000000001"))
	testing.expect(t, !strings.contains(rendered, "More dead ends and merged variants"))
}


@(test)
prompt_recall_prior_work_requires_task_title_evidence :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_index_close(&state.index)
	goal :: "Merge approved changes into origin/main and confirm release telemetry rollout using the existing Hub workflow."
	if !testing.expect(t, prompt_test_add(&state, {
		{kind="task",id="task_18ee000000000051",chain_id="chain_before",owner_user_id="owner",
		 title="Merge approved changes into origin/main",description="Confirm Hub release telemetry rollout."},
		{kind="task",id="task_18ee000000000052",chain_id="chain_before",owner_user_id="owner",
		 title="Repair speaker lock and sound defaults",description="Release telemetry confirmed the speaker lock rollout."},
		{kind="task",id="task_18ee000000000061",chain_id="chain_before",owner_user_id="owner",title="Choose profile colors"},
		{kind="task",id="task_18ee000000000062",chain_id="chain_before",owner_user_id="owner",title="Separate artifact attachment previews"},
		{kind="task",id="task_18ee000000000063",chain_id="chain_before",owner_user_id="owner",title="Group timeline annotations"},
		{kind="task",id="task_18ee000000000064",chain_id="chain_before",owner_user_id="owner",title="Make card keyboard navigation predictable"},
		{kind="task",id="task_18ee000000000065",chain_id="chain_before",owner_user_id="owner",title="Use a dedicated SQLite checkpoint handle"},
		{kind="task",id="task_18ee000000000066",chain_id="chain_before",owner_user_id="owner",title="Render empty dashboard states"},
	})) { return }
	pack :: `{"task_id":"task_here","chain":{"chain_id":"chain_here"}}`
	title :: "Merge speaker lock and sound defaults into origin/main"
	ungrounded := prompt_recall_select(&state,title+" "+goal,"owner",{chain="chain_here",task="task_here"},false,time.now(),time.Second)
	defer prompt_recall_destroy(&ungrounded)
	ungrounded_block := prompt_recall_prior(&ungrounded,nil,2048,nil,&ungrounded.trace)
	testing.expect(t, strings.contains(ungrounded_block,"task_18ee000000000051"),
		"the procedural match must otherwise qualify, or the fixture does not exercise the title gate")
	r := bridge_prompt_recall_via(pack,"","owner",{title=title,goal=goal},
		false,&state)
	defer prompt_recall_destroy(&r)
	block := prompt_recall_prior(&r,nil,2048,nil,&r.trace)
	testing.expect(t, strings.contains(block,"task_18ee000000000052") && !strings.contains(block,"task_18ee000000000051"))
}

@(test)
prompt_recall_prior_work_keeps_siblings_but_skips_self_dependencies_and_chain_dead_ends :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer task_chain_search_index_close(&state.index)
	fixed := []Task_Chain_Search_Document{
		{kind="task", id="task_18ee0000000000c1", task_id="task_18ee0000000000c1", chain_id="chain_current", owner_user_id="owner", updated_at="2026-11-28T00:00:00Z",
		 title="Deploy telemetry framework to dawnstar", description="This task itself"},
		{kind="task", id="task_18ee0000000000d1", task_id="task_18ee0000000000d1", chain_id="chain_current", owner_user_id="owner", updated_at="2026-11-28T00:00:00Z",
		 title="Telemetry framework widgets for dawnstar deploy", description="Dependency already rendered"},
		{kind="handoff", id="task_18ee0000000000d1", task_id="task_18ee0000000000d1", attempt_no=1, part=0, chain_id="chain_current", owner_user_id="owner", updated_at="2026-11-28T00:00:00Z",
		 description="Telemetry framework dawnstar deploy handoff of the dependency"},
		{kind="task", id="task_18ee0000000000e1", task_id="task_18ee0000000000e1", chain_id="chain_current", owner_user_id="owner", updated_at="2026-11-28T00:00:00Z",
		 title="Release and deploy telemetry framework to dawnstar", description="Sibling release task"},
		{kind="dead_end", id="task_18ee0000000000e1", task_id="task_18ee0000000000e1", attempt_no=1, part=1, chain_id="chain_current", owner_user_id="owner", updated_at="2026-11-28T00:00:00Z",
		 description="Deploy telemetry framework to dawnstar failed on a sqlite PATH"},
	}
	rows := make([dynamic]Task_Chain_Search_Document, context.temp_allocator)
	append(&rows, ..fixed)
	// Unrelated rows give the query words realistic BM25 weight.
	for i in 0..<60 {
		append(&rows, Task_Chain_Search_Document{kind="task", id=fmt.tprintf("task_u%d", i), task_id=fmt.tprintf("task_u%d", i),
			chain_id="chain_other", owner_user_id="owner", title=fmt.tprintf("Unrelated item %d", i), description="Palette tokens and cursor padding"})
	}
	if !testing.expect(t, prompt_test_add(&state, rows[:])) do return
	selection := prompt_recall_select(&state, "Deploy telemetry framework to dawnstar", "owner", {chain="chain_current", task="task_18ee0000000000c1"},
		false, prompt_test_now(), time.Second, dependencies=[]string{"task_18ee0000000000d1"})
	defer prompt_recall_destroy(&selection)
	if !testing.expect(t, selection.available) do return
	trace: Recall_Delivery_Trace
	out := prompt_recall_prior(&selection, nil, 4096, nil, &trace)
	testing.expectf(t, strings.contains(out, "[task `task_18ee0000000000e1`]"), "out=%q trace=%v", out, selection.trace)
	testing.expect(t, !strings.contains(out, "task_18ee0000000000c1"), out)
	testing.expect(t, !strings.contains(out, "task_18ee0000000000d1"), out)
	// Same-chain dead ends already appear in the chain summary's Dead Ends.
	testing.expect(t, !strings.contains(out, "[dead_end"), out)
}

@(test)
recall_delivery_terms_ignore_conversational_filler :: proc(t: ^testing.T) {
	terms := recall_delivery_terms("lets also please check recall messages thanks")
	useful := 0
	for term, ok in terms do if ok {
		useful += 1
		testing.expectf(t, term == "recall" || term == "messages", "unexpected evidence term %s", term)
	}
	testing.expect_value(t, useful, 2)
}

@(test)
prompt_recall_dependency_ids_read_the_pack :: proc(t: ^testing.T) {
	ids := prompt_recall_dependency_ids(`{"task_id":"task_x","dependencies":[{"task_id":"task_a","title":"vault:x"},{"task_id":"task_b"},{"title":"no id"}]}`)
	if testing.expect_value(t, len(ids), 2) {
		testing.expect_value(t, ids[0], "task_a")
		testing.expect_value(t, ids[1], "task_b")
	}
	testing.expect_value(t, len(prompt_recall_dependency_ids(`{"task_id":"task_x"}`)), 0)
}
