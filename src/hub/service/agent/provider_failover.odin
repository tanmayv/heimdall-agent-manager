package agent

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import providergroup "odin_test:hub/service/providergroup"
import provider_service "odin_test:hub/service/provider"
import dbt "odin_test:hub/platform/dbtelemetry"

// Provider Groups in the agent lifecycle (REQ-PG-5, REQ-ACP-DEF-4, REQ-DET-5).
//
// Every start of an instance resolves its Provider_Group_Ref (the named group
// in provider_group_id, else the inline 1-entry group of its provider, profile
// and model) through providergroup.select_for_bridge on the instance's bridge
// (launch_group_select), and saves the chosen entry as the instance's active
// provider/profile/model with the selection's transport.
//
// When a status report carries a classified auth/quota/rate/model fault, the
// faulted choice is cooled down (Provider_Group_Health) and the report's
// Lifecycle_Fact asks for a failover. notify_facts runs it after the status
// write committed and its locks were released (provider_failover): the
// instance is relaunched on the next valid entry with
// Start_Reason.Provider_Failover, keeping its row (conversation, project path,
// provider group) and the task lease it holds. Each failover excludes every
// entry already tried in this cycle, and a cycle allows at most one failover
// per group entry, so the loop always ends. Any start that is not a failover
// begins a new cycle. When no entry is left the instance keeps the state the
// Bridge reported (the existing blocked/failed handling) and the exhaustion is
// logged with the tried entries and the earliest retry time.
//
// No queue and no loop: the trigger is the status report the Bridge already
// sends, and the tracker below only lives as long as the Hub process.

// Which faults move an instance to another entry.
provider_fault_fails_over :: proc(kind: contracts.Provider_Fault_Kind) -> bool {
	#partial switch kind {
	case .Auth_Required, .Quota_Exhausted, .Rate_Limited, .Model_Unavailable: return true
	}
	return false
}

// One instance's failover cycle. current is the group entry the last launch
// selected (as stored in the group, so exclusion matches the entry itself and
// not the model it resolved to); tried are the entries failed over from.
@(private = "file")
Failover_Cycle :: struct {
	current:        contracts.Provider_Group_Entry,
	has_current:    bool,
	tried:          [dynamic]contracts.Provider_Group_Entry,
	attempts:       int,
	exhausted_run:  int, // run_count whose exhaustion was already handled (0 = none)
	fault_run:      int, // run_count whose fault was recorded (failover_fault_first)
	fault_kind:     contracts.Provider_Fault_Kind,
}

Provider_Failover_Tracker :: struct {
	mutex:  sync.Mutex,
	cycles: map[string]Failover_Cycle, // keys and entry strings: heap allocator
}

@(private = "file")
tracker_allocator :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private = "file")
cycle_destroy :: proc(c: ^Failover_Cycle) {
	a := tracker_allocator()
	if c.has_current do domain.provider_group_entry_destroy(c.current, a)
	for e in c.tried do domain.provider_group_entry_destroy(e, a)
	delete(c.tried)
	c^ = {}
}

provider_failover_tracker_destroy :: proc(t: ^Provider_Failover_Tracker) {
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	for key, &cycle in t.cycles {
		cycle_destroy(&cycle)
		delete(key, tracker_allocator())
	}
	delete(t.cycles)
	t.cycles = nil
}

// failover_cycle_note_launch records the entry a launch selected. A failover
// launch adds the previous entry to the tried list; any other launch starts a
// new cycle.
@(private = "file")
failover_cycle_note_launch :: proc(service: ^Agent_Service, instance_id: string, entry: contracts.Provider_Group_Entry, failover: bool) {
	t := &service.failover
	a := tracker_allocator()
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	if t.cycles == nil do t.cycles = make(map[string]Failover_Cycle, a)
	cycle, found := t.cycles[instance_id]
	if !found {
		cycle.tried = make([dynamic]contracts.Provider_Group_Entry, a)
	}
	if !failover {
		for e in cycle.tried do domain.provider_group_entry_destroy(e, a)
		clear(&cycle.tried)
		cycle.attempts = 0
		cycle.exhausted_run = 0
		if cycle.has_current do domain.provider_group_entry_destroy(cycle.current, a)
	} else {
		if cycle.has_current do append(&cycle.tried, cycle.current)
		cycle.attempts += 1
	}
	cycle.current = domain.provider_group_entry_clone(entry, a)
	cycle.has_current = true
	if found do t.cycles[instance_id] = cycle
	else do t.cycles[strings.clone(instance_id, a)] = cycle
}

