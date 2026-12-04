package agent

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import "odin_test:hub/domain"
import "odin_test:hub/repository/iface"

// Keep scope filtering on the Hub as before. The blob is deliberately unordered
// by policy priority and contains sealed text, not rendered plaintext.
bootstrap_memory_blob_hashes :: proc(service: ^Agent_Service, owner: domain.User_ID, agent: domain.Agent, project_id: domain.Project_ID, bridge_id: string, inst: ^domain.Agent_Instance = nil) -> (legacy_hash, entries_hash: string) {
	blob := contracts.Bootstrap_Memory_Blob{agent_id = agent.agent_id, agent_budget_bytes = agent.memory_budget_bytes}
	entries := make([dynamic]contracts.Bootstrap_Memory_Entry, context.temp_allocator)
	defer delete(entries)
	if service != nil && service.content != nil {
		if agent.template_id != "" {
			if t, ok, _ := iface.content_get_template(service.content, agent.template_id); ok && (t.is_system || t.owner_user_id == owner) {
				blob.template_budget_bytes = t.memory_budget_bytes
			}
		}
		if memories, err := iface.content_list_memories(service.content, owner); err.code == .None {
			for m in memories {
				if m.type != .Fact && m.type != .Habit do continue
				if inst != nil {
					if !bootstrap_memory_applies(m, service, owner, inst^) do continue
				} else if !bootstrap_memory_applies_agent(m, agent, owner, project_id, bridge_id) {
					continue
				}
				append(&entries, contracts.Bootstrap_Memory_Entry{
					id = m.memory_id, title = m.title, body = m.body, habit = m.type == .Habit,
					created_at = m.created_at, agent = len(m.agent_ids) > 0, project = len(m.project_ids) > 0,
					template = len(m.template_ids) > 0, bridge = len(m.bridge_ids) > 0,
				})
			}
		}
	}
	// Older Bridges still read hash as Markdown. Build both representations
	// from the same set, without repeating the repository scan.
	legacy := strings.builder_make(context.temp_allocator)
	defer strings.builder_destroy(&legacy)
	strings.write_string(&legacy, "# Applicable Memories")
	if len(entries) == 0 {
		strings.write_string(&legacy, "\n\nNo specific memories recorded for this agent.\n")
	}
	for entry in entries {
		fmt.sbprintf(&legacy, "\n\n### %s\nType: %s\n\n%s", entry.title, "habit" if entry.habit else "fact", entry.body)
	}
	legacy_hash = bootstrap_fragment_hash(strings.to_string(legacy))
	hub_fragment_cache_put(legacy_hash, strings.to_string(legacy))
	blob.entries = entries[:]
	encoded, err := json.marshal(blob, allocator = context.temp_allocator)
	if err != nil do return legacy_hash, ""
	entries_hash = bootstrap_fragment_hash(string(encoded))
	hub_fragment_cache_put(entries_hash, string(encoded))
	return
}

// Caller is inside the quoted legacy hash value. Keep that value for older
// Bridges and supply the structured blob separately for upgraded Bridges.
bootstrap_write_memory_entries_hash :: proc(b: ^strings.Builder, hash: string) {
	if hash == "" do return
	strings.write_string(b, "\",\"entries_hash\":\"")
	write_service_json_string(b, hash)
}
