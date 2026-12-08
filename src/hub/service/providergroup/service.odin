package providergroup

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import placement "odin_test:hub/service/placement"
import provider "odin_test:hub/service/provider"

// Provider Groups (REQ-PG-1..4, REQ-ACP-DEF-4): owner-scoped CRUD, resolution
// of a caller's Provider_Group_Ref into a spec (a named group, or the inline
// 1-entry group a plain provider/model choice normalizes to), and selection of
// the entry to launch on one bridge.
//
// Selection reuses the existing gates instead of re-deriving them:
// placement.launchable (agent support on the bridge, provider enabled and
// present, profile, active model), provider.resolve_runtime_transport_ex (the
// one transport precedence and ACP readiness verdict, which also asks the
// bridge to re-detect a non-ready adapter), placement.Selector for strategies,
// and Provider_Group_Health for cooldowns.
Service :: struct {
	repo:      ^iface.Provider_Group_Repository,
	placement: ^placement.Service, // its providers service needs repo and bridges
	clock:     ^platform.Clock,
	ids:       ^platform.ID_Generator,
	health:    Provider_Group_Health,
	// now is the clock cooldowns are judged against; nil uses time.now.
	now:       proc() -> time.Time,
}

PROVIDER_GROUP_NAME_MAX :: 100
PROVIDER_GROUP_DESCRIPTION_MAX :: 1000

new_service :: proc(repo: ^iface.Provider_Group_Repository, placement_service: ^placement.Service, clock: ^platform.Clock, ids: ^platform.ID_Generator, allocator := context.allocator) -> Service {
	s := Service{repo = repo, placement = placement_service, clock = clock, ids = ids}
	health_init(&s.health, allocator)
	return s
}

service_destroy :: proc(s: ^Service) {health_destroy(&s.health)}

service_now :: proc(s: ^Service) -> time.Time {
	if s != nil && s.now != nil do return s.now()
	return time.now()
}

// What a create or update asks for. strategy nil means round_robin (the
// storage default, Open Decision #1).
Group_Input :: struct {
	name:        string,
	description: string,
	strategy:    Maybe(contracts.Provider_Group_Strategy),
	entries:     []contracts.Provider_Group_Entry,
}

// invalid_error maps a contracts validation failure to an Unprocessable_Entity
// whose cause is the stable code and whose details name the entry index.
invalid_error :: proc(problem: contracts.Provider_Group_Invalid, index: int) -> domain.Domain_Error {
	code := contracts.provider_group_invalid_name(problem)
	e := domain.domain_error(.Unprocessable_Entity, code, fmt.tprintf(`{{"code":"%s","index":%d}}`, code, index))
	e.cause = code
	return e
}

@(private)
detail_error :: proc(code: domain.Error_Code, cause, message: string) -> domain.Domain_Error {
	e := domain.domain_error(code, message, fmt.tprintf(`{{"code":"%s"}}`, cause))
	e.cause = cause
	return e
}

// invalid_strategy_error refuses a strategy override that names no strategy.
invalid_strategy_error :: proc() -> domain.Domain_Error {
	return detail_error(.Unprocessable_Entity, "provider_group_invalid_strategy", "unknown provider group strategy")
}

// unavailable_error refuses a Provider Group reference where no Provider
// Group service is wired.
unavailable_error :: proc() -> domain.Domain_Error {
	return detail_error(.Provider_Unavailable, "provider_group_unavailable", "provider groups are not available on this Hub")
}

