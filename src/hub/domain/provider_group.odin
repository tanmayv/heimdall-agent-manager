package domain

import "core:strings"
import contracts "odin_test:contracts"

// A stored Provider Group (REQ-PG-1): provider_groups plus its entries in
// position order. Shapes and validation are shared (contracts/provider_group.odin);
// this is the Hub record with its owner and optimistic revision.
Provider_Group :: struct {
	provider_group_id: string,
	owner_user_id:     string,
	name:              string,
	description:       string,
	strategy:          contracts.Provider_Group_Strategy,
	revision:          i64,
	entries:           []contracts.Provider_Group_Entry,
	created_at:        string,
	updated_at:        string,
}

// Selection state of one entry of a group on one bridge (REQ-PG-4). rr_seq is
// the group's per-bridge sequence value at the entry's last use; the entry with
// the highest rr_seq is the round-robin cursor.
Provider_Group_Usage :: struct {
	bridge_id:        string,
	provider:         string,
	provider_profile: string,
	model:            string,
	transport:        string,
	last_used_at:     string,
	use_count:        i64,
	rr_seq:           i64,
}

provider_group_entry_clone :: proc(e: contracts.Provider_Group_Entry, allocator := context.allocator) -> contracts.Provider_Group_Entry {
	return contracts.Provider_Group_Entry {
		position = e.position,
		provider = strings.clone(e.provider, allocator),
		provider_profile = strings.clone(e.provider_profile, allocator),
		model = strings.clone(e.model, allocator),
		transport = strings.clone(e.transport, allocator),
	}
}

provider_group_entry_destroy :: proc(e: contracts.Provider_Group_Entry, allocator := context.allocator) {
	delete(e.provider, allocator); delete(e.provider_profile, allocator); delete(e.model, allocator); delete(e.transport, allocator)
}

provider_group_entries_clone :: proc(entries: []contracts.Provider_Group_Entry, allocator := context.allocator) -> []contracts.Provider_Group_Entry {
	if len(entries) == 0 do return nil
	out := make([]contracts.Provider_Group_Entry, len(entries), allocator)
	for e, i in entries do out[i] = provider_group_entry_clone(e, allocator)
	return out
}

provider_group_entries_destroy :: proc(entries: []contracts.Provider_Group_Entry, allocator := context.allocator) {
	for e in entries do provider_group_entry_destroy(e, allocator)
	delete(entries, allocator)
}

provider_group_clone :: proc(g: Provider_Group, allocator := context.allocator) -> Provider_Group {
	out := g
	out.provider_group_id = strings.clone(g.provider_group_id, allocator)
	out.owner_user_id = strings.clone(g.owner_user_id, allocator)
	out.name = strings.clone(g.name, allocator)
	out.description = strings.clone(g.description, allocator)
	out.entries = provider_group_entries_clone(g.entries, allocator)
	out.created_at = strings.clone(g.created_at, allocator)
	out.updated_at = strings.clone(g.updated_at, allocator)
	return out
}

provider_group_destroy :: proc(g: Provider_Group, allocator := context.allocator) {
	delete(g.provider_group_id, allocator); delete(g.owner_user_id, allocator); delete(g.name, allocator)
	delete(g.description, allocator); delete(g.created_at, allocator); delete(g.updated_at, allocator)
	provider_group_entries_destroy(g.entries, allocator)
}

provider_groups_destroy :: proc(groups: [dynamic]Provider_Group) {
	for g in groups do provider_group_destroy(g, groups.allocator)
	delete(groups)
}

provider_group_usage_destroy :: proc(u: Provider_Group_Usage, allocator := context.allocator) {
	delete(u.bridge_id, allocator); delete(u.provider, allocator); delete(u.provider_profile, allocator)
	delete(u.model, allocator); delete(u.transport, allocator); delete(u.last_used_at, allocator)
}

provider_group_usages_destroy :: proc(rows: [dynamic]Provider_Group_Usage) {
	for u in rows do provider_group_usage_destroy(u, rows.allocator)
	delete(rows)
}

// provider_group_usage_matches reports whether a usage row belongs to entry:
// the same (provider, profile, model, transport) choice.
provider_group_usage_matches :: proc(u: Provider_Group_Usage, e: contracts.Provider_Group_Entry) -> bool {
	return u.provider == e.provider && u.provider_profile == e.provider_profile && u.model == e.model && u.transport == e.transport
}
