package domain

Publish_State :: enum {
	Draft,
	Published,
}

Task_Chain_Status :: enum {
	Active,
	Completed,
	Cancelled,
	Archived,
}

// Task_State is the human-facing ticket state (Task System v2). Exactly five
// stored states plus Cancelled; everything else (blocked, lease expiring,
// awaiting approval, …) is a BADGE derived from events/leases, never a state.
//
// `ready ⇔ published ∧ deps done ∧ blocked_on = null ∧ no work lease ∧ kind = task`.
// The column `tasks.state` is a cached projection of the fold over task_events
// (see service/taskv2/fold.odin); it is property-tested against the fold.
Task_State :: enum {
	Backlog,
	Ready,
	In_Progress,
	In_Review,
	Done,
	Cancelled,
}

task_state_string :: proc(state: Task_State) -> string {
	switch state {
	case .Backlog: return "backlog"
	case .Ready: return "ready"
	case .In_Progress: return "in_progress"
	case .In_Review: return "in_review"
	case .Done: return "done"
	case .Cancelled: return "cancelled"
	}
	return "backlog"
}

task_state_from_string :: proc(value: string) -> (Task_State, bool) {
	switch value {
	case "backlog": return .Backlog, true
	case "ready": return .Ready, true
	case "in_progress": return .In_Progress, true
	case "in_review": return .In_Review, true
	case "done": return .Done, true
	case "cancelled": return .Cancelled, true
	}
	return .Backlog, false
}

// task_state_is_terminal: Done and Cancelled are the two terminal ticket states.
task_state_is_terminal :: proc(state: Task_State) -> bool {
	return state == .Done || state == .Cancelled
}

// Dependencies require success. Cancelling/excluding work never satisfies them.
task_state_unblocks_dependents :: proc(state: Task_State) -> bool {
	return state == .Done
}

// Task_Kind: `task` is granted to workers; `gate` is a human approval point in a
// workflow chain — it is never granted, is materialised directly into in_review
// and is resolved only by the human verbs.
Task_Kind :: enum {
	Task,
	Gate,
}

task_kind_string :: proc(kind: Task_Kind) -> string {
	switch kind {
	case .Task: return "task"
	case .Gate: return "gate"
	}
	return "task"
}

task_kind_from_string :: proc(value: string) -> Task_Kind {
	if value == "gate" do return .Gate
	return .Task
}

// Every task chain supports both ordinary tickets and workflow runs.
CHAIN_KIND_MIXED_WORK :: "mixed_work"

normalize_chain_kind :: proc(kind: string) -> (string, bool) {
 if kind == "" || kind == CHAIN_KIND_MIXED_WORK do return CHAIN_KIND_MIXED_WORK, true
 return "", false
}

// Task_Priority orders tasks within the matcher's ready queue. Lower ordinal =
// higher urgency (P0 is most urgent). New tasks default to P2.
Task_Priority :: enum {
	P0,
	P1,
	P2,
}

task_priority_string :: proc(priority: Task_Priority) -> string {
	switch priority {
	case .P0: return "p0"
	case .P1: return "p1"
	case .P2: return "p2"
	}
	return "p2"
}

task_priority_from_string :: proc(value: string) -> Task_Priority {
	switch value {
	case "p0", "P0": return .P0
	case "p1", "P1": return .P1
	case "p2", "P2": return .P2
	}
	return .P2
}