// normalize_entries trims every field, stores the default profile under its
// effective id (the provider id, as fleet settings do) so "" and "claude"
// cannot be two entries, validates the list (contracts) and that each
// provider is in the catalog and supports a pinned transport, and returns the
// entries sorted by position (temp-allocated, strings borrowed or temp).
normalize_entries :: proc(s: ^Service, entries: []contracts.Provider_Group_Entry) -> ([]contracts.Provider_Group_Entry, domain.Domain_Error) {
	out := make([]contracts.Provider_Group_Entry, len(entries), context.temp_allocator)
	for e, i in entries {
		p := strings.trim_space(e.provider)
		out[i] = contracts.Provider_Group_Entry {
			position = e.position,
			provider = p,
			provider_profile = domain.profile_effective_id(p, strings.trim_space(e.provider_profile)) if p != "" else "",
			model = strings.trim_space(e.model),
			transport = strings.trim_space(e.transport),
		}
	}
	if problem, index := contracts.provider_group_entries_validate(out); problem != .None do return nil, invalid_error(problem, index)
	if s != nil && s.placement != nil && s.placement.providers != nil && s.placement.providers.repo != nil {
		for e, i in out {
			entry, found, err := iface.provider_catalog_get(s.placement.providers.repo, e.provider)
			if err.code != .None do return nil, err
			defer domain.provider_catalog_entry_destroy(entry)
			if !found || entry.state != "active" {
				x := detail_error(.Unprocessable_Entity, "provider_group_entry_unknown_provider", "provider is unknown or deprecated")
				x.details_json = fmt.tprintf(`{{"code":"provider_group_entry_unknown_provider","index":%d}}`, i)
				return nil, x
			}
			if e.transport != "" {
				if terr := provider.runtime_transport_validate(entry, e.transport); terr.code != .None {
					x := invalid_error(.Invalid_Transport, i)
					x.message = terr.message
					return nil, x
				}
			}
		}
	}
	slice.sort_by(out, proc(a, b: contracts.Provider_Group_Entry) -> bool {return a.position < b.position})
	return out, {}
}

@(private)
normalize_input :: proc(s: ^Service, input: Group_Input) -> (name, description: string, strategy: contracts.Provider_Group_Strategy, entries: []contracts.Provider_Group_Entry, err: domain.Domain_Error) {
	name = strings.trim_space(input.name)
	if name == "" do return "", "", {}, nil, detail_error(.Unprocessable_Entity, "provider_group_name_required", "provider group name is required")
	if len(name) > PROVIDER_GROUP_NAME_MAX do return "", "", {}, nil, detail_error(.Unprocessable_Entity, "provider_group_name_too_long", "provider group name is too long")
	description = strings.trim_space(input.description)
	if len(description) > PROVIDER_GROUP_DESCRIPTION_MAX do return "", "", {}, nil, detail_error(.Unprocessable_Entity, "provider_group_description_too_long", "provider group description is too long")
	strategy = input.strategy.? or_else .Round_Robin
	entries, err = normalize_entries(s, input.entries)
	return
}

create :: proc(s: ^Service, owner: string, input: Group_Input) -> (domain.Provider_Group, domain.Domain_Error) {
	if owner == "" do return {}, domain.domain_error(.Validation_Failed, "owner is required")
	name, description, strategy, entries, err := normalize_input(s, input)
	if err.code != .None do return {}, err
	id := platform.generate_id(s.ids, contracts.PROVIDER_GROUP_ID_PREFIX)
	if !contracts.provider_group_id_valid(id) do return {}, domain.domain_error(.Internal_Error, "could not generate a provider group id")
	now := platform.clock_now(s.clock)
	group := domain.Provider_Group {
		provider_group_id = id, owner_user_id = owner, name = name, description = description,
		strategy = strategy, revision = 1, entries = entries, created_at = now, updated_at = now,
	}
	if cerr := iface.provider_group_create(s.repo, group); cerr.code != .None do return {}, cerr
	return domain.provider_group_clone(group), {}
}

get :: proc(s: ^Service, owner, provider_group_id: string) -> (domain.Provider_Group, domain.Domain_Error) {
	if !contracts.provider_group_id_valid(provider_group_id) do return {}, domain.domain_error(.Not_Found, "provider group not found")
	group, found, err := iface.provider_group_get(s.repo, owner, provider_group_id)
	if err.code != .None do return {}, err
	if !found do return {}, domain.domain_error(.Not_Found, "provider group not found")
	return group, {}
}

list :: proc(s: ^Service, owner: string) -> ([dynamic]domain.Provider_Group, domain.Domain_Error) {
	return iface.provider_group_list(s.repo, owner)
}

