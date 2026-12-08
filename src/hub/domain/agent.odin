package domain

import "core:strings"
import contracts "odin_test:contracts"

Agent_State :: enum {
	Active,
	Archived,
}

// Current_Task_Role describes, for an instance's persisted current_task, whether
// the instance is acting on it as the assignee doing work or as a reviewer.
// None means the instance has no active current task.
Current_Task_Role :: enum {
	None,
	Work,
	Review,
}

Agent :: struct {
	memory_budget_bytes: int, // 0 inherits from the template
	agent_id: string,
	owner_user_id: User_ID,
	name: string,
	slug: string,
	template_id: string,
	instructions: string,
	state: Agent_State,
	created_at: string,
	updated_at: string,
	// permission_mode is AGENT_PERMISSION_MODE_YOLO (default) or _ASK; always a
	// static literal (see agent_permission_mode_normalize), never heap-owned.
	permission_mode: string,
}

// REQ-EXT-PERM-2: 'yolo' launches the provider with the catalog yolo_args; 'ask'
// launches without them so the provider prompts for permissions.
AGENT_PERMISSION_MODE_YOLO :: "yolo"
AGENT_PERMISSION_MODE_ASK :: "ask"

// agent_permission_mode_valid reports whether mode is an accepted API value.
agent_permission_mode_valid :: proc(mode: string) -> bool {
	return mode == AGENT_PERMISSION_MODE_YOLO || mode == AGENT_PERMISSION_MODE_ASK
}

// agent_permission_mode_normalize maps any stored/legacy value to a static
// literal: only an explicit "ask" opts out of yolo.
agent_permission_mode_normalize :: proc(mode: string) -> string {
	if mode == AGENT_PERMISSION_MODE_ASK do return AGENT_PERMISSION_MODE_ASK
	return AGENT_PERMISSION_MODE_YOLO
}

// agent_instance_permission_mode_normalize maps a stored instance override to a
// static literal: "" (inherit), "yolo" or "ask". Unknown values inherit.
agent_instance_permission_mode_normalize :: proc(mode: string) -> string {
	if mode == AGENT_PERMISSION_MODE_ASK do return AGENT_PERMISSION_MODE_ASK
	if mode == AGENT_PERMISSION_MODE_YOLO do return AGENT_PERMISSION_MODE_YOLO
	return ""
}

// runtime_transport_override_normalize maps a stored per-instance transport
// choice to a static literal: "" (follow bridge/catalog), "pty" or "acp".
runtime_transport_override_normalize :: proc(transport: string) -> string {
	return contracts.runtime_transport_canonical(transport)
}

// provider_group_strategy_normalize maps a stored strategy override to a static
// literal: "" (the group's own strategy) or a strategy wire name.
provider_group_strategy_normalize :: proc(name: string) -> string {
	if strategy, ok := contracts.provider_group_strategy_parse(name); ok do return contracts.provider_group_strategy_name(strategy)
	return ""
}

// provider_group_ref_of builds the Provider_Group_Ref a stored selection names:
// the group (with its optional strategy override) when provider_group_id is
// set, else the inline 1-entry choice. Strings are borrowed.
provider_group_ref_of :: proc(provider_group_id, strategy, provider, provider_profile, model: string) -> contracts.Provider_Group_Ref {
	ref := contracts.Provider_Group_Ref{provider_group_id = provider_group_id, provider = provider, provider_profile = provider_profile, model = model}
	if s, ok := contracts.provider_group_strategy_parse(strategy); ok do ref.strategy = s
	return ref
}

// effective_permission_mode is the mode a launch uses: the instance override
// when set, else the agent's mode (yolo when neither says "ask").
effective_permission_mode :: proc(instance_mode, agent_mode: string) -> string {
	if override := agent_instance_permission_mode_normalize(instance_mode); override != "" do return override
	return agent_permission_mode_normalize(agent_mode)
}

// agent_instance_effective_permission_mode applies effective_permission_mode to
// an instance row (agent_permission_mode is filled by the repository).
agent_instance_effective_permission_mode :: proc(inst: Agent_Instance) -> string {
	return effective_permission_mode(inst.permission_mode, inst.agent_permission_mode)
}

