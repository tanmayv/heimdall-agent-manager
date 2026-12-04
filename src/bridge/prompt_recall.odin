package main

import "core:c"
import "core:crypto"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

PROMPT_RECALL_KINDS :: "decision,dead_end,hiccup,handoff,task,memory"
PROMPT_RECALL_MIN_SCORE :: 0.0174
PROMPT_RECALL_PRIOR_LIMIT :: 5
PROMPT_RECALL_DEAD_LIMIT :: 7
PROMPT_RECALL_DEAD_RECENT :: 2
PROMPT_RECALL_SQL_BUDGET :: 15 * time.Millisecond

Prompt_Recall :: struct {
	prior, memory, dead, recent: []Task_Chain_Search_Hit,
	state: ^Task_Chain_Search_State,
	vault_generation: i64,
	available: bool,
}

prompt_recall_destroy :: proc(selection: ^Prompt_Recall) {
	for hits in ([?][]Task_Chain_Search_Hit{selection.prior, selection.memory, selection.dead, selection.recent}) {
		task_chain_search_hits_destroy(hits)
	}
	selection^ = {}
}

bridge_prompt_recall :: proc(pack, project: string, prose: Bridge_Task_Md_Prose, include_memory := false) -> Prompt_Recall {
	if !bridge_config.recall_prompt_context_enabled || pack == "" do return {}
	owner := bridge_enrolled_owner_user_id_try(bridge_config.daemon_id)
	return bridge_prompt_recall_via(pack, project, owner, prose, include_memory, &bridge_task_chain_search_state, capture=bridge_topic_query_capture)
}

bridge_prompt_recall_via :: proc(pack, project, owner: string, prose: Bridge_Task_Md_Prose, include_memory: bool,
	state: ^Task_Chain_Search_State, capture: proc(Topic_Query_Kind, string, string, string, string, i64) = nil) -> Prompt_Recall {
	// Use only the already-opened brief. Unavailable key material leaves a
	// marker in the mandatory render and makes enrichment ineligible.
	if owner == "" || !prompt_recall_plain(prose.title) || !prompt_recall_plain(prose.goal) do return {}
	ta := context.temp_allocator
	task, _ := jsonx.extract_raw_object(pack, "task", true, ta)
	chain, _ := jsonx.extract_raw_object(pack, "chain", true, ta)
	scope := Recall_Closeness{
		project, jsonx.extract_string(chain, "chain_id", "", true, ta),
		jsonx.extract_string(pack, "task_id", jsonx.extract_string(task, "task_id", "", true, ta), true, ta),
	}
	if scope.chain == "" || scope.task == "" do return {}
	title := strings.trim_space(prose.title)
	goal := strings.trim_space(prose.goal)
	if title == goal do title = ""
	query := strings.concatenate({bridge_taskv2_utf8_head(title, 300), " ", bridge_taskv2_utf8_head(goal, 700)}, ta)
	defer crypto.zero_explicit(raw_data(query), len(query))
	selection := prompt_recall_select(state, strings.trim_space(query), owner, scope, include_memory, time.now())
	if capture != nil && selection.available do capture(.Prior_Work, query, scope.task, "", scope.project, selection.vault_generation)
	return selection
}

prompt_recall_plain :: proc(text: string) -> bool {
	return !strings.contains(text, "vault:") && !strings.contains(text, VAULT_LOCKED_MARKER) &&
	       !strings.contains(text, vault.FAILED_MARKER) && !strings.contains(text, vault.OTHER_VAULT_MARKER)
}

