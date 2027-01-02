package agent

import "base:runtime"
import "core:fmt"
import "core:encoding/json"
import base64 "core:encoding/base64"
import "core:strings"
import "core:sync"
import "core:crypto/hash"
import "core:encoding/hex"
import contracts "odin_test:contracts"
import dbt "odin_test:hub/platform/dbtelemetry"
import bootcache "odin_test:hub/bootcache"
import domain "odin_test:hub/domain"
import libvcs "odin_test:lib/vcs"
import iface "odin_test:hub/repository/iface"
import placement "odin_test:hub/service/placement"
import remote_bridge_service "odin_test:hub/service/remote_bridge"
import provider_service "odin_test:hub/service/provider"
import providergroup "odin_test:hub/service/providergroup"
import fleet_settings "odin_test:hub/service/fleet_settings"
import ownership "odin_test:hub/service/ownership"
import project_service "odin_test:hub/service/project"
import skill_service "odin_test:hub/service/skill"
import events "odin_test:hub/service/events"
import platform "odin_test:hub/platform"
import jsonx "odin_test:lib/jsonx"

Agent_Service :: struct {
	// The owner's launch preferences (the last provider and model per machine).
	users: ^iface.User_Repository,
	entitlements: domain.Entitlement_Lookup,
	// The remote-bridge lifecycle (C4.1): placement reads it for kind=remote bridges
	// and choose_bridge. nil: every bridge stays on the live-connection rule.
	remote_bridges: ^remote_bridge_service.Service,
	// The Worker client a pending start kicks (C4.2a, pending_start.odin). nil: the
	// hub has no Worker, so a start on a sleeping remote bridge is refused.
	remote_worker: ^remote_bridge_service.Worker_Client,
	// Asks a live, unreported remote connection for its catalogue again once its last
	// request is past the report bound (C4.2a; wired to the bridge handlers). nil: no
	// re-request (a reconnect asks anew).
	catalogue_request: proc(ctx: rawptr, bridge_id: string) -> bool,
	catalogue_request_ctx: rawptr,
	// A project with no folder launches in a checkout of its primary repo.
	delivery_repos: ^iface.Delivery_Records_Repository,
	// External instances (external_agents.odin); nil refuses attach.
	externals: ^iface.External_Agent_Repository,
	reconfiguration_mutex: sync.Mutex,
	// Instances with a force stop or force restart in flight (force_reset.odin).
	force_reset_mutex: sync.Mutex,
	force_resets: [dynamic]string,
	// Unit fixture only: runs between a confirmed reset and the new start.
	fixture_before_force_start: proc(service: ^Agent_Service),
	// Unit fixture only: runs after the launcher took a pending start and before it
	// launches it (C4.2a; tests re-enter the launcher here to prove the CAS).
	fixture_pending_launch: proc(service: ^Agent_Service, instance_id: string),
	liveness_cache: Agent_Liveness_Cache,
	// Bridge roster-loss hints waiting for their probe (roster_loss_hint.odin).
	roster_loss_hints: Roster_Loss_Hints,
	// Unit fixtures only. The observer is ignored in non-test builds.
	fixture_start_fact: proc(domain.Agent_Instance) -> Agent_Liveness,
	// Unit fixtures only: receives each "agent lifecycle: start" log line.
	fixture_start_log: proc(ctx: rawptr, line: string),
	fixture_start_log_ctx: rawptr,
	agents: ^iface.Agent_Repository,
	bridges: ^iface.Bridge_Repository,
	projects: ^iface.Project_Repository,
	content: ^iface.Content_Repository,
	taskchains: ^iface.Taskchain_Repository,
	providers: ^iface.Provider_Repository,
	// Catalog skills for the bootstrap manifest and their blobs (skills plan
	// §4.1). nil = no catalog entries and no database blob fallback.
	skills: ^skill_service.Skill_Service,
	// Shared with the provider service: launch gates ask the bridge to
	// re-detect a non-ready ACP report (G5). nil disables it.
	acp_redetector: ^provider_service.ACP_Redetector,
	bridge_runtime_registry: ^project_service.Bridge_Runtime_Registry,
	bridge_command_sink: project_service.Bridge_Command_Sink,
	clock: ^platform.Clock,
	ids: ^platform.ID_Generator,
	// lifecycle hooks (Task System v2): set by wiring so every instance death
	// path funnels into ONE chokepoint (taskv2.on_instance_terminal) without the
	// agent package importing the engine.
	hooks: Lifecycle_Hooks,
	// resource_events: after-write change hints for the owner's UI (REQ-2). Set
	// by wiring to the user event bus; every field is nil-safe.
	resource_events: Resource_Event_Hooks,
	// Optional role-specific restriction, after normal destination validation.
	runtime_policy: Runtime_Policy_Hook,
	// event_bus: realtime UI frames (agent_blockers_changed, ...); optional.
	event_bus: ^events.User_Event_Bus,
	// blockers: in-memory agent blockers fed by bridge snapshots (agent_blockers.odin).
	blockers: Agent_Blocker_Store,
	// sandbox_access: remembered boundary_access decisions (agent_sandbox_access.odin);
	// nil refuses the remember/lookup/list/revoke routes.
	sandbox_access: ^iface.Sandbox_Access_Repository,
	// sandbox_events: the audit repository; a user revocation writes one
	// boundary_access/revoked row through it (nil skips that row).
	sandbox_events: ^iface.Sandbox_Event_Repository,
	tool_live: Tool_Live_Store,
	// provider_groups resolves every launch through Provider Groups and owns
	// the cooldowns failover consults (provider_failover.odin). nil keeps the
	// plain launch path (unit fixtures, embedders without the wiring).
	provider_groups: ^providergroup.Service,
	failover: Provider_Failover_Tracker,
	// Backoff of failed sleep_until wakes (C9 9.1, agent_sleep.odin).
	sleep_wakes: Sleep_Wake_Retries,
}

Runtime_Policy_Hook :: struct {
	ctx: rawptr,
	check: proc(ctx: rawptr, inst: domain.Agent_Instance, bridge_id, provider, requested_model, resolved_model: string) -> domain.Domain_Error,
}

validate_runtime_policy :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, bridge_id, provider, requested_model, resolved_model: string) -> domain.Domain_Error {
	if service.runtime_policy.check == nil do return {}
	return service.runtime_policy.check(service.runtime_policy.ctx, inst, bridge_id, provider, requested_model, resolved_model)
}

// Resource_Event_Hooks are invoked only after the write they describe returned
// success. change for reconfigurations is created|progress|error|succeeded|failed|cancelled
// (cancelled: a queued after_turn operation was cancelled or superseded);
// config_committed is true on the advance that committed the destination (the
// SQL trigger that rewrites agent_instances bridge/provider/model/revision).
Resource_Event_Hooks :: struct {
	ctx:                        rawptr,
	on_reconfiguration_changed: proc(ctx: rawptr, op: domain.Instance_Reconfiguration, change: string, config_committed: bool),
	on_instance_ready: proc(ctx: rawptr, inst: domain.Agent_Instance),
}

Lifecycle_Hooks :: struct {
	ctx:              rawptr,
	on_terminal:      proc(ctx: rawptr, instance_id: string),
	on_activity:      proc(ctx: rawptr, instance_id, activity_status: string),
	on_start_success: proc(ctx: rawptr, inst: domain.Agent_Instance),
	// Returned strings are owned by the caller. Existing task holders keep their
	// context through the native reconfiguration launch, without bootstrap RPCs.
	launch_context: proc(ctx: rawptr, inst: domain.Agent_Instance) -> (Start_Lease, bool, domain.Domain_Error),
	// on_user_stopped: a person stopped the instance (stopped_by is already
	// persisted). The engine releases its lease without spending an attempt and
	// hands the task to another instance — BEFORE the stop is sent, so the later
	// terminal report finds nothing to expire (F4).
	on_user_stopped:  proc(ctx: rawptr, instance_id: string),
	// on_provider_failover: the instance was relaunched on another Provider
	// Group entry, or its group is exhausted on this bridge (notice.exhausted).
	// Called after the relaunch was sent, outside every lock; optional.
	on_provider_failover: proc(ctx: rawptr, inst: domain.Agent_Instance, notice: Provider_Failover_Notice),
}

// STOPPED_BY_USER marks an instance a person stopped; the lease matcher never
// picks it again until a user starts or restarts it.
STOPPED_BY_USER :: "user"

// notify_instance_terminal is the ONE place every death path (status report
// stopped|failed|unreachable, heartbeat reconcile, bridge disconnect, reaper,
// delete) calls; the engine expires the instance's lease and re-plans.
notify_instance_terminal :: proc(service: ^Agent_Service, instance_id: string) {
	if service == nil || instance_id == "" do return
	// A dead instance has nothing left to answer: clear its agent blockers.
	clear_instance_blockers(service, instance_id)
	tool_stream_terminal(service, instance_id)
	if service.hooks.on_terminal == nil do return
	service.hooks.on_terminal(service.hooks.ctx, instance_id)
}

// Lifecycle_Fact is what a status write learned about an instance; callers that
// run under a Bridge_Runtime_Connection.state_mutex collect facts and deliver
// them with notify_facts AFTER the unlock (lock order tx_mutex → state_mutex).
Lifecycle_Fact :: struct {
	instance_id: string,
	terminal:    bool,
	activity:    string,
	// fault: the report carried a provider fault that fails over (REQ-DET-5);
	// delivering the fact first tries provider_failover, and a relaunch replaces
	// the terminal notification (the lease stays with the instance).
	fault:       Maybe(Fault_Fact),
}

notify_facts :: proc(service: ^Agent_Service, facts: []Lifecycle_Fact) {
	for f in facts do deliver_fact(service, f)
}

@(private = "file")
deliver_fact :: proc(service: ^Agent_Service, f: Lifecycle_Fact) {
	if fault, has_fault := f.fault.?; has_fault {
		if provider_failover(service, fault, f.instance_id) do return
	}
	if f.terminal do notify_instance_terminal(service, f.instance_id)
	else do notify_instance_activity(service, f.instance_id, f.activity)
}

// notify_instances_terminal delivers the terminal fact for every instance a
// liveness sweep (reconcile_bridge_heartbeat, mark_bridge_instances_unreachable,
// reap_stale_instances) returned. Those procs never call the hooks themselves
// because two of their callers hold a connection state_mutex.
notify_instances_terminal :: proc(service: ^Agent_Service, insts: []domain.Agent_Instance) {
	for inst in insts do notify_instance_terminal(service, inst.agent_instance_id)
}

notify_instance_activity :: proc(service: ^Agent_Service, instance_id, activity_status: string) {
	if service == nil || instance_id == "" || activity_status == "" do return
	if service.hooks.on_activity != nil do service.hooks.on_activity(service.hooks.ctx, instance_id, activity_status)
	// The turn ended: fire a reconfiguration queued "after_turn" (T4). Facts are
	// delivered after the status write committed and its locks were released.
	if activity_status == "idle" do reconfiguration_fire_waiting(service, instance_id)
}

instance_runtime_is_terminal :: proc(runtime_status: string) -> bool {
	switch runtime_status {
	case "stopped", "failed", "unreachable": return true
	}
	return false
}

Create_Agent_Input :: struct {
	memory_budget_bytes: int,
	has_memory_budget_bytes: bool,
	name: string,
	slug: string,
	template_id: string,
	instructions: string,
	has_template_id: bool,
	// permission_mode: "yolo" | "ask" (REQ-EXT-PERM-2); empty keeps the current
	// value on update and defaults to "yolo" on create.
	permission_mode: string,
}

Support_Input :: struct {
	bridge_id: string,
	enabled: bool,
	priority: int,
	max_instances: int,
}

Run_Request :: struct {
	provider_profile: string,
	provider: string,
	model: string,
}

List_Instances_Filter :: struct {
	name: string,
	agent_id: string,
	bridge_id: string,
	runtime_status: string,
	project_id: string,
}

Create_Instance_Input :: struct {
	// Trusted server paths only; never populated from a generic launch body.
	fleet_scope: string,
	provider_profile: string,
	agent_id: string,
	bridge_id: string,
	provider: string,
	model: string,
	project_id: domain.Project_ID,
	chain_id: string,
	display_name: string,
	member_role: string,
	// A Provider Group to launch from (REQ-PG-5; "" = provider/model inline).
	// provider/model may be empty with a group: its representative entry is
	// stored until the first launch selects one.
	provider_group_id: string,
	provider_group_strategy: string,
	// Make this instance the coordinator of project_id: its new chain becomes the
	// project's home chain. Refused when the project already has one.
	project_coordinator: bool,
}

// run_fenced: send the run-scoped `cmd_task_stop_<run>_<id>` command whose Bridge
// receipt apply_task_stop_receipt settles to stopped. Hub-initiated stops that
// nobody waits on (canonical idle TTL) use it so they never stay "stopping".
Stop_Instance_Input :: struct { reason: Stop_Reason, force: bool, run_fenced: bool }
Reconfigure_Instance_Input :: struct { provider_profile, provider, model, agent_id, bridge_id, chain_id, conversation_id, display_name: string, project_id: domain.Project_ID, has_agent_id, has_bridge_id, has_project_id, has_chain_id, has_conversation_id, has_display_name: bool }

new_agent_service :: proc(agents: ^iface.Agent_Repository, bridges: ^iface.Bridge_Repository, clock: ^platform.Clock, ids: ^platform.ID_Generator) -> Agent_Service {
	s := Agent_Service{agents = agents, bridges = bridges, clock = clock, ids = ids}
	tool_live_init(&s.tool_live)
	return s
}

new_agent_service_with_runtime :: proc(agents: ^iface.Agent_Repository, bridges: ^iface.Bridge_Repository, projects: ^iface.Project_Repository, content: ^iface.Content_Repository, taskchains: ^iface.Taskchain_Repository, sink: project_service.Bridge_Command_Sink, registry: ^project_service.Bridge_Runtime_Registry, clock: ^platform.Clock, ids: ^platform.ID_Generator) -> Agent_Service {
	s := Agent_Service{agents = agents, bridges = bridges, projects = projects, content = content, taskchains = taskchains, bridge_command_sink = sink, bridge_runtime_registry = registry, clock = clock, ids = ids}
	tool_live_init(&s.tool_live)
	return s
}

create_agent :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, input: Create_Agent_Input) -> (domain.Agent, bool, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return domain.Agent{}, false, err
	if strings.trim_space(input.name) == "" do return domain.Agent{}, false, domain.domain_error(.Validation_Failed, "agent name is required")
	slug := input.slug
	if slug == "" do slug = input.name
	// Default new agents to the built-in 'empty' template when none is supplied so
	// every agent has a valid template (see domain.TEMPLATE_EMPTY_ID).
	template_id := strings.trim_space(input.template_id)
	if template_id == "" do template_id = domain.TEMPLATE_EMPTY_ID
	now := platform.clock_now(service.clock)
	permission_mode := strings.trim_space(input.permission_mode)
	if permission_mode == "" do permission_mode = domain.AGENT_PERMISSION_MODE_YOLO
	if !domain.agent_permission_mode_valid(permission_mode) do return domain.Agent{}, false, domain.domain_error(.Validation_Failed, "permission_mode must be 'yolo' or 'ask'")
	if !contracts.bootstrap_memory_budget_valid(input.memory_budget_bytes) do return {}, false, domain.domain_error(.Validation_Failed, "memory_budget_bytes must be 0 or at least 21")
	agent := domain.Agent{memory_budget_bytes = input.memory_budget_bytes, agent_id = platform.generate_id(service.ids, "agt_"), owner_user_id = owner, name = input.name, slug = slug, template_id = template_id, instructions = input.instructions, state = .Active, created_at = now, updated_at = now, permission_mode = domain.agent_permission_mode_normalize(permission_mode)}
	return iface.agent_save(service.agents, agent)
}

list_agents :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, limit: int = 50, cursor: string = "") -> ([]domain.Agent, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return nil, err
	return iface.agent_list_by_owner(service.agents, owner, limit, cursor)
}

get_agent :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, agent_id: string) -> (domain.Agent, bool, domain.Domain_Error) {
	agent, ok, err := iface.agent_get(service.agents, agent_id)
	if !ok do return domain.Agent{}, false, err
	if owner_ok, owner_err := ownership.require_owner(auth, agent.owner_user_id); !owner_ok do return domain.Agent{}, false, owner_err
	return agent, true, domain.Domain_Error{}
}

update_agent :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, agent_id: string, input: Create_Agent_Input) -> (domain.Agent, bool, domain.Domain_Error) {
	agent, ok, err := get_agent(service, auth, agent_id)
	if !ok do return domain.Agent{}, false, err
	if input.name != "" do agent.name = input.name
	if input.slug != "" do agent.slug = input.slug
	if input.has_template_id {
		template_id := strings.trim_space(input.template_id)
		if template_id == "" do template_id = domain.TEMPLATE_EMPTY_ID
		if !agent_template_available(service, agent.owner_user_id, template_id) do return domain.Agent{}, false, domain.domain_error(.Validation_Failed, "template not found")
		agent.template_id = template_id
	}
	if input.instructions != "" do agent.instructions = input.instructions
	if input.has_memory_budget_bytes {
		if !contracts.bootstrap_memory_budget_valid(input.memory_budget_bytes) do return {}, false, domain.domain_error(.Validation_Failed, "memory_budget_bytes must be 0 or at least 21")
		agent.memory_budget_bytes = input.memory_budget_bytes
	}
	if permission_mode := strings.trim_space(input.permission_mode); permission_mode != "" {
		if !domain.agent_permission_mode_valid(permission_mode) do return domain.Agent{}, false, domain.domain_error(.Validation_Failed, "permission_mode must be 'yolo' or 'ask'")
		agent.permission_mode = domain.agent_permission_mode_normalize(permission_mode)
	}
	agent.updated_at = platform.clock_now(service.clock)
	return iface.agent_save(service.agents, agent)
}

// agent_template_available reports whether template_id is usable by owner: the
// built-in 'empty' template, any system template, or a template the owner owns.
// Mirrors content_service.template_available but reads the content repository the
// agent service already holds (avoiding a cross-service dependency).
agent_template_available :: proc(service: ^Agent_Service, owner: domain.User_ID, template_id: string) -> bool {
	if template_id == "" do return false
	switch template_id {
	case domain.TEMPLATE_BOT_WEB_ID, domain.TEMPLATE_BOT_ID, domain.TEMPLATE_EMPTY_ID, domain.TEMPLATE_COORDINATOR_ID, domain.TEMPLATE_WORKER_ID, domain.TEMPLATE_REVIEWER_ID, domain.TEMPLATE_SOLOIST_ID, domain.TEMPLATE_CURATOR_ID:
		return true
	}
	if service.content == nil do return false
	t, ok, _ := iface.content_get_template(service.content, template_id)
	return ok && (t.is_system || t.owner_user_id == owner)
}

archive_agent :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, agent_id: string) -> (domain.Agent, bool, domain.Domain_Error) {
	agent, ok, err := get_agent(service, auth, agent_id)
	if !ok do return domain.Agent{}, false, err
	agent.state = .Archived
	agent.updated_at = platform.clock_now(service.clock)
	return iface.agent_save(service.agents, agent)
}

// unarchive_agent returns an archived agent to Active (the reverse of archive_agent).
unarchive_agent :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, agent_id: string) -> (domain.Agent, bool, domain.Domain_Error) {
	agent, ok, err := get_agent(service, auth, agent_id)
	if !ok do return domain.Agent{}, false, err
	agent.state = .Active
	agent.updated_at = platform.clock_now(service.clock)
	return iface.agent_save(service.agents, agent)
}

list_support :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, agent_id: string) -> ([]domain.Agent_Bridge_Support, domain.Domain_Error) {
	agent, ok, err := get_agent(service, auth, agent_id)
	if !ok do return nil, err
	return iface.agent_list_support(service.agents, agent.agent_id, agent.owner_user_id)
}

upsert_support :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, agent_id: string, input: Support_Input) -> (domain.Agent_Bridge_Support, bool, domain.Domain_Error) {
	agent, ok, err := get_agent(service, auth, agent_id)
	if !ok do return domain.Agent_Bridge_Support{}, false, err
	if valid, validate_err := validate_support_input(service, auth, agent, input); !valid do return domain.Agent_Bridge_Support{}, false, validate_err
	now := platform.clock_now(service.clock)
	existing, existing_ok, _ := iface.agent_get_support(service.agents, agent_id, input.bridge_id)
	created_at := now
	if existing_ok do created_at = existing.created_at
	support := domain.Agent_Bridge_Support{agent_id = agent.agent_id, bridge_id = input.bridge_id, owner_user_id = agent.owner_user_id, enabled = input.enabled, priority = input.priority, max_instances = input.max_instances, created_at = created_at, updated_at = now}
	return iface.agent_save_support(service.agents, support)
}

validate_support_input :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, agent: domain.Agent, input: Support_Input) -> (bool, domain.Domain_Error) {
	bridge, bridge_ok, bridge_err := iface.bridge_get_bridge(service.bridges, input.bridge_id)
	if !bridge_ok do return false, bridge_err
	if owner_ok, owner_err := ownership.require_owner(auth, bridge.owner_user_id); !owner_ok do return false, owner_err
	if bridge.owner_user_id != agent.owner_user_id do return false, domain.domain_error(.Not_Found, "bridge not found")
	if input.max_instances < 0 do return false, domain.domain_error(.Validation_Failed, "max_instances must be positive")
	return true, domain.Domain_Error{}
}

replace_supports :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, agent_id: string, inputs: []Support_Input) -> ([]domain.Agent_Bridge_Support, bool, domain.Domain_Error) {
	agent, agent_ok, agent_err := get_agent(service, auth, agent_id)
	if !agent_ok do return nil, false, agent_err
	for input in inputs {
		if valid, validate_err := validate_support_input(service, auth, agent, input); !valid do return nil, false, validate_err
	}
	existing, list_err := iface.agent_list_support(service.agents, agent.agent_id, agent.owner_user_id)
	if list_err.code != .None do return nil, false, list_err
	for support in existing {
		_, delete_err := iface.agent_delete_support(service.agents, agent.agent_id, support.bridge_id, agent.owner_user_id)
		if delete_err.code != .None do return nil, false, delete_err
	}
	out := make([dynamic]domain.Agent_Bridge_Support)
	for input in inputs {
		support, saved, save_err := upsert_support(service, auth, agent_id, input)
		if !saved do return nil, false, save_err
		append(&out, support)
	}
	return out[:], true, domain.Domain_Error{}
}

delete_support :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, agent_id, bridge_id: string) -> (bool, domain.Domain_Error) {
	agent, ok, err := get_agent(service, auth, agent_id)
	if !ok do return false, err
	return iface.agent_delete_support(service.agents, agent.agent_id, bridge_id, agent.owner_user_id)
}

default_support_for_agent_bridge :: proc(agent: domain.Agent, bridge_id: string) -> domain.Agent_Bridge_Support {
	return domain.Agent_Bridge_Support{agent_id = agent.agent_id, bridge_id = bridge_id, owner_user_id = agent.owner_user_id, enabled = true}
}


