package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"

@(test)
bt_memory_orders_type_scope_recency_and_ties :: proc(t: ^testing.T) {
	E :: contracts.Bootstrap_Memory_Entry
	entries := [?]E{
		{id="z", title="agent-second", agent=true, created_at="2026-12-02"},
		{id="b", title="bridge", bridge=true, created_at="2026-12-04"},
		{id="g", title="global", created_at="2026-12-05"},
		{id="h", title="old-global-habit", habit=true, created_at="2026-10-01"},
		{id="p", title="project", project=true, created_at="2026-12-01"},
		{id="t", title="template", template=true, bridge=true, created_at="2026-12-06"},
		{id="a", title="agent-first", agent=true, project=true, created_at="2026-12-02"},
		{id="n", title="agent-newest", agent=true, created_at="2026-12-03"},
	}
	out := bridge_bootstrap_render_memory({entries=entries[:]})
	defer delete(out)
	previous := -1
	for title in ([]string{"old-global-habit", "agent-newest", "agent-first", "agent-second", "project", "template", "bridge", "global"}) {
		at := strings.index(out, fmt.tprintf("\n\n### %s\n", title))
		testing.expect(t, at > previous, title)
		previous = at
	}
	testing.expect(t, !strings.contains(out, "Omitted memories"))
}

@(test)
bt_memory_budget_counts_utf8_and_only_keeps_whole_entries :: proc(t: ^testing.T) {
	E :: contracts.Bootstrap_Memory_Entry
	want :: BOOTSTRAP_MEMORY_HEADER + "\n\n### Fits\nType: fact\n\né🎵"
	entries := [?]E{
		{id="mem_big", title="Big", habit=true, body="A body that cannot fit in this budget"},
		{id="mem_fit", title="Fits", body="é🎵"},
	}
	out := bridge_bootstrap_render_memory({agent_id="agt_1", agent_budget_bytes=len(want), entries=entries[:]})
	defer delete(out)
	testing.expect_value(t, out, want + "\n\nOmitted memories (use ham-ctl memory show <id>): Big (mem_big)")
	under := bridge_bootstrap_render_memory({agent_id="agt_1", agent_budget_bytes=len(want)-1, entries=entries[:]})
	defer delete(under)
	testing.expect_value(t, under, BOOTSTRAP_MEMORY_HEADER + "\n\nOmitted memories (use ham-ctl memory show <id>): Big (mem_big), Fits (mem_fit)")
	empty := bridge_bootstrap_render_memory({})
	defer delete(empty)
	testing.expect_value(t, empty, BOOTSTRAP_MEMORY_EMPTY)
}

@(test)
bt_memory_budget_uses_agent_then_template_then_default :: proc(t: ^testing.T) {
	E :: contracts.Bootstrap_Memory_Entry
	entries := [?]E{{id="mem_fit", title="Fits", body="content"}}
	minimum := len(BOOTSTRAP_MEMORY_HEADER)
	included_default := bridge_bootstrap_render_memory({entries=entries[:]})
	defer delete(included_default)
	omitted_template := bridge_bootstrap_render_memory({entries=entries[:], template_budget_bytes=minimum})
	defer delete(omitted_template)
	included_override := bridge_bootstrap_render_memory({entries=entries[:], agent_budget_bytes=1_000, template_budget_bytes=minimum})
	defer delete(included_override)
	testing.expect(t, strings.contains(omitted_template, "Fits (mem_fit)"))
	testing.expect_value(t, included_override, included_default)
	testing.expect(t, strings.contains(included_default, "### Fits\nType: fact\n\ncontent"))
	testing.expect_value(t, bridge_bootstrap_memory_budget(0, 0), 12_000)
}

@(test)
bt_memory_overflow_line_caps_utf8_and_gives_total_remaining :: proc(t: ^testing.T) {
	E :: contracts.Bootstrap_Memory_Entry
	entries: [40]E
	title := strings.repeat("é", 81, context.temp_allocator)
	for &e, i in entries {
		e = {id=fmt.tprintf("mem_%02d", i), title=title, body="omitted"}
	}
	out := bridge_bootstrap_render_memory({agent_id="agt_test", agent_budget_bytes=len(BOOTSTRAP_MEMORY_HEADER), entries=entries[:]})
	defer delete(out)
	line := out[len(BOOTSTRAP_MEMORY_HEADER)+2:]
	testing.expect(t, len(line) <= 2_000)
	testing.expect(t, !strings.contains(line, title))
	limit := strings.repeat("é", 80, context.temp_allocator)
	testing.expect(t, strings.contains(line, fmt.tprintf("%s (mem_00)", limit)))
	shown := strings.count(line, "(mem_")
	testing.expect(t, shown > 0 && shown < len(entries))
	testing.expect(t, strings.has_suffix(line, fmt.tprintf("+%d more: ham-ctl memory list --agent-ids agt_test", len(entries)-shown)))
}

@(test)
bt_memory_structured_blob_decrypts_before_budgeting :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex)
	defer sync.mutex_unlock(&keystore_test_mutex)
	prev, had := os.lookup_env("HEIMDALL_VAULT_KEYRING", context.allocator)
	defer {
		if had { _ = os.set_env("HEIMDALL_VAULT_KEYRING", prev) } else { os.unset_env("HEIMDALL_VAULT_KEYRING") }
		delete(prev)
	}
	_ = os.set_env("HEIMDALL_VAULT_KEYRING", test_keyring_env_value(TEST_VAULT_KEY_HEX))
	title, _ := test_encrypt_hex("Private title", TEST_VAULT_KEY_HEX, context.temp_allocator)
	body, _ := test_encrypt_hex("Private body", TEST_VAULT_KEY_HEX, context.temp_allocator)
	want :: BOOTSTRAP_MEMORY_HEADER + "\n\n### Private title\nType: habit\n\nPrivate body"
	wire, err := json.marshal(contracts.Bootstrap_Memory_Blob{
		agent_id="agt_1", agent_budget_bytes=len(want),
		entries={{id="mem_private", title=title, body=body, habit=true}},
	}, allocator=context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	out, ok := bridge_bootstrap_memory_content(`{"hash":"legacy","entries_hash":"structured"}`, strings.clone(string(wire)))
	defer delete(out)
	testing.expect(t, ok)
	testing.expect_value(t, out, want)
}