// Deliveries never wait for a refresh, a search reader, a model worker or the
// network. Exclusive try-lock lets us install a connection-local SQLite
// deadline without interrupting regular searches on the same handle.
prompt_recall_select :: proc(state: ^Task_Chain_Search_State, query, owner: string, scope: Recall_Closeness,
	include_memory: bool, now: time.Time, budget := PROMPT_RECALL_SQL_BUDGET) -> (selection: Prompt_Recall) {
	if owner == "" || !recall_query_input_valid(query) || !sync.rw_mutex_try_lock(&state.mutex) do return
	defer sync.rw_mutex_unlock(&state.mutex)
	if state.vault_locked || state.stale || state.index.db == nil || !state.index.recall_ready do return
	index := &state.index
	deadline := time.tick_add(time.tick_now(), budget)
	expired :: proc "c" (arg: rawptr) -> c.int {
		return 1 if time.tick_diff((^time.Tick)(arg)^, time.tick_now()) >= 0 else 0
	}
	sqlite3_progress_handler(index.db, 100, expired, &deadline)
	defer sqlite3_progress_handler(index.db, 0, nil, nil)
	defer if !selection.available do prompt_recall_destroy(&selection)

	ok: bool
	selection.prior, ok = recall_hybrid_query(index, query, {
		owner = owner, kinds = PROMPT_RECALL_KINDS if include_memory else "decision,dead_end,hiccup,handoff,task",
		not_chains = scope.chain, not_tasks = scope.task,
	}, 64, {}, now, scope)
	if !ok do return
	if include_memory {
		selection.memory, ok = recall_hybrid_query(index, query, {owner = owner, kinds = "memory"}, RECALL_ARM_DEPTH, {}, now, scope)
		if !ok do return
	}
	if scope.chain != "" {
		filter := Task_Chain_Search_Filter{owner = owner, kinds = "dead_end", chains = scope.chain, raw_excerpt = true}
		selection.dead, ok = recall_hybrid_query(index, query, filter, 24, {}, now, scope)
		if !ok do return
		selection.recent, ok = recall_index_arm(index, "", filter, 32, .Recent)
		if !ok do return
	}
	selection.state = state
	selection.vault_generation = state.vault_generation
	selection.available = expired(&deadline) == 0
	return
}

// A pack or bootstrap can take time to prepare after selection. A lock or
// lock/unlock between selection and rendering must invalidate the excerpts.
prompt_recall_current :: proc(selection: ^Prompt_Recall) -> bool {
	if selection == nil || !selection.available do return false
	state := selection.state
	if state == nil || !sync.rw_mutex_try_shared_lock(&state.mutex) do return false
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	return !state.vault_locked && !state.stale && selection.vault_generation == state.vault_generation
}

// This marker only authorizes keeping the already-delivered prompt. It
// contains no pack, excerpt, or memory IDs and is never sent to the Hub.
PROMPT_BOOTSTRAP_MARKER_PREFIX :: "local-recall:"

prompt_recall_bootstrap_stamp :: proc() -> string {
	if !bridge_config.recall_prompt_context_enabled do return ""
	boot := bridge_unseal_boot_id_try()
	if boot == "" do return ""
	state := &bridge_task_chain_search_state
	if !sync.rw_mutex_try_shared_lock(&state.mutex) do return ""
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	if state.vault_locked || state.stale || !state.index.recall_ready do return ""
	return fmt.tprintf("%s:%d", boot, state.vault_generation)
}

prompt_recall_pack_marker :: proc(pack, stamp: string) -> string {
	if stamp == "" do return ""
	ta := context.temp_allocator
	value, err := json.parse_string(pack, .JSON, true, ta)
	obj, ok := value.(json.Object)
	if err != nil || !ok do return ""
	// Bootstrap may register the worktree before the first lease read.
	// These three decorations are not rendered in TASK.md. All other
	// fields, including workdir, lease phase, requirements and findings, bind
	// the marker. Canonical keys make differing wire serializations equivalent.
	strip_registration :: proc(obj: json.Object) -> json.Object {
		p := obj
		for name in ([?]string{"registered_workdir", "registered_branch", "registered_base_sha"}) do delete_key(&p, name)
		return p
	}
	if place, found := obj["placement"].(json.Object); found do obj["placement"] = strip_registration(place)
	if lease, found := obj["lease"].(json.Object); found {
		if place, exists := lease["placement"].(json.Object); exists do lease["placement"] = strip_registration(place)
		obj["lease"] = lease
	}
	wire, merr := json.marshal(obj, json.Marshal_Options{sort_maps_by_key=true}, ta)
	if merr != nil do return ""
	data := strings.concatenate({stamp, "\n", string(wire)}, ta)
	defer crypto.zero_explicit(raw_data(data), len(data))
	defer crypto.zero_explicit(raw_data(wire), len(wire))
	buf: [32]byte
	hash.hash_string_to_buffer(.SHA256, data, buf[:])
	return strings.concatenate({PROMPT_BOOTSTRAP_MARKER_PREFIX, string(hex.encode(buf[:], ta))}, ta)
}