// failover_cycle_snapshot returns the entries to exclude from the next
// failover (tried + current, temp-allocated) and how many failovers the cycle
// already made; exhausted is true when run_count's exhaustion was handled.
@(private = "file")
failover_cycle_snapshot :: proc(service: ^Agent_Service, instance_id: string, run_count: int) -> (exclude: []contracts.Provider_Group_Entry, attempts: int, exhausted: bool) {
	t := &service.failover
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	cycle, found := t.cycles[instance_id]
	if !found do return nil, 0, false
	out := make([dynamic]contracts.Provider_Group_Entry, context.temp_allocator)
	for e in cycle.tried do append(&out, domain.provider_group_entry_clone(e, context.temp_allocator))
	if cycle.has_current do append(&out, domain.provider_group_entry_clone(cycle.current, context.temp_allocator))
	return out[:], cycle.attempts, cycle.exhausted_run != 0 && cycle.exhausted_run == run_count
}

@(private = "file")
failover_cycle_mark_exhausted :: proc(service: ^Agent_Service, instance_id: string, run_count: int) {
	t := &service.failover
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	if cycle, found := &t.cycles[instance_id]; found do cycle.exhausted_run = run_count
}

// failover_fault_first reports whether this is the first report of a fault of
// `kind` for the instance's run, and notes it.
failover_fault_first :: proc(service: ^Agent_Service, instance_id: string, run_count: int, kind: contracts.Provider_Fault_Kind) -> bool {
	t := &service.failover
	a := tracker_allocator()
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	if t.cycles == nil do t.cycles = make(map[string]Failover_Cycle, a)
	cycle, found := &t.cycles[instance_id]
	if !found {
		t.cycles[strings.clone(instance_id, a)] = Failover_Cycle{tried = make([dynamic]contracts.Provider_Group_Entry, a), fault_run = run_count, fault_kind = kind}
		return true
	}
	if cycle.fault_run == run_count && cycle.fault_kind == kind do return false
	cycle.fault_run, cycle.fault_kind = run_count, kind
	return true
}

// failover_cycle_forget drops an instance's cycle (the instance was deleted).
failover_cycle_forget :: proc(service: ^Agent_Service, instance_id: string) {
	t := &service.failover
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	key, cycle, found := delete_key_value(&t.cycles, instance_id)
	if !found do return
	cycle_destroy(&cycle)
	delete(key, tracker_allocator())
}

@(private = "file")
delete_key_value :: proc(m: ^map[string]Failover_Cycle, key: string) -> (string, Failover_Cycle, bool) {
	if key not_in m^ do return "", {}, false
	k, v := delete_key(m, key)
	return k, v, true
}

// instance_group_ref is the Provider_Group_Ref the instance launches from.
// Strings are borrowed from inst.
instance_group_ref :: proc(inst: domain.Agent_Instance) -> contracts.Provider_Group_Ref {
	return domain.provider_group_ref_of(inst.provider_group_id, inst.provider_group_strategy, inst.provider, inst.provider_profile, inst.model)
}

// Start reasons that are a person asking for this instance to run again: they
// clear the cooldowns of the instance's choices on its bridge first ("user
// retry", REQ-DET-5), so a fixed login or a reset quota is tried at once. A
// quota cooldown whose reset the provider stated and that has not ended is
// kept (REQ-AGYQ-8): retrying it would only fail the next turn again.
@(private = "file")
start_reason_is_user_retry :: proc(reason: Start_Reason) -> bool {
	return reason == .User_Start || reason == .User_Restart
}

// Group_Launch is what launch_group_select chose (strings in context.allocator).
Group_Launch :: struct {
	selection: providergroup.Selection,
	resolution: provider_service.Runtime_Transport_Resolution,
}

