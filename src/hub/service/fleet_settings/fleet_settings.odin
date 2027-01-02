package fleet_settings

import "core:encoding/json"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import placement "odin_test:hub/service/placement"
import provider "odin_test:hub/service/provider"
import providergroup "odin_test:hub/service/providergroup"
import contracts "odin_test:contracts"

Service :: struct {
	bridges: ^iface.Bridge_Repository,
	agents: ^iface.Agent_Repository,
	providers: ^iface.Provider_Repository,
	// groups resolves runtimes that name a Provider Group (REQ-PG-5); nil
	// refuses them (no Provider Group wiring).
	groups: ^providergroup.Service,
	// users holds the provider and model the owner last picked per machine; nil
	// skips them and an unconfigured agent gets the catalog default.
	users: ^iface.User_Repository,
}

// last_picked is the owner's last pick on the machine when it can launch there,
// with any Provider Group resolved. Strings are temp.
last_picked :: proc(s: ^Service, vs: ^placement.Service, owner: domain.User_ID, bridge_id, agent_id: string) -> (domain.Fleet_Runtime, bool) {
	last, found := iface.last_launch_runtime(s.users, string(owner), bridge_id)
	if !found do return {}, false
	r, err := group_runtime_resolve(s, owner, bridge_id, agent_id, {last.provider, last.provider_profile, last.model, last.provider_group_id, last.provider_group_strategy})
	if err.code != .None do return {}, false
	r.provider_profile = domain.profile_effective_id(r.provider, r.provider_profile)
	available, launch_err := placement.launchable(vs, agent_id, bridge_id, r.provider, r.model, r.provider_profile)
	delete(available.provider); delete(available.model)
	return r, launch_err.code == .None
}

// group_runtime_resolve fills a runtime that names a Provider Group with the
// group's representative entry on bridge_id (providergroup.representative),
// keeping the group. A plain runtime is returned unchanged. Strings are temp.
group_runtime_resolve :: proc(s: ^Service, owner: domain.User_ID, bridge_id, agent_id: string, r: domain.Fleet_Runtime) -> (domain.Fleet_Runtime, domain.Domain_Error) {
	if r.provider_group_id == "" do return r, {}
	if r.provider_group_strategy != "" && domain.provider_group_strategy_normalize(r.provider_group_strategy) == "" {
		return {}, providergroup.invalid_strategy_error()
	}
	if s.groups == nil do return {}, providergroup.unavailable_error()
	ref := domain.provider_group_ref_of(r.provider_group_id, r.provider_group_strategy, "", "", "")
	p, profile, model, err := providergroup.representative(s.groups, string(owner), agent_id, bridge_id, ref, context.temp_allocator)
	if err.code != .None do return {}, err
	out := r
	out.provider, out.provider_profile, out.model = p, profile, model
	out.provider_group_strategy = domain.provider_group_strategy_normalize(r.provider_group_strategy)
	return out, {}
}
// group_check validates a runtime's Provider Group for a saved row: a known
// strategy and a group of the owner, with an entry launchable on bridge_id when
// one is given (group_runtime_resolve). A plain runtime passes.
group_check :: proc(s: ^Service, owner: domain.User_ID, bridge_id, agent_id: string, r: domain.Fleet_Runtime) -> domain.Domain_Error {
	if r.provider_group_id == "" do return {}
	if bridge_id != "" {
		_, err := group_runtime_resolve(s, owner, bridge_id, agent_id, r)
		return err
	}
	if r.provider_group_strategy != "" && domain.provider_group_strategy_normalize(r.provider_group_strategy) == "" {
		return providergroup.invalid_strategy_error()
	}
	if s.groups == nil do return providergroup.unavailable_error()
	_, err := providergroup.resolve_spec(s.groups, string(owner), domain.provider_group_ref_of(r.provider_group_id, r.provider_group_strategy, "", "", ""), context.temp_allocator)
	return err
}
Resolved :: struct {
	runtime: domain.Fleet_Runtime,
	source: string, // agent_override | bridge_default | legacy | last_used | catalog_default
	revision: i64,
}