// Reserve active tracking capacity before any launch is sent. Reservations are
// generation-scoped and expire if no status report confirms the launch.
reserve_runtime_launch :: proc(service: ^Agent_Service, inst: domain.Agent_Instance) -> (int, bool, domain.Domain_Error) {
	generation := project_service.bridge_runtime_registry_generation(service.bridge_runtime_registry, inst.bridge_id)
	_, admitted, err := project_service.bridge_runtime_instance_apply(service.bridge_runtime_registry, inst.bridge_id, generation, inst.agent_instance_id, string(inst.owner_user_id), "launching", "unknown", 0, reserve = true)
	return generation, admitted, err
}

// pending_out (C4.2a): set to PENDING_START_REMOTE when the launch waits for a remote
// bridge to start and report (the route answers 202).
create_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, input: Create_Instance_Input, pending_out: ^string = nil) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
 inst, created, err := create_instance_stopped(service, auth, input)
 if !created do return {}, false, err
 defer domain.agent_instance_destroy(&inst)
 started, _, ok, start_err := start(service, auth, inst.agent_instance_id, {if_live=.Refuse, reason=.Instance_Create, pending_out=pending_out})
 return started, ok, start_err
}

// prepare_instance validates and creates a stopped instance, conversation and
// membership. It never opens a generation or reserves launch quota; only
// create_instance_stopped calls it. The legacy generation result is always zero.
prepare_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, input: Create_Instance_Input, default_title_override:string="") -> (inst: domain.Agent_Instance, generation: int, ok: bool, err: domain.Domain_Error) {
	input := input
	owner, owner_ok, owner_err := ownership.owner_from_auth(auth)
	if !owner_ok do return domain.Agent_Instance{}, 0, false, owner_err
	agent, agent_ok, agent_err := get_agent(service, auth, input.agent_id)
	if !agent_ok do return domain.Agent_Instance{}, 0, false, agent_err
	if agent.state != .Active do return {}, 0, false, domain.domain_error(.Conflict, "archived agents cannot be launched")
	bridge_id := strings.trim_space(input.bridge_id)
	if bridge_id == "" && auth.bridge_id != "" {
		bridge_id = auth.bridge_id
	}
	// A request a user made: their browser session or OIDC token, or an MCP call
	// through their grant. Hub-internal launches (.Internal_User without an MCP grant:
	// the matcher's JIT launch, the bots supervisor, automations) are NOT user callers:
	// they keep the live-connection rule and never use choose_bridge (plan rev 3 §3.3).
	user_caller := contracts.is_user_auth(auth) && (auth.kind != .Internal_User || auth.mcp_grant_id != "")
	ps:=agent_placement(service)
	if bridge_id == "" {
		// C4.1: nothing names a bridge. A user (UI, MCP) gets choose_bridge: an own
		// bridge first, the remote bridge otherwise, or a refusal with its card.
		if !user_caller do return domain.Agent_Instance{}, 0, false, domain.domain_error(.Validation_Failed, "bridge_id is required; choose the bridge to run this agent on")
		choice, cerr := placement.choose_bridge(&ps, string(owner), agent.agent_id, input.provider, input.model)
		if cerr.code != .None do return {}, 0, false, cerr
		if !placement.choice_ok(choice) do return {}, 0, false, placement.choice_error(choice)
		bridge_id = choice.bridge_id
	}
	bridge, bridge_ok, bridge_err := iface.bridge_get_bridge(service.bridges, bridge_id)
	if !bridge_ok do return domain.Agent_Instance{}, 0, false, bridge_err
	if bridge.owner_user_id != owner || bridge.owner_user_id != agent.owner_user_id do return domain.Agent_Instance{}, 0, false, domain.domain_error(.Not_Found, "bridge not found")
	// A user may create an instance on a sleeping remote bridge (it is started when the
	// instance starts, 4.2a); bridge and instance tokens keep the live-connection rule.
 if eligible,reason:=placement.bridge_eligible(&ps,bridge,{owner=string(owner),allow_remote_waiting=user_caller}); !eligible {
		// A draining remote bridge takes no new launch, but a user's instance may be
		// created on it: its start becomes a pending start that the restart after the
		// drain launches (C4.2a, plan rev 3 §3.3).
		if !(user_caller && reason == placement.REASON_REMOTE_DRAINING) do return {},0,false,agent_placement_error(&ps,bridge,reason,"bridge is offline")
	}
	// A new managed instance takes the Fleet default (launch_runtime.odin).
	if input.fleet_scope == "chain" {
		runtime, e := new_instance_runtime(service, owner, input.chain_id, bridge.bridge_id, agent.agent_id, {input.provider, input.provider_profile, input.model, input.provider_group_id, input.provider_group_strategy})
		if e.code != .None do return {}, 0, false, e
		defer domain.fleet_runtime_destroy(runtime)
		input.provider, input.provider_profile, input.model = strings.clone(runtime.provider, context.temp_allocator), strings.clone(runtime.provider_profile, context.temp_allocator), strings.clone(runtime.model, context.temp_allocator)
		input.provider_group_id, input.provider_group_strategy = strings.clone(runtime.provider_group_id, context.temp_allocator), strings.clone(runtime.provider_group_strategy, context.temp_allocator)
	} else if input.provider_group_id != "" {
		s := fleet_service(service)
		grouped, e := fleet_settings.group_runtime_resolve(&s, owner, bridge.bridge_id, agent.agent_id, {provider_group_id = input.provider_group_id, provider_group_strategy = input.provider_group_strategy})
		if e.code != .None do return {}, 0, false, e
		input.provider, input.provider_profile, input.model, input.provider_group_strategy = grouped.provider, grouped.provider_profile, grouped.model, grouped.provider_group_strategy
	}
	resolved, resolved_ok, resolved_err := resolve_provider_model(service, auth, agent.agent_id, bridge.bridge_id, Run_Request{provider = input.provider, model = input.model,provider_profile=input.provider_profile})
	if !resolved_ok do return domain.Agent_Instance{}, 0, false, resolved_err
	transport, transport_err := resolve_launch_transport(service,bridge.bridge_id,resolved.provider,input.provider_profile)
	if transport_err.code!=.None do return {},0,false,transport_err
	// Check the project before anything is minted or saved, so a launch the
	// project cannot host leaves no chain (and burns no title counter).
	project_path := ""
	if input.project_id != "" {
		path, path_ok, path_err := resolve_project_path_for_launch(service, owner, input.project_id, bridge.bridge_id)
		if !path_ok do return domain.Agent_Instance{}, 0, false, path_err
		project_path = path
	}
	if input.project_coordinator {
		if perr := check_project_coordinator_launch(service, owner, input); perr.code != .None do return {}, 0, false, perr
	}
	// Mint one per-agent global counter for this run and derive the default title
	// "<agent-name> #<n>". The same default title is used for the (new) chain and
	// the conversation so a run is identifiable before the agent/user renames it.
	default_title := default_title_for_agent(service, owner, agent)
	// A delegated adapter can reuse an already sealed owned label. Appending a
	// plaintext counter to an armored vault token would corrupt that token.
	if default_title_override!="" do default_title=default_title_override
	chain_id, chain_ok, chain_err := resolve_instance_chain(service, owner, input.chain_id, default_title)
	if !chain_ok do return domain.Agent_Instance{}, 0, false, chain_err
	now := platform.clock_now(service.clock)
	instance_id := platform.generate_id(service.ids, "inst_")
	conversation_id := platform.generate_id(service.ids, "chat_")
	display_name := strings.trim_space(input.display_name)
	if display_name == "" do display_name = default_title
	instance := domain.Agent_Instance{runtime_transport=transport,agent_instance_id = instance_id, owner_user_id = owner, agent_id = agent.agent_id, bridge_id = bridge.bridge_id, display_name = display_name, provider = resolved.provider, provider_profile=domain.profile_effective_id(resolved.provider,input.provider_profile), model = resolved.model, project_id = input.project_id, project_path = project_path, chain_id = chain_id, conversation_id = conversation_id, runtime_status = "stopped", startup_status = "stopped", activity_status = "unknown", last_applied_seq = 0, run_count = 0, created_at = now, updated_at = now, provider_group_id = input.provider_group_id, provider_group_strategy = domain.provider_group_strategy_normalize(input.provider_group_strategy)}
	saved, saved_ok, save_err := iface.agent_save_instance(service.agents, instance)
	if !saved_ok do return domain.Agent_Instance{}, 0, false, save_err
	scope := input.fleet_scope
	if scope == "" do scope = "manual"
	if e := iface.fleet_scope_set(service.bridges, saved, scope); e.code != .None do return {}, 0, false, e
	conv, conv_ok, conv_err := ensure_instance_conversation(service, saved, default_title)
	if !conv_ok do return domain.Agent_Instance{}, 0, false, conv_err
	if saved.conversation_id == "" { saved.conversation_id = conv.conversation_id; saved, saved_ok, save_err = iface.agent_save_instance(service.agents, saved); if !saved_ok do return domain.Agent_Instance{}, 0, false, save_err }
	if service.taskchains != nil && saved.chain_id != "" {
		role := input.member_role
		if role == "" {
			members, member_err := iface.taskchain_list_members_by_chain(service.taskchains, domain.Task_Chain_ID(saved.chain_id), saved.owner_user_id)
			if member_err.code != .None do return {}, 0, false, member_err
			role = "coordinator" if len(members) == 0 else "worker"
		}
		now_m := platform.clock_now(service.clock)
		member := domain.Task_Chain_Member{chain_id = domain.Task_Chain_ID(saved.chain_id), agent_instance_id = saved.agent_instance_id, agent_id = saved.agent_id, owner_user_id = saved.owner_user_id, role = role, created_at = now_m}
		if _, member_ok, member_err := iface.taskchain_save_member(service.taskchains, member); !member_ok do return {}, 0, false, member_err
		if role == "coordinator" {
			update_private_chain_coordinator(service, saved)
		}
	}
	if input.project_coordinator {
		named, name_err := iface.project_set_coordinator(service.projects, saved.project_id, owner, saved.chain_id)
		if name_err.code != .None do return {}, 0, false, name_err
		if !named do return {}, 0, false, project_has_coordinator_error()
	}
	return saved, 0, true, domain.Domain_Error{}
}

// send_instance_launch pushes the launch_agent command for a prepared instance.
send_instance_launch :: proc(service: ^Agent_Service, saved: domain.Agent_Instance) -> (bool, domain.Domain_Error) {
	command_id := strings.concatenate({platform.generate_id(service.ids, "cmd_launch_"), "_", saved.agent_instance_id})
	return send_frozen_instance_launch(service, command_id, saved)
}

// Recheck capability on command redelivery too: a reconnect may be an older
// Bridge, but settings must never replace the persisted launch snapshot.
send_frozen_instance_launch :: proc(service: ^Agent_Service, command_id: string, inst: domain.Agent_Instance) -> (bool, domain.Domain_Error) {
	if err:=validate_frozen_runtime_transport(service,inst);err.code!=.None do return false,err
	body := start_launch_json(service, {instance=inst, command_id=command_id})
	defer delete(body)
	entry := Start_Run_Entry{bridge_id=inst.bridge_id, deliver=contracts.START_DELIVER_LAUNCH, launch_json=body}
	return start_command_send(service, inst.bridge_id, command_id, inst.chain_id, {entry}, nil)
}

launch_agent :: create_instance

create_provider_test_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, bridge_id, provider, model: string,provider_profile: string = "") -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	owner, owner_ok, owner_err := ownership.owner_from_auth(auth)
	if !owner_ok do return {}, false, owner_err
	bridge, bridge_ok, bridge_err := iface.bridge_get_bridge(service.bridges, bridge_id)
	if !bridge_ok do return {}, false, bridge_err
	defer domain.bridge_destroy(&bridge)
	if bridge.owner_user_id != owner do return {}, false, domain.domain_error(.Not_Found, "bridge not found")
	ps:=agent_placement(service)
 if eligible,reason:=placement.bridge_eligible(&ps,bridge,{owner=string(bridge.owner_user_id)}); !eligible do return {},false,agent_placement_error(&ps,bridge,reason,"bridge is not connected")
	resolved,_,model_err:=agent_launchable(&ps,"",bridge_id,provider,model,provider_profile)
 if model_err.code!=.None do return {},false,model_err
	now := platform.clock_now(service.clock)
	instance_id := platform.generate_id(service.ids, "provider-test-")
	transport,transport_err:=resolve_launch_transport(service,bridge_id,provider,provider_profile)
	if transport_err.code!=.None do return {},false,transport_err
	inst := domain.Agent_Instance{runtime_transport=transport,launch_epoch=runtime_launch_epoch(service,transport),agent_instance_id=instance_id,owner_user_id=owner,bridge_id=bridge_id,display_name="Provider test",provider=provider,provider_profile=domain.profile_effective_id(provider,provider_profile),model=resolved.model,kind="provider_test",runtime_status="launching",startup_status="starting",activity_status="unknown",run_count=1,created_at=now,updated_at=now,started_at=now,last_seen_at=now}
	saved, saved_ok, save_err := iface.agent_save_instance(service.agents, inst)
	if !saved_ok do return {}, false, save_err
	return saved, true, {}
}

launch_provider_test_instance :: proc(service: ^Agent_Service, saved: domain.Agent_Instance) -> domain.Domain_Error {
	if saved.kind != "provider_test" do return domain.domain_error(.Validation_Failed, "instance is not a provider test")
	if err:=validate_frozen_runtime_transport(service,saved);err.code!=.None do return err
	generation, admitted, quota_err := reserve_runtime_launch(service, saved)
	if !admitted do return quota_err
	launch_sent := false
	defer if !launch_sent do project_service.bridge_runtime_instance_cancel_reservation(service.bridge_runtime_registry, saved.bridge_id, generation, saved.agent_instance_id)
	command_id := strings.concatenate({platform.generate_id(service.ids, "cmd_provider_test_"), "_", saved.agent_instance_id})
	b := strings.builder_make()
	strings.write_string(&b, "{\"type\":\"launch_provider_test\",\"command_id\":\""); write_service_json_string(&b, command_id)
	strings.write_string(&b, "\",\"agent_instance_id\":\""); write_service_json_string(&b, saved.agent_instance_id)
	strings.write_string(&b, "\",\"provider\":\""); write_service_json_string(&b, saved.provider)
	strings.write_string(&b, "\",\"provider_profile\":\""); write_service_json_string(&b, domain.profile_effective_id(saved.provider,saved.provider_profile))
	write_launch_transport_json(&b,service,saved)
	strings.write_string(&b, "\",\"launch_epoch\":\""); write_service_json_string(&b, saved.launch_epoch)
	strings.write_string(&b, "\",\"model\":\""); write_service_json_string(&b, saved.model)
	strings.write_string(&b, "\",\"run_count\":"); strings.write_string(&b, fmt.tprintf("%d", saved.run_count))
	strings.write_string(&b, "}")
	command := project_service.Runtime_Command{bridge_id=saved.bridge_id,command_id=command_id,body_json=strings.to_string(b)}
	if sent, send_err := project_service.bridge_command_send_runtime(service.bridge_command_sink, command); !sent {
		return send_err
	}
	launch_sent = true
	return {}
}

cleanup_provider_test_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string) -> domain.Domain_Error {
	inst, ok, err := get_instance(service, auth, instance_id)
	if !ok do return err
	if inst.kind != "provider_test" do return domain.domain_error(.Forbidden, "instance is not a provider test")
	if project_service.bridge_runtime_registry_has_live(service.bridge_runtime_registry, inst.bridge_id) {
		command_id := strings.concatenate({platform.generate_id(service.ids, "cmd_provider_test_stop_"), "_", inst.agent_instance_id})
		command := project_service.Runtime_Command{bridge_id=inst.bridge_id,command_id=command_id,body_json=stop_command_json(command_id, inst.agent_instance_id, "provider_test_complete")}
		_, _ = project_service.bridge_command_send_runtime(service.bridge_command_sink, command)
	}
	deleted, delete_err := iface.agent_delete_instance(service.agents, instance_id)
	if deleted && delete_err.code == .None do notify_instance_terminal(service, instance_id)
	return delete_err
}

list_instances :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, limit: int = 50, cursor: string = "") -> ([]domain.Agent_Instance, domain.Domain_Error) {
	return list_instances_filtered(service, auth, List_Instances_Filter{}, limit, cursor)
}

// Filters run in SQL (owner-scoped, indexed), so results are exact past any page size.
list_instances_filtered :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, filter: List_Instances_Filter, limit: int = 50, cursor: string = "") -> ([]domain.Agent_Instance, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return nil, err
	repo_filter := iface.Agent_Instance_Filter{name = filter.name, agent_id = filter.agent_id, bridge_id = filter.bridge_id, project_id = filter.project_id}
	single := [1]string{filter.runtime_status}
	if filter.runtime_status == "live" || filter.runtime_status == "active" {
		repo_filter.runtime_statuses = RUNTIME_EXPECTED_ACTIVE_STATUSES[:]
	} else if filter.runtime_status != "" {
		repo_filter.runtime_statuses = single[:]
	}
	return iface.agent_list_instances_filtered(service.agents, owner, repo_filter, limit, cursor)
}

active_instance_count_for_bridge :: proc(service: ^Agent_Service, bridge_id: string) -> int {
	if service == nil || service.agents == nil || bridge_id == "" do return 0
	instances, err := iface.agent_list_instances_by_bridge(service.agents, bridge_id)
	if err.code != .None do return 0
	count := 0
	for inst in instances { if runtime_expected_active(inst.runtime_status) do count += 1 }
	return count
}

active_instance_count_for_agent :: proc(service: ^Agent_Service, agent: domain.Agent) -> int {
	if service == nil || service.agents == nil do return 0
	instances, err := iface.agent_list_instances_by_owner(service.agents, agent.owner_user_id, 1000, "")
	if err.code != .None do return 0
	count := 0
	for inst in instances { if inst.agent_id == agent.agent_id && runtime_expected_active(inst.runtime_status) do count += 1 }
	return count
}

supported_bridge_count_for_agent :: proc(service: ^Agent_Service, agent: domain.Agent) -> int {
 if service==nil || service.bridges==nil do return 0
 ps:=agent_placement(service)
 rows:=placement.candidates(&ps,{owner=string(agent.owner_user_id),agent_id=agent.agent_id},context.temp_allocator)
 defer placement.candidates_destroy(rows,context.temp_allocator)
 count:=0
 for c,i in rows {
  seen:=false
  for prev in rows[:i] do if prev.bridge_id==c.bridge_id do seen=true
  if !seen do count+=1
 }
 return count
}

get_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	inst, ok, err := iface.agent_get_instance(service.agents, instance_id)
	if !ok do return domain.Agent_Instance{}, false, err
	if owner_ok, owner_err := ownership.require_owner(auth, inst.owner_user_id); !owner_ok {
		domain.agent_instance_destroy(&inst)
		return domain.Agent_Instance{}, false, owner_err
	}
	return inst, true, domain.Domain_Error{}
}

verify_instance_token :: proc(service: ^Agent_Service, token: string) -> (contracts.Auth_Context, domain.Agent_Instance, bool, domain.Domain_Error) {
	if service == nil || service.agents == nil do return contracts.Auth_Context{}, domain.Agent_Instance{}, false, domain.domain_error(.Internal_Error, "agent service is not configured")
	if !strings.has_prefix(token, "hit_") do return contracts.Auth_Context{}, domain.Agent_Instance{}, false, domain.domain_error(.Unauthenticated, "instance bearer token is required")
	instance_id := instance_id_from_assertion(strings.trim_space(token))
	if instance_id == "" do return contracts.Auth_Context{}, domain.Agent_Instance{}, false, domain.domain_error(.Unauthenticated, "instance bearer token is invalid")
	inst, ok, err := iface.agent_get_instance(service.agents, instance_id)
	if !ok do return contracts.Auth_Context{}, domain.Agent_Instance{}, false, err
	// No bridge ever issued a token for an external instance (X2).
	if domain.agent_instance_is_external(inst) do return {}, {}, false, domain.domain_error(.Unauthenticated, "instance bearer token is invalid")
	expected := instance_assertion_token(inst); defer delete(expected)
	if token != expected do return {}, {}, false, domain.domain_error(.Unauthenticated, "superseded launch token")
	return contracts.Auth_Context{kind = .Instance_Token, user_id = string(inst.owner_user_id), agent_instance_id = inst.agent_instance_id, bridge_id = inst.bridge_id}, inst, true, domain.Domain_Error{}
}

mark_instance_start_success :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, expected_run_count := -1) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	if service == nil do return {}, false, domain.domain_error(.Internal_Error, "agent service is not configured")
	sync.lock(&service.reconfiguration_mutex)
	saved, ok, err := mark_instance_start_success_locked(service, auth, expected_run_count)
	sync.unlock(&service.reconfiguration_mutex)
	if ok && service.hooks.on_start_success != nil do service.hooks.on_start_success(service.hooks.ctx, saved)
	if ok && service.resource_events.on_instance_ready != nil do service.resource_events.on_instance_ready(service.resource_events.ctx, saved)
	return saved, ok, err
}

mark_instance_start_success_locked :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, expected_run_count: int) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	if auth.kind != .Instance_Token || auth.agent_instance_id == "" do return domain.Agent_Instance{}, false, domain.domain_error(.Forbidden, "instance token is required")
	inst, ok, err := iface.agent_get_instance(service.agents, auth.agent_instance_id)
	if !ok do return domain.Agent_Instance{}, false, err
	if inst.owner_user_id != domain.User_ID(auth.user_id) do return domain.Agent_Instance{}, false, domain.domain_error(.Not_Found, "agent instance not found")
	if expected_run_count >= 0 && inst.run_count != expected_run_count do return {}, false, domain.domain_error(.Conflict, "superseded startup generation")
	// No Bridge launched an external instance, so it never reports a start:
	// marking it running would drop its external status (X2).
	if xerr := refuse_external(inst); xerr.code != .None {
		domain.agent_instance_destroy(&inst)
		return {}, false, xerr
	}
	fact := agent_liveness(service, inst, cache_only = true)
	bot_idle_reopen := inst.kind == "bot" && inst.stop_reason == "bot_idle"
	if inst.stopped_by != "" || (!bot_idle_reopen && (inst.stop_reason != "" || fact.state == .Exited || fact.reason == .never_started)) {
		domain.agent_instance_destroy(&inst)
		return {}, false, domain.domain_error(.Conflict, "startup signal is for an inactive launch")
	}
	now := platform.clock_now(service.clock)
	inst.runtime_status = "running"
	inst.startup_status = "ready"
	inst.activity_status = "idle"
	inst.last_applied_seq += 1
	inst.last_seen_at = now
	inst.stopped_at = ""
	inst.updated_at = now
	saved, saved_ok, save_err := iface.agent_save_instance(service.agents, inst)
	return saved, saved_ok, save_err
}

// Keep sealed fields separate: plaintext substitution into hub-generated YAML
// can invalidate its syntax. The bridge owns decryption and serialization.
bootstrap_skill_file_content :: proc(m: domain.Memory, name: string) -> string {
	payload := contracts.Dynamic_Skill_Blob{
		format = contracts.DYNAMIC_SKILL_FORMAT, memory_id = m.memory_id,
		name = name, title = m.title, description = m.description, body = m.body,
	}
	encoded, _ := json.marshal(payload)
	return string(encoded)
}

bootstrap_skill_name :: proc(m: domain.Memory) -> string {
	// memory_id is a unique, short public identity, independent of ciphertext,
	// title edits, vault key rotation, and identical-title memories.
	return bootstrap_safe_slug(m.memory_id)
}