// update replaces the group's name, description, strategy and entries when
// expected_revision is current (optimistic concurrency), and returns the
// stored result.
update :: proc(s: ^Service, owner, provider_group_id: string, expected_revision: i64, input: Group_Input) -> (domain.Provider_Group, domain.Domain_Error) {
	if !contracts.provider_group_id_valid(provider_group_id) do return {}, domain.domain_error(.Not_Found, "provider group not found")
	if expected_revision < 1 do return {}, detail_error(.Validation_Failed, "provider_group_revision_required", "expected revision is required")
	name, description, strategy, entries, err := normalize_input(s, input)
	if err.code != .None do return {}, err
	group := domain.Provider_Group {
		provider_group_id = provider_group_id, owner_user_id = owner, name = name, description = description,
		strategy = strategy, entries = entries, updated_at = platform.clock_now(s.clock),
	}
	if _, uerr := iface.provider_group_update(s.repo, group, expected_revision); uerr.code != .None do return {}, uerr
	return get(s, owner, provider_group_id)
}

// delete_group removes a group; expected_revision 0 deletes whatever is current.
delete_group :: proc(s: ^Service, owner, provider_group_id: string, expected_revision: i64 = 0) -> domain.Domain_Error {
	if !contracts.provider_group_id_valid(provider_group_id) do return domain.domain_error(.Not_Found, "provider group not found")
	deleted, err := iface.provider_group_delete(s.repo, owner, provider_group_id, expected_revision)
	if err.code != .None do return err
	if !deleted do return domain.domain_error(.Not_Found, "provider group not found")
	return {}
}

// resolve_spec turns a caller's reference into the spec selection runs over
// (REQ-PG-2): a named group is loaded for its owner, with the reference's
// strategy override applied; a plain provider/model is the inline 1-entry
// group (id "", ordered). Entries and their strings belong to allocator.
resolve_spec :: proc(s: ^Service, owner: string, ref: contracts.Provider_Group_Ref, allocator := context.allocator) -> (contracts.Provider_Group_Spec, domain.Domain_Error) {
	if !contracts.provider_group_ref_is_named(ref) {
		if strings.trim_space(ref.provider) == "" do return {}, detail_error(.Unprocessable_Entity, "provider_required", "provider or provider group is required")
		inline, _ := contracts.provider_group_spec_inline(ref, context.temp_allocator)
		inline.entries = domain.provider_group_entries_clone(inline.entries, allocator)
		return inline, {}
	}
	group, err := get(s, owner, ref.provider_group_id)
	if err.code != .None do return {}, err
	defer domain.provider_group_destroy(group)
	return contracts.Provider_Group_Spec {
		id = strings.clone(group.provider_group_id, allocator),
		strategy = contracts.provider_group_ref_strategy(ref, group.strategy),
		entries = domain.provider_group_entries_clone(group.entries, allocator),
	}, {}
}

spec_destroy :: proc(spec: contracts.Provider_Group_Spec, allocator := context.allocator) {
	delete(spec.id, allocator)
	domain.provider_group_entries_destroy(spec.entries, allocator)
}

// What to select for. exclude lists entries already tried in this launch or
// failover cycle (matched as the same choice); instance_override is the
// instance's own transport override, which outranks an entry's pin. preferred
// is a person's explicit pick (REQ-AGYQ-9), matched by position and
// provider/profile/model against the resolved spec.
Select_Request :: struct {
	owner, agent_id, bridge_id: string,
	ref:                        contracts.Provider_Group_Ref,
	exclude:                    []contracts.Provider_Group_Entry,
	instance_override:          string,
	preferred:                  Maybe(contracts.Provider_Group_Entry),
}

// Why an entry was not chosen, for the audit trail and error details.
Skip_Reason :: enum u8 {
	Excluded,          // tried already in this cycle
	Cooling_Down,      // Provider_Group_Health holds it
	Not_Launchable,    // placement.launchable refused it on this bridge
	No_Model,          // model "" and the provider has no active model here
	Transport_Unavailable, // an explicit transport cannot run here (incl. ACP not ready)
	ACP_Not_Ready,     // ACP by catalog default not ready: PTY fallback candidate only
}