Agent_Bridge_Support :: struct {
	agent_id: string,
	bridge_id: string,
	owner_user_id: User_ID,
	enabled: bool,
	kind: string,
	priority: int,
	max_instances: int,
	created_at: string,
	updated_at: string,
}

Resolved_Provider_Model :: struct {
	provider: string,
	model: string,
}

Agent_Instance :: struct {
	runtime_transport: string, // owned persisted launch snapshot; empty legacy input means PTY
	agent_instance_id: string,
	owner_user_id: User_ID,
	agent_id: string,
	bridge_id: string,
	// display_name is the human-readable title for this instance (defaults to "<agent-name> #<n>").
	display_name: string,
	provider: string,
	provider_profile: string,
	model: string,
	kind: string,
	project_id: Project_ID,
	project_path: string,
	chain_id: string,
	conversation_id: string,
	runtime_status: string,
	startup_status: string,
	activity_status: string,
	status_message: string,
	// last_error_json is the wire error object (contracts.Wire_Error) the bridge
	// reported when the instance last went "failed"; "" otherwise (REQ-ERR-PROTO-A).
	last_error_json: string,
	last_applied_seq: int,
	run_count: int,
	configuration_revision: int,
	launch_epoch: string,
	// Cause of the current generation; empty for manual starts.
	start_ref: string,
	// current_task_id is the single task this instance is actively focused on
	// (either working or reviewing). Empty when the instance has no current task.
	current_task_id: string,
	// current_task_role indicates whether current_task_id is work or review.
	current_task_role: Current_Task_Role,
	created_at: string,
	updated_at: string,
	started_at: string,
	stopped_at: string,
	last_seen_at: string,
	// idle_since (Task System v2): when the instance last released a lease
	// (set by the engine, cleared on grant). "" = never idle under the lease
	// system. Keys the Idle_TTL timer's moved-deadline check and boot rebuild.
	idle_since: string,
	// stopped_by (Task System v2 F4): "user" when a person stopped the instance;
	// the lease matcher never picks such an instance. Cleared on a user
	// start/restart. "" otherwise.
	stopped_by: string,
	// stop_reason: the reason of the Hub's last stop_instance for this run
	// (user_requested, bot_idle, coordinator_idle_completed, coordinator_idle,
	// ...). Read-only through save_instance; cleared when a new run starts.
	stop_reason: string,
	// Provider extension (ham.ext.v1). Written only by the extension ingest path.
	// provider_session_id is the harness's own session id (session/hello events,
	// overwritten when it changes); extension_capabilities is a JSON string array.
	provider_session_id: string,
	provider_transcript_path: string,
	extension_provider: string,
	extension_version: string,
	extension_capabilities: string,
	extension_last_seen_at: string,
	// Token usage (T3r, migration 197). token_usage_json is the latest
	// canonical bridge snapshot (agent_token_usage.odin), "" when none.
	// has_token_totals is false while the token_total_* columns are NULL (no
	// run counted yet); token_totals_last_run is the newest run_count added.
	token_usage_json: string,
	token_usage_updated_at: string,
	has_token_totals: bool,
	token_total_context_tokens: i64,
	token_total_est_tool_tokens: i64,
	token_total_output_tokens: i64,
	token_runs_counted: int,
	token_totals_last_run: int,
	// Consumption totals (token usage accuracy chain, migration 353): sums over
	// counted runs that carried consumption (token_consumption_runs of them).
	// token_cost_reported holds AGENT_TOKEN_COST_* bits OR-ed over those runs;
	// token_total_legacy_tokens is context + output of counted runs WITHOUT
	// consumption (older bridges, or runs counted before migration 353).
	token_total_input_uncached: i64,
	token_total_cache_read: i64,
	token_total_cache_write: i64,
	token_total_consumed_output: i64,
	token_total_reasoning: i64,
	token_total_cost_usd_micros: i64,
	token_cost_reported: int,
	token_consumption_runs: int,
	token_total_legacy_tokens: i64,
	// token_total_tool_calls sums counted runs' tool_calls (migration 357;
	// runs counted before it add 0).
	token_total_tool_calls: i64,
	// permission_mode is this instance's override of the agent's mode: "" inherits
	// (agents.permission_mode), "yolo" / "ask" override. agent_permission_mode is
	// the owning agent's mode, read alongside the row. Both are always static
	// literals (see agent_instance_permission_mode_normalize), never heap-owned.
	permission_mode: string,
	agent_permission_mode: string,
	// runtime_transport_override is this instance's explicit PTY/ACP choice: ""
	// follows the bridge-provider setting and then the catalog default; "pty" /
	// "acp" win over both on every launch (see freeze_runtime_transport). Written
	// only by the reconfiguration commit trigger. Always a static literal (see
	// runtime_transport_override_normalize), never heap-owned.
	runtime_transport_override: string,
	// provider_group_id names the Provider Group this instance launches from
	// (REQ-PG-5); "" is the inline 1-entry group of provider/provider_profile/
	// model. With a group, provider/provider_profile/model hold the entry the
	// last launch or failover selected. Owned.
	provider_group_id: string,
	// provider_group_strategy overrides the group's strategy ("" = the group's
	// own). Always a static literal (provider_group_strategy_normalize).
	provider_group_strategy: string,
}