bootstrap_skill_frontmatter_value :: proc(body, key: string) -> string {
	text := body
	if strings.index(text, "\\n") >= 0 { replaced, _ := strings.replace_all(text, "\\n", "\n"); text = replaced }
	trimmed := strings.trim_space(text)
	if !strings.has_prefix(trimmed, "---") do return ""
	prefix := strings.concatenate({key, ":"})
	defer delete(prefix)
	idx := 0
	for line in strings.split_lines_iterator(&trimmed) {
		line_trimmed := strings.trim_space(line)
		if idx == 0 {
			if line_trimmed != "---" do return ""
			idx += 1
			continue
		}
		if line_trimmed == "---" do break
		if strings.has_prefix(line_trimmed, prefix) do return strings.trim(strings.trim_space(line_trimmed[len(prefix):]), " \t\"'")
		idx += 1
	}
	return ""
}

bootstrap_safe_slug :: proc(value: string) -> string {
	b := strings.builder_make()
	last_dash := false
	for ch in strings.to_lower(strings.trim_space(value)) {
		switch ch {
		case 'a'..='z', '0'..='9':
			strings.write_rune(&b, ch); last_dash = false
		case '-', '_', ' ', '.', '/', ':':
			if !last_dash { strings.write_byte(&b, '-'); last_dash = true }
		case:
		}
	}
	return strings.trim(strings.to_string(b), "-")
}

write_bootstrap_memories :: proc(b: ^strings.Builder, service: ^Agent_Service, owner: domain.User_ID, inst: domain.Agent_Instance) {
	if service == nil || service.content == nil do return
	memories, err := iface.content_list_memories(service.content, owner)
	if err.code != .None do return
	written := 0
	for m in memories {
		if !bootstrap_memory_applies(m, service, owner, inst) do continue
		if written > 0 do strings.write_byte(b, ',')
		strings.write_string(b, "{\"memory_id\":\""); write_service_json_string(b, m.memory_id)
		strings.write_string(b, "\",\"agent_ids\":"); write_service_memory_id_array(b, m.agent_ids)
		strings.write_string(b, ",\"project_ids\":"); write_service_memory_project_array(b, m.project_ids)
		strings.write_string(b, ",\"template_ids\":"); write_service_memory_id_array(b, m.template_ids)
		strings.write_string(b, ",\"bridge_ids\":"); write_service_memory_id_array(b, m.bridge_ids)
		strings.write_string(b, ",\"type\":\""); write_service_json_string(b, domain.memory_type_string(m.type))
		strings.write_string(b, "\",\"status\":\""); write_service_json_string(b, m.status)
		strings.write_string(b, "\",\"title\":\""); write_service_json_string(b, m.title)
		strings.write_string(b, "\",\"body\":\""); write_service_json_string(b, m.body)
		strings.write_string(b, "\",\"evidence\":\""); write_service_json_string(b, m.evidence)
		strings.write_string(b, "\"}")
		written += 1
	}
}

// write_service_memory_id_array / write_service_memory_project_array emit a
// memory targeting list as a JSON string array (empty list = applies to all).
write_service_memory_id_array :: proc(b: ^strings.Builder, values: []string) {
	strings.write_byte(b, '[')
	for v, i in values {
		if i > 0 do strings.write_byte(b, ',')
		strings.write_byte(b, '"'); write_service_json_string(b, v); strings.write_byte(b, '"')
	}
	strings.write_byte(b, ']')
}
write_service_memory_project_array :: proc(b: ^strings.Builder, values: []domain.Project_ID) {
	strings.write_byte(b, '[')
	for v, i in values {
		if i > 0 do strings.write_byte(b, ',')
		strings.write_byte(b, '"'); write_service_json_string(b, string(v)); strings.write_byte(b, '"')
	}
	strings.write_byte(b, ']')
}

write_bootstrap_memory_markdown :: proc(b: ^strings.Builder, service: ^Agent_Service, owner: domain.User_ID, inst: domain.Agent_Instance) {
	if service == nil || service.content == nil do return
	memories, err := iface.content_list_memories(service.content, owner)
	if err.code != .None do return
	written := 0
	for m in memories {
		if !bootstrap_memory_applies(m, service, owner, inst) do continue
		// Only fact and habit memories belong inline in AGENTS.md. Skill
		// memories are materialized as separate SKILL.md files and must not be
		// duplicated here (that just pollutes the bootstrap doc). Other types
		// (episode/expertise) are intentionally excluded from the inline doc.
		if m.type != .Fact && m.type != .Habit do continue
		if written == 0 do strings.write_string(b, "\\n\\n## Applicable Memories")
		strings.write_string(b, "\\n\\n### "); write_service_json_string(b, m.title)
		strings.write_string(b, "\\nType: "); write_service_json_string(b, domain.memory_type_string(m.type))
		strings.write_string(b, "\\n\\n"); write_bootstrap_markdown_json_string(b, m.body)
		written += 1
	}
}

write_bootstrap_markdown_json_string :: proc(b: ^strings.Builder, value: string) {
	text := value
	if strings.index(text, "\\n") >= 0 {
		replaced, _ := strings.replace_all(text, "\\n", "\n")
		text = replaced
	}
	write_service_json_string(b, text)
}

// bootstrap_memory_applies decides whether an active memory targets a specific
// instance. Each targeting dimension is a LIST: an empty list matches all; a
// non-empty list matches only when the instance's value is a member. The
// dimensions are ANDed, so every non-empty list must match.
bootstrap_memory_applies :: proc(m: domain.Memory, service: ^Agent_Service, owner: domain.User_ID, inst: domain.Agent_Instance) -> bool {
	if m.status != "active" do return false
	if !memory_list_matches(m.agent_ids, inst.agent_id) do return false
	if !memory_project_list_matches(m.project_ids, inst.project_id) do return false
	if len(m.template_ids) > 0 {
		if service == nil || service.agents == nil || strings.trim_space(inst.agent_id) == "" do return false
		agent, ok, _ := iface.agent_get(service.agents, inst.agent_id)
		if !ok || agent.owner_user_id != owner || !memory_list_contains(m.template_ids, agent.template_id) do return false
	}
	if !memory_list_matches(m.bridge_ids, inst.bridge_id) do return false
	return true
}

// memory_list_matches reports whether a targeting list applies to value: an
// empty list applies to all; otherwise value must be a member.
memory_list_matches :: proc(list: []string, value: string) -> bool {
	if len(list) == 0 do return true
	return memory_list_contains(list, value)
}
memory_list_contains :: proc(list: []string, value: string) -> bool {
	for v in list do if v == value do return true
	return false
}
memory_project_list_matches :: proc(list: []domain.Project_ID, value: domain.Project_ID) -> bool {
	if len(list) == 0 do return true
	for v in list do if v == value do return true
	return false
}

write_bootstrap_task_context :: proc(b: ^strings.Builder, service: ^Agent_Service, inst: domain.Agent_Instance, chain: domain.Task_Chain, chain_ok: bool) {
	// Task System v2: the current task is whatever lease the instance holds
	// (the lease verbs keep agent_instances.current_task_id in sync); the
	// runnable frontier is the chain's READY tasks (the matcher decides who gets
	// them — the agent never picks).
	strings.write_string(b, "{\"current_task\":")
	current_written := false
	if service.taskchains != nil && chain_ok {
		tasks, err := iface.taskchain_list_tasks_by_chain(service.taskchains, chain.chain_id, chain.owner_user_id)
		if err.code == .None {
			// CT-8: the current task is the SERVER-AUTHORITATIVE persisted pointer
			// on the instance (set by the auto-promotion engine), not a transient
			// client-side inference. Resolve the concrete task and surface its role
			// (work vs review) so the bootstrap doc is a single source of truth. Fall
			// back to null when the pointer is unset or the task is no longer present.
			if inst.current_task_id != "" {
				for task in tasks {
					if string(task.task_id) == inst.current_task_id {
						write_bootstrap_current_task_json(b, task, inst.current_task_role)
						current_written = true
						break
					}
				}
			}
			if !current_written do strings.write_string(b, "null")
			strings.write_string(b, ",\"runnable_frontier\":[")
			written := 0
			for task in tasks {
				if task.publish_state != .Published || task.state != .Ready do continue
				if written > 0 do strings.write_string(b, ",")
				write_bootstrap_task_json(b, task)
				written += 1
				if written >= 10 do break
			}
			strings.write_string(b, "]}")
			return
		}
	}
	if !current_written do strings.write_string(b, "null")
	strings.write_string(b, ",\"runnable_frontier\":[]}")
}

// write_bootstrap_current_task_json serializes the persisted current task with its
// role (work|review) and priority so the agent's bootstrap doc states, without
// ambiguity, whether the agent should WORK or REVIEW the task (R8/CT-8).
write_bootstrap_current_task_json :: proc(b: ^strings.Builder, task: domain.Task, role: domain.Current_Task_Role) {
	strings.write_string(b, "{\"task_id\":\""); write_service_json_string(b, string(task.task_id))
	strings.write_string(b, "\",\"title\":\""); write_service_json_string(b, task.title)
	strings.write_string(b, "\",\"state\":\""); write_service_json_string(b, domain.task_state_string(task.state))
	strings.write_string(b, "\",\"priority\":\""); write_service_json_string(b, domain.task_priority_string(task.priority))
	strings.write_string(b, "\",\"role\":\""); write_service_json_string(b, domain.current_task_role_string(role))
	strings.write_string(b, "\"}")
}

write_bootstrap_task_json :: proc(b: ^strings.Builder, task: domain.Task) {
	strings.write_string(b, "{\"task_id\":\""); write_service_json_string(b, string(task.task_id))
	strings.write_string(b, "\",\"title\":\""); write_service_json_string(b, task.title)
	strings.write_string(b, "\",\"state\":\""); write_service_json_string(b, domain.task_state_string(task.state))
	strings.write_string(b, "\"}")
}

write_bootstrap_messages :: proc(b: ^strings.Builder, service: ^Agent_Service, inst: domain.Agent_Instance) {
	if service.content == nil || inst.conversation_id == "" do return
	messages, err := iface.content_list_messages(service.content, inst.conversation_id, inst.owner_user_id, 20, "")
	if err.code != .None do return
	for m, i in messages {
		if i > 0 do strings.write_string(b, ",")
		strings.write_string(b, "{\"message_id\":\""); write_service_json_string(b, m.message_id)
		strings.write_string(b, "\",\"direction\":\""); write_service_json_string(b, m.direction)
		strings.write_string(b, "\",\"body\":\""); write_service_json_string(b, m.body)
		strings.write_string(b, "\",\"created_at\":\""); write_service_json_string(b, m.created_at)
		strings.write_string(b, "\"}")
	}
}

stop_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, input: Stop_Instance_Input, guard_ctx:rawptr=nil, guard:proc(ctx:rawptr)->domain.Domain_Error=nil) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	// X2: detach is the external equivalent of a stop.
	if e := refuse_external_id(service, instance_id); e.code != .None do return {}, false, e
	lock_tok := dbt.timed_lock(&service.reconfiguration_mutex, .Reconfig)
	defer dbt.timed_unlock(&service.reconfiguration_mutex, .Reconfig, lock_tok)
	if guard!=nil {if err:=guard(guard_ctx);err.code!=.None do return {},false,err}
	if input.force {
		if inst, handled, err := force_stop_instance_reconfiguration_locked(service, auth, instance_id); handled do return inst, err.code == .None, err
	}
	if idle, err := reconfiguration_require_idle(service, instance_id); !idle do return {}, false, err
	inst, ok, err := get_instance(service, auth, instance_id)
	if !ok do return domain.Agent_Instance{}, false, err
	reason := input.reason; if reason == "" do reason = STOP_USER_REQUESTED
	// C4.2a: a stop while the start is pending clears it; there is no process.
	if stopped, handled, perr := stop_pending_start(service, inst, reason); handled do return stopped, perr.code == .None, perr
	if !project_service.bridge_runtime_registry_has_live(service.bridge_runtime_registry, inst.bridge_id) do return domain.Agent_Instance{}, false, domain.domain_error(.Bridge_Offline, "bridge is offline")
	// F4: a user stop sticks. Persist it first (the matcher reads stopped_by),
	// then let the engine release the lease and re-plan, then send the stop.
	if stop_reason_is_user(reason) && inst.stopped_by != STOPPED_BY_USER {
		inst.stopped_by = STOPPED_BY_USER
		inst.updated_at = platform.clock_now(service.clock)
		saved, sok, serr := iface.agent_save_instance(service.agents, inst)
		if !sok do return domain.Agent_Instance{}, false, serr
		inst = saved
	}
	if stop_reason_is_user(reason) && service.hooks.on_user_stopped != nil {
		service.hooks.on_user_stopped(service.hooks.ctx, inst.agent_instance_id)
		if fresh, fok, _ := iface.agent_get_instance(service.agents, inst.agent_instance_id); fok do inst = fresh
	}
	if input.run_fenced && !input.force do return stop_instance_run_fenced_locked(service, inst, reason)
	command_id := strings.concatenate({platform.generate_id(service.ids, "cmd_stop_"), "_", inst.agent_instance_id})
	command := project_service.Runtime_Command{bridge_id = inst.bridge_id, command_id = command_id, body_json = stop_command_json(command_id, inst.agent_instance_id, reason, force = input.force)}
	if sent, send_err := project_service.bridge_command_send_runtime(service.bridge_command_sink, command); !sent do return domain.Agent_Instance{}, false, send_err
	// A Stop wins over a change queued "after_turn": cancel it so the next idle
	// sweep cannot relaunch the agent (T4).
	reconfiguration_cancel_waiting_locked(service, string(inst.owner_user_id), inst.agent_instance_id)
	// Record why the Hub stopped it (UI label, instance events). Saves never
	// write the column; the next run clears it.
	if recorded, _ := iface.agent_set_stop_reason(service.agents, inst.agent_instance_id, string(reason)); recorded do inst.stop_reason = strings.clone(string(reason))
	inst.runtime_status = "stopping"
	inst.updated_at = platform.clock_now(service.clock)
	return iface.agent_save_instance(service.agents, inst)
}

// stop_instance_run_fenced_locked records the stop (reason, then stopping) for
// the current run BEFORE dispatch, so the Bridge receipt, which may arrive at
// once, finds both and settles the row to stopped (apply_task_stop_receipt); a
// failed result restores it (apply_stop_command_result). The reason is written
// first: a relaunch after it clears it (new-run trigger) and fails the guarded
// save; one before it fails the guarded save, which then withdraws the reason.
// A failed dispatch restores the row, and only a sent stop cancels a change
// queued after the turn. Call with reconfiguration_mutex held.
stop_instance_run_fenced_locked :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, reason: Stop_Reason) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	if recorded, reason_err := iface.agent_set_stop_reason(service.agents, inst.agent_instance_id, string(reason)); !recorded {
		if reason_err.code == .None do reason_err = domain.domain_error(.Internal_Error, "failed to record stop intent")
		return {}, false, reason_err
	}
	next := inst
	next.runtime_status = "stopping"
	next.stop_reason = strings.clone(string(reason))
	next.updated_at = platform.clock_now(service.clock)
	saved, applied, save_err := iface.agent_save_instance_guarded(service.agents, next, inst.run_count, inst.launch_epoch, inst.configuration_revision)
	if !applied {
		delete(next.stop_reason)
		// The row changed (possibly a new run): never put an old run's reason back.
		stop_instance_withdraw_reason(service, inst.agent_instance_id, reason, "")
		if save_err.code == .None do save_err = domain.domain_error(.Conflict, "instance changed before stop")
		return {}, false, save_err
	}
	saved.stop_reason = next.stop_reason
	command := task_stop_command(inst.bridge_id, inst.agent_instance_id, reason, inst.run_count)
	defer delete(command.command_id)
	defer delete(command.body_json)
	if sent, send_err := project_service.bridge_command_send_runtime(service.bridge_command_sink, command); !sent {
		// Restore only the status this call wrote, on a fresh read of the same
		// run, so a status report that landed meanwhile is kept.
		if fresh, found, _ := iface.agent_get_instance(service.agents, inst.agent_instance_id); found {
			if fresh.runtime_status == "stopping" && fresh.run_count == inst.run_count && fresh.launch_epoch == inst.launch_epoch {
				restore := fresh
				restore.runtime_status = inst.runtime_status
				restore.updated_at = platform.clock_now(service.clock)
				if put_back, restored, _ := iface.agent_save_instance_guarded(service.agents, restore, fresh.run_count, fresh.launch_epoch, fresh.configuration_revision); restored && put_back.runtime_transport != fresh.runtime_transport {
					delete(put_back.runtime_transport)
				}
			}
			domain.agent_instance_destroy(&fresh)
		}
		stop_instance_withdraw_reason(service, inst.agent_instance_id, reason, inst.stop_reason)
		return {}, false, send_err
	}
	reconfiguration_cancel_waiting_locked(service, string(inst.owner_user_id), inst.agent_instance_id)
	return saved, true, {}
}

// Withdraw a stop reason this call wrote, only while the row still carries it.
@(private = "file")
stop_instance_withdraw_reason :: proc(service: ^Agent_Service, instance_id: string, written: Stop_Reason, previous: string) {
	current, found, _ := iface.agent_get_instance(service.agents, instance_id)
	if !found do return
	defer domain.agent_instance_destroy(&current)
	if current.stop_reason == string(written) do _, _ = iface.agent_set_stop_reason(service.agents, instance_id, previous)
}

// An explicit stop is confirmed by the Bridge before publishing stopped or
// releasing its user's task. Neither the lifecycle lock nor a DB transaction
// may be held across a Bridge round trip: the websocket reader needs the lock.
stop_instance_confirmed :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, input: Stop_Instance_Input, guard_ctx: rawptr = nil, guard: proc(ctx: rawptr) -> domain.Domain_Error = nil) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	if e := refuse_external_id(service, instance_id); e.code != .None do return {}, false, e
	lock_tok := dbt.timed_lock(&service.reconfiguration_mutex, .Reconfig)
	held := true
	defer if held do dbt.timed_unlock(&service.reconfiguration_mutex, .Reconfig, lock_tok)
	if guard != nil { if err := guard(guard_ctx); err.code != .None do return {}, false, err }
	if input.force {
		if inst, handled, err := force_stop_instance_reconfiguration_locked(service, auth, instance_id); handled do return inst, err.code == .None, err
	}
	if idle, err := reconfiguration_require_idle(service, instance_id); !idle do return {}, false, err
	inst, ok, err := get_instance(service, auth, instance_id)
	if !ok do return {}, false, err
	defer domain.agent_instance_destroy(&inst)
	reason := input.reason
	if reason == "" do reason = STOP_USER_REQUESTED
	// C4.2a: a stop while the start is pending clears it; there is no process.
	if stopped, handled, perr := stop_pending_start(service, inst, reason); handled do return stopped, perr.code == .None, perr
	dbt.timed_unlock(&service.reconfiguration_mutex, .Reconfig, lock_tok)
	held = false
	fact := agent_liveness(service, inst, force_probe = true)
	op := "" // generate_id results are temp-allocated; never delete them
	switch fact.state {
	case .Alive:
		op = platform.generate_id(service.ids, "cmd_stop_")
		if err := confirm_stop_observed_process(service, inst, fact, op, reason, force = input.force); err.code != .None do return {}, false, err
	case .Exited:
	case .Unknown:
		if fact.reason == .probe_timed_out do return {}, false, domain.domain_error(.Bridge_Timeout, "process verification timed out")
		if fact.reason == .bridge_unavailable do return {}, false, domain.domain_error(.Bridge_Offline, "bridge is not available to verify the process")
		if fact.reason != .never_started do return {}, false, domain.domain_error(.Conflict, "could not confirm the instance process state")
	}
	lock_tok = dbt.timed_lock(&service.reconfiguration_mutex, .Reconfig)
	held = true
	fresh, found, read_err := get_instance(service, auth, instance_id)
	if !found do return {}, false, read_err
	defer domain.agent_instance_destroy(&fresh)
	if fresh.bridge_id != inst.bridge_id || fresh.run_count != inst.run_count || fresh.launch_epoch != inst.launch_epoch ||
	   fresh.configuration_revision != inst.configuration_revision {
		return {}, false, domain.domain_error(.Conflict, "instance changed before stop confirmation")
	}
	next := fresh
	next.runtime_status, next.startup_status, next.activity_status = "stopped", "stopped", "idle"
	next.status_message = "pty_stop_confirmed"
	next.updated_at = platform.clock_now(service.clock)
	next.stopped_at = next.updated_at
	user_stop := stop_reason_is_user(reason)
	if user_stop do next.stopped_by = STOPPED_BY_USER
	saved, applied, save_err := iface.agent_save_instance_guarded(service.agents, next, inst.run_count, inst.launch_epoch, inst.configuration_revision)
	if !applied {
		if save_err.code == .None do save_err = domain.domain_error(.Conflict, "instance changed before stop confirmation")
		return {}, false, save_err
	}
	log_runtime_terminal_transition(saved, fresh.runtime_status, "stop_instance_confirmed", "pty_stop_confirmed", op)
	generation := project_service.bridge_runtime_registry_generation(service.bridge_runtime_registry, saved.bridge_id)
	project_service.bridge_runtime_instance_retire(service.bridge_runtime_registry, saved.bridge_id, generation, instance_id, "stopped", "pty_stop_confirmed", op)
	if recorded, _ := iface.agent_set_stop_reason(service.agents, instance_id, string(reason)); recorded do saved.stop_reason = string(reason)
	if user_stop && service.hooks.on_user_stopped != nil do service.hooks.on_user_stopped(service.hooks.ctx, instance_id)
	defer if saved.runtime_transport != fresh.runtime_transport do delete(saved.runtime_transport)
	return domain.agent_instance_clone(saved), true, {}
}

// restart_instance replaces the child (or starts a stopped one) with the
// instance's own runtime. Self-restarts (context rollover) name the generation
// they replace and require it to be live.
restart_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, reason: Start_Reason, input: contracts.Restart_Instance_Input = {expected_run_count=-1}) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
 req := Start_Request{if_live=.Relaunch, reason=reason, require_live=input.expected_run_count >= 0 || auth.kind == .Instance_Token && auth.agent_instance_id == instance_id, preferred_entry=input.preferred_entry}
 expected_run_count := input.expected_run_count
 if expected_run_count >= 0 do req.expected_run_count = &expected_run_count
 inst, _, ok, err := start(service, auth, instance_id, req)
 return inst, ok, err
}

// Restart an owner's exact confirmed instance snapshot using the normal start
// reservation, stable command ID and bridge replacement path. The caller's
// authority check and the runtime reservation commit together before I/O.
restart_confirmed_settings :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, confirmed: ^domain.Agent_Instance, ref: string, guard_ctx: rawptr, guard: proc(rawptr) -> domain.Domain_Error, factory: ^iface.Unit_Of_Work_Factory) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	if confirmed == nil || ref == "" || len(ref) > START_REF_MAX_BYTES || guard == nil || factory == nil {
		return {}, false, domain.domain_error(.Validation_Failed, "confirmed restart requires a snapshot, reference and authority")
	}
	inst, _, ok, err := start(service, auth, confirmed.agent_instance_id, {
		if_live=.Relaunch, reason=.User_Restart, expected=confirmed, ref=ref,
		confirmed_transport=contracts.runtime_transport_or_pty(confirmed.runtime_transport),
		guard=guard, guard_ctx=guard_ctx, guard_factory=factory,
	})
	return inst, ok, err
}