SKIP_REASON_NAMES := [Skip_Reason]string {
	.Excluded              = "excluded",
	.Cooling_Down          = "cooling_down",
	.Not_Launchable        = "not_launchable",
	.No_Model              = "no_model",
	.Transport_Unavailable = "transport_unavailable",
	.ACP_Not_Ready         = "acp_not_ready",
}

Entry_Skip :: struct {
	position: int,
	reason:   Skip_Reason,
	cause:    string, // the refusing gate's cause or reason code (temp), may be ""
}

// The chosen entry. entry is the group's entry as stored (model may be "");
// model is what to launch (the provider's first active model when the entry
// names none, else the catalog model id an alias resolves to). transport is the
// effective transport; acp_fallback marks a Pass 2 PTY fallback.
Selection :: struct {
	provider_group_id:   string, // "" for an inline 1-entry group
	strategy:            contracts.Provider_Group_Strategy,
	entry:               contracts.Provider_Group_Entry,
	model:               string,
	transport:           string,
	transport_source:    provider.Runtime_Transport_Source,
	acp_fallback:        bool,
	acp_fallback_reason: contracts.ACP_Availability_Reason,
	skipped:             []Entry_Skip,
}

selection_destroy :: proc(sel: Selection, allocator := context.allocator) {
	delete(sel.provider_group_id, allocator)
	domain.provider_group_entry_destroy(sel.entry, allocator)
	delete(sel.model, allocator)
	delete(sel.skipped, allocator)
}

@(private)
Pass_Candidate :: struct {
	index:      int, // into spec.entries
	model:      string,
	resolution: provider.Runtime_Transport_Resolution,
}