Task_Chain :: struct {
	chain_id:                      Task_Chain_ID,
	owner_user_id:                 User_ID,
	title:                         string,
	description:                   string,
	publish_state:                 Publish_State,
	status:                        Task_Chain_Status,
	// kind ∈ {ticket, workflow}. See CHAIN_KIND_*.
	kind:                          string,
	coordinator_agent_instance_id: string,
	// Workflow chains (M3b): the definition reference and the immutable snapshot
	// `(def_id, version, inputs)` written once at `workflow.run`.
	// defaults_json: chain-level defaults (a pending proposal, …), JSON object.
	defaults_json:                 string,
	work_revision:                 i64,
	completion_summary:            string,
	// Title-nudge tracking fields (persisted). See Chat_Conversation for semantics.
	last_activity_at:              string,
	last_title_nudge_at:           string,
	title_source:                  string,
	created_at:                    string,
	updated_at:                    string,
	published_at:                  string,
	completed_at:                  string,
	is_pinned:                     bool,
	pinned_at:                     string,
	// Chain cap (spec SCHED REQ-SCHED-34): at most max_parallel non-coordinator
	// instances occupied, review_reserve of them never taken by work. 0 = unlimited.
	max_parallel:                  int,
	review_reserve:                int,
	// execution_mode: "" (inherit the project's), "host" or "sandbox". User-set only.
	execution_mode:                string,
}

// A revisioned invalidation entry for the encrypted Bridge search document feed.
// Content is intentionally absent: the current task_chains row remains canonical.
Task_Chain_Search_Change :: struct {
	revision: i64,
	chain_id: Task_Chain_ID,
	operation: string,
}

TASK_CHAINS_MAX_PINNED :: 10

// TASK_MAX_ATTEMPTS is the default budget (`brief.budget.max_attempts`): counting
// attempts beyond it send the task to backlog · blocked_on human.
TASK_MAX_ATTEMPTS :: 5

Task :: struct {
	// task_key is an optional, chain-local label, not a task identity.
	task_key:               string,
	task_id:                Task_ID,
	chain_id:               Task_Chain_ID,
	owner_user_id:          User_ID,
	title:                  string,
	description:            string,
	publish_state:          Publish_State,
	// state is the cached fold projection (see Task_State).
	state:                  Task_State,
	kind:                   Task_Kind,
	priority:               Task_Priority,
	// attempt_no is the current attempt (0 until the first work lease is granted).
	attempt_no:             int,
	// brief_json: the task brief (goal, acceptance[], inputs[],
	// assignee, reviewers[], review_focus{…}, budget{…}, output?, …) as a JSON object.
	brief_json:             string,
	// blocked_on_json: `{"kind": "human"|"task"|"bridge"|…, "ref": …, "reason": …,
	// "since": ts}` while the task sits in backlog with the blocked badge; "" when
	// not blocked.
	blocked_on_json:        string,
	requires_user_approval: bool,
	// ready_since: timestamp of the last transition into `ready` (drives the
	// ready_unclaimed alert); "" otherwise.
	ready_since:            string,
	// bridge_id pins which bridge instantiates this task's workers (REQ-TB-1).
	// Empty = inherit: resolved at grant time task pin → fleet row → chain
	// directory → coordinator bridge. A pin edit is a brief edit (409 while leased).
	bridge_id:              string,
	workflow_run_id:        Workflow_Run_ID,
	workflow_execution_no:  int,
	// Stage identity is unique within one run execution.
	stage_key:              string,
	stage_index:            int,
	// generated_by_json: provenance only (never a dependency kind).
	generated_by_json:      string,
	created_at:             string,
	updated_at:             string,
	published_at:           string,
	started_at:             string,
	completed_at:           string,
}

Task_Comment :: struct {
	delegated_client_id,delegated_grant_id:string,
	comment_id:               string,
	task_id:                  Task_ID,
	chain_id:                 Task_Chain_ID,
	owner_user_id:            User_ID,
	author_agent_instance_id: string,
	body:                     string,
	created_at:               string,
	updated_at:               string,
	// origin is CONTENT_ORIGIN_SANDBOX when a sandboxed instance wrote it, else "".
	content_origin:           string,
}

Task_Comment_Page_Item :: struct {comment:Task_Comment,body_bytes:int}

// Task_Comment_Summary is the compact comment rollup embedded on task objects so
// list/show/context can convey "there is discussion, and how recent" without
// shipping every comment body. Derived by a cheap COUNT + last-row query.
Task_Comment_Summary :: struct {
	count:                    int,    // total comments on the task
	last_comment_at:          string, // "" when count == 0
	last_comment_author:      string, // last comment's author_agent_instance_id
	last_comment_preview:     string, // first ~80 chars of the last comment body
}