start_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, reason: Start_Reason, guard_ctx:rawptr=nil, guard:proc(ctx:rawptr)->domain.Domain_Error=nil) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
 inst, _, ok, err := start(service, auth, instance_id, {if_live=.Refuse, reason=reason, guard=guard, guard_ctx=guard_ctx})
 return inst, ok, err
}

get_instance_pane :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, since_hash: string, width, line_limit: int) -> (string, bool, domain.Domain_Error) {
	inst, ok, err := get_instance(service, auth, instance_id)
	if !ok do return "", false, err
	// An external agent has no terminal; the UI shows its chat instead.
	if e := refuse_external(inst); e.code != .None do return "", false, e

	if inst.runtime_status == "stopped" || inst.runtime_status == "failed" {
		b := strings.builder_make()
		strings.write_string(&b, "{\"ok\":true,\"status\":\"")
		write_service_json_string(&b, inst.runtime_status)
		strings.write_string(&b, "\",\"unchanged\":true,\"hash\":\"\",\"output\":\"\"}")
		return strings.to_string(b), true, domain.Domain_Error{}
	}

	if strings.trim_space(inst.bridge_id) == "" {
		return "", false, domain.domain_error(.Bridge_Offline, "agent instance has no bridge")
	}

	cmd_id := ""
	if service.ids != nil {
		cmd_id = platform.generate_id(service.ids, "cmd_")
	}

	cmd_b := strings.builder_make()
	strings.write_string(&cmd_b, "{\"type\":\"get_agent_pane\",\"command_id\":\"")
	write_service_json_string(&cmd_b, cmd_id)
	strings.write_string(&cmd_b, "\",\"agent_instance_id\":\"")
	write_service_json_string(&cmd_b, instance_id)
	strings.write_string(&cmd_b, "\",\"since_hash\":\"")
	write_service_json_string(&cmd_b, since_hash)
	strings.write_string(&cmd_b, "\",\"width\":")
	strings.write_int(&cmd_b, width)
	strings.write_string(&cmd_b, ",\"line_limit\":")
	strings.write_int(&cmd_b, line_limit)
	strings.write_string(&cmd_b, "}")

	reply, reply_ok, reply_err := project_service.bridge_command_send_runtime_wait(
		service.bridge_command_sink,
		project_service.Runtime_Command{
			bridge_id = inst.bridge_id,
			command_id = cmd_id,
			body_json = strings.to_string(cmd_b),
		},
		5000,
	)
	if !reply_ok {
		return "", false, reply_err
	}

	return reply, true, domain.Domain_Error{}
}

// REQ-PANE-INPUT-1/2: `enc_b64` carries vault ciphertext straight through to the bridge,
// which owns the vault key and decrypts it in bridge_hub_handle_shell_pty_input
// (src/bridge/hub_runtime_client.odin:1327-1395). The Hub never decrypts keystrokes — it
// holds only an encrypted vault key — so this is a relay, not a plaintext hop.
// Mirror of bridge_service.shell_pty_input_command_json (src/hub/service/bridge/bridge_service.odin:391):
// both panes emit the same `shell_pty_input` wire shape and must stay in step.
agent_pty_input_command_json :: proc(command_id, instance_id, data: string, enc_b64: string = "") -> string {
	b := strings.builder_make()
	strings.write_string(&b, "{\"type\":\"shell_pty_input\",\"command_id\":\"")
	write_service_json_string(&b, command_id)
	strings.write_string(&b, "\",\"shell_id\":\"")
	write_service_json_string(&b, instance_id)
	strings.write_string(&b, "\",\"data_b64\":\"")
	payload := enc_b64
	if payload == "" { payload = string(base64.encode(transmute([]byte)data, allocator = context.temp_allocator)) }
	// An armored v2 token is re-framed to the PTY v2 binary layout (u32be epoch |
	// salt16 | nonce | tag | ct) so the bridge sees the epoch it must check; a non-armored
	// enc_b64 is already base64 of that layout and passes through untouched.
	if domain.is_vault_armored(payload) {
		if framed, ok := domain.vault_pty_v2_payload_from_armor(payload, context.temp_allocator); ok {
			payload = string(base64.encode(framed, allocator = context.temp_allocator))
		} else {
			payload = ""
		}
	}
	write_service_json_string(&b, payload)
	strings.write_string(&b, "\",\"is_encrypted\":")
	strings.write_string(&b, "true" if enc_b64 != "" else "false")
	strings.write_string(&b, "}")
	return strings.to_string(b)
}

shell_pty_input_command_json :: agent_pty_input_command_json

// agent_service_send_pty_input forwards keystrokes to the instance's bridge. `data` is
// plaintext and `enc_b64` is vault ciphertext; exactly one of them is normally set — see
// agent_pty_input_command_json above for why the ciphertext is relayed rather than decrypted.
//
// wait_for_result (REST callers, T10 REQ-T10-2) waits for the bridge's command_result so a
// `vault_locked` refusal returns as a typed error; the pane WebSocket stays fire-and-forget
// and is told by the bridge's in-stream `shell_pty_vault_locked` frame instead.
agent_service_send_pty_input :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, data: string, enc_b64: string = "", wait_for_result := false) -> (bool, domain.Domain_Error) {
	inst, ok, err := get_instance(service, auth, instance_id)
	if !ok do return false, err
	if e := refuse_external(inst); e.code != .None {
		domain.agent_instance_destroy(&inst)
		return false, e
	}

	if strings.trim_space(inst.bridge_id) == "" {
		return false, domain.domain_error(.Bridge_Offline, "agent instance has no bridge")
	}

	cmd_id := ""
	if service.ids != nil {
		cmd_id = platform.generate_id(service.ids, "cmd_input_")
	}

	cmd_json := agent_pty_input_command_json(cmd_id, instance_id, data, enc_b64)
	defer delete(cmd_json)
	command := project_service.Runtime_Command{
		bridge_id = inst.bridge_id,
		command_id = cmd_id,
		body_json = cmd_json,
	}
	sent, send_err := project_service.bridge_command_send_runtime_checked(service.bridge_command_sink, command, wait_for_result)
	if !sent do return false, send_err

	return true, domain.Domain_Error{}
}

send_pty_input :: agent_service_send_pty_input

cancel_turn :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, input: contracts.Agent_Turn_Cancel_Input) -> (bool, domain.Domain_Error) {
	inst, ok, err := get_instance(service, auth, instance_id)
	if !ok do return false, err
	if e := refuse_external(inst); e.code != .None {
		domain.agent_instance_destroy(&inst)
		return false, e
	}
	if strings.trim_space(input.reason) == "" || len(input.reason) > 80 {
		return false, domain.domain_error(.Validation_Failed, "reason must be between 1 and 80 bytes")
	}
	kind := contracts.AGENT_TURN_CANCEL_COMMAND
	guarded := input.expected_launch_epoch != "" || input.expected_turn_id != ""
	if guarded {
		if input.expected_launch_epoch == "" || input.expected_turn_id == "" ||
			len(input.expected_launch_epoch) > 256 || len(input.expected_turn_id) > 256 {
			return false, domain.domain_error(.Validation_Failed, "expected launch epoch and turn ID are both required")
		}
		if input.expected_launch_epoch != inst.launch_epoch {
			return false, domain.domain_error_from_wire(contracts.wire_error(.Conflict, "stale_launch", "the observed agent launch has changed"))
		}
		kind = contracts.AGENT_TURN_CANCEL_EXPECTED_COMMAND
	}
	if inst.bridge_id == "" do return false, domain.domain_error(.Bridge_Offline, "agent instance has no bridge")
	cmd_id := platform.generate_id(service.ids, "cmd_cancel_")
	body, enc_err := json.marshal(contracts.Agent_Turn_Cancel_Command{
		type = kind, command_id = cmd_id,
		agent_instance_id = instance_id, launch_epoch = inst.launch_epoch, reason = input.reason, expected_turn_id = input.expected_turn_id,
	}, allocator = context.temp_allocator)
	if enc_err != nil do return false, domain.domain_error(.Internal_Error, "could not encode turn cancellation")
	return project_service.bridge_command_send_runtime_checked(service.bridge_command_sink, {
		bridge_id = inst.bridge_id, command_id = cmd_id, body_json = string(body),
	}, true)
}

// agent_service_send_pty_input_binary is the pane-WebSocket form: one binary pty_wire
// INPUT frame, no command_id, no ack (REQ-PTY-NET-3). Twin of
// bridge_service.send_shell_input_binary; the bridge keys both on shell_id.
//
// REQ-MEM-HUB-1: called once per keystroke frame from a pane read loop that runs on
// the persistent heap, so the fetched instance row is destroyed here. The encoded
// frame lives in context.temp_allocator, which the caller resets per frame.
agent_service_send_pty_input_binary :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, payload: []byte, encrypted: bool) -> (bool, domain.Domain_Error) {
	inst, ok, err := get_instance(service, auth, instance_id)
	if !ok do return false, err
	defer domain.agent_instance_destroy(&inst)
	if strings.trim_space(inst.bridge_id) == "" {
		return false, domain.domain_error(.Bridge_Offline, "agent instance has no bridge")
	}
	if len(payload) == 0 do return true, domain.Domain_Error{}
	frame := contracts.pty_wire_encode_session_frame(contracts.PTY_WIRE_KIND_INPUT, contracts.pty_wire_flags(false, encrypted), instance_id, payload, context.temp_allocator)
	if frame == nil do return false, domain.domain_error(.Validation_Failed, "instance id too long for a pty frame")
	return project_service.bridge_command_send_runtime_binary(service.bridge_command_sink, inst.bridge_id, frame)
}

agent_pty_resize_command_json :: proc(command_id, instance_id: string, rows, cols: int) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "{\"type\":\"shell_pty_resize\",\"command_id\":\"")
	write_service_json_string(&b, command_id)
	strings.write_string(&b, "\",\"shell_id\":\"")
	write_service_json_string(&b, instance_id)
	strings.write_string(&b, "\",\"agent_instance_id\":\"")
	write_service_json_string(&b, instance_id)
	strings.write_string(&b, "\",\"rows\":")
	strings.write_int(&b, rows)
	strings.write_string(&b, ",\"cols\":")
	strings.write_int(&b, cols)
	strings.write_string(&b, "}")
	return strings.to_string(b)
}

shell_pty_resize_command_json :: agent_pty_resize_command_json

// REQ-MEM-HUB-1: per-frame from the pane read loop, like the input relay above; the
// instance row and the command JSON are freed here.
agent_service_send_pty_resize :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, rows, cols: int) -> (bool, domain.Domain_Error) {
	inst, ok, err := get_instance(service, auth, instance_id)
	if !ok do return false, err
	if e := refuse_external(inst); e.code != .None {
		domain.agent_instance_destroy(&inst)
		return false, e
	}
	defer domain.agent_instance_destroy(&inst)

	if strings.trim_space(inst.bridge_id) == "" {
		return false, domain.domain_error(.Bridge_Offline, "agent instance has no bridge")
	}

	cmd_id := ""
	if service.ids != nil {
		cmd_id = platform.generate_id(service.ids, "cmd_resize_")
	}

	cmd_json := agent_pty_resize_command_json(cmd_id, instance_id, rows, cols)
	defer delete(cmd_json)
	sent, send_err := project_service.bridge_command_send_runtime(
		service.bridge_command_sink,
		project_service.Runtime_Command{
			bridge_id = inst.bridge_id,
			command_id = cmd_id,
			body_json = cmd_json,
		},
	)
	if !sent do return false, send_err

	return true, domain.Domain_Error{}
}

send_pty_resize :: agent_service_send_pty_resize

// relaunched reports that a replacement launch was sent successfully, not
// that the replacement has acknowledged readiness.
reconfigure_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, input: Reconfigure_Instance_Input, relaunched: ^bool = nil) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	if relaunched != nil do relaunched^ = false
	observed, observed_ok, probe_err := get_instance(service, auth, instance_id)
	if !observed_ok do return {}, false, probe_err
	defer domain.agent_instance_destroy(&observed)
	if e := refuse_external(observed); e.code != .None do return {}, false, e
	fact := agent_liveness(service, observed)
	if fact.state == .Unknown && fact.reason != .never_started {
		return {}, false, domain.domain_error(.Bridge_Busy, "instance process could not be verified")
	}
	lock_tok := dbt.timed_lock(&service.reconfiguration_mutex, .Reconfig)
	defer dbt.timed_unlock(&service.reconfiguration_mutex, .Reconfig, lock_tok)
	if idle, err := reconfiguration_require_idle(service, instance_id); !idle do return {}, false, err
	inst, ok, err := get_instance(service, auth, instance_id)
	if !ok do return domain.Agent_Instance{}, false, err
	if agent_liveness_key(inst) != agent_liveness_key(observed) || inst.configuration_revision != observed.configuration_revision {
		domain.agent_instance_destroy(&inst)
		return {}, false, domain.domain_error(.Conflict, "instance changed before reconfiguration")
	}
	if input.has_agent_id || input.has_bridge_id || input.has_project_id || input.has_chain_id || input.has_conversation_id do return domain.Agent_Instance{}, false, domain.domain_error(.Conflict, "agent_id, bridge_id, project_id, chain_id, and conversation_id are immutable for an instance; changing them requires a new instance")
	provider := input.provider; if provider == "" do provider = inst.provider
	if input.provider_profile!="" {inst.provider_profile=input.provider_profile} else if provider!=inst.provider {inst.provider_profile=provider}
	inst.provider=provider
	model := input.model; if model == "" do model = inst.model
	resolved, resolved_ok, resolved_err := validate_pinned_provider_model(service, auth, inst, provider, model)
	if !resolved_ok do return domain.Agent_Instance{}, false, resolved_err
	inst.provider = resolved.provider
	inst.model = resolved.model
	if input.has_display_name do inst.display_name = input.display_name
	if fact.state == .Alive {
  ticket, begin_err := start_begin(service, auth, instance_id, {if_live=.Relaunch, reason=.Reconfiguration, provider=resolved.provider, model=resolved.model, profile=inst.provider_profile, expected=&inst})
  if begin_err.code != .None do return {}, false, begin_err
  defer start_ticket_destroy(&ticket)
  if input.has_display_name {
   next := ticket.instance
   next.display_name = input.display_name
   _, saved, save_err := iface.agent_save_instance_guarded(service.agents, next, next.run_count, next.launch_epoch, next.configuration_revision)
   if !saved {
    start_settle(service, &ticket, false)
    if save_err.code == .None do return {}, false, domain.domain_error(.Conflict, "instance changed before runtime action")
    return {}, false, save_err
   }
   delete(ticket.instance.display_name)
   ticket.instance.display_name = strings.clone(input.display_name)
  }
  if send_err := start_send(service, &ticket); send_err.code != .None do return {}, false, send_err
  if relaunched != nil do relaunched^ = true
  result := ticket.instance
  ticket.instance = {}
  return result, true, {}
 }
	inst.updated_at = platform.clock_now(service.clock)
	return iface.agent_save_instance(service.agents, inst)
}

relaunch_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, inst: domain.Agent_Instance, reason: Start_Reason, provider, model: string, provider_profile:string = "") -> (domain.Agent_Instance, bool, domain.Domain_Error) {
 expected := inst
 next, _, ok, err := start(service, auth, inst.agent_instance_id, {if_live=.Relaunch, reason=reason, provider=provider, model=model, profile=provider_profile, expected=&expected})
 return next, ok, err
}

// error_json is the report's wire error object (REQ-ERR-PROTO-A), recorded as the
// instance's last_error (with a consecutive-failure attempt count) while it is
// failed; a successful start or a stop clears it, a retry in flight keeps it.
// facts: when non-nil the lifecycle hook is NOT called; the fact is appended
// for the caller to deliver after it releases its locks (review B1).
apply_bridge_status_report :: proc(service: ^Agent_Service, bridge_id, instance_id: string, state_seq: int, runtime_status, activity_status: string, owner_user_id: string = "", launch_epoch: string = "", error_json: string = "", facts: ^[dynamic]Lifecycle_Fact = nil, changed: ^bool = nil, source := "bridge_status_report", reason := "", process_exit: ^Process_Exit_Evidence = nil) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	if changed != nil do changed^ = false
	inst, ok, err := iface.agent_get_instance(service.agents, instance_id)
	if !ok do return domain.Agent_Instance{}, false, err
	if inst.bridge_id != bridge_id || (owner_user_id != "" && string(inst.owner_user_id) != owner_user_id) {
		domain.agent_instance_destroy(&inst)
		return domain.Agent_Instance{}, false, domain.domain_error(.Not_Found, "agent instance not found on bridge")
	}
	if inst.launch_epoch != launch_epoch {
		domain.agent_instance_destroy(&inst)
		return {}, false, domain.domain_error(.Conflict, "superseded launch status report")
	}
	// Status frames are observations. Only the pty-host's generation-bound
	// exit evidence can project a process into a terminal state, with one
	// exception (REQ-DET-5): an ACP runtime that failed with an error the
	// report carries, whose child exited (acp_error_child_closed) or which the
	// Bridge closed (acp_runtime_failed). There is no PTY exit to report; the
	// matching launch_epoch (checked above) is the generation proof, so the
	// instance stops with the real cause and a classified fault can cool the
	// entry down and fail over.
	fault, is_fault := status_report_fault(error_json)
	acp_failed_closed := error_json != "" && runtime_status == "stopped" && acp_failure_stop_reason(reason) && inst.launch_epoch != "" && contracts.runtime_transport_capabilities(inst.runtime_transport).explicit_launch_epoch
	if instance_runtime_is_terminal(runtime_status) && !acp_failed_closed {
		if process_exit == nil || runtime_status == "unreachable" || process_exit.pid <= 0 || process_exit.exit_code == nil ||
		   process_exit.run_count <= 0 || process_exit.run_count != inst.run_count || reason != "pty_child_exited" {
			domain.agent_instance_destroy(&inst)
			return {}, false, domain.domain_error(.Conflict, "terminal status report has no current child exit evidence")
		}
	}
	normalized_reason := runtime_observation_reason(reason)
	// The stopped ACP runtime's status names its real cause (acp_model_unavailable,
	// acp_protocol_error, ...), not only how the child went away.
	if acp_failed_closed {
		if code := acp_failure_status_code(error_json); code != "" do normalized_reason = code
	}
	// These durable fence reasons are reserved. Neither a delayed ready
	// observation nor a legacy status hint can manufacture or undo one.
	if normalized_reason == "pty_stop_confirmed" || normalized_reason == "missing_from_pty_roster" || normalized_reason == "orphan_reaped" || normalized_reason == BRIDGE_UPDATE_STOPPED_STATUS || normalized_reason == CONTAINER_STOPPED_STATUS ||
	   (normalized_reason == "pty_child_exited" && !instance_runtime_is_terminal(runtime_status)) {
		normalized_reason = ""
	}
	fenced := inst.status_message == "pty_stop_confirmed" || inst.status_message == "pty_child_exited" ||
			inst.status_message == "missing_from_pty_roster" || inst.status_message == "orphan_reaped" || inst.status_message == BRIDGE_UPDATE_STOPPED_STATUS ||
			inst.status_message == CONTAINER_STOPPED_STATUS
	if fenced && inst.stopped_at != "" && runtime_expected_active(runtime_status) && !(inst.kind == "bot" && inst.stop_reason == "bot_idle") {
		domain.agent_instance_destroy(&inst)
		return {}, false, domain.domain_error(.Conflict, "runtime report follows a confirmed exit")
	}
	effective_state_seq := state_seq
	if effective_state_seq <= inst.last_applied_seq {
		// Bridge runtime state is in-memory and can restart while ham-wrapper
		// processes keep running. A wrapper reconnect/liveness report with a reset
		// bridge-local seq is authoritative for recovery from non-live Hub states.
		if runtime_expected_active(runtime_status) && (inst.runtime_status == "unreachable" || inst.runtime_status == "launching" || inst.runtime_status == "starting") {
			effective_state_seq = inst.last_applied_seq + 1
		} else if runtime_expected_active(runtime_status) && runtime_expected_active(inst.runtime_status) {
			// Heartbeat/liveness update for an active instance: refresh last_seen_at
			// even if state_seq didn't advance, so idle agents are not falsely reaped.
			now := platform.clock_now(service.clock)
			if len(inst.last_seen_at) > 0 do delete(inst.last_seen_at)
			inst.last_seen_at = strings.clone(now)
			if len(inst.updated_at) > 0 do delete(inst.updated_at)
			inst.updated_at = strings.clone(now)
			if activity_status != "" && activity_status != inst.activity_status {
				// The only user-visible field a liveness refresh can move (REQ-2:
				// unchanged heartbeats must not fan out events).
				if changed != nil do changed^ = true
				if len(inst.activity_status) > 0 do delete(inst.activity_status)
				inst.activity_status = strings.clone(activity_status)
			}
			saved, saved_ok, save_err := iface.agent_save_instance(service.agents, inst)
			if saved_ok do emit_fact(service, facts, Lifecycle_Fact{instance_id = instance_id, activity = activity_status})
			return saved, saved_ok, save_err
		} else {
			domain.agent_instance_destroy(&inst)
			return domain.Agent_Instance{}, false, domain.Domain_Error{}
		}
	}
	now := platform.clock_now(service.clock)
	prior_runtime := strings.clone(inst.runtime_status)
	defer delete(prior_runtime)
	if changed != nil {
		changed^ = (runtime_status != "" && runtime_status != inst.runtime_status) || (activity_status != "" && activity_status != inst.activity_status) || error_json != ""
	}
	inst.last_applied_seq = effective_state_seq
	if runtime_status != "" {
		if len(inst.runtime_status) > 0 do delete(inst.runtime_status)
		inst.runtime_status = strings.clone(runtime_status)
		if normalized_reason != "" && (inst.runtime_status != prior_runtime || inst.status_message == "") {
			delete(inst.status_message)
			inst.status_message = strings.clone(normalized_reason)
		}
	}
	if activity_status != "" {
		if len(inst.activity_status) > 0 do delete(inst.activity_status)
		inst.activity_status = strings.clone(activity_status)
	}
	if len(inst.last_seen_at) > 0 do delete(inst.last_seen_at)
	inst.last_seen_at = strings.clone(now)
	if len(inst.updated_at) > 0 do delete(inst.updated_at)
	inst.updated_at = strings.clone(now)
	switch inst.runtime_status {
	case "failed":
		if error_json != "" {
			recorded := instance_last_error_record(inst.last_error_json, error_json)
			if len(inst.last_error_json) > 0 do delete(inst.last_error_json)
			inst.last_error_json = recorded
		}
	case "launching", "starting":
		// A retry in flight keeps the failure (and its attempt count) until it succeeds.
	case:
		// An exhausted Provider Group failover stays visible while the
		// instance remains blocked or stopped on that run (REQ-DET-5); any
		// other state clears it as before.
		keep := (inst.runtime_status == "blocked" || inst.runtime_status == "stopped") && strings.contains(inst.last_error_json, `"provider_group_exhausted"`)
		if inst.runtime_status == "blocked" && error_json != "" && !keep {
			// A blocked start says why (the provider needs a sign-in, ...). The same
			// report repeated is not another attempt.
			if prior_runtime != "blocked" || inst.last_error_json == "" {
				recorded := instance_last_error_record(inst.last_error_json, error_json)
				if len(inst.last_error_json) > 0 do delete(inst.last_error_json)
				inst.last_error_json = recorded
			}
		} else if acp_failed_closed && !keep {
			// A failed ACP runtime stays explained while it is stopped; a
			// repeated report of the same stop does not count another attempt.
			if prior_runtime != "stopped" || inst.last_error_json == "" {
				recorded := instance_last_error_record(inst.last_error_json, error_json)
				if len(inst.last_error_json) > 0 do delete(inst.last_error_json)
				inst.last_error_json = recorded
			}
		} else if !keep {
			if len(inst.last_error_json) > 0 do delete(inst.last_error_json)
			inst.last_error_json = ""
		}
	}
	switch inst.runtime_status {
	case "running", "idle", "busy":
		if len(inst.startup_status) > 0 do delete(inst.startup_status)
		inst.startup_status = strings.clone("ready")
	case "launching", "starting":
		if len(inst.startup_status) > 0 do delete(inst.startup_status)
		inst.startup_status = strings.clone("starting")
	case "blocked":
		if len(inst.startup_status) > 0 do delete(inst.startup_status)
		inst.startup_status = strings.clone("startup_blocked")
	case "failed":
		if len(inst.startup_status) > 0 do delete(inst.startup_status)
		inst.startup_status = strings.clone("startup_failed")
		if len(inst.stopped_at) > 0 do delete(inst.stopped_at)
		inst.stopped_at = strings.clone(now)
		clear_instance_current_task(&inst)
	case "stopped", "unreachable":
		if len(inst.startup_status) > 0 do delete(inst.startup_status)
		inst.startup_status = strings.clone("stopped")
		if len(inst.stopped_at) > 0 do delete(inst.stopped_at)
		inst.stopped_at = strings.clone(now)
		clear_instance_current_task(&inst)
	}
	saved, saved_ok, save_err := iface.agent_save_instance(service.agents, inst)
	if saved_ok {
		op_id := ""
		if process_exit != nil && process_exit.pid > 0 && instance_runtime_is_terminal(saved.runtime_status) {
			op_id = fmt.tprintf("pty_exit_%d_%d", process_exit.run_count, process_exit.pid)
		}
		log_runtime_terminal_transition(saved, prior_runtime, source, normalized_reason if normalized_reason != "" else ("reported_with_error" if error_json != "" else "reported_without_error"), op_id)
		fact := Lifecycle_Fact{instance_id = instance_id, terminal = instance_runtime_is_terminal(saved.runtime_status), activity = activity_status}
		// REQ-DET-5: a classified auth/quota/rate/model fault cools the active
		// choice down now and asks for a failover once the write committed.
		// A fault the Bridge re-sends with later reports of the same run is
		// recorded once, so its cooldown is not restarted by every report.
		if is_fault && failover_fault_first(service, instance_id, saved.run_count, fault.kind) && record_instance_fault(service, saved, fault) {
			fact.fault = Fault_Fact{run_count = saved.run_count, kind = fault.kind, scope = fault.scope, reason = fault.reason_code, retry_ms = fault.retry_after_ms}
		}
		emit_fact(service, facts, fact)
	}
	return saved, saved_ok, save_err
}