// select_for_bridge picks the entry of ref's group to launch on req.bridge_id
// (REQ-PG-3, REQ-PG-4, REQ-ACP-DEF-4). The bridge itself must be eligible
// (owned, online, connected); then every entry is judged on that bridge:
//   - skipped when excluded, cooling down, or not launchable there;
//   - its transport resolved with the usual precedence (instance override >
//     entry pin > profile setting > catalog default) and ACP readiness;
//   - Pass 1 keeps entries whose transport can run now (PTY, or ACP ready);
//     an entry whose catalog-default ACP is not ready is left to Pass 2, and
//     the bridge is asked to re-detect its adapter (resolver side effect);
//   - Pass 2, only when Pass 1 is empty, keeps those default-ACP entries on
//     PTY (never an entry pinned or set to ACP explicitly).
// A preferred entry (a person's pick, REQ-AGYQ-9) must be in the spec (same
// position, provider, profile and model) or the request is refused
// (Conflict, cause provider_group_entry_mismatch: the group changed under the
// caller). It is judged like any entry except that no cooldown skips it; when
// kept it is chosen over the strategy and its own Entry-scope cooldown is
// cleared. Profile- and Provider-scope cooldowns are shared with other entries
// and stay. A preferred entry that cannot launch here falls back to the
// strategy over the rest.
// The group's strategy then picks among the kept entries. With none left the
// result is Provider_Unavailable (cause provider_group_no_valid_entry) whose
// details list every entry's skip reason and, when an entry is cooling down,
// retry_after_ms: the earliest cooldown end (the HTTP Retry-After). The
// Selection belongs to allocator.
// Selection does not record usage: the launch that uses it calls record_use.
select_for_bridge :: proc(s: ^Service, req: Select_Request, allocator := context.allocator) -> (Selection, domain.Domain_Error) {
	if s == nil || s.placement == nil || s.placement.providers == nil do return {}, domain.domain_error(.Internal_Error, "provider group service is not configured")
	if err := bridge_check(s, req.owner, req.bridge_id); err.code != .None do return {}, err
	spec, serr := resolve_spec(s, req.owner, req.ref, context.temp_allocator)
	if serr.code != .None do return {}, serr
	preferred_index := -1
	if pick, picked := req.preferred.?; picked {
		preferred_index = preferred_entry_index(spec, pick)
		if preferred_index < 0 do return {}, preferred_mismatch_error(pick)
	}
	now := service_now(s)
	skipped := make([dynamic]Entry_Skip, context.temp_allocator)
	pass1 := make([dynamic]Pass_Candidate, context.temp_allocator)
	pass2 := make([dynamic]Pass_Candidate, context.temp_allocator)
	earliest_ms: i64 = 0 // the soonest a cooling entry is retried
	for e, i in spec.entries {
		excluded := false
		for x in req.exclude do if entry_same_choice(x, e) do excluded = true
		if excluded {append(&skipped, Entry_Skip{e.position, .Excluded, ""}); continue}
		model := e.model
		if model == "" {
			first, found, merr := first_active_model(s, req.bridge_id, e.provider, e.provider_profile)
			if merr.code != .None || !found {append(&skipped, Entry_Skip{e.position, .No_Model, merr.cause}); continue}
			model = first
		}
		resolved, lerr := placement.launchable(s.placement, req.agent_id, req.bridge_id, e.provider, model, e.provider_profile)
		if lerr.code != .None {append(&skipped, Entry_Skip{e.position, .Not_Launchable, skip_cause(lerr)}); continue}
		model = strings.clone(resolved.model, context.temp_allocator)
		delete(resolved.provider); delete(resolved.model)
		// Cooldowns are keyed by the model actually launched (Selection.model).
		// A person's pick is tried past its cooldown (REQ-AGYQ-9).
		if cooldown, cooling := health_cooling(&s.health, req.bridge_id, e.provider, e.provider_profile, model, now); cooling && i != preferred_index {
			append(&skipped, Entry_Skip{e.position, .Cooling_Down, cooldown.reason_code})
			ms := i64(time.duration_milliseconds(time.diff(now, cooldown.until)))
			if ms > 0 && (earliest_ms == 0 || ms < earliest_ms) do earliest_ms = ms
			continue
		}
		resolution, terr := provider.resolve_runtime_transport_ex(s.placement.providers, req.bridge_id, e.provider, e.provider_profile, req.instance_override, e.transport)
		if terr.code != .None {append(&skipped, Entry_Skip{e.position, .Transport_Unavailable, skip_cause(terr)}); continue}
		candidate := Pass_Candidate{index = i, model = model, resolution = resolution}
		if resolution.acp_fallback {
			append(&skipped, Entry_Skip{e.position, .ACP_Not_Ready, contracts.ACP_AVAILABILITY_REASON_WIRE[resolution.acp_fallback_reason]})
			append(&pass2, candidate)
			continue
		}
		append(&pass1, candidate)
	}
	kept := pass1[:] if len(pass1) > 0 else pass2[:]
	if len(kept) == 0 do return {}, no_valid_entry_error(spec, skipped[:], earliest_ms)
	// The pick wins over the strategy (on its PTY fallback too, when that is
	// how it can run); only its own Entry cooldown goes.
	if preferred_index >= 0 {
		for c in ([2][]Pass_Candidate{pass1[:], pass2[:]}) do for candidate in c {
			if candidate.index != preferred_index do continue
			e := spec.entries[candidate.index]
			health_clear_entry(&s.health, req.bridge_id, e.provider, e.provider_profile, candidate.model)
			return selection_of(spec, candidate, skipped[:], allocator), {}
		}
	}
	usage := Usage_Context{entries = spec.entries}
	rows: [dynamic]domain.Provider_Group_Usage
	defer domain.provider_group_usages_destroy(rows)
	// Ordered and inline groups need no usage.
	if spec.id != "" && spec.strategy != .Ordered {
		uerr: domain.Domain_Error
		rows, uerr = iface.provider_group_usage_list(s.repo, spec.id, req.bridge_id)
		if uerr.code != .None do return {}, uerr
		usage.usage = rows[:]
	}
	return finish_selection(s, req, spec, kept, &usage, skipped[:], allocator)
}