// TASK_COMMENT_PREVIEW_MAX bounds the preview length (runes) in the summary.
TASK_COMMENT_PREVIEW_MAX :: 80

// Byte caps for agent-settable chain text (REQ-VCAP-1). These bound the
// PLAINTEXT; an encrypted value is checked against the inflated armored budget
// instead — see domain.validate_capped_text in vault_text_caps.odin.
CHAIN_TITLE_MAX_BYTES       :: 120
CHAIN_DESCRIPTION_MAX_BYTES :: 4000

Task_Chain_Member :: struct {
	chain_id:          Task_Chain_ID,
	agent_instance_id: string,
	agent_id:          string,
	owner_user_id:     User_ID,
	role:              string,
	created_at:        string,
}

Task_Dependency :: struct {
	task_id:            Task_ID,
	depends_on_task_id: Task_ID,
	chain_id:           Task_Chain_ID,
	owner_user_id:      User_ID,
	created_at:         string,
}

Task_Chain_Directory :: struct {
	directory_id:  string,
	chain_id:      Task_Chain_ID,
	owner_user_id: User_ID,
	path:          string,
	bridge_id:     string,
	vcs_kind:      string,
	vcs_info_json: string,
	destination_ref: string,
	created_at:    string,
	updated_at:    string,
}

Fleet_Bridge_Model :: struct {
	provider_profile: string,
	provider: string,
	model: string,
}

// A fleet row is the per-(chain, agent) placement policy (spec SCHED
// REQ-SCHED-1): it has no roles. Work goes to a task's assignee agent and reviews
// to its listed reviewer agents. The coordinator is not a fleet row.
Task_Chain_Fleet :: struct {
	provider_profile: string,
	task_chain_id:    Task_Chain_ID,
	agent_id:         string,
	capacity:         int,
	min_warm:         int,
	// idle_ttl_seconds: armed on lease release for the released instance; fire →
	// stop[] if it still holds no lease (coordinator exempt).
	idle_ttl_seconds: int,
	bridge_models_json: string,
	// provider/model are the provider selection for JIT-provisioned
	// instances. "" means inherit the standard resolution order.
	provider:   string,
	model:       string,
	// bridge_id: where instances of this template are placed. "" = resolve via
	// chain directory → coordinator bridge.
	bridge_id:  string,
	// paused (REQ-SCHED-2): no new lease of any kind for this agent in the chain;
	// live leases are untouched.
	paused: bool,
	// runner (docs/plans/external-agents.md 12.7 R1): FLEET_RUNNER_BRIDGE ("" reads
	// as bridge) or FLEET_RUNNER_EXTERNAL, an agent that works in this chain only as
	// an external agent. The matcher never launches or wakes an external row.
	runner: string,
	created_at: string,
	updated_at: string,
	// provider_group_id (REQ-PG-5): "" keeps provider/profile/model (an inline
	// 1-entry group); set, instances of this row launch from the Provider Group
	// with provider_group_strategy ("" = the group's own). bridge_models_json
	// entries still win on their bridges.
	provider_group_id: string,
	provider_group_strategy: string,
}

FLEET_RUNNER_BRIDGE :: "bridge"
FLEET_RUNNER_EXTERNAL :: "external"

fleet_runner_valid :: proc(runner: string) -> bool {
	return runner == "" || runner == FLEET_RUNNER_BRIDGE || runner == FLEET_RUNNER_EXTERNAL
}

// fleet_is_external: this row's agent works in the chain only as an external agent.
fleet_is_external :: proc(fleet: Task_Chain_Fleet) -> bool {
	return fleet.runner == FLEET_RUNNER_EXTERNAL
}

task_is_workable :: proc(task: Task) -> bool {
	return task.publish_state == .Published && !task_state_is_terminal(task.state)
}