// The Bridge's runtime reasons for an ACP runtime stopped by an error: its
// child exited on its own, or the Bridge closed it (Bridge_Runtime_Reason).
acp_failure_stop_reason :: proc(reason: string) -> bool {
	return reason == "acp_error_child_closed" || reason == "acp_runtime_failed"
}

// The ACP error code a failed runtime's status report carries: the wire error's
// message is the Bridge's acp_error_code (bridge_runtime_write_instance_error).
// "" when it is not a bounded acp_* code.
acp_failure_status_code :: proc(error_json: string) -> string {
	werr, found := contracts.wire_error_parse(strings.concatenate({"{\"error\":", error_json, "}"}, context.temp_allocator), context.temp_allocator)
	if !found || !strings.has_prefix(werr.message, "acp_") do return ""
	return runtime_observation_reason(werr.message)
}

runtime_observation_reason :: proc(reason: string) -> string {
	if len(reason) > 64 do return ""
	for ch in reason do if !(('a' <= ch && ch <= 'z') || ch == '_') do return ""
	return reason
}

log_runtime_terminal_transition :: proc(inst: domain.Agent_Instance, previous, source, reason: string, op_id := "") {
	if previous == inst.runtime_status || (inst.runtime_status != "failed" && inst.runtime_status != "stopped" && inst.runtime_status != "unreachable") do return
	fmt.eprintfln("agent_runtime_transition component=hub instance=%q bridge=%q from=%q to=%q source=%q reason=%q op_id=%q", inst.agent_instance_id, inst.bridge_id, previous, inst.runtime_status, source, reason, op_id)
}

@(private = "file")
emit_fact :: proc(service: ^Agent_Service, facts: ^[dynamic]Lifecycle_Fact, f: Lifecycle_Fact) {
	if facts != nil {
		out := Lifecycle_Fact{instance_id = strings.clone(f.instance_id), terminal = f.terminal, activity = strings.clone(f.activity)}
		if fault, has_fault := f.fault.?; has_fault {
			fault.reason = strings.clone(fault.reason)
			out.fault = fault
		}
		append(facts, out)
		return
	}
	deliver_fact(service, f)
}

lifecycle_facts_destroy :: proc(facts: ^[dynamic]Lifecycle_Fact) {
	for f in facts {
		delete(f.instance_id); delete(f.activity)
		if fault, has_fault := f.fault.?; has_fault do delete(fault.reason)
	}
	delete(facts^)
}

// reconcile_bridge_heartbeat marks instances the bridge no longer reports active
// as unreachable, and refreshes last_seen_at for the ones it does.
//
// Returns the instances it marked unreachable, so callers can fan out on each one
// rather than only learning how many changed. That is what the other two
// liveness paths (mark_bridge_instances_unreachable, reap_stale_instances) already
// do, and REQ-SHELL-2 §9 needs the identities: this is the only SINGLE-INSTANCE
// unreachability signal in the hub — the bridge is still connected and reporting,
// and just this one instance has gone — so it is the most precise trigger for the
// foreground-run liveness rule. The caller owns the returned slice.
reconcile_bridge_heartbeat :: proc(service: ^Agent_Service, bridge_id: string, active_instance_ids: []string, source := "reconcile_bridge_heartbeat") -> []domain.Agent_Instance {
	instances, err := iface.agent_list_instances_by_bridge(service.agents, bridge_id)
	if err.code != .None do return nil
	// NO BLANKET `defer agent_instances_destroy(instances)` HERE. The elements this
	// proc RETURNS must outlive it, and a deferred destroy frees every element on the
	// way out — handing the caller freed strings, which it then frees again. Ownership
	// is therefore per element: an instance that escapes into `changed` is the
	// CALLER'S to destroy, every other one is destroyed here, and only the backing
	// slice is deleted at the end.
	//
	// This mirrors mark_bridge_instances_unreachable and reap_stale_instances exactly,
	// which is deliberate: all three return instances to a caller that destroys them,
	// so a third ownership pattern here would be a third thing to get wrong.
	changed := make([dynamic]domain.Agent_Instance)
	now := platform.clock_now(service.clock)
	for i in 0..<len(instances) {
		inst := instances[i]
		reported_active := string_slice_contains(active_instance_ids, inst.agent_instance_id)
		if runtime_expected_active(inst.runtime_status) && !reported_active {
			prior_runtime := strings.clone(inst.runtime_status)
			defer delete(prior_runtime)
			// Mutated IN PLACE rather than through a copy, and every overwritten field
			// is freed then CLONED. A shallow copy would alias inst's strings, so the
			// copy could not escape while inst was destroyed; and assigning a literal
			// ("unreachable") or aliasing `now` would hand the caller static storage and
			// one shared pointer to free once per instance.
			//
			// apply_runtime_startup_projection is deliberately NOT used on this path for
			// the same reason — it assigns literals and aliases `now`, which is correct
			// only for a struct that stays local. runtime_status is always "unreachable"
			// here, so the projection's branch for it is inlined verbatim: startup_status
			// "stopped", stopped_at now, and the current-task pointer cleared.
			if len(inst.runtime_status) > 0 do delete(inst.runtime_status)
			inst.runtime_status = strings.clone("unreachable")
			delete(inst.status_message)
			inst.status_message = strings.clone("liveness_timeout")
			if len(inst.updated_at) > 0 do delete(inst.updated_at)
			inst.updated_at = strings.clone(now)
			if len(inst.startup_status) > 0 do delete(inst.startup_status)
			inst.startup_status = strings.clone("stopped")
			if len(inst.stopped_at) > 0 do delete(inst.stopped_at)
			inst.stopped_at = strings.clone(now)
			clear_instance_current_task(&inst)
			saved, ok, _ := iface.agent_save_instance(service.agents, inst)
			if ok {
				log_runtime_terminal_transition(saved, prior_runtime, source, "missing_from_active_inventory")
				// Escapes to the caller, which owns it from here. NOT destroyed below.
				append(&changed, saved)
			} else {
				domain.agent_instance_destroy(&inst)
			}
			continue
		}
		if reported_active {
			// The heartbeat's active_instance_ids IS the liveness proof for a running
			// instance: refresh last_seen_at so the stale reaper (reap_stale_instances,
			// which checks last_seen_at age) does not falsely mark a steady-state
			// running agent "unreachable" between status-change pushes. Without this,
			// a running-but-idle agent's last_seen_at only advanced on a status change,
			// so after BRIDGE_INSTANCE_STALE_MS it was reaped despite every heartbeat
			// reporting it active.
			//
			// `to_save` is a local copy that does NOT escape, so aliasing `now` is fine
			// and nothing is cloned: the repository copies into the DB and returns the
			// input, and `inst` below still owns its original strings.
			if inst.last_seen_at != now {
				to_save := inst
				to_save.last_seen_at = now
				_, _, _ = iface.agent_save_instance(service.agents, to_save)
			}
		}
		// Did not escape: this proc owns it.
		domain.agent_instance_destroy(&inst)
	}
	// The backing slice only — its elements have each been destroyed above or handed
	// to the caller.
	delete(instances)
	if len(changed) == 0 {
		delete(changed)
		return nil
	}
	return changed[:]
}

// detect_superseded_instances is the H7 cross-bridge reap detector. Given the
// instance ids a bridge just reported as active, it returns those whose CANONICAL
// bridge_id (per the hub's durable record) is now a DIFFERENT bridge — i.e. the
// instance was relaunched/moved to another bridge, so the reporting bridge is
// running a superseded old runtime. The caller (bridge WS handler) sends each id
// back to the reporting bridge in the heartbeat ack, and the bridge invalidates
// that instance's local tokens so the old ham-wrapper self-terminates on its next
// liveness ping. This is the authoritative cross-bridge coordination the user
// specified: the hub tracks running instance ids across bridges and tells a
// bridge when one of its instances is supposed to be running elsewhere.
detect_superseded_instances :: proc(service: ^Agent_Service, reporting_bridge_id: string, active_instance_ids: []string) -> []string {
	if service == nil || service.agents == nil || strings.trim_space(reporting_bridge_id) == "" do return nil
	out := make([dynamic]string)
	for id in active_instance_ids {
		inst, ok, _ := iface.agent_get_instance(service.agents, id)
		if !ok do continue
		if strings.trim_space(inst.bridge_id) != "" && inst.bridge_id != reporting_bridge_id {
			append(&out, strings.clone(id))
		}
		domain.agent_instance_destroy(&inst)
	}
	return out[:]
}

// Mark connectivity unknown without declaring a PTY child stopped. Keep the
// current task, readiness, and activity intact so a surviving child can resume.
mark_bridge_instances_unreachable :: proc(service: ^Agent_Service, bridge_id: string) -> []domain.Agent_Instance {
	if service == nil || service.agents == nil || strings.trim_space(bridge_id) == "" do return nil
	instances, err := iface.agent_list_instances_by_bridge(service.agents, bridge_id)
	if err.code != .None do return nil
	now := platform.clock_now(service.clock)
	changed := make([dynamic]domain.Agent_Instance)
	for i in 0..<len(instances) {
		inst := instances[i]
		if !runtime_expected_active(inst.runtime_status) {
			domain.agent_instance_destroy(&inst)
			continue
		}
		prior_runtime := strings.clone(inst.runtime_status)
		defer delete(prior_runtime)
		if len(inst.runtime_status) > 0 do delete(inst.runtime_status)
		inst.runtime_status = strings.clone("unreachable")
		delete(inst.status_message)
		inst.status_message = strings.clone("bridge_disconnected")
		if len(inst.updated_at) > 0 do delete(inst.updated_at)
		inst.updated_at = strings.clone(now)
		saved, ok, _ := iface.agent_save_instance(service.agents, inst)
		if ok {
			log_runtime_terminal_transition(saved, prior_runtime, "mark_bridge_instances_unreachable", "bridge_disconnected")
			append(&changed, saved)
		} else {
			domain.agent_instance_destroy(&inst)
		}
	}
	delete(instances)
	if len(changed) == 0 {
		delete(changed)
		return nil
	}
	return changed[:]
}

// reap_stale_instances is a time-based safety net: any instance still in an
// active runtime state whose last_seen_at is older than stale_after_ms is marked
// unreachable. This catches states that survived a disconnect the hub never
// observed (e.g. hub restart with a persisted DB, or a lost WS close), so the UI
// self-heals without requiring a fresh bridge event. Returns affected instances.
reap_stale_instances :: proc(service: ^Agent_Service, stale_after_ms: i64) -> []domain.Agent_Instance {
	if service == nil || service.agents == nil || stale_after_ms <= 0 do return nil
	now_str := platform.clock_now(service.clock)
	now_ms, now_ok := rfc3339_to_unix_ms(now_str)
	if !now_ok do return nil
	instances, err := iface.agent_list_active_runtime_instances(service.agents)
	if err.code != .None do return nil
	changed := make([dynamic]domain.Agent_Instance)
	for i in 0..<len(instances) {
		inst := instances[i]
		if !runtime_expected_active(inst.runtime_status) {
			domain.agent_instance_destroy(&inst)
			continue
		}
		seen_ms, seen_ok := rfc3339_to_unix_ms(inst.last_seen_at)
		if !seen_ok {
			domain.agent_instance_destroy(&inst)
			continue
		}
		if now_ms - seen_ms < stale_after_ms {
			domain.agent_instance_destroy(&inst)
			continue
		}
		prior_runtime := strings.clone(inst.runtime_status)
		defer delete(prior_runtime)
		if len(inst.runtime_status) > 0 do delete(inst.runtime_status)
		inst.runtime_status = strings.clone("unreachable")
		delete(inst.status_message)
		inst.status_message = strings.clone("liveness_timeout")
		if len(inst.activity_status) > 0 do delete(inst.activity_status)
		inst.activity_status = strings.clone("idle")
		if len(inst.updated_at) > 0 do delete(inst.updated_at)
		inst.updated_at = strings.clone(now_str)
		if len(inst.startup_status) > 0 do delete(inst.startup_status)
		inst.startup_status = strings.clone("stopped")
		if len(inst.stopped_at) > 0 do delete(inst.stopped_at)
		inst.stopped_at = strings.clone(now_str)
		clear_instance_current_task(&inst)
		saved, ok, _ := iface.agent_save_instance(service.agents, inst)
		if ok {
			log_runtime_terminal_transition(saved, prior_runtime, "reap_stale_instances", "last_seen_expired")
			append(&changed, saved)
		} else {
			domain.agent_instance_destroy(&inst)
		}
	}
	delete(instances)
	if len(changed) == 0 {
		delete(changed)
		return nil
	}
	return changed[:]
}

// rfc3339_to_unix_ms parses the hub's canonical "YYYY-MM-DDTHH:MM:SSZ" UTC
// timestamps into unix milliseconds. Returns ok=false for empty/malformed input
// so callers skip rather than misclassify. Only the fixed hub format is handled.
//
// DELEGATES to platform.rfc3339_to_unix_ms (REQ-SHELL-9 boy-scout). The body used to
// live here, duplicated character-for-character in the content package, and a third
// copy was about to be written for the shell-session age reap. It now sits next to
// format_rfc3339_utc, the proc that produces the strings it reads. Kept as a named
// wrapper rather than deleted so this package's callers and tests are unaffected.
rfc3339_to_unix_ms :: proc(s: string) -> (i64, bool) {
	return platform.rfc3339_to_unix_ms(s)
}

// days_from_civil returns days since 1970-01-01 for a proleptic Gregorian date.
// Delegates for the same reason as above; the algorithm lives in platform.
days_from_civil :: proc(y_in, m, d: int) -> int {
	return platform.days_from_civil(y_in, m, d)
}


update_private_chain_coordinator :: proc(service: ^Agent_Service, inst: domain.Agent_Instance) {
	if service.taskchains == nil || inst.chain_id == "" do return
	chain, ok, _ := iface.taskchain_get_chain(service.taskchains, domain.Task_Chain_ID(inst.chain_id))
	if !ok || chain.owner_user_id != inst.owner_user_id || chain.coordinator_agent_instance_id != "" do return
	chain.coordinator_agent_instance_id = inst.agent_instance_id
	chain.updated_at = inst.updated_at
	_, _, _ = iface.taskchain_save_chain(service.taskchains, chain)
}

project_has_coordinator_error :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Conflict, "this project already has a coordinator; open its chat instead", `{"code":"project_has_coordinator"}`)
}

// check_project_coordinator_launch refuses before anything is saved. A project
// coordinator starts its own home chain, so it never joins an existing one.
check_project_coordinator_launch :: proc(service: ^Agent_Service, owner: domain.User_ID, input: Create_Instance_Input) -> domain.Domain_Error {
	if input.project_id == "" do return domain.domain_error(.Validation_Failed, "project_id is required for a project coordinator")
	if input.chain_id != "" do return domain.domain_error(.Validation_Failed, "a project coordinator starts its own chain; do not name one")
	project, ok, err := iface.project_get(service.projects, input.project_id)
	if !ok do return err
	if project.owner_user_id != owner do return domain.domain_error(.Not_Found, "project not found")
	if domain.project_is_conversation(project) do return domain.domain_error(.Validation_Failed, "chats without a project have no coordinator")
	if project.state != .Active do return domain.domain_error(.Conflict, "an archived project cannot start a coordinator")
	if project.coordinator_agent_instance_id != "" do return project_has_coordinator_error()
	return {}
}

// instance_coordinates_project: the instance is its project's own coordinator.
instance_coordinates_project :: proc(service: ^Agent_Service, inst: domain.Agent_Instance) -> bool {
	if service == nil || service.projects == nil || inst.project_id == "" do return false
	project, ok, _ := iface.project_get(service.projects, inst.project_id)
	return ok && project.owner_user_id == inst.owner_user_id && project.coordinator_agent_instance_id == inst.agent_instance_id
}

resolve_instance_chain :: proc(service: ^Agent_Service, owner: domain.User_ID, chain_id: string, default_title: string) -> (string, bool, domain.Domain_Error) {
	if service.taskchains == nil do return "", false, domain.domain_error(.Internal_Error, "taskchain repository is not configured")
	if chain_id != "" {
		chain, ok, err := iface.taskchain_get_chain(service.taskchains, domain.Task_Chain_ID(chain_id))
		if !ok do return "", false, err
		if chain.owner_user_id != owner do return "", false, domain.domain_error(.Not_Found, "task chain not found")
		return string(chain.chain_id), true, domain.Domain_Error{}
	}
	now := platform.clock_now(service.clock)
	title := strings.trim_space(default_title); if title == "" do title = "Private conversation"
	chain := domain.Task_Chain{chain_id = domain.Task_Chain_ID(platform.generate_id(service.ids, "chain_")), owner_user_id = owner, title = title, publish_state = .Published, status = .Active, kind = domain.CHAIN_KIND_MIXED_WORK, last_activity_at = now, title_source = "default", created_at = now, updated_at = now, published_at = now}
	created, saved, save_err := iface.taskchain_save_chain(service.taskchains, chain)
	if !saved do return "", false, save_err
	return string(created.chain_id), true, domain.Domain_Error{}
}

ensure_instance_conversation :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, default_title: string = "") -> (domain.Chat_Conversation, bool, domain.Domain_Error) {
	if service.content == nil do return domain.Chat_Conversation{}, false, domain.domain_error(.Internal_Error, "content repository is not configured")
	// Indexed owner+instance lookup: a capped owner-wide page missed older
	// conversations and created a duplicate for the same instance.
	c, found, lookup_err := iface.content_conversation_by_instance(service.content, inst.owner_user_id, inst.agent_instance_id)
	if !found && lookup_err.code != .Not_Found do return domain.Chat_Conversation{}, false, lookup_err
	if found {
		if c.agent_id != inst.agent_id do return domain.Chat_Conversation{}, false, domain.domain_error(.Conflict, "conversation agent binding is inconsistent")
		if c.chain_id != inst.chain_id do return domain.Chat_Conversation{}, false, domain.domain_error(.Conflict, "conversation chain binding is inconsistent")
		if inst.conversation_id != "" && c.conversation_id != inst.conversation_id do return domain.Chat_Conversation{}, false, domain.domain_error(.Conflict, "conversation identity is inconsistent")
		return c, true, domain.Domain_Error{}
	}
	now := platform.clock_now(service.clock)
	conv_id := inst.conversation_id; if conv_id == "" do conv_id = platform.generate_id(service.ids, "chat_")
	// Never emit a raw agt_ id as a title: prefer the supplied default title
	// ("<agent-name> #<n>"), falling back to the agent's display name.
	title := strings.trim_space(default_title)
	if title == "" do title = strings.trim_space(inst.display_name)
	if title == "" do title = agent_display_name_for_id(service, inst.owner_user_id, inst.agent_id)
	conv := domain.Chat_Conversation{conversation_id = conv_id, owner_user_id = inst.owner_user_id, agent_id = inst.agent_id, agent_instance_id = inst.agent_instance_id, project_id = inst.project_id, chain_id = inst.chain_id, title = title, last_activity_at = now, title_source = "default", created_at = now, updated_at = now}
	return iface.content_save_conversation(service.content, conv)
}

agent_display_name_for_id :: proc(service: ^Agent_Service, owner: domain.User_ID, agent_id: string) -> string {
	fallback := strings.trim_space(agent_id)
	if service != nil && service.agents != nil && strings.trim_space(agent_id) != "" {
		if agent, ok, _ := iface.agent_get(service.agents, agent_id); ok && agent.owner_user_id == owner {
			if name := strings.trim_space(agent.name); name != "" do return name
			if slug := strings.trim_space(agent.slug); slug != "" do return slug
		}
	}
	return fallback
}

// default_title_for_agent mints the per-agent global counter and returns a
// default per-run title of the form "<agent-name> #<n>". The agent name never
// falls back to a raw agt_ id; if the display name is empty it uses "Agent".
default_title_for_agent :: proc(service: ^Agent_Service, owner: domain.User_ID, agent: domain.Agent) -> string {
	name := strings.trim_space(agent.name)
	if name == "" do name = strings.trim_space(agent.slug)
	if name == "" do name = "Agent"
	now := platform.clock_now(service.clock)
	n, ok, _ := iface.agent_next_title_counter(service.agents, agent.agent_id, owner, now)
	if !ok || n <= 0 do return name
	return fmt.tprintf("%s #%d", name, n)
}