current_task_role_string :: proc(role: Current_Task_Role) -> string {
	switch role {
	case .Work: return "work"
	case .Review: return "review"
	case .None: return "none"
	}
	return "none"
}

current_task_role_from_string :: proc(value: string) -> Current_Task_Role {
	switch value {
	case "work": return .Work
	case "review": return .Review
	}
	return .None
}

agent_state_string :: proc(state: Agent_State) -> string {
	if state == .Archived do return "archived"
	return "active"
}

// agent_instance_runtime_stopped: the instance has no running process and can
// be started without replacing one (stopped, failed, or its process is
// unreachable). Live, launching, stopping and terminated instances are not.
agent_instance_runtime_stopped :: proc(runtime_status: string) -> bool {
	return runtime_status == "stopped" || runtime_status == "failed" || runtime_status == "unreachable"
}

agent_instance_destroy :: proc(inst: ^Agent_Instance) {
	if inst == nil do return
	if len(inst.runtime_transport)>0 do delete(inst.runtime_transport)
	if len(inst.agent_instance_id) > 0 do delete(inst.agent_instance_id)
	if len(string(inst.owner_user_id)) > 0 do delete(string(inst.owner_user_id))
	if len(inst.agent_id) > 0 do delete(inst.agent_id)
	if len(inst.bridge_id) > 0 do delete(inst.bridge_id)
	if len(inst.display_name) > 0 do delete(inst.display_name)
	if len(inst.provider_profile)>0 do delete(inst.provider_profile)
	if len(inst.provider) > 0 do delete(inst.provider)
	if len(inst.model) > 0 do delete(inst.model)
	if len(inst.kind) > 0 do delete(inst.kind)
	if len(string(inst.project_id)) > 0 do delete(string(inst.project_id))
	if len(inst.project_path) > 0 do delete(inst.project_path)
	if len(inst.chain_id) > 0 do delete(inst.chain_id)
	if len(inst.conversation_id) > 0 do delete(inst.conversation_id)
	if len(inst.runtime_status) > 0 do delete(inst.runtime_status)
	if len(inst.startup_status) > 0 do delete(inst.startup_status)
	if len(inst.activity_status) > 0 do delete(inst.activity_status)
	if len(inst.status_message) > 0 do delete(inst.status_message)
	if len(inst.last_error_json) > 0 do delete(inst.last_error_json)
	if len(inst.launch_epoch) > 0 do delete(inst.launch_epoch)
	if len(inst.start_ref) > 0 do delete(inst.start_ref)
	if len(inst.current_task_id) > 0 do delete(inst.current_task_id)
	if len(inst.created_at) > 0 do delete(inst.created_at)
	if len(inst.updated_at) > 0 do delete(inst.updated_at)
	if len(inst.started_at) > 0 do delete(inst.started_at)
	if len(inst.stopped_at) > 0 do delete(inst.stopped_at)
	if len(inst.last_seen_at) > 0 do delete(inst.last_seen_at)
	if len(inst.idle_since) > 0 do delete(inst.idle_since)
	if len(inst.stopped_by) > 0 do delete(inst.stopped_by)
	if len(inst.stop_reason) > 0 do delete(inst.stop_reason)
	if len(inst.provider_session_id) > 0 do delete(inst.provider_session_id)
	if len(inst.provider_transcript_path) > 0 do delete(inst.provider_transcript_path)
	if len(inst.extension_provider) > 0 do delete(inst.extension_provider)
	if len(inst.extension_version) > 0 do delete(inst.extension_version)
	if len(inst.extension_capabilities) > 0 do delete(inst.extension_capabilities)
	if len(inst.extension_last_seen_at) > 0 do delete(inst.extension_last_seen_at)
	if len(inst.token_usage_json) > 0 do delete(inst.token_usage_json)
	if len(inst.token_usage_updated_at) > 0 do delete(inst.token_usage_updated_at)
	if len(inst.provider_group_id) > 0 do delete(inst.provider_group_id)
	inst^ = {}
}