// launch_group_select runs Provider Group selection for the instance about to
// start (next carries the requested provider/profile/model for an inline
// group). preferred is a person's one-shot entry pick (REQ-AGYQ-9): only a
// user Start/Restart may carry one; selection tries it first, past its own
// cooldown, and refuses one that is not in the group. Returns ok=false without
// error when the service has no Provider Group wiring (tests and legacy
// embedders keep the plain launch path).
launch_group_select :: proc(service: ^Agent_Service, next: domain.Agent_Instance, reason: Start_Reason, exclude: []contracts.Provider_Group_Entry, preferred: Maybe(contracts.Provider_Group_Entry) = nil) -> (launch: Group_Launch, ok: bool, err: domain.Domain_Error) {
	if _, picked := preferred.?; picked && !start_reason_is_user_retry(reason) {
		return {}, false, domain.domain_error(.Validation_Failed, "only a user start or restart can pick a provider group entry")
	}
	groups := service.provider_groups
	if groups == nil do return {}, false, {}
	owner := string(next.owner_user_id)
	ref := instance_group_ref(next)
	// A refused pick has no side effects: check it before the retry clear.
	if pick, picked := preferred.?; picked {
		if perr := providergroup.preferred_entry_check(groups, owner, ref, pick); perr.code != .None do return {}, true, perr
	}
	if start_reason_is_user_retry(reason) do provider_group_clear_ref_cooldowns(service, owner, next.bridge_id, ref)
	req := providergroup.Select_Request {
		owner = owner, agent_id = next.agent_id, bridge_id = next.bridge_id, ref = ref, exclude = exclude,
		instance_override = domain.runtime_transport_override_normalize(next.runtime_transport_override),
		preferred = preferred,
	}
	selection, serr := providergroup.select_for_bridge(groups, req)
	if serr.code != .None do return {}, true, serr
	return Group_Launch {
		selection = selection,
		resolution = {transport = selection.transport, source = selection.transport_source, acp_fallback = selection.acp_fallback, acp_fallback_reason = selection.acp_fallback_reason},
	}, true, {}
}

// launch_group_selected records a committed group launch: the group's usage
// (round-robin cursor, LRU/MRU recency) and the instance's failover cycle.
launch_group_selected :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, launch: Group_Launch, reason: Start_Reason) {
	if service.provider_groups == nil do return
	sel := launch.selection
	if err := providergroup.record_use(service.provider_groups, sel.provider_group_id, inst.bridge_id, sel.entry); err.code != .None {
		fmt.eprintfln("provider_group_usage component=hub instance=%q group=%q error=%q", inst.agent_instance_id, sel.provider_group_id, err.message)
	}
	failover_cycle_note_launch(service, inst.agent_instance_id, sel.entry, reason == .Provider_Failover)
	if sel.acp_fallback {
		fmt.eprintfln("agent_acp_fallback component=hub instance=%q bridge=%q provider=%q profile=%q reason=%q",
			inst.agent_instance_id, inst.bridge_id, inst.provider, inst.provider_profile, contracts.ACP_AVAILABILITY_REASON_WIRE[sel.acp_fallback_reason])
	}
}

// provider_group_clear_ref_cooldowns drops the Profile and Entry cooldowns of
// every choice ref names on bridge_id (a user retry), except unexpired quota
// cooldowns with a provider-stated reset (REQ-AGYQ-8).
provider_group_clear_ref_cooldowns :: proc(service: ^Agent_Service, owner, bridge_id: string, ref: contracts.Provider_Group_Ref) {
	groups := service.provider_groups
	if groups == nil do return
	spec, err := providergroup.resolve_spec(groups, owner, ref, context.temp_allocator)
	if err.code != .None do return
	now := providergroup.service_now(groups)
	for e in spec.entries do providergroup.health_clear(&groups.health, bridge_id, e.provider, e.provider_profile, keep_known_quota_until = now)
}

// Fault_Fact is the failover request a status report's Lifecycle_Fact carries.
Fault_Fact :: struct {
	run_count: int,
	kind:      contracts.Provider_Fault_Kind,
	scope:     contracts.Provider_Fault_Scope,
	reason:    string, // owned by the fact
	retry_ms:  i64,
}

// status_report_fault reads a classified provider fault from a status report's
// wire error object; ok only for the kinds that fail over.
status_report_fault :: proc(error_json: string) -> (contracts.Provider_Fault, bool) {
	if error_json == "" do return {}, false
	werr, found := contracts.wire_error_parse(strings.concatenate({"{\"error\":", error_json, "}"}, context.temp_allocator), context.temp_allocator)
	if !found || !provider_fault_fails_over(werr.fault_kind) do return {}, false
	reason := werr.cause if contracts.provider_fault_reason_code_valid(werr.cause) else contracts.provider_fault_kind_name(werr.fault_kind)
	retry := max(werr.retry_after_ms, 0)
	return contracts.Provider_Fault{kind = werr.fault_kind, scope = werr.fault_scope, reason_code = reason, retry_after_ms = retry, reset_known = werr.reset_known && retry > 0}, true
}