// Shared, local-only read. Every returned string is owned by the caller.
resolve :: proc(s: ^Service, owner: domain.User_ID, bridge_id, agent_id: string, legacy: domain.Fleet_Runtime, catalog_fallback := true) -> (Resolved, domain.Domain_Error) {
	snapshot, err := iface.fleet_settings_get(s.bridges, owner, bridge_id)
	if err.code != .None do return {}, err
	defer domain.fleet_settings_destroy(snapshot)
	r := legacy
	source := "legacy"
	if snapshot.revision > 0 {
		r, source = snapshot.default_runtime, "bridge_default"
		for o in snapshot.overrides do if o.agent_id == agent_id {r, source = o.runtime, "agent_override"; break}
	}
	// A Provider Group decides its own entry; its representative stands in
	// where a concrete runtime is needed (a new instance before its launch).
	if r.provider_group_id != "" {
		grouped, gerr := group_runtime_resolve(s, owner, bridge_id, agent_id, r)
		if gerr.code != .None do return {}, gerr
		return {domain.fleet_runtime_clone(grouped), source, snapshot.revision}, {}
	}
	// Placement selects policy before bridge/workspace eligibility. Keep catalog
	// availability out of its configuration fingerprint and structural diagnosis.
	// Legacy integrations without catalog wiring may still keep a live child;
	// the existing real-start validation remains mandatory before any spawn.
	if !catalog_fallback || (snapshot.revision == 0 && s.providers == nil) {
		r.provider_profile = domain.profile_effective_id(r.provider, r.provider_profile)
		return {domain.fleet_runtime_clone(r), source, snapshot.revision}, {}
	}
	if r.provider == "" || r.model == "" {
		// Partial explicit legacy choices constrain catalog fallback, never erase
		// them. Managed snapshots always contain full explicit selections.
		catalog, ce := iface.provider_catalog_list(s.providers)
		if ce.code != .None do return {}, ce
		defer domain.provider_catalog_destroy(catalog)
		ps := provider.Provider_Service{repo = s.providers}
		vs := placement.Service{agents = s.agents, providers = &ps, bridges = s.bridges} // bridges: remote_claude_only (C6.1)
		if r.provider == "" && r.model == "" {
			if last, usable := last_picked(s, &vs, owner, bridge_id, agent_id); usable do return {domain.fleet_runtime_clone(last), "last_used", snapshot.revision}, {}
		}
		for &entry in catalog {
			if entry.state != "active" || (r.provider != "" && r.provider != entry.provider) do continue
			if e := provider.apply_effective_models(s.providers, bridge_id, &entry, r.provider_profile); e.code != .None do continue
			for m in entry.models {
				if m.state != "active" || (r.model != "" && r.model != m.model_id) do continue
				available, e := placement.launchable(&vs, agent_id, bridge_id, entry.provider, m.model_id, r.provider_profile)
				delete(available.provider); delete(available.model)
				if e.code == .None {
					r = {entry.provider, domain.profile_effective_id(entry.provider, r.provider_profile), m.model_id, "", ""}
					return {domain.fleet_runtime_clone(r), "catalog_default", snapshot.revision}, {}
				}
			}
		}
		return {}, domain.domain_error(.Provider_Unavailable, "no available Fleet runtime matches the selection", `{"code":"fleet_selection_unavailable"}`)
	}
	r.provider_profile = domain.profile_effective_id(r.provider, r.provider_profile)
	return {domain.fleet_runtime_clone(r), source, snapshot.revision}, {}
}

legacy_runtime :: proc(f: domain.Task_Chain_Fleet, bridge_id: string) -> domain.Fleet_Runtime {
	if f.bridge_models_json != "" {
		entries: map[string]domain.Fleet_Bridge_Model
		if json.unmarshal_string(f.bridge_models_json, &entries, allocator = context.temp_allocator) == nil {
			if r, found := entries[bridge_id]; found do return {r.provider, domain.profile_effective_id(r.provider, r.provider_profile), r.model, "", ""}
		}
	}
	return {f.provider, domain.profile_effective_id(f.provider, f.provider_profile), f.model, f.provider_group_id, f.provider_group_strategy}
}