prompt_recall_first_line :: proc(text: string) -> string {
	s := strings.trim_space(text)
	for ch, i in s {
		if ch == '\r' || ch == '\n' do return strings.trim_space(s[:i])
	}
	return s
}

prompt_recall_prior_eligible :: proc(hit: Task_Chain_Search_Hit, allowed_memory: map[string]bool, min_score: f64) -> bool {
	return hit.score >= min_score && (allowed_memory[hit.id] if hit.kind == "memory" else hit.chain_id != "")
}

prompt_recall_prior :: proc(selection: ^Prompt_Recall, allowed_memory: map[string]bool, max_bytes: int,
	delivered: ^[dynamic]string) -> string {
	if selection == nil || !selection.available || max_bytes <= 0 do return ""
	heading :: "\n## Relevant prior work\n"
	b := strings.builder_make(context.temp_allocator)
	count := 0
	for hit in selection.prior {
		if count == PROMPT_RECALL_PRIOR_LIMIT do break
		if !prompt_recall_prior_eligible(hit, allowed_memory, PROMPT_RECALL_MIN_SCORE) do continue
		title := bridge_taskv2_utf8_head(prompt_recall_first_line(hit.title), 140)
		body := bridge_taskv2_utf8_head(prompt_recall_first_line(hit.description_snippet), 240)
		if !prompt_recall_plain(title) || !prompt_recall_plain(body) || (title == "" && body == "") do continue
		line := fmt.tprintf("- [%s `%s`] %s%s%s\n", hit.kind, hit.id, title, " — " if title != "" && body != "" else "", body)
		cost := len(line) + (len(heading) if count == 0 else 0)
		if len(strings.to_string(b)) + cost > max_bytes do continue
		if count == 0 do strings.write_string(&b, heading)
		strings.write_string(&b, line)
		count += 1
		if delivered != nil && hit.kind == "memory" do append(delivered, strings.clone(hit.id))
	}
	return strings.to_string(b)
}

Prompt_Dead_End :: struct {
	citation, text: string,
}

prompt_recall_dead_bullet :: proc(line: string) -> (entry: Prompt_Dead_End, ok: bool) {
	if !strings.has_prefix(line, "- [task_") do return
	at := strings.index(line, "] ")
	if at < 0 do return
	citation := line[3:at]
	hash := strings.index_byte(citation, '#')
	if hash <= len("task_") || hash == len(citation)-1 do return
	for ch in citation[len("task_"):hash] {
		if !(ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch == '_' || ch == '-') do return
	}
	for ch in citation[hash+1:] {
		if ch < '0' || ch > '9' do return
	}
	return {citation, line[at+2:]}, true
}