// Result strings borrow the inputs or context.temp_allocator; do not free them.
resolve_provider_model :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, agent_id, bridge_id: string, req: Run_Request) -> (domain.Resolved_Provider_Model, bool, domain.Domain_Error) {
	agent, ok, err := get_agent(service, auth, agent_id)
	if !ok do return domain.Resolved_Provider_Model{}, false, err
	ps:=agent_placement(service)
 return agent_launchable(&ps,agent_id,bridge_id,req.provider,req.model,req.provider_profile)
}

// Result strings borrow the inputs or context.temp_allocator; do not free them.
validate_pinned_provider_model :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, inst: domain.Agent_Instance, provider, model: string) -> (domain.Resolved_Provider_Model, bool, domain.Domain_Error) {
	agent, ok, err := get_agent(service, auth, inst.agent_id)
	if !ok do return domain.Resolved_Provider_Model{}, false, err
	if agent.owner_user_id != inst.owner_user_id do return domain.Resolved_Provider_Model{}, false, domain.domain_error(.Not_Found, "agent not found")
	resolved_provider := provider if strings.trim_space(provider) != "" else inst.provider
	resolved_model := model if strings.trim_space(model) != "" else inst.model
	ps:=agent_placement(service)
	resolved, eligible, launch_err := agent_launchable(&ps,inst.agent_id,inst.bridge_id,resolved_provider,resolved_model,inst.provider_profile if resolved_provider==inst.provider else "")
	if !eligible do return {}, false, launch_err
	if denied := validate_runtime_policy(service, inst, inst.bridge_id, resolved_provider, resolved_model, resolved.model); denied.code != .None do return {}, false, denied
	return resolved, true, {}
}

// Transitional wrapper: T4 redirects task consumers and deletes this.
// Retains the old borrowed result contract, including for callers discarding it.
validate_provider_model_intersection :: proc(service: ^Agent_Service, bridge_id, provider, model: string, profile_id: string = "") -> (domain.Resolved_Provider_Model,bool,domain.Domain_Error) {
 ps:=agent_placement(service)
 return agent_launchable(&ps,"",bridge_id,provider,model,profile_id)
}

agent_placement :: proc(service: ^Agent_Service) -> placement.Service {
 ps:=new(provider_service.Provider_Service,context.temp_allocator)
 ps^={repo=service.providers,bridges=service.bridges}
 out := placement.Service{bridges=service.bridges,agents=service.agents,providers=ps,registry=service.bridge_runtime_registry,entitlements=service.entitlements}
 if service.remote_bridges != nil {
  out.remote_bridges = service.remote_bridges.repo
  out.admission, out.admission_ctx = remote_admission, service.remote_bridges
 }
 return out
}

// remote_admission adapts remote_bridge.admission to placement's seam (C4.1).
remote_admission :: proc(ctx: rawptr, owner: string) -> (bool, string) {
	a, err := remote_bridge_service.admission((^remote_bridge_service.Service)(ctx), domain.User_ID(owner))
	if err.code != .None do return false, "" // fail closed: an unknown refusal
	return a.ok, a.reason
}


// validate_launch_project applies the launch-time project rule (owned by the
// caller, active, path resolvable for bridge_id) without creating anything, so
// chain-create adapters can reject a bad project_id before the chain row,
// coordinator instance or runtime reservation exist. It is the same rule
// prepare_instance enforces later through resolve_project_path_for_launch.
validate_launch_project :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, project_id: domain.Project_ID, bridge_id: string) -> domain.Domain_Error {
	if project_id == "" do return domain.Domain_Error{}
	owner, owner_ok, owner_err := ownership.owner_from_auth(auth)
	if !owner_ok do return owner_err
	_, ok, err := resolve_project_path_for_launch(service, owner, project_id, strings.trim_space(bridge_id))
	if !ok do return err
	return domain.Domain_Error{}
}

resolve_project_path_for_launch :: proc(service: ^Agent_Service, owner: domain.User_ID, project_id: domain.Project_ID, bridge_id: string) -> (string, bool, domain.Domain_Error) {
	if service.projects == nil do return "", false, domain.domain_error(.Internal_Error, "project repository is not configured")
	project, ok, err := iface.project_get(service.projects, project_id)
	if !ok do return "", false, err
	if project.owner_user_id != owner do return "", false, domain.domain_error(.Not_Found, "project not found")
	if project.state != .Active do return "", false, domain.domain_error(.Conflict, "archived projects cannot be used for launches")
	path, path_ok, path_err := iface.project_get_bridge_path(service.projects, project.project_id, bridge_id)
	if path_ok && strings.trim_space(path.path) != "" do return path.path, true, domain.Domain_Error{}
	if !path_ok && path_err.code != .Not_Found do return "", false, path_err
	// REQ-PROJ-FALLBACK-1: an absent or empty per-Bridge override inherits the
	// project's default path instead of preventing the launch.
	if strings.trim_space(project.default_path) != "" do return project.default_path, true, domain.Domain_Error{}
	// No folder: the project lives in its repos. The Bridge resolves the
	// primary repo to a checkout on its machine at launch.
	if repo, has, rerr := project_primary_repo(service, owner, project); has {
		return domain.project_repo_launch_path(repo), true, domain.Domain_Error{}
	} else if rerr.code != .None {
		return "", false, rerr
	}
	// Neither: a project needs only a name. Its agents launch in their own run
	// directory and set the folder or repository on each task chain.
	return "", true, domain.Domain_Error{}
}

repo_url_identity :: proc(norm: string) -> string {
	if i := strings.index(norm, "://"); i >= 0 do return norm[i + 3:]
	return norm
}

// project_primary_repo is the repo the project's repo URL names, else its
// oldest linked repo.
project_primary_repo :: proc(service: ^Agent_Service, owner: domain.User_ID, project: domain.Project) -> (domain.Repo, bool, domain.Domain_Error) {
	if service.delivery_repos == nil || service.delivery_repos.list_repos == nil do return {}, false, {}
	repos, err := service.delivery_repos.list_repos(service.delivery_repos.ctx, string(owner), string(project.project_id))
	if err.code != .None do return {}, false, err
	// https and ssh spellings of one remote name the same repo.
	if named := repo_url_identity(libvcs.normalize_repo_url(project.repo_url)); named != "" {
		for r in repos do if repo_url_identity(r.remote_url_norm) == named do return r, true, {}
	}
	best := -1
	for r, i in repos {
		if best < 0 || r.created_at < repos[best].created_at || (r.created_at == repos[best].created_at && r.repo_id < repos[best].repo_id) do best = i
	}
	if best < 0 do return {}, false, {}
	return repos[best], true, {}
}

publish_state_string :: proc(state: domain.Publish_State) -> string { if state == .Published do return "published"; return "draft" }
chain_status_string :: proc(status: domain.Task_Chain_Status) -> string { if status == .Completed do return "completed"; if status == .Cancelled do return "cancelled"; if status == .Archived do return "archived"; return "active" }
json_or_empty_array :: proc(value: string) -> string { if strings.trim_space(value) == "" do return "[]"; return value }

// clear_instance_current_task drops an instance's persisted current_task pointer
// in place. Used by the runtime projection when an instance reaches a terminal
// runtime state (stopped/unreachable/failed) so the dashboard does not show a
// stale focus for an agent that is gone.
clear_instance_current_task :: proc(inst: ^domain.Agent_Instance) {
	if inst == nil do return
	inst.current_task_id = ""
	inst.current_task_role = .None
}

runtime_expected_active :: proc(runtime_status: string) -> bool {
	// "blocked" is active-but-not-ready: the wrapper is alive (still heartbeating),
	// so the instance counts as live and must not be reaped, but its startup_status
	// projects to startup_blocked rather than ready.
	for status in RUNTIME_EXPECTED_ACTIVE_STATUSES do if runtime_status == status do return true
	return false
}

// Statuses runtime_expected_active accepts; list_instances_filtered sends them to SQL.
RUNTIME_EXPECTED_ACTIVE_STATUSES := [?]string{"launching", "starting", "running", "idle", "busy", "stopping", "blocked"}

string_slice_contains :: proc(values: []string, needle: string) -> bool {
	for value in values { if strings.trim_space(value) == needle do return true }
	return false
}

launch_command_json :: proc(command_id: string, inst: domain.Agent_Instance) -> string {
	return launch_command_json_full(nil, command_id, inst)
}

// launch_command_json_full builds the enriched launch_agent WS payload. Beyond
// the routing fields it carries the per-instance DESCRIPTOR the bridge needs to
// (a) form the (agent_id, role, provider, project_id) key for the conditional
// bootstrap-manifest GET and (b) render the AGENTS.md header + coordinator wiring
// locally — WITHOUT the bridge querying hub chains/agents tables. When `service`
// is nil (or lookups fail) the descriptor fields degrade to empty strings and the
// role defaults to "worker"; the routing fields are always present.
launch_command_json_full :: proc(service: ^Agent_Service, command_id: string, inst: domain.Agent_Instance, lease: ^Start_Lease = nil) -> string {
	role := "worker"
	coordinator_id := ""
	chain_title := ""
	agent_name := ""
	// REQ-EXT-PERM-2: the instance override wins over the agent's mode.
	permission_mode := domain.agent_instance_effective_permission_mode(inst)
	if service != nil {
		if service.taskchains != nil && inst.chain_id != "" {
			if chain, chain_ok, _ := iface.taskchain_get_chain(service.taskchains, domain.Task_Chain_ID(inst.chain_id)); chain_ok {
				coordinator_id = chain.coordinator_agent_instance_id
				chain_title = chain.title
				if chain.coordinator_agent_instance_id == inst.agent_instance_id do role = "coordinator"
			}
		}
		if service.agents != nil && inst.agent_id != "" {
			if agent, agent_ok, _ := iface.agent_get(service.agents, inst.agent_id); agent_ok {
				agent_name = agent.name
				permission_mode = domain.effective_permission_mode(inst.permission_mode, agent.permission_mode)
			}
		}
	}
	if lease != nil {
		role = lease.role
		if lease.permission_mode != "" do permission_mode = lease.permission_mode
	}
	b := strings.builder_make()
	strings.write_string(&b, "{\"type\":\"launch_agent\",\"protocol_version\":1,\"message_id\":\""); write_service_json_string(&b, strings.concatenate({"msg_", command_id}))
	strings.write_string(&b, "\",\"command_id\":\""); write_service_json_string(&b, command_id)
	strings.write_string(&b, "\",\"payload\":{\"agent_instance_id\":\""); write_service_json_string(&b, inst.agent_instance_id)
	if lease != nil {
		strings.write_string(&b, "\",\"task_id\":\""); write_service_json_string(&b, lease.task_id)
	}
	strings.write_string(&b, "\",\"agent_id\":\""); write_service_json_string(&b, inst.agent_id)
	strings.write_string(&b, "\",\"agent_name\":\""); write_service_json_string(&b, agent_name)
	strings.write_string(&b, "\",\"display_name\":\""); write_service_json_string(&b, inst.display_name)
	strings.write_string(&b, "\",\"role\":\""); write_service_json_string(&b, role)
	strings.write_string(&b, "\",\"coordinator_agent_instance_id\":\""); write_service_json_string(&b, coordinator_id)
	strings.write_string(&b, "\",\"chain_title\":\""); write_service_json_string(&b, chain_title)
	strings.write_string(&b, "\",\"project_id\":\""); write_service_json_string(&b, string(inst.project_id))
	strings.write_string(&b, "\",\"project_path\":\""); write_service_json_string(&b, inst.project_path)
	strings.write_string(&b, "\",\"chain_id\":\""); write_service_json_string(&b, inst.chain_id)
	strings.write_string(&b, "\",\"conversation_id\":\""); write_service_json_string(&b, inst.conversation_id)
	strings.write_string(&b, "\",\"provider\":\""); write_service_json_string(&b, inst.provider)
	strings.write_string(&b, "\",\"provider_profile\":\""); write_service_json_string(&b, domain.profile_effective_id(inst.provider,inst.provider_profile))
	write_launch_transport_json(&b,service,inst)
	strings.write_string(&b, "\",\"model\":\""); write_service_json_string(&b, inst.model)
	strings.write_string(&b, "\",\"launch_epoch\":\""); write_service_json_string(&b, inst.launch_epoch)
	strings.write_string(&b, "\",\"run_count\":"); strings.write_string(&b, fmt.tprintf("%d", inst.run_count))
	// REQ-EXT-PERM-2: "ask" makes the bridge launch without the catalog yolo flags.
	strings.write_string(&b, ",\"permission_mode\":\""); write_service_json_string(&b, permission_mode)
	// REQ-SBX-1/2: "sandbox" makes the bridge launch through its sandbox launcher
	// or fail closed; it never falls back to the host.
	// Omitted for host launches so existing (and old-bridge) launch bytes stay unchanged.
	if mode := instance_execution_mode(service, inst); mode != domain.EXECUTION_MODE_HOST {
		strings.write_string(&b, "\",\"execution_mode\":\""); write_service_json_string(&b, mode)
	}
	token := instance_assertion_token(inst); defer delete(token)
	strings.write_string(&b, "\",\"instance_token\":\""); write_service_json_string(&b, token)
	strings.write_byte(&b, '"')
	// The project's own coordinator runs many chains (bootstrap section).
	if role == "coordinator" && instance_coordinates_project(service, inst) do strings.write_string(&b, ",\"project_coordinator\":true")
	strings.write_string(&b, ",\"bootstrap_url\":\"/api/v1/bridge/agent-instances/"); write_service_json_string(&b, inst.agent_instance_id)
	strings.write_string(&b, "/bootstrap\"")
	if lease != nil {
		if lease.lease_id != "" {
			strings.write_string(&b, ",\"lease_id\":\""); write_service_json_string(&b, lease.lease_id); strings.write_byte(&b, '"')
		}
		if strings.has_prefix(strings.trim_space(lease.pack_json), "{") {
			strings.write_string(&b, ",\"pack\":"); strings.write_string(&b, strings.trim_space(lease.pack_json))
		}
	}
	strings.write_string(&b, "}}")
	return strings.to_string(b)
}

// The one stop command builder: every agent stop the Hub sends is built here.
stop_command_json :: proc(command_id, instance_id: string, reason: Stop_Reason, force: bool = false, expected_pid: int = 0, expected_run_count := -1) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "{\"type\":\"stop_agent\",\"protocol_version\":1,\"message_id\":\"msg_"); write_service_json_string(&b, command_id)
	strings.write_string(&b, "\",\"command_id\":\""); write_service_json_string(&b, command_id)
	strings.write_string(&b, "\",\"payload\":{\"agent_instance_id\":\""); write_service_json_string(&b, instance_id)
	strings.write_string(&b, "\",\"reason\":\""); write_service_json_string(&b, string(reason))
	strings.write_string(&b, "\",\"grace_seconds\":"); strings.write_string(&b, "0" if force else "10")
	strings.write_string(&b, ",\"force\":"); strings.write_string(&b, "true" if force else "false")
	if expected_pid > 0 do strings.write_string(&b, fmt.tprintf(",\"expected_process_pid\":%d", expected_pid))
	if expected_run_count >= 0 do strings.write_string(&b, fmt.tprintf(",\"expected_run_count\":%d", expected_run_count))
	strings.write_string(&b, "}}")
	return strings.to_string(b)
}

// Wake_Agent_Run_Entry is one instance the bridge SHOULD have running for a chain:
// the agent instance, the task it is focused on, and its action role ("worker" or
// "reviewer"). Coordinators are never emitted (the reconcile pass excludes them).
Wake_Agent_Run_Entry :: struct {
	effective_transport, catalog_etag, launch_epoch: string,
	provider_profile:string,
	run_count:         int,
	agent_instance_id: string,
	task_id:           string,
	role:              string,
	provider:          string,
	model:              string,
	// REQ-37: enriched descriptor (parity with launch_command_json_full) so the
	// bridge's wake path forms the (agent_id, role, provider, project) key and takes
	// the full agent-keyed template bootstrap instead of the header-only instance
	// fallback (which, post BT-6, carries only the 6-line header). agent_id is the
	// load-bearing field; without it the bridge cannot fetch the template manifest.
	agent_id:          string,
	agent_name:        string,
	chain_id:          string,
	chain_title:       string,
	coordinator_id:    string,
	project_id:        string,
	project_path:      string,
	// Task System v2: the lease this run entry delivers and its context pack
	// (a JSON object, emitted verbatim). Empty for non-lease wakes.
	lease_id:          string,
	pack_json:         string,
	// REQ-EXT-PERM-2: the durable agent's permission mode ("yolo" | "ask");
	// omitted when empty so the bridge keeps the yolo launch.
	permission_mode:   string,
	// REQ-SBX-2: "sandbox" makes the bridge refuse unless it can sandbox; omitted
	// when empty or "host".
	execution_mode:    string,
	// T8: "nudge" when the instance is already running on the same
	// provider/model: the bridge keeps the child (same run_count), refreshes
	// TASK.md and types a `lease next` nudge instead of killing and
	// re-bootstrapping it. Empty (omitted) = launch/restart as before.
	deliver:           string,
}

// wake_agent_command_json builds the ephemeral-lifecycle push the reconcile pass
// sends to a bridge (REQ-10): the run[] entries name the non-coordinator agents that
// should be running (started fresh, or restarted) and stop[] names the agent
// instances that should be stopped (were running, task no longer actionable). One
// command is sent per (chain × bridge). Shape:
//   {"type":"wake_agent","protocol_version":1,"command_id":"<id>","chain_id":"<id>","payload":{"run":[{"agent_instance_id":"..","task_id":"..","role":"..","provider":"..","model":".."}],"stop":["..",..]}}
// command_id is required: wake_agent is a queued command on the bridge, and the
// bridge's dispatcher rejects queued commands without one (missing_command_id).
// provider/model are optional per entry (omitted when empty) so the bridge restarts
// the instance on its saved provider/model rather than the bridge defaults (REQ-33).
wake_agent_command_json :: proc(command_id, chain_id: string, run: []Wake_Agent_Run_Entry, stop: []string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "{\"type\":\"wake_agent\",\"protocol_version\":1,\"command_id\":\""); write_service_json_string(&b, command_id)
	strings.write_string(&b, "\",\"chain_id\":\""); write_service_json_string(&b, chain_id)
	strings.write_string(&b, "\",\"payload\":{\"run\":[")
	for entry, i in run {
		if i > 0 do strings.write_string(&b, ",")
		strings.write_string(&b, "{\"agent_instance_id\":\""); write_service_json_string(&b, entry.agent_instance_id)
		strings.write_string(&b, "\",\"task_id\":\""); write_service_json_string(&b, entry.task_id)
		strings.write_string(&b, "\",\"role\":\""); write_service_json_string(&b, entry.role)
		strings.write_string(&b, "\"")   // close role value
		// provider/model are emitted only when non-empty so an old bridge that
		// ignores them, and a hub restarting an instance with no saved values,
		// both keep the previous "fall back to bridge defaults" behavior.
		if entry.provider != "" {
			strings.write_string(&b, ",\"provider\":\""); write_service_json_string(&b, entry.provider); strings.write_string(&b, "\"")
		}
		strings.write_string(&b,",\"effective_transport\":\"");write_service_json_string(&b,contracts.runtime_transport_or_pty(entry.effective_transport));strings.write_byte(&b,'"')
		strings.write_string(&b,",\"catalog_etag\":\"");write_service_json_string(&b,entry.catalog_etag);strings.write_byte(&b,'"')
		strings.write_string(&b,",\"launch_epoch\":\"");write_service_json_string(&b,entry.launch_epoch);strings.write_byte(&b,'"')
		if entry.provider_profile!="" {
			strings.write_string(&b,",\"provider_profile\":\"");write_service_json_string(&b,entry.provider_profile);strings.write_byte(&b,'"')
		}
		if entry.model != "" {
			strings.write_string(&b, ",\"model\":\""); write_service_json_string(&b, entry.model); strings.write_string(&b, "\"")
		}
		// REQ-37: enriched descriptor fields (same JSON keys as launch_command_json_full)
		// so the bridge takes the full agent-keyed template bootstrap. Emitted only when
		// non-empty; an old bridge ignores unknown keys and keeps its prior behavior.
		if entry.agent_id != "" {
			strings.write_string(&b, ",\"agent_id\":\""); write_service_json_string(&b, entry.agent_id); strings.write_string(&b, "\"")
		}
		if entry.agent_name != "" {
			strings.write_string(&b, ",\"agent_name\":\""); write_service_json_string(&b, entry.agent_name); strings.write_string(&b, "\"")
		}
		if entry.chain_id != "" {
			strings.write_string(&b, ",\"chain_id\":\""); write_service_json_string(&b, entry.chain_id); strings.write_string(&b, "\"")
		}
		if entry.chain_title != "" {
			strings.write_string(&b, ",\"chain_title\":\""); write_service_json_string(&b, entry.chain_title); strings.write_string(&b, "\"")
		}
		if entry.coordinator_id != "" {
			strings.write_string(&b, ",\"coordinator_agent_instance_id\":\""); write_service_json_string(&b, entry.coordinator_id); strings.write_string(&b, "\"")
		}
		if entry.project_id != "" {
			strings.write_string(&b, ",\"project_id\":\""); write_service_json_string(&b, entry.project_id); strings.write_string(&b, "\"")
		}
		if entry.project_path != "" {
			strings.write_string(&b, ",\"project_path\":\""); write_service_json_string(&b, entry.project_path); strings.write_string(&b, "\"")
		}
		if entry.lease_id != "" {
			strings.write_string(&b, ",\"lease_id\":\""); write_service_json_string(&b, entry.lease_id); strings.write_string(&b, "\"")
		}
		if entry.permission_mode != "" {
			strings.write_string(&b, ",\"permission_mode\":\""); write_service_json_string(&b, entry.permission_mode); strings.write_string(&b, "\"")
		}
		if entry.execution_mode != "" && entry.execution_mode != domain.EXECUTION_MODE_HOST {
			strings.write_string(&b, ",\"execution_mode\":\""); write_service_json_string(&b, entry.execution_mode); strings.write_string(&b, "\"")
		}
		strings.write_string(&b, ",\"run_count\":"); strings.write_string(&b, fmt.tprintf("%d", entry.run_count))
		if entry.deliver != "" {
			strings.write_string(&b, ",\"deliver\":\""); write_service_json_string(&b, entry.deliver); strings.write_string(&b, "\"")
		}
		if strings.has_prefix(strings.trim_space(entry.pack_json), "{") {
			strings.write_string(&b, ",\"pack\":"); strings.write_string(&b, strings.trim_space(entry.pack_json))
		}
		strings.write_string(&b, "}")   // close entry object
	}
	strings.write_string(&b, "],\"stop\":[")
	for id, i in stop {
		if i > 0 do strings.write_string(&b, ",")
		strings.write_string(&b, "\""); write_service_json_string(&b, id); strings.write_string(&b, "\"")
	}
	strings.write_string(&b, "]}}")
	return strings.to_string(b)
}

write_service_json_string :: proc(b: ^strings.Builder, value: string) {
	contracts.write_json_string(b, value)
}

bootstrap_fragment_hash :: proc(body: string) -> string {
	buf: [32]byte
	hash.hash_string_to_buffer(.SHA256, body, buf[:])
	hex_str := hex.encode(buf[:])
	defer delete(hex_str)
	return strings.concatenate({"sha256:", string(hex_str)})
}

