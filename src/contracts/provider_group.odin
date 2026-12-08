package contracts

import "core:strings"

// Provider Groups (REQ-PG-1, REQ-PG-2): a named, ordered set of
// (provider, provider_profile, model[, transport]) entries plus the strategy
// that picks among the valid ones. A plain (provider, profile, model) choice is
// the inline 1-entry group (provider_group_spec_inline), so the backend has one
// resolution path. Storage, selection and health live in the Hub
// (service/providergroup); this file holds only the shared shapes and the pure
// validation every layer (Hub API, MCP, CLI, storage) applies alike.

PROVIDER_GROUP_MAX_ENTRIES :: 32
PROVIDER_GROUP_ID_PREFIX :: "pg_"

// How a group picks its next entry among the currently valid ones.
//   Round_Robin: a per (group, bridge) cursor advances in position order.
//   LRU:         the least recently used entry first.
//   MRU:         the most recently used entry first (sticky).
//   Ordered:     strict position order; later entries are fallbacks only.
Provider_Group_Strategy :: enum u8 { Round_Robin, LRU, MRU, Ordered }

PROVIDER_GROUP_STRATEGY_NAMES := [Provider_Group_Strategy]string{
	.Round_Robin = "round_robin",
	.LRU         = "lru",
	.MRU         = "mru",
	.Ordered     = "ordered",
}

// provider_group_strategy_name is the wire/storage name of a strategy.
provider_group_strategy_name :: proc(s: Provider_Group_Strategy) -> string {
	return PROVIDER_GROUP_STRATEGY_NAMES[s]
}

// provider_group_strategy_parse maps a wire name (exact, lowercase) back to its
// strategy; ok is false for "" or an unknown name, so callers choose their own
// default (storage defaults to round_robin) instead of guessing here.
provider_group_strategy_parse :: proc(name: string) -> (Provider_Group_Strategy, bool) {
	if name == "" do return .Round_Robin, false
	for n, s in PROVIDER_GROUP_STRATEGY_NAMES do if n == name do return s, true
	return .Round_Robin, false
}

// One entry of a group. transport is "" (the catalog/bridge default applies),
// "pty" or "acp" (an explicit pin). model "" means the provider's default model.
Provider_Group_Entry :: struct {
	position:         int    `json:"position"`,
	provider:         string `json:"provider"`,
	provider_profile: string `json:"provider_profile"`,
	model:            string `json:"model"`,
	transport:        string `json:"transport"`,
}

// What a caller (agent, fleet setting, task lease, action, bot) refers to:
// either a named group (provider_group_id set; strategy optionally overrides
// the group's own) or, when provider_group_id is "", an inline single choice.
Provider_Group_Ref :: struct {
	provider_group_id: string,
	strategy:          Maybe(Provider_Group_Strategy), // nil: use the group's strategy
	provider:          string,
	provider_profile:  string,
	model:             string,
}

// A resolved group: what selection runs over. id is "" for an inline group.
Provider_Group_Spec :: struct {
	id:       string,
	strategy: Provider_Group_Strategy,
	entries:  []Provider_Group_Entry,
}

// The listing / API shape of a stored group. strategy is the wire name.
Provider_Group_Summary :: struct {
	provider_group_id: string                 `json:"provider_group_id"`,
	name:              string                 `json:"name"`,
	description:       string                 `json:"description"`,
	strategy:          string                 `json:"strategy"`,
	revision:          i64                    `json:"revision"`,
	entries:           []Provider_Group_Entry `json:"entries"`,
	created_at:        string                 `json:"created_at"`,
	updated_at:        string                 `json:"updated_at"`,
}

// Why a group or entry list is invalid. The first problem found is reported,
// with the index of the offending entry where one applies.
Provider_Group_Invalid :: enum u8 {
	None,
	No_Entries,
	Too_Many_Entries,
	Missing_Provider,
	Invalid_Transport,
	Negative_Position,
	Duplicate_Position,
	Duplicate_Entry,
	Invalid_Id,
}

PROVIDER_GROUP_INVALID_NAMES := [Provider_Group_Invalid]string{
	.None               = "",
	.No_Entries         = "provider_group_no_entries",
	.Too_Many_Entries   = "provider_group_too_many_entries",
	.Missing_Provider   = "provider_group_entry_missing_provider",
	.Invalid_Transport  = "provider_group_entry_invalid_transport",
	.Negative_Position  = "provider_group_entry_negative_position",
	.Duplicate_Position = "provider_group_entry_duplicate_position",
	.Duplicate_Entry    = "provider_group_entry_duplicate",
	.Invalid_Id         = "provider_group_invalid_id",
}