// Synap Core 9eb5159 retrieval_manager.py uses token-set Jaccard after
// scoring. Apply it only to dead-end prose, with a conservative cutoff so
// distinct technical failures survive even when they share several terms.
prompt_recall_dead_tokens :: proc(text: string) -> map[string]bool {
	lower := strings.to_lower(bridge_taskv2_utf8_head(text, 512), context.temp_allocator)
	terms := make(map[string]bool, context.temp_allocator)
	start := 0
	for ch, i in lower {
		if (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_' || ch >= 128 do continue
		if i > start do terms[lower[start:i]] = true
		start = i+1
	}
	if start < len(lower) do terms[lower[start:]] = true
	return terms
}

prompt_recall_dead_duplicate :: proc(a, b: map[string]bool) -> bool {
	if len(a) == 0 || len(b) == 0 do return false
	common := 0
	for word in a {
		if b[word] do common += 1
	}
	return common * 5 >= (len(a) + len(b) - common) * 4
}

prompt_recall_dead_summary :: proc(selection: ^Prompt_Recall, summary: string) -> string {
	if selection == nil || !selection.available || (len(selection.dead) == 0 && len(selection.recent) == 0) do return summary
	// Mechanical Dead Ends is appended by the Hub. Don't touch coordinator
	// prose or a non-mechanical section that happens to have the same heading.
	header :: "\n## Dead Ends\n"
	at := strings.last_index(summary, header)
	if at < 0 do return summary
	ta := context.temp_allocator
	entries := make([dynamic]Prompt_Dead_End, ta)
	omitted_by_hub := false
	for line in strings.split_lines(summary[at+len(header):], ta) {
		if strings.trim_space(line) == "" do continue
		if strings.has_prefix(line, "- [+") && strings.has_suffix(line, ":handoff`]") {
			omitted_by_hub = true
			continue
		}
		entry, ok := prompt_recall_dead_bullet(line)
		if !ok || !prompt_recall_plain(entry.text) do return summary
		append(&entries, entry)
	}
	if len(entries) == 0 && !omitted_by_hub do return summary
	// Find the display line by task + attempt + matching first-line text.
	// An overflowed Hub summary can omit newer indexed events entirely.
	resolve :: proc(hit: Task_Chain_Search_Hit, entries: []Prompt_Dead_End, overflow: bool) -> Prompt_Dead_End {
		citation := fmt.tprintf("%s#%d", hit.task_id, hit.attempt_no)
		text := prompt_recall_first_line(hit.description_snippet)
		if hit.task_id == "" || hit.attempt_no <= 0 || text == "" || !prompt_recall_plain(text) do return {}
		for entry in entries {
			if entry.citation == citation && strings.has_prefix(entry.text, text) do return entry
		}
		return {citation, text} if overflow else {}
	}
	kept := make([dynamic]Prompt_Dead_End, 0, PROMPT_RECALL_DEAD_LIMIT, ta)
	terms := make([dynamic]map[string]bool, 0, PROMPT_RECALL_DEAD_LIMIT, ta)
	add :: proc(kept: ^[dynamic]Prompt_Dead_End, terms: ^[dynamic]map[string]bool, entry: Prompt_Dead_End) {
		if entry.citation == "" || len(kept) >= PROMPT_RECALL_DEAD_LIMIT do return
		next := prompt_recall_dead_tokens(entry.text)
		for prev, i in kept^ {
			if entry.text == prev.text || prompt_recall_dead_duplicate(next, terms^[i]) do return
		}
		append(kept, entry)
		append(terms, next)
	}
	for hit in selection.dead {
		if len(kept) >= PROMPT_RECALL_DEAD_LIMIT - PROMPT_RECALL_DEAD_RECENT do break
		add(&kept, &terms, resolve(hit, entries[:], omitted_by_hub))
	}
	for hit in selection.recent {
		if len(kept) >= PROMPT_RECALL_DEAD_LIMIT do break
		add(&kept, &terms, resolve(hit, entries[:], omitted_by_hub))
	}
	for entry in entries {
		if len(kept) >= PROMPT_RECALL_DEAD_LIMIT do break
		add(&kept, &terms, entry)
	}
	b := strings.builder_make(ta)
	strings.write_string(&b, summary[:at+len(header)])
	for entry in kept do fmt.sbprintf(&b, "- [%s] %s\n", entry.citation, entry.text)
	if omitted_by_hub || len(kept) < len(entries) {
		strings.write_string(&b, "- More dead ends and merged variants remain in the handoff history. See `ham-ctl task-chain summary get` and `ham-ctl task fetch <task-id> facet:<task-id>:<attempt>:handoff`.\n")
	}
	return strings.to_string(b)
}