// record_instance_fault cools down the instance's active choice on its bridge
// at the fault's scope. Returns false when there is no Provider Group wiring.
record_instance_fault :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, fault: contracts.Provider_Fault) -> bool {
	if service.provider_groups == nil do return false
	providergroup.record_fault(service.provider_groups, inst.bridge_id, inst.provider, inst.provider_profile, inst.model, fault)
	return true
}

// provider_failover moves the instance to its group's next valid entry after a
// classified fault (see the file comment). Runs outside every status lock.
// Returns true when a relaunch was sent (the caller then skips the terminal
// notification: the instance and its lease live on).
provider_failover :: proc(service: ^Agent_Service, f: Fault_Fact, instance_id: string) -> bool {
	if service == nil || service.provider_groups == nil do return false
	inst, found, _ := iface.agent_get_instance(service.agents, instance_id)
	if !found do return false
	defer domain.agent_instance_destroy(&inst)
	// A later launch superseded the faulted run, or a person stopped it.
	if inst.run_count != f.run_count || inst.stopped_by != "" do return false
	exclude, attempts, exhausted := failover_cycle_snapshot(service, instance_id, inst.run_count)
	if exhausted do return false
	spec, serr := providergroup.resolve_spec(service.provider_groups, string(inst.owner_user_id), instance_group_ref(inst), context.temp_allocator)
	if serr.code != .None do return false
	from := fmt.tprintf("%s/%s/%s", inst.provider, domain.profile_effective_id(inst.provider, inst.provider_profile), inst.model)
	if len(spec.entries) < 2 || attempts >= len(spec.entries) {
		provider_failover_exhausted(service, inst, spec, f, from, attempts, nil)
		return false
	}
	auth := contracts.Auth_Context{kind = .Session, user_id = string(inst.owner_user_id)}
	run_count := inst.run_count
	next, sent, err := start_with_launch_context(service, auth, instance_id, Start_Request{if_live = .Relaunch, reason = .Provider_Failover, expected_run_count = &run_count, exclude = exclude})
	if !sent {
		if err.cause == "provider_group_no_valid_entry" {
			provider_failover_exhausted(service, inst, spec, f, from, attempts, &err)
		} else {
			fmt.eprintfln("agent_provider_failover component=hub instance=%q bridge=%q outcome=start_failed from=%q fault_kind=%q reason=%q error=%q",
				instance_id, inst.bridge_id, from, contracts.provider_fault_kind_name(f.kind), f.reason, err.message)
		}
		return false
	}
	defer domain.agent_instance_destroy(&next)
	fmt.eprintfln("agent_provider_failover component=hub instance=%q bridge=%q outcome=relaunched group=%q from=%q to=%q transport=%q fault_kind=%q fault_scope=%q reason=%q attempt=%d/%d run_count=%d",
		instance_id, inst.bridge_id, inst.provider_group_id, from,
		fmt.tprintf("%s/%s/%s", next.provider, domain.profile_effective_id(next.provider, next.provider_profile), next.model), next.runtime_transport,
		contracts.provider_fault_kind_name(f.kind), contracts.provider_fault_scope_name(f.scope), f.reason, attempts + 1, len(spec.entries) - 1, next.run_count)
	if service.hooks.on_provider_failover != nil {
		service.hooks.on_provider_failover(service.hooks.ctx, next, Provider_Failover_Notice{from = from, fault_kind = f.kind, reason = f.reason, attempt = attempts + 1})
	}
	return true
}

// What an on_provider_failover hook is told (strings borrowed for the call).
Provider_Failover_Notice :: struct {
	from:       string, // provider/profile/model failed over from
	fault_kind: contracts.Provider_Fault_Kind,
	reason:     string,
	attempt:    int,
	exhausted:  bool,
	retry_after_ms: i64, // exhausted: the earliest time an entry is retried
}

// provider_failover_exhausted: nothing left to fail over to on this bridge.
// The instance keeps the state its Bridge reported (existing blocked/failed
// handling); this logs the tried entries and the earliest cooldown end, and a
// failed row's last_error names the exhaustion with that retry time.
@(private = "file")
provider_failover_exhausted :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, spec: contracts.Provider_Group_Spec, f: Fault_Fact, from: string, attempts: int, select_err: ^domain.Domain_Error) {
	failover_cycle_mark_exhausted(service, inst.agent_instance_id, inst.run_count)
	retry_ms := providergroup.earliest_retry_ms(service.provider_groups, inst.bridge_id, spec.entries)
	if retry_ms <= 0 do retry_ms = f.retry_ms
	details := select_err.details_json if select_err != nil else ""
	fmt.eprintfln("agent_provider_failover component=hub instance=%q bridge=%q outcome=exhausted group=%q from=%q fault_kind=%q reason=%q failovers=%d entries=%d retry_after_ms=%d skipped=%s",
		inst.agent_instance_id, inst.bridge_id, inst.provider_group_id, from, contracts.provider_fault_kind_name(f.kind), f.reason, attempts, len(spec.entries), retry_ms, details if details != "" else "[]")
	if len(spec.entries) > 1 do provider_failover_record_exhaustion(service, inst, attempts, retry_ms)
	if service.hooks.on_provider_failover != nil {
		service.hooks.on_provider_failover(service.hooks.ctx, inst, Provider_Failover_Notice{from = from, fault_kind = f.kind, reason = f.reason, attempt = attempts, exhausted = true, retry_after_ms = retry_ms})
	}
}