// Whether saving a fleet row changes the legacy runtime it gives any bridge.
// Pinning a bridge to what it already resolved to is not a change.
legacy_runtime_changed :: proc(before, after: domain.Task_Chain_Fleet) -> bool {
	base :: proc(f: domain.Task_Chain_Fleet) -> domain.Fleet_Runtime {
		return {f.provider, domain.profile_effective_id(f.provider, f.provider_profile), f.model, f.provider_group_id, f.provider_group_strategy}
	}
	if !domain.fleet_runtime_equal(base(before), base(after)) do return true
	if before.bridge_models_json == after.bridge_models_json do return false
	for text in ([]string{before.bridge_models_json, after.bridge_models_json}) {
		if text == "" do continue
		entries: map[string]domain.Fleet_Bridge_Model
		if json.unmarshal_string(text, &entries, allocator = context.temp_allocator) != nil do return true
		for bridge_id in entries do if !domain.fleet_runtime_equal(legacy_runtime(before, bridge_id), legacy_runtime(after, bridge_id)) do return true
	}
	return false
}

// F2 calls validate + save inside its Apply UOW together with application/target
// records. This layer performs no lifecycle actions and creates no network calls.
validate :: proc(s: ^Service, owner: domain.User_ID, bridge_id: string, draft: domain.Fleet_Settings_Draft) -> domain.Domain_Error {
	b, found, err := iface.bridge_get_bridge(s.bridges, bridge_id)
	defer domain.bridge_destroy(&b)
	if err.code != .None do return err
	if !found || b.owner_user_id != owner do return domain.domain_error(.Not_Found, "bridge not found")
	ps := provider.Provider_Service{repo = s.providers}
	vs := placement.Service{agents = s.agents, providers = &ps, bridges = s.bridges} // bridges: remote_claude_only (C6.1)
	if e := validate_group_runtime(s, owner, bridge_id, "", draft.default_runtime, &vs); e.code != .None do return e
	seen := make(map[string]bool, context.temp_allocator)
	for o in draft.overrides {
		if seen[o.agent_id] do return domain.domain_error(.Unprocessable_Entity, "duplicate Fleet agent override")
		seen[o.agent_id] = true
		a, exists, ae := iface.agent_get(s.agents, o.agent_id)
		if ae.code != .None do return ae
		if !exists || a.owner_user_id != owner do return domain.domain_error(.Not_Found, "agent not found")
		if a.state != .Active do return domain.domain_error(.Unprocessable_Entity, "Fleet override agent is archived")
		if e := validate_group_runtime(s, owner, bridge_id, o.agent_id, o.runtime, &vs); e.code != .None do return e
	}
	return {}
}

// validate_group_runtime: a group runtime needs a group of the owner with an
// entry launchable on the bridge (its representative); a plain one is checked
// as before (validate_runtime).
validate_group_runtime :: proc(s: ^Service, owner: domain.User_ID, bridge_id, agent_id: string, r: domain.Fleet_Runtime, vs: ^placement.Service) -> domain.Domain_Error {
	if r.provider_group_id == "" do return validate_runtime(vs, bridge_id, agent_id, r)
	_, err := group_runtime_resolve(s, owner, bridge_id, agent_id, r)
	if err.code == .None || err.code == .Internal_Error do return err
	return domain.domain_error(.Unprocessable_Entity, err.message, `{"code":"fleet_selection_unavailable"}` if err.code == .Provider_Unavailable && err.cause == "provider_group_no_valid_entry" else err.details_json)
}

