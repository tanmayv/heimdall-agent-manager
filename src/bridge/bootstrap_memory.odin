package main

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

BOOTSTRAP_MEMORY_HEADER :: "# Applicable Memories"
BOOTSTRAP_MEMORY_EMPTY :: "# Applicable Memories\n\nNo specific memories recorded for this agent.\n"
BOOTSTRAP_MEMORY_OVERFLOW_BYTES :: 2_000

bridge_bootstrap_memory_hash :: proc(file_obj: string) -> string {
	h := bridge_provider_json_extract_string(file_obj, "entries_hash", "")
	if h != "" do return h
	delete(h)
	return bridge_provider_json_extract_string(file_obj, "hash", "")
}

// sandboxed: the run dir is mounted into a sandbox box, so global and
// bridge-scoped memories (hosts, deploy details, this machine) are left out and
// only agent, project and role memories are rendered (spec §5.4, C8). A legacy
// whole-file MEMORY.md cannot be filtered and is replaced by the empty file.
bridge_bootstrap_memory_content :: proc(file_obj, owned_blob: string, delivered: ^[dynamic]string = nil,
	recall: ^Prompt_Recall = nil, allowed_memory: ^map[string]bool = nil, sandboxed := false) -> (string, bool) {
	h := bridge_provider_json_extract_string(file_obj, "entries_hash", "")
	defer delete(h)
	if h == "" {
		if sandboxed {
			delete(owned_blob)
			return strings.clone(BOOTSTRAP_MEMORY_EMPTY), true
		}
		// Legacy whole-file MEMORY.md: Hub-composed markdown, so with a vault it is
		// shown only inside the unverified-Hub-text fence (F6).
		if strings.trim_space(owned_blob) != "" && bridge_vault_configured() {
			fenced := bridge_sealed_open(owned_blob, .Fence)
			delete(owned_blob)
			return fenced, true
		}
		return bridge_bootstrap_decrypt_owned(owned_blob), true
	}
	defer delete(owned_blob)
	blob: contracts.Bootstrap_Memory_Blob
	if json.unmarshal_string(owned_blob, &blob, allocator = context.temp_allocator) != nil do return "", false
	if sandboxed do blob.entries = bridge_bootstrap_memory_box_scoped(blob.entries)
	vault_configured := bridge_vault_configured()
	for &entry in blob.entries {
		// F6: memories are always sealed by their author (UI, ctl, bridge). With a
		// vault, an entry with an unsealed title or body did not come from the
		// account and is withheld whole.
		if vault_configured && !(bridge_bootstrap_memory_field_sealed(entry.title) && bridge_bootstrap_memory_field_sealed(entry.body)) {
			entry.title = strings.clone(BOOTSTRAP_MEMORY_WITHHELD_TITLE)
			entry.body = strings.clone(SEALED_REFUSED_MARKER)
			continue
		}
		entry.title = bridge_bootstrap_decrypt_owned(strings.clone(entry.title))
		entry.body = bridge_bootstrap_decrypt_owned(strings.clone(entry.body))
	}
	defer {
		for entry in blob.entries {
			delete(entry.title)
			delete(entry.body)
		}
	}
	if allowed_memory != nil {
		for entry in blob.entries {
			if prompt_recall_plain(entry.title) && prompt_recall_plain(entry.body) do allowed_memory^[entry.id] = true
		}
	}
	return bridge_bootstrap_render_memory(blob, delivered, recall), true
}

BOOTSTRAP_MEMORY_WITHHELD_TITLE :: "Withheld memory"

// bridge_bootstrap_memory_box_scoped keeps the entries a sandboxed agent may see:
// agent, project and role (template) scope. Global and bridge-only entries stay
// on the host. Temp-allocated (the blob is).
bridge_bootstrap_memory_box_scoped :: proc(entries: []contracts.Bootstrap_Memory_Entry) -> []contracts.Bootstrap_Memory_Entry {
	kept := make([dynamic]contracts.Bootstrap_Memory_Entry, 0, len(entries), context.temp_allocator)
	for e in entries do if e.agent || e.project || e.template do append(&kept, e)
	return kept[:]
}

// An empty field carries nothing; anything else must be one sealed token.
bridge_bootstrap_memory_field_sealed :: proc(s: string) -> bool {
	return strings.trim_space(s) == "" || bridge_sealed_whole(s)
}

bridge_bootstrap_memory_budget :: proc(agent, template: int) -> int {
	if agent >= contracts.BOOTSTRAP_MEMORY_MIN_BYTES do return agent
	if template >= contracts.BOOTSTRAP_MEMORY_MIN_BYTES do return template
	return contracts.BOOTSTRAP_MEMORY_DEFAULT_BYTES
}

bridge_bootstrap_memory_scope :: proc(e: contracts.Bootstrap_Memory_Entry) -> int {
	if e.agent do return 4
	if e.project do return 3
	if e.template do return 2
	if e.bridge do return 1
	return 0
}