// BT-2: the single static AGENTS.md template. All static prose is inline; the
// bridge substitutes {scalar} placeholders and evaluates the three role blocks
// {{#is_coordinator}}/{{#is_worker}}/{{#is_reviewer}}. Served as a
// content-addressed blob in the manifest (kind=AGENTS_TEMPLATE) so an unchanged
// template skips re-transfer, exactly like every fragment blob. F11: bridges
// render from their own compiled copy (contracts) and only compare this hash.
BOOTSTRAP_AGENTS_TEMPLATE :: contracts.AGENT_SCAFFOLD_AGENTS_TEMPLATE
BOOTSTRAP_BOT_AGENTS_TEMPLATE :: contracts.AGENT_SCAFFOLD_BOT_AGENTS_TEMPLATE

// Bootstrap_Variable is one DB-derived value the hub serves individually so the
// bridge can substitute it into the template. `value` is inlined in the manifest
// (the strings are tiny) AND the value is pushed into the fragment cache under
// `hash` so a bridge that prefers a per-hash blob GET can still fetch it. `hash`
// feeds the manifest version so a changed value re-bases the ETag.
Bootstrap_Variable :: struct {
	name:  string,
	value: string,
	hash:  string,
}

// bootstrap_build_project_variables produces the five project_* variables in a
// FIXED order (always all five, even when empty, for a deterministic version and
// explicit empty substitution). Each value is hashed + cached. BT-2a appends the
// identity variables (template_persona/template_instructions/agent_instructions)
// onto the slice this returns.
bootstrap_build_project_variables :: proc(project_name, project_path, project_repo, project_vcs, project_desc: string) -> [dynamic]Bootstrap_Variable {
	vars := make([dynamic]Bootstrap_Variable)
	add :: proc(vars: ^[dynamic]Bootstrap_Variable, name, value: string) {
		h := bootstrap_fragment_hash(value)
		hub_fragment_cache_put(h, value)
		append(vars, Bootstrap_Variable{name = name, value = value, hash = h})
	}
	add(&vars, "project_name", project_name)
	add(&vars, "project_path", project_path)
	add(&vars, "project_repo", project_repo)
	add(&vars, "project_vcs", project_vcs)
	add(&vars, "project_description", project_desc)
	return vars
}

// bootstrap_append_identity_variables appends the three identity variables
// (BT-2a) onto a variable slice in FIXED order: template_persona,
// template_instructions, agent_instructions. Each is hashed + cached. The bridge
// substitutes them into the template's {template_persona}/{template_instructions}/
// {agent_instructions} slots; the template's static ### Persona / ### Instructions
// headings + the approved persona->template_instructions->agent_instructions
// order live in bootstrap_agents.md (BT-1 §2.1). Empty values are still emitted
// (deterministic version + explicit empty substitution; a stray empty heading is
// acceptable per the approved design).
bootstrap_append_identity_variables :: proc(vars: ^[dynamic]Bootstrap_Variable, template_persona, template_instructions, agent_instructions: string) {
	add :: proc(vars: ^[dynamic]Bootstrap_Variable, name, value: string) {
		h := bootstrap_fragment_hash(value)
		hub_fragment_cache_put(h, value)
		append(vars, Bootstrap_Variable{name = name, value = value, hash = h})
	}
	add(vars, "template_persona", template_persona)
	add(vars, "template_instructions", template_instructions)
	add(vars, "agent_instructions", agent_instructions)
}

// Skill_Manifest_Item is one skill entry in the manifest skills[] array: the
// slug (name) plus the content-addressed hash the bridge fetches + caches.
Skill_Manifest_Item :: struct {
	name: string,
	hash: string,
}

// bootstrap_append_static_skills appends the compile-time static skill set
// (contracts.AGENT_SCAFFOLD_SKILLS, generated by tools/gen_static_skills from src/prompts/skills/)
// to skills_list. BT-6: the SAME set goes to EVERY agent — no role gating — so
// the hashes are identical across agents and dedupe in the bridge cache. Each
// entry is hashed + cached under that hash so the existing /blobs/<hash> path
// serves it, exactly like the former hardcoded skill procs did.
bootstrap_append_static_skills :: proc(skills_list: ^[dynamic]Skill_Manifest_Item) {
	for s in contracts.AGENT_SCAFFOLD_SKILLS {
		hash := bootstrap_fragment_hash(s.content)
		hub_fragment_cache_put(hash, s.content)
		append(skills_list, Skill_Manifest_Item{name = s.slug, hash = hash})
	}
}

// bootstrap_template_hash hashes the template body and caches it under that hash
// so the existing /blobs/<hash> path serves it. Returns the hash.
bootstrap_template_hash :: proc(template_id: string) -> string {
	body := contracts.agent_scaffold_agents_template(template_id)
	h := bootstrap_fragment_hash(body)
	hub_fragment_cache_put(h, body)
	return h
}

// bootstrap_write_template_and_variables_json appends the `template` object and
// the `variables` array to a manifest builder. Shared by both hub render paths
// so the contract is identical (BT-2). Caller writes the leading comma context.
bootstrap_write_template_and_variables_json :: proc(b: ^strings.Builder, template_hash: string, vars: []Bootstrap_Variable) {
	strings.write_string(b, ",\"template\":{\"kind\":\"AGENTS_TEMPLATE\",\"hash\":\"")
	write_service_json_string(b, template_hash)
	strings.write_string(b, "\"},\"variables\":[")
	for v, i in vars {
		if i > 0 do strings.write_byte(b, ',')
		strings.write_string(b, "{\"name\":\""); write_service_json_string(b, v.name)
		strings.write_string(b, "\",\"hash\":\""); write_service_json_string(b, v.hash)
		strings.write_string(b, "\",\"value\":\""); write_service_json_string(b, v.value)
		strings.write_string(b, "\"}")
	}
	strings.write_string(b, "]")
}

// bootstrap_template_identity_fields fetches the agent's template persona +
// instructions for the identity fragment. Returns empty strings when the agent
// has no template or the lookup misses (miss treated as empty, never an error).
// Built-in templates resolve to their compiled-in src/templates/*.md content so
// rows seeded by older migrations cannot shadow the current text.
bootstrap_template_identity_fields :: proc(service: ^Agent_Service, agent: domain.Agent) -> (persona: string, instructions: string) {
	if strings.trim_space(agent.template_id) == "" do return "", ""
	if builtin, ok := domain.builtin_template(agent.template_id); ok do return builtin.persona, builtin.instructions
	if service == nil || service.content == nil do return "", ""
	tmpl, ok, _ := iface.content_get_template(service.content, agent.template_id)
	if !ok do return "", ""
	return tmpl.persona, tmpl.instructions
}

bootstrap_bridge_structured_skills :: proc(service: ^Agent_Service, bridge_id: string) -> bool {
	structured, _ := bootstrap_bridge_skill_features(service, bridge_id)
	return structured
}

// bootstrap_bridge_skill_features reads the bridge's skill features with one
// lookup: dynamic_skill_v2 (structured memory skills) and catalog_skill_v1
// (catalog entries, skills plan §4.1 step 2).
bootstrap_bridge_skill_features :: proc(service: ^Agent_Service, bridge_id: string) -> (structured, catalog: bool) {
	if service == nil || service.bridges == nil do return false, false
	bridge, ok, _ := iface.bridge_get_bridge(service.bridges, bridge_id)
	if !ok do return false, false
	defer domain.bridge_destroy(&bridge)
	return placement.bridge_has_feature(bridge, contracts.BRIDGE_FEATURE_DYNAMIC_SKILL_V2), placement.bridge_has_feature(bridge, contracts.BRIDGE_FEATURE_CATALOG_SKILL_V1)
}

// bootstrap_append_catalog_skills appends the agent's effective catalog skills
// after the static and memory entries (skills plan §4.1), only for a bridge
// advertising catalog_skill_v1. Each entry's hash is the revision's blob_hash;
// the blob is never put in the fragment cache (resolve_single_blob reads it
// from the database). Memory and catalog skills share the per-agent cap
// (§2.5): memory entries are kept and the catalog fills the rest in slug
// order. The returned slice owns the appended strings; free it with
// skill_service.manifest_catalog_skills_destroy after the manifest is written.
bootstrap_append_catalog_skills :: proc(service: ^Agent_Service, skills_list: ^[dynamic]Skill_Manifest_Item, catalog: bool, owner: domain.User_ID, agent: domain.Agent, project_id: domain.Project_ID) -> []skill_service.Catalog_Manifest_Skill {
	if !catalog || service == nil || service.skills == nil do return nil
	memory_count := len(skills_list) - len(contracts.AGENT_SCAFFOLD_SKILLS)
	items, err := skill_service.manifest_catalog_skills(service.skills, domain.Skill_Install_Scope_Set{
		owner_user_id = owner, agent_id = agent.agent_id, template_id = agent.template_id, project_id = string(project_id),
	}, contracts.SKILL_DELIVERED_PER_AGENT_MAX - memory_count)
	if err.code != .None {
		fmt.eprintln("bootstrap manifest: catalog skills unavailable for agent", agent.agent_id, "-", err.message)
		return nil
	}
	for item in items do append(skills_list, Skill_Manifest_Item{name = item.slug, hash = item.blob_hash})
	return items
}

render_skill :: proc(m: domain.Memory, structured := true) -> (string, string) {
	name := bootstrap_skill_name(m)
	content: string
	if structured {
		content = bootstrap_skill_file_content(m, name)
	} else {
		// Old bridges decrypt embedded body tokens but cannot serialize YAML.
		// Keep all frontmatter independent of encrypted or arbitrary user fields.
		content = fmt.aprintf("---\nname: %s\ndescription: %s\nheimdall_managed: true\n---\n\n%s", name, name, m.body)
	}
	return name, content
}

render_header_inline :: proc(agent_name, instance_id, chain_title, chain_id, coordinator_id: string, is_coordinator: bool) -> string {
	b := strings.builder_make()
	fmt.sbprintf(&b, "# Agent bootstrap\n\nAgent: %s\nInstance: %s", agent_name, instance_id)
	if chain_title != "" || chain_id != "" {
		fmt.sbprintf(&b, "\nTask chain: %s (%s)", chain_title, chain_id)
		if is_coordinator {
			strings.write_string(&b, "\nCoordinator: you (coordinator)")
		} else if coordinator_id != "" {
			fmt.sbprintf(&b, "\nCoordinator: %s", coordinator_id)
		}
	}
	return strings.to_string(b)
}

Hub_Fragment_Cache_Entry :: struct {
	hash: string,
	body: string,
}

Hub_Fragment_Cache :: struct {
	entries: map[string]Hub_Fragment_Cache_Entry,
	lock: sync.Mutex,
}

global_hub_fragment_cache: Hub_Fragment_Cache

// Upper bound on distinct cached fragments. The cache previously never evicted,
// so it grew without limit as new content hashes appeared (every skills/manifest
// revision). Fragments are content-addressed and cheap to re-render, so a simple
// capacity cap is safe.
HUB_FRAGMENT_CACHE_MAX :: 512

hub_fragment_cache_put :: proc(hash, body: string) {
	// The cache outlives the request that populates it, so it MUST own its strings
	// on the persistent heap — never on the caller's per-request arena. Previously
	// it stored the caller's pointers verbatim (a use-after-free waiting to happen
	// once callers freed per request) and overwrote entries without freeing the
	// prior body (a leak on every re-render).
	heap := runtime.heap_allocator()
	sync.mutex_lock(&global_hub_fragment_cache.lock)
	defer sync.mutex_unlock(&global_hub_fragment_cache.lock)
	if global_hub_fragment_cache.entries == nil {
		global_hub_fragment_cache.entries = make(map[string]Hub_Fragment_Cache_Entry, heap)
	}
	if prev, ok := global_hub_fragment_cache.entries[hash]; ok {
		delete_key(&global_hub_fragment_cache.entries, hash)
		delete(prev.hash, heap)
		delete(prev.body, heap)
	} else if len(global_hub_fragment_cache.entries) >= HUB_FRAGMENT_CACHE_MAX {
		// Evict one entry (capture first, then mutate — never delete during range).
		evict_key, evict_hash, evict_body: string
		for k, v in global_hub_fragment_cache.entries {
			evict_key, evict_hash, evict_body = k, v.hash, v.body
			break
		}
		delete_key(&global_hub_fragment_cache.entries, evict_key)
		delete(evict_hash, heap)
		delete(evict_body, heap)
	}
	key := strings.clone(hash, heap)
	global_hub_fragment_cache.entries[key] = Hub_Fragment_Cache_Entry{hash = key, body = strings.clone(body, heap)}
}

hub_fragment_cache_get :: proc(hash: string) -> (string, bool) {
	sync.mutex_lock(&global_hub_fragment_cache.lock)
	defer sync.mutex_unlock(&global_hub_fragment_cache.lock)
	if global_hub_fragment_cache.entries == nil do return "", false
	entry, ok := global_hub_fragment_cache.entries[hash]
	if !ok do return "", false
	return entry.body, true
}

bootstrap_manifest_json_for_bridge :: proc(service: ^Agent_Service, owner: domain.User_ID, bridge_id, instance_id: string) -> (string, bool, domain.Domain_Error) {
	inst, ok, err := iface.agent_get_instance(service.agents, instance_id)
	if !ok do return "", false, err
	if inst.bridge_id != bridge_id || inst.owner_user_id != owner do return "", false, domain.domain_error(.Not_Found, "agent instance not found")
	// This read-only bootstrap belongs to the authenticated owning Bridge.
	// A stale lifecycle projection is never launch authorization. A durable
	// explicit stop, unlike the projection, remains an authorization fence.
	if inst.stopped_by == STOPPED_BY_USER do return "", false, domain.domain_error(.Conflict, "agent instance was explicitly stopped")
	agent, agent_ok, agent_err := iface.agent_get(service.agents, inst.agent_id)
	if !agent_ok do return "", false, agent_err
	bridge, bridge_ok, bridge_err := iface.bridge_get_bridge(service.bridges, bridge_id)
	if !bridge_ok do return "", false, bridge_err
	project_name := ""
	project_repo := ""
	project_vcs := ""
	project_desc := ""
	project_path := domain.project_path_display(inst.project_path)
	if inst.project_id != "" && service.projects != nil {
		if project, project_ok, _ := iface.project_get(service.projects, inst.project_id); project_ok {
			project_name = project.name
			project_repo = project.repo_url
			project_vcs = project.vcs_kind
			project_desc = project.description
			// Keep the instance's resolved bridge path, including an intentionally empty path.
		}
	}
	chain := domain.Task_Chain{}
	chain_ok := false
	if inst.chain_id != "" && service.taskchains != nil { chain, chain_ok, _ = iface.taskchain_get_chain(service.taskchains, domain.Task_Chain_ID(inst.chain_id)) }

	header_inline := render_header_inline(agent.name, inst.agent_instance_id, chain.title, string(chain.chain_id), chain.coordinator_agent_instance_id, chain.coordinator_agent_instance_id == inst.agent_instance_id)

	template_persona, template_instructions := bootstrap_template_identity_fields(service, agent)
	is_coordinator := chain_ok && chain.coordinator_agent_instance_id == inst.agent_instance_id

	skills_list := make([dynamic]Skill_Manifest_Item)
	// BT-6: the SAME static skill set goes to every agent (no role gating).
	// contracts.AGENT_SCAFFOLD_SKILLS is generated by tools/gen_static_skills from
	// src/prompts/skills/<slug>/SKILL.md (see contracts/agent_scaffold_skills_gen.odin).
	bootstrap_append_static_skills(&skills_list)
	structured, catalog := bootstrap_bridge_skill_features(service, bridge_id)
	if service != nil && service.content != nil {
		memories, err := iface.content_list_memories(service.content, owner)
		if err.code == .None {
			for m in memories {
				if !bootstrap_memory_applies(m, service, owner, inst) || m.type != .Skill do continue
				name, content := render_skill(m, structured)
				skill_hash := bootstrap_fragment_hash(content)
				hub_fragment_cache_put(skill_hash, content)
				append(&skills_list, Skill_Manifest_Item{name = name, hash = skill_hash})
			}
		}
	}
	catalog_items := bootstrap_append_catalog_skills(service, &skills_list, catalog, owner, agent, inst.project_id)
	defer skill_service.manifest_catalog_skills_destroy(catalog_items)

	// REQ-37 (B1): the instance descriptor the bridge's scheduler wake path reads to
	// build an enriched launch command (it only knows the instance_id locally). role
	// mirrors the wake/launch role vocabulary: coordinator > reviewer (current review
	// focus) > worker.
	instance_role := "worker"
	if is_coordinator {
		instance_role = "coordinator"
	} else if inst.current_task_role == .Review {
		instance_role = "reviewer"
	}

	mem_hash, mem_entries_hash := bootstrap_memory_blob_hashes(service, owner, agent, inst.project_id, inst.bridge_id, &inst)
	defer delete(mem_hash)
	defer delete(mem_entries_hash)

	b := strings.builder_make()
	strings.write_string(&b, "{\"protocol\":2,\"instance\":{\"agent_instance_id\":\"")
	write_service_json_string(&b, inst.agent_instance_id)
	strings.write_string(&b, "\",\"agent_id\":\""); write_service_json_string(&b, agent.agent_id)
	strings.write_string(&b, "\",\"agent_name\":\""); write_service_json_string(&b, agent.name)
	strings.write_string(&b, "\",\"template_id\":\""); write_service_json_string(&b, agent.template_id)
	strings.write_string(&b, "\",\"role\":\""); write_service_json_string(&b, instance_role)
	strings.write_string(&b, "\",\"chain_id\":\""); write_service_json_string(&b, inst.chain_id)
	strings.write_string(&b, "\",\"chain_title\":\""); write_service_json_string(&b, chain.title)
	strings.write_string(&b, "\",\"coordinator_agent_instance_id\":\""); write_service_json_string(&b, chain.coordinator_agent_instance_id)
	strings.write_string(&b, "\",\"project_id\":\""); write_service_json_string(&b, string(inst.project_id))
	strings.write_string(&b, "\",\"conversation_id\":\""); write_service_json_string(&b, inst.conversation_id)
	strings.write_string(&b, "\",\"project_path\":\""); write_service_json_string(&b, inst.project_path)
	// The scheduler wake builds its launch from this descriptor alone, so it must
	// carry the instance's provider/model; without them every wake failed at spawn
	// with provider_missing (REQ-ERR-6).
	strings.write_string(&b, "\",\"provider\":\""); write_service_json_string(&b, inst.provider)
	strings.write_string(&b, "\",\"provider_profile\":\""); write_service_json_string(&b, domain.profile_effective_id(inst.provider,inst.provider_profile))
	write_launch_transport_json(&b,service,inst)
	strings.write_string(&b, "\",\"model\":\""); write_service_json_string(&b, inst.model)
	strings.write_string(&b, "\",\"launch_epoch\":\""); write_service_json_string(&b, inst.launch_epoch)
	strings.write_string(&b, "\",\"run_count\":"); strings.write_string(&b, fmt.tprintf("%d", inst.run_count))
	if inst.stopped_at != "" && inst.stop_reason == "bot_idle" && inst.stopped_by != STOPPED_BY_USER {
		strings.write_string(&b, ",\"bot_idle_restart\":true")
	}
	if is_coordinator && instance_coordinates_project(service, inst) do strings.write_string(&b, ",\"project_coordinator\":true")
	strings.write_string(&b, ",\"permission_mode\":\""); write_service_json_string(&b, domain.effective_permission_mode(inst.permission_mode, agent.permission_mode))
	token := instance_assertion_token(inst); defer delete(token)
	strings.write_string(&b, "\",\"instance_token\":\""); write_service_json_string(&b, token)
	strings.write_string(&b, "\",\"hub_url\":\""); write_service_json_string(&b, bridge.hub_url)
	strings.write_string(&b, "\"},\"files\":[{\"kind\":\"AGENTS_MD\",\"relative_path\":\"AGENTS.md\",\"assembly\":[")

	// BT-6: only the bridge-injected header is carried as an assembly section for
	// the legacy fallback path; the live path renders from the single template
	// blob + variables below. The old per-fragment sections (agent_identity/
	// project/tasks_guidance/role_guidance/memories) are gone.
	strings.write_string(&b, "{\"section\":\"header\",\"inline\":\"")
	write_service_json_string(&b, header_inline)
	strings.write_string(&b, "\"}]},{\"kind\":\"MEMORY_MD\",\"relative_path\":\"MEMORY.md\",\"hash\":\"")
	write_service_json_string(&b, mem_hash)
	bootstrap_write_memory_entries_hash(&b, mem_entries_hash)
	strings.write_string(&b, "\"}]")

	// BT-2/BT-2a: single-template blob + all DB-derived variables (project_* + identity).
	instance_template_hash := bootstrap_template_hash(agent.template_id)
	instance_variables := bootstrap_build_project_variables(project_name, project_path, project_repo, project_vcs, project_desc)
	defer delete(instance_variables)
	bootstrap_append_identity_variables(&instance_variables, template_persona, template_instructions, agent.instructions)
	bootstrap_write_template_and_variables_json(&b, instance_template_hash, instance_variables[:])

	strings.write_string(&b, ",\"skills\":[")
	for item, i in skills_list {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, "{\"kind\":\"SKILL\",\"name\":\"")
		write_service_json_string(&b, item.name)
		strings.write_string(&b, "\",\"target_hint\":\"")
		write_service_json_string(&b, fmt.tprintf(".agents/skills/%s/SKILL.md", item.name))
		strings.write_string(&b, "\",\"hash\":\"")
		write_service_json_string(&b, item.hash)
		strings.write_string(&b, "\"}")
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b), true, domain.Domain_Error{}
}

json_string_array :: proc(body, key: string, allocator := context.allocator) -> []string {
	dyn := jsonx.extract_string_array(body, key, allocator = allocator)
	return dyn[:]
}

resolve_blobs_json :: proc(service: ^Agent_Service, request_body: string) -> string {
	hashes := json_string_array(request_body, "hashes")
	defer {
		for h in hashes do delete(h)
		delete(hashes)
	}
	b := strings.builder_make()
	strings.write_string(&b, "{\"blobs\":[")
	blobs_written := 0
	missing := make([dynamic]string)
	defer delete(missing)
	for hash in hashes {
		if body, found := hub_fragment_cache_get(hash); found {
			if blobs_written > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, "{\"hash\":\"")
			write_service_json_string(&b, hash)
			strings.write_string(&b, "\",\"body\":\"")
			write_service_json_string(&b, body)
			strings.write_string(&b, "\"}")
			blobs_written += 1
		} else {
			append(&missing, hash)
		}
	}
	strings.write_string(&b, "],\"missing\":[")
	for m_hash, i in missing {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, "\"")
		write_service_json_string(&b, m_hash)
		strings.write_string(&b, "\"")
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

// resolve_single_blob returns one immutable content-addressed fragment body by
// hash (HUB-3). Fragment bodies are populated in the in-process cache during
// manifest render, so a per-hash GET always follows a manifest render for the
// same agent and finds its blob. Catalog skill blobs are never cached: on a
// cache miss the hash is looked up in skill_revisions among the skills of
// owner (the calling bridge's owner) and the blob is rendered from that row
// and checked against the hash (skills plan §4.1). Returns ("", false) for an
// unknown hash.
resolve_single_blob :: proc(service: ^Agent_Service, hash: string, owner: domain.User_ID = "") -> (string, bool) {
	if strings.trim_space(hash) == "" do return "", false
	if body, found := hub_fragment_cache_get(hash); found do return body, true
	if service == nil || service.skills == nil || owner == "" do return "", false
	return skill_service.catalog_blob_by_hash(service.skills, owner, hash)
}