// start_with_launch_context is start() for an automatic relaunch of an
// instance that may hold a task lease: the launch frame carries the lease
// context (hooks.launch_context) so the relaunched agent keeps its task, as a
// reconfiguration launch does.
start_with_launch_context :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, req: Start_Request) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	lock_tok := dbt.timed_lock(&service.reconfiguration_mutex, .Reconfig)
	ticket, begin_err := start_begin(service, auth, instance_id, req)
	dbt.timed_unlock(&service.reconfiguration_mutex, .Reconfig, lock_tok)
	if begin_err.code != .None do return {}, false, begin_err
	defer start_ticket_destroy(&ticket)
	if ticket.kept_live || ticket.reused do return domain.agent_instance_clone(ticket.instance), true, {}
	if err := validate_frozen_runtime_transport(service, ticket.instance); err.code != .None {
		start_settle(service, &ticket, false)
		return {}, false, err
	}
	lease: Start_Lease
	has_lease := false
	if service.hooks.launch_context != nil {
		err: domain.Domain_Error
		lease, has_lease, err = service.hooks.launch_context(service.hooks.ctx, ticket.instance)
		if err.code != .None {
			start_settle(service, &ticket, false)
			return {}, false, err
		}
	}
	defer {delete(lease.task_id); delete(lease.role); delete(lease.lease_id); delete(lease.pack_json); delete(lease.permission_mode)}
	ptr: ^Start_Lease
	if has_lease do ptr = &lease
	body := start_launch_json(service, ticket, ptr)
	defer delete(body)
	entry := Start_Run_Entry{bridge_id = ticket.instance.bridge_id, deliver = contracts.START_DELIVER_LAUNCH, launch_json = body}
	sent, err := start_command_send(service, ticket.instance.bridge_id, ticket.command_id, ticket.instance.chain_id, {entry}, nil)
	if !sent {
		start_settle(service, &ticket, false)
		return {}, false, err
	}
	start_settle(service, &ticket, true)
	inst := ticket.instance
	ticket.instance = {}
	return inst, true, {}
}

// provider_failover_record_exhaustion persists the exhaustion on the row
// (last_error: cause provider_group_exhausted, the tried count, retry_after_ms)
// whether the run ended blocked, stopped or failed, so users and the API see
// it. It re-reads the row and writes only last_error_json onto it, guarded by
// the faulted run's generation: a later launch or reconfiguration wins, and a
// same-run status update in between is not overwritten with stale values.
@(private = "file")
provider_failover_record_exhaustion :: proc(service: ^Agent_Service, snapshot: domain.Agent_Instance, attempts: int, retry_ms: i64) {
	current, found, _ := iface.agent_get_instance(service.agents, snapshot.agent_instance_id)
	if !found do return
	defer domain.agent_instance_destroy(&current)
	if current.run_count != snapshot.run_count || current.launch_epoch != snapshot.launch_epoch || current.stopped_by != "" do return
	if current.runtime_status != "failed" && current.runtime_status != "blocked" && current.runtime_status != "stopped" do return
	werr := contracts.wire_error(.Provider_Unavailable, cause = "provider_group_exhausted",
		message = fmt.tprintf("Every provider group entry on this bridge failed or is cooling down (%d tried).", attempts + 1), retry_after_ms = retry_ms)
	next := current
	next.last_error_json = instance_last_error_record(current.last_error_json, contracts.wire_error_json(werr, context.temp_allocator))
	defer delete(next.last_error_json)
	saved, ok, _ := iface.agent_save_instance_guarded(service.agents, next, current.run_count, current.launch_epoch, current.configuration_revision)
	if ok && saved.runtime_transport != next.runtime_transport do delete(saved.runtime_transport)
}