@(private)
finish_selection :: proc(s: ^Service, req: Select_Request, spec: contracts.Provider_Group_Spec, kept: []Pass_Candidate, usage: ^Usage_Context, skipped: []Entry_Skip, allocator := context.allocator) -> (Selection, domain.Domain_Error) {
	candidates := make([]placement.Candidate, len(kept), context.temp_allocator)
	for c, i in kept {
		e := spec.entries[c.index]
		candidates[i] = placement.Candidate{bridge_id = req.bridge_id, provider = e.provider, provider_profile = e.provider_profile, model = c.model, rule_position = e.position}
	}
	selector := strategy_selector(spec.strategy, usage)
	index, ok := selector.pick(selector.ctx, candidates, placement.Requirements{owner = req.owner, agent_id = req.agent_id, only_bridge = req.bridge_id})
	if !ok || index < 0 || index >= len(kept) do return {}, no_valid_entry_error(spec, skipped)
	return selection_of(spec, kept[index], skipped, allocator), {}
}

@(private)
selection_of :: proc(spec: contracts.Provider_Group_Spec, chosen: Pass_Candidate, skipped: []Entry_Skip, allocator := context.allocator) -> Selection {
	out_skipped := make([]Entry_Skip, len(skipped), allocator)
	copy(out_skipped, skipped)
	return Selection {
		provider_group_id = strings.clone(spec.id, allocator),
		strategy = spec.strategy,
		entry = domain.provider_group_entry_clone(spec.entries[chosen.index], allocator),
		model = strings.clone(chosen.model, allocator),
		transport = chosen.resolution.transport,
		transport_source = chosen.resolution.source,
		acp_fallback = chosen.resolution.acp_fallback,
		acp_fallback_reason = chosen.resolution.acp_fallback_reason,
		skipped = out_skipped,
	}
}

// preferred_entry_index is the spec index of a person's pick: the entry at the
// same position naming the same provider, profile (by effective id) and model;
// -1 when there is none (an unknown position or an edited group).
@(private)
preferred_entry_index :: proc(spec: contracts.Provider_Group_Spec, pick: contracts.Provider_Group_Entry) -> int {
	for e, i in spec.entries {
		if e.position != pick.position do continue
		same := e.provider == pick.provider && e.model == pick.model &&
			domain.profile_effective_id(e.provider, e.provider_profile) == domain.profile_effective_id(pick.provider, pick.provider_profile)
		return i if same else -1
	}
	return -1
}

// preferred_entry_check refuses a pick that is not in ref's group (the same
// refusal select_for_bridge gives), so a caller can check before any side
// effect such as a user retry's cooldown clear.
preferred_entry_check :: proc(s: ^Service, owner: string, ref: contracts.Provider_Group_Ref, pick: contracts.Provider_Group_Entry) -> domain.Domain_Error {
	spec, err := resolve_spec(s, owner, ref, context.temp_allocator)
	if err.code != .None do return err
	if preferred_entry_index(spec, pick) < 0 do return preferred_mismatch_error(pick)
	return {}
}

@(private)
preferred_mismatch_error :: proc(pick: contracts.Provider_Group_Entry) -> domain.Domain_Error {
	e := domain.domain_error(.Conflict, "the picked entry is not in this provider group (it may have changed)",
		fmt.tprintf(`{{"code":"provider_group_entry_mismatch","position":%d}}`, pick.position))
	e.cause = "provider_group_entry_mismatch"
	return e
}

// entry_same_choice: the same (provider, profile, model, transport), with the
// default profile compared by its effective id.
entry_same_choice :: proc(a, b: contracts.Provider_Group_Entry) -> bool {
	return a.provider == b.provider && domain.profile_effective_id(a.provider, a.provider_profile) == domain.profile_effective_id(b.provider, b.provider_profile) && a.model == b.model && a.transport == b.transport
}

@(private)
skip_cause :: proc(err: domain.Domain_Error) -> string {
	if err.cause != "" do return err.cause
	return domain.error_code_string(err.code)
}