agent_instances_destroy :: proc(instances: []Agent_Instance) {
	for &inst in instances {
		agent_instance_destroy(&inst)
	}
	delete(instances)
}

// Clone the owned text fields; normalized permission modes remain static literals.
agent_instance_clone :: proc(inst: Agent_Instance) -> Agent_Instance {
	out := inst
	out.runtime_transport = strings.clone(inst.runtime_transport)
	out.agent_instance_id = strings.clone(inst.agent_instance_id)
	out.agent_id = strings.clone(inst.agent_id)
	out.bridge_id = strings.clone(inst.bridge_id)
	out.display_name = strings.clone(inst.display_name)
	out.provider_profile = strings.clone(inst.provider_profile)
	out.provider = strings.clone(inst.provider)
	out.model = strings.clone(inst.model)
	out.kind = strings.clone(inst.kind)
	out.project_path = strings.clone(inst.project_path)
	out.chain_id = strings.clone(inst.chain_id)
	out.conversation_id = strings.clone(inst.conversation_id)
	out.runtime_status = strings.clone(inst.runtime_status)
	out.startup_status = strings.clone(inst.startup_status)
	out.activity_status = strings.clone(inst.activity_status)
	out.status_message = strings.clone(inst.status_message)
	out.last_error_json = strings.clone(inst.last_error_json)
	out.launch_epoch = strings.clone(inst.launch_epoch)
	out.start_ref = strings.clone(inst.start_ref)
	out.current_task_id = strings.clone(inst.current_task_id)
	out.created_at = strings.clone(inst.created_at)
	out.updated_at = strings.clone(inst.updated_at)
	out.started_at = strings.clone(inst.started_at)
	out.stopped_at = strings.clone(inst.stopped_at)
	out.last_seen_at = strings.clone(inst.last_seen_at)
	out.idle_since = strings.clone(inst.idle_since)
	out.stopped_by = strings.clone(inst.stopped_by)
	out.stop_reason = strings.clone(inst.stop_reason)
	out.provider_session_id = strings.clone(inst.provider_session_id)
	out.provider_transcript_path = strings.clone(inst.provider_transcript_path)
	out.extension_provider = strings.clone(inst.extension_provider)
	out.extension_version = strings.clone(inst.extension_version)
	out.extension_capabilities = strings.clone(inst.extension_capabilities)
	out.extension_last_seen_at = strings.clone(inst.extension_last_seen_at)
	out.token_usage_json = strings.clone(inst.token_usage_json)
	out.token_usage_updated_at = strings.clone(inst.token_usage_updated_at)
	out.provider_group_id = strings.clone(inst.provider_group_id)
	out.owner_user_id = User_ID(strings.clone(string(inst.owner_user_id)))
	out.project_id = Project_ID(strings.clone(string(inst.project_id)))
	return out
}