// -----------------------------------------------------------------------------
// Conditional, agent-keyed bootstrap manifest (HUB-1, HUB-2).
//
// The manifest is keyed by (agent_id, role, provider, project) and carries NO
// per-instance data — the bridge injects the per-instance header/tokens locally.
// A per-agent `bootstrap_version = sha256(concat of input fragment hashes)` is
// computed during render and embedded in the ETag. A shared content epoch (see
// hub/bootcache) lets a warm request short-circuit to a 304 with an indexed
// compare only (no render, no memories scan, no multi-table SQL).
// -----------------------------------------------------------------------------

Bootstrap_Manifest_Cache_Entry :: struct {
	epoch:         u64,
	version:       string,
	etag:          string,
	manifest_json: string,
}

Bootstrap_Manifest_Cache :: struct {
	entries: map[string]Bootstrap_Manifest_Cache_Entry,
	lock:    sync.Mutex,
}

global_bootstrap_manifest_cache: Bootstrap_Manifest_Cache

// manifest_render_count counts full manifest renders (each a memories scan +
// fragment hashing). Warm 304s must NOT increment it; tests assert an unchanged
// agent's second launch does not re-render. Exposed for observability/tests.
manifest_render_count: u64

bootstrap_manifest_render_count :: proc() -> u64 {
	return sync.atomic_load(&manifest_render_count)
}

bootstrap_manifest_cache_key :: proc(agent_id, role, provider, project, bridge_id: string) -> string {
	// bridge_id is part of the key so two bridges requesting the same agent's
	// manifest get separate cache entries — a bridge-scoped skill materialized for
	// one bridge must never be served to instances on another bridge.
	return strings.concatenate({agent_id, "|", role, "|", provider, "|", project, "|", bridge_id})
}

// Bootstrap_Manifest_Result carries everything the transport layer needs to emit
// a conditional response without knowing manifest internals.
Bootstrap_Manifest_Result :: struct {
	status:        int, // 200 or 304
	etag:          string,
	version:       string,
	manifest_json: string, // empty on 304
	was_render:    bool, // true when this request performed a full render (MISS)
}

// bootstrap_manifest_conditional resolves the conditional agent-keyed manifest.
// On a warm cache (cached epoch == current content epoch) it does an indexed
// ETag compare only: a matching If-None-Match yields 304 with no render/scan;
// otherwise it returns the cached 200 body (still no render). When the epoch has
// advanced (some memory/agent/project write) or nothing is cached, it renders
// once, recomputes the version, and then compares.
bootstrap_manifest_conditional :: proc(service: ^Agent_Service, owner: domain.User_ID, agent_id, role, provider, project, bridge_id, if_none_match: string) -> (Bootstrap_Manifest_Result, bool, domain.Domain_Error) {
	if service == nil || service.agents == nil do return {}, false, domain.domain_error(.Internal_Error, "agent service is not configured")
	agent, agent_ok, agent_err := iface.agent_get(service.agents, agent_id)
	if !agent_ok do return {}, false, agent_err
	if agent.owner_user_id != owner do return {}, false, domain.domain_error(.Not_Found, "agent not found")

	norm_role := role
	if norm_role != "coordinator" do norm_role = "worker"
	is_coordinator := norm_role == "coordinator"

	current_epoch := bootcache.content_epoch()
	// Each skill feature changes the rendered skills[], so both are in the key.
	structured_feature, catalog_feature := bootstrap_bridge_skill_features(service, bridge_id)
	capability_key := strings.concatenate({bridge_id, "|dynamic_skill_v2" if structured_feature else "", "|catalog_skill_v1" if catalog_feature else ""})
	defer delete(capability_key)
	key := bootstrap_manifest_cache_key(agent_id, norm_role, provider, project, capability_key)
	defer delete(key)

	sync.mutex_lock(&global_bootstrap_manifest_cache.lock)
	defer sync.mutex_unlock(&global_bootstrap_manifest_cache.lock)
	if global_bootstrap_manifest_cache.entries == nil {
		// Heap-back the map itself: on the request path context.allocator is the
		// per-request arena (MEM-4), so a default make() would put the map's backing
		// store on the arena and free it after the response.
		global_bootstrap_manifest_cache.entries = make(map[string]Bootstrap_Manifest_Cache_Entry, runtime.heap_allocator())
	}

	entry, have := global_bootstrap_manifest_cache.entries[key]
	did_render := false
	if !have || entry.epoch != current_epoch {
		// MISS: (re)render the manifest and recompute the version. This is the
		// only path that scans memories / hashes fragments.
		manifest_json, version := render_agent_manifest(service, owner, agent, is_coordinator, provider, project, bridge_id)
		etag := strings.concatenate({agent_id, ":", norm_role, ":", provider, ":", project, ":", version})
		// The cache outlives this request. render_agent_manifest and the concatenate
		// above build these strings on the caller's per-request arena (MEM-4), which is
		// freed after the response, so the cache MUST own heap copies or every cached
		// entry dangles (and the delete() below would free arena pointers via the heap
		// allocator). Clone the values onto the persistent heap.
		heap := runtime.heap_allocator()
		new_entry := Bootstrap_Manifest_Cache_Entry{
			epoch = current_epoch,
			version = strings.clone(version, heap),
			etag = strings.clone(etag, heap),
			manifest_json = strings.clone(manifest_json, heap),
		}
		if have {
			// Overwrite under the ALREADY-STORED (stable) key: Odin maps store the
			// string header without copying the key bytes, so we must not insert a
			// transient key here. Free the superseded (heap-owned) value strings first
			// to avoid a per-re-render leak.
			delete(entry.version, heap)
			delete(entry.etag, heap)
			delete(entry.manifest_json, heap)
			global_bootstrap_manifest_cache.entries[key] = new_entry
		} else {
			// First insert: clone the key onto the heap so the map owns a stable buffer
			// that outlives this call's `defer delete(key)` (mirrors device_auth/service).
			global_bootstrap_manifest_cache.entries[strings.clone(key, heap)] = new_entry
		}
		entry = new_entry
		did_render = true
		sync.atomic_add(&manifest_render_count, 1)
	}

	result := Bootstrap_Manifest_Result{etag = entry.etag, version = entry.version, was_render = did_render}
	if if_none_match != "" && if_none_match == entry.etag {
		result.status = 304
	} else {
		result.status = 200
		result.manifest_json = entry.manifest_json
	}
	return result, true, domain.Domain_Error{}
}

// render_agent_manifest renders the agent-keyed manifest (no per-instance data)
// and returns (manifest_json, bootstrap_version). Every fragment/skill body is
// pushed into the in-process blob cache so the subsequent per-hash blob GETs are
// served without another render. The version is sha256 over the ordered set of
// input fragment hashes (identity, project, tasks, role, memories, skills) so it
// changes iff any input changes (HUB-1).
render_agent_manifest :: proc(service: ^Agent_Service, owner: domain.User_ID, agent: domain.Agent, is_coordinator: bool, provider, project_id, bridge_id: string) -> (string, string) {
	project_name := ""
	project_repo := ""
	project_vcs := ""
	project_desc := ""
	project_path := ""
	if project_id != "" && service != nil && service.projects != nil {
		if project, project_ok, _ := iface.project_get(service.projects, domain.Project_ID(project_id)); project_ok {
			project_name = project.name
			project_repo = project.repo_url
			project_vcs = project.vcs_kind
			project_desc = project.description
			project_path = project.default_path
		}
	}

	template_persona, template_instructions := bootstrap_template_identity_fields(service, agent)

	skills_list := make([dynamic]Skill_Manifest_Item)
	defer delete(skills_list)
	// BT-6: the SAME static skill set goes to every agent (no role gating),
	// generated by tools/gen_static_skills from src/prompts/skills/.
	bootstrap_append_static_skills(&skills_list)
	structured, catalog := bootstrap_bridge_skill_features(service, bridge_id)
	if service != nil && service.content != nil {
		memories, err := iface.content_list_memories(service.content, owner)
		if err.code == .None {
			for m in memories {
				if !bootstrap_memory_applies_agent(m, agent, owner, domain.Project_ID(project_id), bridge_id) || m.type != .Skill do continue
				name, content := render_skill(m, structured)
				skill_hash := bootstrap_fragment_hash(content)
				hub_fragment_cache_put(skill_hash, content)
				append(&skills_list, Skill_Manifest_Item{name = name, hash = skill_hash})
			}
		}
	}
	// Catalog entries fold into the version below like every other skill, so an
	// install, disable, pin, revision or archive changes it (§4.1).
	catalog_items := bootstrap_append_catalog_skills(service, &skills_list, catalog, owner, agent, domain.Project_ID(project_id))
	defer skill_service.manifest_catalog_skills_destroy(catalog_items)

	// BT-2/BT-2a: single-template blob + all DB-derived variables (project_* + identity).
	template_hash := bootstrap_template_hash(agent.template_id)
	variables := bootstrap_build_project_variables(project_name, project_path, project_repo, project_vcs, project_desc)
	defer delete(variables)
	bootstrap_append_identity_variables(&variables, template_persona, template_instructions, agent.instructions)
	agent_mem_hash, agent_mem_entries_hash := bootstrap_memory_blob_hashes(service, owner, agent, domain.Project_ID(project_id), bridge_id)
	defer delete(agent_mem_hash)
	defer delete(agent_mem_entries_hash)

	// bootstrap_version = sha256(concat of input hashes) in a stable order. BT-6:
	// the per-fragment sections are gone; the version now folds each skill
	// (name=hash), the single template hash, the memory_md hash, and each variable (name=hash), so the
	// The ETag also binds the template ID, since identical template text can
	// confer different topic scope.
	vb := strings.builder_make()
	defer strings.builder_destroy(&vb)
	for item in skills_list {
		strings.write_string(&vb, item.name); strings.write_byte(&vb, '=')
		strings.write_string(&vb, item.hash); strings.write_byte(&vb, '\n')
	}
	strings.write_string(&vb, "template="); strings.write_string(&vb, template_hash); strings.write_byte(&vb, '\n')
	strings.write_string(&vb, "template_id="); strings.write_string(&vb, agent.template_id); strings.write_byte(&vb, '\n')
	strings.write_string(&vb, "memory_entries="); strings.write_string(&vb, agent_mem_entries_hash); strings.write_byte(&vb, '\n')
	strings.write_string(&vb, "memory_md="); strings.write_string(&vb, agent_mem_hash); strings.write_byte(&vb, '\n')
	for v in variables {
		strings.write_string(&vb, v.name); strings.write_byte(&vb, '=')
		strings.write_string(&vb, v.hash); strings.write_byte(&vb, '\n')
	}
	version := bootstrap_fragment_hash(strings.to_string(vb))

	b := strings.builder_make()
	strings.write_string(&b, "{\"protocol\":2,\"version\":\"")
	write_service_json_string(&b, version)
	strings.write_string(&b, "\",\"agent_id\":\""); write_service_json_string(&b, agent.agent_id)
	strings.write_string(&b, "\",\"template_id\":\""); write_service_json_string(&b, agent.template_id)
	strings.write_string(&b, "\",\"role\":\""); write_service_json_string(&b, "coordinator" if is_coordinator else "worker")
	strings.write_string(&b, "\",\"provider\":\""); write_service_json_string(&b, provider)
	strings.write_string(&b, "\",\"project_id\":\""); write_service_json_string(&b, project_id)
	strings.write_string(&b, "\",\"files\":[{\"kind\":\"AGENTS_MD\",\"relative_path\":\"AGENTS.md\",\"assembly\":[]},{\"kind\":\"MEMORY_MD\",\"relative_path\":\"MEMORY.md\",\"hash\":\"")
	write_service_json_string(&b, agent_mem_hash)
	bootstrap_write_memory_entries_hash(&b, agent_mem_entries_hash)
	strings.write_string(&b, "\"}]")

	bootstrap_write_template_and_variables_json(&b, template_hash, variables[:])

	strings.write_string(&b, ",\"skills\":[")
	for item, i in skills_list {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, "{\"kind\":\"SKILL\",\"name\":\"")
		write_service_json_string(&b, item.name)
		strings.write_string(&b, "\",\"target_hint\":\"")
		write_service_json_string(&b, fmt.tprintf(".agents/skills/%s/SKILL.md", item.name))
		strings.write_string(&b, "\",\"hash\":\"")
		write_service_json_string(&b, item.hash)
		strings.write_string(&b, "\"}")
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b), version
}

// bootstrap_memory_applies_agent is the agent-keyed (instance-free) variant of
// bootstrap_memory_applies used by the manifest render. It resolves scope from
// the agent + selected project + the REQUESTING bridge. The manifest is not
// per-instance, but the hub authenticates the calling bridge, so bridge_id is
// known at render time and bridge scope is honored the same way as every other
// dimension (empty list = applies to all; non-empty = the requesting bridge must
// be a member). bridge_id is threaded into the cache key so a bridge-scoped skill
// cannot bleed across bridges. An empty bridge_id (an unattributable request)
// safely excludes any bridge-scoped memory.
bootstrap_memory_applies_agent :: proc(m: domain.Memory, agent: domain.Agent, owner: domain.User_ID, project_id: domain.Project_ID, bridge_id: string) -> bool {
	if m.status != "active" do return false
	if !memory_list_matches(m.agent_ids, agent.agent_id) do return false
	if !memory_project_list_matches(m.project_ids, project_id) do return false
	if len(m.template_ids) > 0 {
		if agent.owner_user_id != owner || !memory_list_contains(m.template_ids, agent.template_id) do return false
	}
	if !memory_list_matches(m.bridge_ids, bridge_id) do return false
	return true
}


// resolve_launch_transport calls the Hub's one transport resolver,
// provider_service.resolve_runtime_transport, with this service's repositories:
// the instance override wins over the profile's setting on the bridge, which
// wins over the catalog default; ACP must be ready for that profile.
resolve_launch_transport :: proc(service: ^Agent_Service, bridge_id, provider, provider_profile: string, instance_override: string = "") -> (string,domain.Domain_Error) {
 svc:=provider_service.Provider_Service{repo=service.providers,bridges=service.bridges,redetector=service.acp_redetector}
 return provider_service.resolve_runtime_transport(&svc,bridge_id,provider,provider_profile,instance_override)
}

// Only new launches call this helper. Re-delivery serializers use the snapshot.
// keep_frozen is the transport the instance's previous run of the same
// provider and profile used ("" when there is none or it must not be kept);
// see runtime_transport_keep_frozen.
freeze_runtime_transport :: proc(service: ^Agent_Service, inst: ^domain.Agent_Instance, keep_frozen: string = "") -> domain.Domain_Error {
 svc:=provider_service.Provider_Service{repo=service.providers,bridges=service.bridges,redetector=service.acp_redetector}
 resolution,err:=provider_service.resolve_runtime_transport_ex(&svc,inst.bridge_id,inst.provider,inst.provider_profile,domain.runtime_transport_override_normalize(inst.runtime_transport_override))
 if err.code!=.None do return err
 transport:=runtime_transport_keep_frozen(resolution,keep_frozen)
 if transport!=resolution.transport {
  // Keep the frozen choice only while the catalog still supports it.
  entry,found,cerr:=iface.provider_catalog_get(service.providers,inst.provider)
  if cerr.code!=.None do return cerr
  if found {
   if provider_service.runtime_transport_validate(entry,transport).code!=.None do transport=resolution.transport
   domain.provider_catalog_entry_destroy(entry)
  } else do transport=resolution.transport
 }
 inst.runtime_transport=strings.clone(sandbox_runtime_transport(service,inst^,transport,resolution.source))
 return {}
}

// sandbox_runtime_transport keeps a sandboxed launch on a runtime the sandbox
// launcher can wrap. A transport that is only the catalog default gives way to
// PTY when the catalog lists it; the bridge would refuse the launch otherwise.
// An explicit choice stands, and still fails closed. The result is transport
// itself or a literal.
sandbox_runtime_transport :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, transport: string, source: provider_service.Runtime_Transport_Source) -> string {
 if source!=.Catalog_Default || contracts.runtime_transport_capabilities(transport).sandbox_launch do return transport
 if instance_execution_mode(service,inst)!=domain.EXECUTION_MODE_SANDBOX do return transport
 entry,found,err:=iface.provider_catalog_get(service.providers,inst.provider)
 if err.code!=.None || !found do return transport
 defer domain.provider_catalog_entry_destroy(entry)
 fallback:=contracts.runtime_transport_or_pty("")
 if provider_service.runtime_transport_validate(entry,fallback).code!=.None do return transport
 return fallback
}

// runtime_transport_keep_frozen applies REQ-ACP-DEF-2's rule for existing
// instances (Open Decision #6): when the transport would come only from the
// catalog default, an instance that already ran this provider and profile
// keeps the transport it ran with, so the ACP default does not flip existing
// PTY agents on their next start. Any explicit choice (instance override,
// group entry pin, the profile's setting on the bridge) still wins, and a
// frozen ACP that cannot run now gives way to the resolved fallback. The
// result is a literal.
runtime_transport_keep_frozen :: proc(resolution: provider_service.Runtime_Transport_Resolution, keep_frozen: string) -> string {
 frozen:=contracts.runtime_transport_canonical(keep_frozen)
 if resolution.source!=.Catalog_Default || frozen=="" do return resolution.transport
 // A frozen transport that needs no recipe/adapter (PTY) can always run again.
 if !contracts.runtime_transport_capabilities(frozen).requires_recipe do return frozen
 return resolution.transport
}

// launch_keep_frozen_transport is the frozen transport a start may keep: the
// previous run's, when the instance ran before with the same provider and
// profile it launches now. A reconfiguration re-resolves (explicit change).
launch_keep_frozen_transport :: proc(previous, next: domain.Agent_Instance, reason: Start_Reason) -> string {
 if reason==.Reconfiguration || previous.run_count<=0 do return ""
 if previous.provider!=next.provider || domain.profile_effective_id(previous.provider,previous.provider_profile)!=domain.profile_effective_id(next.provider,next.provider_profile) do return ""
 return previous.runtime_transport
}

// runtime_launch_epoch names a new launch. A runtime with explicit epochs (ACP,
// whose resolution already required acp_runtime_v1) always gets a fresh one. A
// runtime without them keeps run_count-only identity ("") unless it already
// carries an epoch from a reconfiguration: reusing that epoch made a restart
// indistinguishable from the old launch, so the bridge kept the old child and its
// status readied the new run (Mundus Ninjy, 2026-11-29). Such a run gets a fresh
// epoch when its bridge replaces older-generation children
// (pty_launch_supersede_v1); an older bridge keeps the previous behavior, since
// it would refuse a launch with a new assertion while the old child is listed.
runtime_launch_epoch :: proc(service: ^Agent_Service, transport: string, legacy_epoch: string = "", bridge_supersedes := false) -> string {
 if contracts.runtime_transport_capabilities(transport).explicit_launch_epoch do return platform.generate_id(service.ids, "launch_")
 if legacy_epoch != "" && bridge_supersedes do return platform.generate_id(service.ids, "launch_")
 return legacy_epoch
}

// bridge_supports_pty_launch_supersede reports whether the instance's bridge
// advertises pty_launch_supersede_v1.
bridge_supports_pty_launch_supersede :: proc(service: ^Agent_Service, bridge_id: string) -> bool {
 if service == nil || service.bridges == nil || bridge_id == "" do return false
 bridge, found, err := iface.bridge_get_bridge(service.bridges, bridge_id)
 if err.code != .None || !found do return false
 defer domain.bridge_destroy(&bridge)
 return placement.bridge_has_feature(bridge, contracts.BRIDGE_FEATURE_PTY_LAUNCH_SUPERSEDE_V1)
}

write_launch_transport_json :: proc(b: ^strings.Builder, service: ^Agent_Service, inst: domain.Agent_Instance) {
 strings.write_string(b,"\",\"effective_transport\":\"");write_service_json_string(b,contracts.runtime_transport_or_pty(inst.runtime_transport))
 etag:=""
 if service!=nil && service.providers!=nil {
  svc:=provider_service.Provider_Service{repo=service.providers}
  etag,_=provider_service.catalog_etag(&svc)
 }
 defer delete(etag)
 strings.write_string(b,"\",\"catalog_etag\":\"");write_service_json_string(b,etag)
}

validate_frozen_runtime_transport :: proc(service: ^Agent_Service, inst:domain.Agent_Instance)->domain.Domain_Error {
 transport:=contracts.runtime_transport_or_pty(inst.runtime_transport)
 if !contracts.runtime_transport_valid(transport) do return domain.domain_error(.Invalid_Transport,"unsupported runtime transport")
 if !contracts.runtime_transport_capabilities(transport).requires_recipe do return {}
 if service==nil do return domain.domain_error(.ACP_Unavailable,"ACP launch service is unavailable")
 entry,found,err:=iface.provider_catalog_get(service.providers,inst.provider)
 if err.code!=.None do return err
 if !found do return domain.domain_error(.ACP_Unavailable,"ACP provider is unavailable")
 defer domain.provider_catalog_entry_destroy(entry)
 if validation_err:=provider_service.runtime_transport_validate(entry,transport);validation_err.code!=.None do return validation_err
 svc:=provider_service.Provider_Service{repo=service.providers,bridges=service.bridges,redetector=service.acp_redetector}
 return provider_service.require_acp_ready(&svc,inst.bridge_id,entry,inst.provider_profile)
}


// The predicate owns the decision and reason; callers retain contextual wording.
agent_placement_error :: proc(ps:^placement.Service,b:domain.Bridge,reason,offline_message:string,missing_feature_message:string="")->domain.Domain_Error {
 e:=placement.eligibility_error(ps,b,reason)
 if e.code==.Bridge_Offline do e.message=offline_message
 if reason==placement.REASON_MISSING_FEATURE && missing_feature_message!="" do e.message=missing_feature_message
 return e
}


// Agent services historically return borrowed provider/model strings. Keep that
// contract at the seam: shared placement results are owned and always released,
// while a canonical model differing from the input is request-scoped scratch.
agent_launchable :: proc(ps:^placement.Service,agent_id,bridge_id,provider,model,profile:string)->(domain.Resolved_Provider_Model,bool,domain.Domain_Error) {
 resolved,e:=placement.launchable(ps,agent_id,bridge_id,provider,model,profile)
 defer {delete(resolved.provider);delete(resolved.model)}
 if e.code!=.None do return {},false,e
 canonical:=model
 if resolved.model!=model do canonical=strings.clone(resolved.model,context.temp_allocator)
 return {provider=provider,model=canonical},true,{}
}

// Action routing reads only this owner/agent/bridge partition, with no page cap.
list_action_instances :: proc(service:^Agent_Service,auth:contracts.Auth_Context,agent_id,bridge_id:string)->([]domain.Agent_Instance,domain.Domain_Error) {
 owner,ok,err:=ownership.owner_from_auth(auth)
 if !ok do return nil,err
 if service.agents.list_action_instances==nil do return nil,domain.domain_error(.Internal_Error,"action instance lookup unavailable")
 return service.agents.list_action_instances(service.agents.ctx,owner,agent_id,bridge_id)
}