// normalize_draft stores each group runtime with its representative entry
// (so instance runtimes and Fleet Apply always have a concrete selection) and
// a normalized strategy. Plain runtimes are unchanged. Strings are temp.
normalize_draft :: proc(s: ^Service, owner: domain.User_ID, bridge_id: string, draft: domain.Fleet_Settings_Draft) -> (domain.Fleet_Settings_Draft, domain.Domain_Error) {
	out := draft
	r, err := group_runtime_resolve(s, owner, bridge_id, "", draft.default_runtime)
	if err.code != .None do return {}, err
	out.default_runtime = r
	if len(draft.overrides) > 0 {
		overrides := make([]domain.Fleet_Agent_Override, len(draft.overrides), context.temp_allocator)
		for o, i in draft.overrides {
			overrides[i] = o
			overrides[i].runtime, err = group_runtime_resolve(s, owner, bridge_id, o.agent_id, o.runtime)
			if err.code != .None do return {}, err
		}
		out.overrides = overrides
	}
	return out, {}
}

validate_runtime :: proc(vs: ^placement.Service, bridge_id, agent_id: string, r: domain.Fleet_Runtime) -> domain.Domain_Error {
	resolved, err := placement.launchable(vs, agent_id, bridge_id, r.provider, r.model, r.provider_profile)
	defer {delete(resolved.provider); delete(resolved.model)}
	if err.code != .None {
		if err.code == .Internal_Error do return err
		return domain.domain_error(.Unprocessable_Entity, err.message, `{"code":"fleet_selection_unavailable"}`)
	}
	return {}
}

save :: proc(s: ^Service, owner: domain.User_ID, bridge_id: string, draft: domain.Fleet_Settings_Draft) -> (domain.Fleet_Settings, bool, domain.Domain_Error) {
	if e := validate(s, owner, bridge_id, draft); e.code != .None do return {}, false, e
	normalized, ne := normalize_draft(s, owner, bridge_id, draft)
	if ne.code != .None do return {}, false, ne
	return iface.fleet_settings_save(s.bridges, owner, bridge_id, normalized)
}

managed_error :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Conflict, "Runtime is managed by bridge Fleet settings; edit Home Fleet for this bridge", `{"code":"fleet_runtime_managed"}`)
}

// A bridge is managed from its first Fleet Apply on.
bridge_managed :: proc(s: ^Service, owner: domain.User_ID, bridge_id: string) -> (bool, domain.Domain_Error) {
	snapshot, err := iface.fleet_settings_get(s.bridges, owner, bridge_id)
	if err.code != .None do return false, err
	defer domain.fleet_settings_destroy(snapshot)
	return snapshot.revision > 0, {}
}

owner_has_managed_bridge :: proc(s: ^Service, owner: domain.User_ID) -> (bool, domain.Domain_Error) {
	bridges, err := iface.bridge_list_by_owner(s.bridges, owner)
	if err.code != .None do return false, err
	defer {for &b in bridges do domain.bridge_destroy(&b); delete(bridges)}
	for b in bridges {
		managed, e := bridge_managed(s, owner, b.bridge_id)
		if e.code != .None do return false, e
		if managed do return true, {}
	}
	return false, {}
}

// Legacy field writes may still configure staffing/placement. Changes to runtime
// values which could apply on a managed bridge must be redirected explicitly.
guard_legacy_write :: proc(s: ^Service, owner: domain.User_ID, before, after: domain.Task_Chain_Fleet) -> domain.Domain_Error {
	bridges, err := iface.bridge_list_by_owner(s.bridges, owner)
	if err.code != .None do return err
	defer {for &b in bridges do domain.bridge_destroy(&b); delete(bridges)}
	for b in bridges {
		managed, e := bridge_managed(s, owner, b.bridge_id)
		if e.code != .None do return e
		if !managed do continue
		if before.provider != after.provider || before.model != after.model || domain.profile_effective_id(before.provider, before.provider_profile) != domain.profile_effective_id(after.provider, after.provider_profile) do return managed_error()
		if !domain.fleet_runtime_equal(legacy_runtime(before, b.bridge_id), legacy_runtime(after, b.bridge_id)) do return managed_error()
	}
	return {}
}