bridge_bootstrap_render_memory :: proc(blob: contracts.Bootstrap_Memory_Blob, delivered: ^[dynamic]string = nil, recall: ^Prompt_Recall = nil) -> string {
	budget := bridge_bootstrap_memory_budget(blob.agent_budget_bytes, blob.template_budget_bytes)
	if len(blob.entries) == 0 do return strings.clone(BOOTSTRAP_MEMORY_EMPTY if budget >= len(BOOTSTRAP_MEMORY_EMPTY) else BOOTSTRAP_MEMORY_HEADER)
	slice.sort_by(blob.entries, proc(a, b: contracts.Bootstrap_Memory_Entry) -> bool {
		if a.habit != b.habit do return a.habit
		a_scope, b_scope := bridge_bootstrap_memory_scope(a), bridge_bootstrap_memory_scope(b)
		if a_scope != b_scope do return a_scope > b_scope
		if a.created_at != b.created_at do return a.created_at > b.created_at
		return a.id < b.id
	})
	bridge_bootstrap_order_recall_memory(blob.entries, recall)
	b := strings.builder_make()
	strings.write_string(&b, BOOTSTRAP_MEMORY_HEADER)
	omitted := make([dynamic]contracts.Bootstrap_Memory_Entry, context.temp_allocator)
	defer delete(omitted)
	for e in blob.entries {
		type_name := "habit" if e.habit else "fact"
		overhead := len("\n\n### \nType: \n\n") + len(type_name)
		if overhead + len(e.title) + len(e.body) > budget - len(strings.to_string(b)) {
			append(&omitted, e)
			continue
		}
		if delivered != nil && e.body != SEALED_REFUSED_MARKER && e.title != VAULT_LOCKED_MARKER && e.body != VAULT_LOCKED_MARKER && e.title != vault.FAILED_MARKER && e.body != vault.FAILED_MARKER do append(delivered, strings.clone(e.id))
		fmt.sbprintf(&b, "\n\n### %s\nType: %s\n\n%s", e.title, type_name, e.body)
	}
	if len(omitted) > 0 {
		strings.write_string(&b, "\n\n")
		bridge_bootstrap_memory_overflow(&b, omitted[:], blob.agent_id)
	}
	return strings.to_string(b)
}

// Reserve the fallback suffix before appending entries, so even UTF-8 titles
// cannot overrun the line cap. Normalize newlines to keep a single physical line.
bridge_bootstrap_memory_overflow :: proc(b: ^strings.Builder, omitted: []contracts.Bootstrap_Memory_Entry, agent_id: string) {
	start := len(strings.to_string(b^))
	strings.write_string(b, "Omitted memories (use ham-ctl memory show <id>): ")
	shown := 0
	for e in omitted {
		title := strings.builder_make(context.temp_allocator)
		chars := 0
		for r in e.title {
			strings.write_rune(&title, ' ' if r == '\n' || r == '\r' || r == '\t' else r)
			chars += 1
			if chars == 80 do break
		}
		item := fmt.tprintf("%s (%s)", strings.to_string(title), e.id)
		strings.builder_destroy(&title)
		sep := ", " if shown > 0 else ""
		remaining := len(omitted) - shown - 1
		tail := ""
		if remaining > 0 do tail = fmt.tprintf("; +%d more: ham-ctl memory list --agent-ids %s", remaining, agent_id)
		if len(strings.to_string(b^)) - start + len(sep) + len(item) + len(tail) > BOOTSTRAP_MEMORY_OVERFLOW_BYTES do break
		strings.write_string(b, sep)
		strings.write_string(b, item)
		shown += 1
	}
	if shown < len(omitted) {
		if shown > 0 do strings.write_string(b, "; ")
		fmt.sbprintf(b, "+%d more: ham-ctl memory list --agent-ids %s", len(omitted) - shown, agent_id)
	}
}

// The existing Hub-scoped manifest is the authority. Recall supplies scores,
// never new entries. Habits and role/project/agent guidance are pinned in
// their existing order. Unindexed or unscored facts keep their recency order.
bridge_bootstrap_order_recall_memory :: proc(entries: []contracts.Bootstrap_Memory_Entry, recall: ^Prompt_Recall) {
	if !prompt_recall_current(recall) || len(recall.memory) == 0 do return
	score := make(map[string]f64, len(recall.memory), context.temp_allocator)
	for hit in recall.memory do score[hit.id] = hit.score
	start := len(entries)
	for e, i in entries {
		if !e.habit && !e.agent && !e.project && !e.template {
			start = i
			break
		}
	}
	Ranked :: struct {
		entry: contracts.Bootstrap_Memory_Entry,
		score: f64,
		original: int,
	}
	ranked := make([]Ranked, len(entries)-start, context.temp_allocator)
	matched := false
	for e, i in entries[start:] {
		relevance := score[e.id] if prompt_recall_plain(e.title) && prompt_recall_plain(e.body) else 0
		ranked[i] = {e, relevance, i}
		matched ||= relevance > 0
	}
	if !matched do return
	slice.sort_by(ranked, proc(a, b: Ranked) -> bool {
		if a.score != b.score do return a.score > b.score
		return a.original < b.original
	})
	for r, i in ranked do entries[start+i] = r.entry
}