@(private)
no_valid_entry_error :: proc(spec: contracts.Provider_Group_Spec, skipped: []Entry_Skip, retry_after_ms: i64 = 0) -> domain.Domain_Error {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"code":"provider_group_no_valid_entry","skipped":[`)
	for skip, i in skipped {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"position":%d,"reason":"%s","cause":"%s"}}`, skip.position, SKIP_REASON_NAMES[skip.reason], json_safe(skip.cause))
	}
	strings.write_string(&b, "]")
	if retry_after_ms > 0 do fmt.sbprintf(&b, `,"retry_after_ms":%d`, retry_after_ms)
	strings.write_string(&b, "}")
	e := domain.domain_error(.Provider_Unavailable, "no provider group entry can launch on this bridge", strings.to_string(b))
	e.cause = "provider_group_no_valid_entry"
	return e
}

// json_safe keeps a cause token JSON-safe: causes are static tokens, but a
// stray quote or backslash must never break the details document.
@(private)
json_safe :: proc(s: string) -> string {
	if !strings.contains_any(s, "\"\\\n\r\t") do return s
	b := strings.builder_make(context.temp_allocator)
	for r in s do if r != '"' && r != '\\' && r >= ' ' do strings.write_rune(&b, r)
	return strings.to_string(b)
}

// bridge_check requires the bridge to be the owner's and launch-eligible now
// (placement.bridge_eligible: not revoked or plan-disabled, online, with a live
// connection), with the same errors placement reports.
@(private)
bridge_check :: proc(s: ^Service, owner, bridge_id: string) -> domain.Domain_Error {
	if bridge_id == "" do return domain.domain_error(.Validation_Failed, "bridge is required")
	b, found, err := iface.bridge_get_bridge(s.placement.bridges, bridge_id)
	if err.code != .None do return err
	defer domain.bridge_destroy(&b)
	if !found || string(b.owner_user_id) != owner do return domain.domain_error(.Not_Found, "bridge not found")
	if ok, reason := placement.bridge_eligible(s.placement, b, placement.Requirements{owner = owner}); !ok do return placement.eligibility_error(s.placement, b, reason)
	return {}
}

// first_active_model is the model an entry with model "" launches: the
// provider's first active model in this bridge's effective catalog order (the
// same "first model" a wildcard placement rule takes).
@(private)
first_active_model :: proc(s: ^Service, bridge_id, provider_id, profile: string) -> (string, bool, domain.Domain_Error) {
	entry, found, err := iface.provider_catalog_get(s.placement.providers.repo, provider_id)
	if err.code != .None do return "", false, err
	defer domain.provider_catalog_entry_destroy(entry)
	if !found || entry.state != "active" do return "", false, {}
	if merr := provider.apply_effective_models(s.placement.providers.repo, bridge_id, &entry, profile); merr.code != .None do return "", false, merr
	for m in entry.models do if m.state == "active" do return strings.clone(m.model_id, context.temp_allocator), true, {}
	return "", false, {}
}

// record_use marks the selected entry as used on bridge_id now, advancing the
// round-robin cursor and the LRU/MRU recency. An inline group keeps no usage.
record_use :: proc(s: ^Service, provider_group_id, bridge_id: string, entry: contracts.Provider_Group_Entry) -> domain.Domain_Error {
	if provider_group_id == "" do return {}
	return iface.provider_group_usage_record(s.repo, provider_group_id, bridge_id, entry, platform.clock_now(s.clock))
}

// record_fault cools down the faulted choice on bridge_id (Provider_Group_Health)
// at the fault's scope. model is the launched model (Selection.model). Returns
// false when the fault kind does not cool down.
record_fault :: proc(s: ^Service, bridge_id, provider_id, profile, model: string, fault: contracts.Provider_Fault) -> bool {
	return health_record(&s.health, bridge_id, provider_id, profile, model, fault, service_now(s))
}