// provider_group_invalid_name is the stable cause string for a validation
// failure (for Wire_Error.cause); "" for None.
provider_group_invalid_name :: proc(v: Provider_Group_Invalid) -> string {
	return PROVIDER_GROUP_INVALID_NAMES[v]
}

// provider_group_transport_valid accepts "" (the entry follows the normal
// precedence) and any known runtime transport (runtime_transport_valid).
provider_group_transport_valid :: proc(transport: string) -> bool {
	return transport == "" || runtime_transport_valid(transport)
}

// provider_group_id_valid checks the pg_<id> shape: the prefix and a non-empty
// [A-Za-z0-9_-] suffix (ids are generated, never user text).
provider_group_id_valid :: proc(id: string) -> bool {
	if !strings.has_prefix(id, PROVIDER_GROUP_ID_PREFIX) || len(id) == len(PROVIDER_GROUP_ID_PREFIX) || len(id) > 128 do return false
	for c in id[len(PROVIDER_GROUP_ID_PREFIX):] {
		switch c {
		case 'a'..='z', 'A'..='Z', '0'..='9', '_', '-':
		case: return false
		}
	}
	return true
}

// provider_group_entry_same reports whether two entries name the same choice:
// the storage uniqueness key (provider, provider_profile, model, transport).
provider_group_entry_same :: proc(a, b: Provider_Group_Entry) -> bool {
	return a.provider == b.provider && a.provider_profile == b.provider_profile && a.model == b.model && a.transport == b.transport
}

// provider_group_entries_validate checks an entry list: 1..32 entries, each
// with a provider and a valid transport, unique non-negative positions and no
// two entries naming the same choice. index is the offending entry (-1 when
// the problem is the list as a whole).
provider_group_entries_validate :: proc(entries: []Provider_Group_Entry) -> (problem: Provider_Group_Invalid, index: int) {
	if len(entries) == 0 do return .No_Entries, -1
	if len(entries) > PROVIDER_GROUP_MAX_ENTRIES do return .Too_Many_Entries, -1
	for e, i in entries {
		if strings.trim_space(e.provider) == "" do return .Missing_Provider, i
		if !provider_group_transport_valid(e.transport) do return .Invalid_Transport, i
		if e.position < 0 do return .Negative_Position, i
		// At most 32 entries: the quadratic scan is cheaper than a map.
		for j in 0 ..< i {
			if entries[j].position == e.position do return .Duplicate_Position, i
			if provider_group_entry_same(entries[j], e) do return .Duplicate_Entry, i
		}
	}
	return .None, -1
}

// provider_group_spec_validate checks a resolved spec: a named spec's id must
// be a pg_<id>, an inline spec has id "", and its entries must validate.
provider_group_spec_validate :: proc(spec: Provider_Group_Spec) -> (problem: Provider_Group_Invalid, index: int) {
	if spec.id != "" && !provider_group_id_valid(spec.id) do return .Invalid_Id, -1
	return provider_group_entries_validate(spec.entries)
}

// provider_group_ref_is_named reports whether ref names a stored group (else it
// is an inline single choice).
provider_group_ref_is_named :: proc(ref: Provider_Group_Ref) -> bool {
	return ref.provider_group_id != ""
}

// provider_group_spec_inline normalizes an inline ref (REQ-PG-2) into its
// 1-entry spec: id "", strategy Ordered, the ref's choice at position 0 with
// the default transport. The entries slice is allocated with `allocator`;
// strings are borrowed from ref. A named ref yields ok=false: the Hub loads it.
provider_group_spec_inline :: proc(ref: Provider_Group_Ref, allocator := context.allocator) -> (spec: Provider_Group_Spec, ok: bool) {
	if provider_group_ref_is_named(ref) do return {}, false
	entries := make([]Provider_Group_Entry, 1, allocator)
	entries[0] = Provider_Group_Entry{position = 0, provider = ref.provider, provider_profile = ref.provider_profile, model = ref.model}
	return Provider_Group_Spec{strategy = .Ordered, entries = entries}, true
}

// provider_group_ref_strategy is the strategy selection uses: the ref's
// override when set, else the group's own.
provider_group_ref_strategy :: proc(ref: Provider_Group_Ref, group_strategy: Provider_Group_Strategy) -> Provider_Group_Strategy {
	if s, ok := ref.strategy.?; ok do return s
	return group_strategy
}