// earliest_retry_ms is how long until the first of entries stops cooling down
// on bridge_id (0 when none is cooling): the retry hint of an exhausted
// failover. An entry with model "" is judged by its Profile and Provider
// cooldowns (its launched model is not known here).
earliest_retry_ms :: proc(s: ^Service, bridge_id: string, entries: []contracts.Provider_Group_Entry) -> i64 {
	if s == nil do return 0
	now := service_now(s)
	best: i64 = 0
	for e in entries {
		cooldown, cooling := health_cooling(&s.health, bridge_id, e.provider, e.provider_profile, e.model, now)
		if !cooling do continue
		ms := i64(time.duration_milliseconds(time.diff(now, cooldown.until)))
		if ms > 0 && (best == 0 || ms < best) do best = ms
	}
	return best
}

// representative is the entry of ref's group that stands for it where a
// concrete provider/profile/model is stored (Fleet settings, a new instance
// before its first launch): the first entry in position order that is
// launchable on bridge_id for agent_id (placement.launchable; the bridge need
// not be online, cooldowns and ACP readiness are left to launch selection).
// The model is the launched one (an entry's "" resolves to the provider's
// first active model). Strings are allocated with `allocator`.
representative :: proc(s: ^Service, owner, agent_id, bridge_id: string, ref: contracts.Provider_Group_Ref, allocator := context.allocator) -> (provider_id, profile, model: string, err: domain.Domain_Error) {
	if s == nil || s.placement == nil || s.placement.providers == nil do return "", "", "", domain.domain_error(.Internal_Error, "provider group service is not configured")
	spec, serr := resolve_spec(s, owner, ref, context.temp_allocator)
	if serr.code != .None do return "", "", "", serr
	skipped := make([dynamic]Entry_Skip, context.temp_allocator)
	for e in spec.entries {
		m := e.model
		if m == "" {
			first, found, merr := first_active_model(s, bridge_id, e.provider, e.provider_profile)
			if merr.code != .None || !found {append(&skipped, Entry_Skip{e.position, .No_Model, merr.cause}); continue}
			m = first
		}
		resolved, lerr := placement.launchable(s.placement, agent_id, bridge_id, e.provider, m, e.provider_profile)
		if lerr.code != .None {append(&skipped, Entry_Skip{e.position, .Not_Launchable, skip_cause(lerr)}); continue}
		defer {delete(resolved.provider); delete(resolved.model)}
		return strings.clone(e.provider, allocator), strings.clone(domain.profile_effective_id(e.provider, e.provider_profile), allocator), strings.clone(resolved.model, allocator), {}
	}
	return "", "", "", no_valid_entry_error(spec, skipped[:])
}

// expand_rules turns placement rules that name a Provider Group (action target
// rules, bot placement candidates; REQ-PG-5) into one rule per group entry,
// in entry order, at the group rule's position, tier and bridge. Each keeps
// the group, so the candidate it matches creates an instance that launches
// from the group (select_for_bridge applies the strategy and cooldowns then).
// An entry without a model matches any model of its provider. Plain rules pass
// through. The result and its strings are allocated with `allocator`.
expand_rules :: proc(s: ^Service, owner: string, rules: []placement.Rule, allocator := context.temp_allocator) -> ([]placement.Rule, domain.Domain_Error) {
	grouped := false
	for r in rules do if r.provider_group_id != "" {grouped = true; break}
	if !grouped do return rules, {}
	if s == nil do return nil, unavailable_error()
	out := make([dynamic]placement.Rule, allocator)
	for r in rules {
		if r.provider_group_id == "" {append(&out, r); continue}
		spec, err := resolve_spec(s, owner, domain.provider_group_ref_of(r.provider_group_id, r.provider_group_strategy, "", "", ""), allocator)
		if err.code != .None do return nil, err
		for e in spec.entries {
			append(&out, placement.Rule{
				position = r.position, bridge_id = r.bridge_id, tier = r.tier,
				provider = e.provider, model = e.model if e.model != "" else placement.ANY,
				provider_group_id = r.provider_group_id, provider_group_strategy = r.provider_group_strategy,
			})
		}
	}
	return out[:], {}
}
