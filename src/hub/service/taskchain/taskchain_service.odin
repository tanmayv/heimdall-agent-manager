package taskchain


import provider_service "odin_test:hub/service/provider"
import fleet_settings "odin_test:hub/service/fleet_settings"

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import ownership "odin_test:hub/service/ownership"
import platform "odin_test:hub/platform"
import project "odin_test:hub/service/project"
import agent "odin_test:hub/service/agent"
import events "odin_test:hub/service/events"
import shell_session "odin_test:hub/service/shell_session"
import taskv2 "odin_test:hub/service/taskv2"
import eventinbox "odin_test:hub/service/eventinbox"
import jsonx "odin_test:lib/jsonx"
import taskseal "odin_test:lib/taskseal"
import json "core:encoding/json"

// Taskchain_Service owns chains, members, directories, fleets and the task ROWS
// (create/update/publish/comments/dependencies). Everything about a task's
// lifecycle after publish — state, leases, attempts, reviews, timers — is the
// Task System v2 engine's (service/taskv2), which this service calls on every
// mutation that can change who should act next. There is no manual reconcile.
Taskchain_Service :: struct {
	repo: ^iface.Taskchain_Repository,
	// Optional: lets create_task attach a repo (Create_Task_Input.repo_id).
	delivery_records: ^iface.Delivery_Records_Repository,
	agents: ^iface.Agent_Repository,
	clock: ^platform.Clock,
	ids: ^platform.ID_Generator,
	bridge_command_sink: project.Bridge_Command_Sink,
	agent_service: ^agent.Agent_Service,
	event_bus: ^events.User_Event_Bus,
	// shell_sessions backs REQ-SHELL-9 trigger A: a closed chain's servers are
	// killed. Optional, like agent_service and event_bus above and set the same way
	// (set_shell_session_service) — a service constructed without it simply does not
	// reap, which keeps every existing test that builds a bare Taskchain_Service
	// working unchanged.
	shell_sessions: ^shell_session.Shell_Session_Service,
	// engine is the Task System v2 service. Optional for the same reason: a bare
	// service (tests) records nothing and schedules nothing.
	engine: ^taskv2.Service,
	// uow_factory (Task System v2, M2 / review C1): every mutating verb runs
	// its row writes AND the engine (events, refold, matcher) in ONE unit of
	// work under tx_mutex. The engine's own entry points nest as SAVEPOINTs
	// and hand their effects to the outer commit. nil in bare tests (autocommit).
	uow_factory: ^iface.Unit_Of_Work_Factory,
	// attention reports task/comment writes to the card projector (attention
	// deck). Optional: nil in bare test services; see attention_notify.odin.
	attention: ^contracts.Attention_Notifier,
	// card_source removes a chain's cards when it is archived and brings them
	// back when it is restored. Optional: empty in bare test services.
	card_source: iface.Card_Source_Hook,
	archive_idle_days: int,
}

// verb_begin / verb_end wrap a mutating taskchain verb in one unit of work.
// Without a factory (unit tests over fake repos) they are no-ops.
Verb_Tx :: struct {
	tx:  iface.Unit_Of_Work,
	has: bool,
}

verb_begin :: proc(service: ^Taskchain_Service) -> Verb_Tx {
	if service == nil || service.uow_factory == nil do return Verb_Tx{}
	tx, ok, _ := iface.unit_of_work_begin(service.uow_factory)
	if !ok do return Verb_Tx{}
	return Verb_Tx{tx = tx, has = true}
}

verb_end :: proc(v: ^Verb_Tx, ok: bool) -> domain.Domain_Error {
	if !v.has do return domain.Domain_Error{}
	v.has = false
	if ok {
		if committed, err := iface.unit_of_work_commit(&v.tx); !committed do return err
		return domain.Domain_Error{}
	}
	iface.unit_of_work_rollback(&v.tx)
	return domain.Domain_Error{}
}

set_uow_factory :: proc(service: ^Taskchain_Service, factory: ^iface.Unit_Of_Work_Factory) {
	service.uow_factory = factory
}

Create_Chain_Input :: struct {
	title: string,
	description: string,
	owner_user_id: string,
	// kind ∈ {ticket, workflow}; "" and the pre-v2 "team_work" mean ticket.
	kind: string,
	coordinator_agent_id: string,
}

Update_Chain_Input :: struct {
	title: string,
	description: string,
	// has_description distinguishes "absent" (leave as-is) from "explicitly set"
	// (including clearing to empty), mirroring has_coordinator.
	has_description: bool,
	status: string,
	// coordinator_agent_instance_id sets/changes the chain's designated coordinator
	// after creation (H5 finding: chains created via a user token had an empty
	// coordinator and PATCH could not set one). has_coordinator distinguishes
	// "absent" from "explicitly clear". The target must belong to the same chain.
	coordinator_agent_instance_id: string,
	has_coordinator: bool,
	// title_source records who set the title ("default"|"agent"|"user"). When an
	// agent or user explicitly renames the chain we stamp this so the activity-
	// gated title-nudge engine (T2) stops nudging. Empty = leave unchanged.
	title_source: string,
	is_pinned: bool,
	has_is_pinned: bool,
	// Chain cap (REQ-SCHED-34). has_* distinguishes "absent" from "set".
	// max_parallel 0 removes the cap (and the reserve); otherwise M >= 2 and
	// 1 <= review_reserve <= M - 1, with review_reserve defaulting to 1.
	max_parallel: int,
	has_max_parallel: bool,
	review_reserve: int,
	has_review_reserve: bool,
	// execution_mode (REQ-SBX-1): "" inherits the project's, "host" or "sandbox".
	// Only the user's own session may change it.
	execution_mode: string,
	has_execution_mode: bool,
}

// apply_chain_caps validates and applies a chain-cap change (REQ-SCHED-34,
// spec decision 3). Returns true when the stored caps changed.
apply_chain_caps :: proc(chain: ^domain.Task_Chain, input: Update_Chain_Input) -> (bool, domain.Domain_Error) {
	if !input.has_max_parallel && !input.has_review_reserve do return false, {}
	m := chain.max_parallel
	r := chain.review_reserve
	if input.has_max_parallel do m = input.max_parallel
	if input.has_review_reserve do r = input.review_reserve
	if m < 0 do return false, domain.domain_error(.Validation_Failed, "max_parallel must be 0 (no cap) or at least 2")
	if m == 0 {
		if input.has_review_reserve && input.review_reserve != 0 && !input.has_max_parallel do return false, domain.domain_error(.Validation_Failed, "review_reserve needs max_parallel; set max_parallel first")
		r = 0
	} else {
		if m < 2 do return false, domain.domain_error(.Validation_Failed, "max_parallel must be at least 2: a cap of 1 with reviews cannot avoid deadlock")
		if !input.has_review_reserve && r < 1 do r = 1
		if r < 1 do return false, domain.domain_error(.Validation_Failed, "review_reserve must be at least 1")
		if r > m - 1 {
			if input.has_review_reserve do return false, domain.domain_error(.Validation_Failed, "review_reserve must be at most max_parallel - 1")
			r = m - 1
		}
	}
	changed := m != chain.max_parallel || r != chain.review_reserve
	chain.max_parallel = m
	chain.review_reserve = r
	return changed, {}
}

// Create_Task_Input (Task System v2). The brief carries goal/acceptance/
// inputs/assignee/reviewers/budget; the convenience fields below are merged
// into it so ctl/UI callers that only know assignee + reviewers keep working.
Create_Task_Input :: struct {
	chain_id: domain.Task_Chain_ID,
	title: string,
	description: string,
	owner_user_id: string,
	// brief_json: a JSON object; "" → built from title/description + the fields below.
	brief_json: string,
	// assignee_agent_id pins the worker TEMPLATE (brief.assignee). Instance pins are gone.
	assignee_agent_id: string,
	// review_roles: REMOVED (REQ-SCHED-8). Kept only so a caller that still sends
	// it is refused with review_roles_removed instead of being ignored.
	review_roles: []string,
	// reviewer_agent_ids: agent ids (or `user`) added to brief.reviewers.
	reviewer_agent_ids: []string,
	requires_user_approval: bool,
	has_requires_user_approval: bool,
	// priority sets the task priority (P0/P1/P2) at create time. has_priority
	// distinguishes an explicit choice from "field absent" so a create that omits
	// priority keeps the documented P2 default (REQ-CLI-2).
	priority: domain.Task_Priority,
	has_priority: bool,
	depends_on: []domain.Task_ID,
	// bridge_id pins the task to a specific bridge (REQ-TB-1). Empty = inherit
	// (resolved at grant time). A non-empty value must reference a bridge owned by
	// the chain owner.
	bridge_id: string,
	// kind: task (default) or gate (workflow materialiser only).
	kind: domain.Task_Kind,
	// repo_id / dest_ref attach the task to a repo (delivery records) as it is
	// created, before anything can start it. dest_ref needs repo_id; "" = the
	// repo's default branch. Without repo_id the chain's repo is inherited.
	repo_id: string,
	dest_ref: string,
}

Update_Task_Input :: struct {
    require_requirements_context: bool,
	// Public adapters supply the revision they read and a sealed change reason.
	// Zero keeps trusted internal callers compatible; every route still records
	// requirement history. It is not the broad MCP record revision.
	expected_requirements_revision: i64,
	requirements_reason: string,
	requirements_request_id: string,
	title: string,
	description: string,
	// brief_json is a top-level key merge into the stored brief (an explicit
	// null removes a key); replace_brief swaps the whole brief instead. Keys
	// outside taskv2.BRIEF_KEYS are rejected. Live goal/acceptance edits are versioned.
	brief_json: string,
	replace_brief: bool,
	assignee_agent_id: string,
	has_assignee: bool,
	// review_roles / has_review_roles: REMOVED (REQ-SCHED-8); a caller that
	// still sends them is refused with review_roles_removed.
	review_roles: []string,
	has_review_roles: bool,
	reviewer_agent_ids: []string,
	// has_reviewers: the request carried `reviewers` (possibly empty), so the
	// task's named reviewers are replaced; absent leaves them untouched.
	has_reviewers: bool,
	requires_user_approval: bool,
	has_requires_user_approval: bool,
	// priority sets the task priority (P0/P1/P2). has_priority distinguishes an
	// explicit change from "field absent" so a PATCH that omits priority leaves it
	// untouched. A priority change re-orders the matcher's ready queue.
	priority: domain.Task_Priority,
	has_priority: bool,
	depends_on: []domain.Task_ID,
	has_depends_on: bool,
	// bridge_id repins the task's bridge (REQ-TB-1). nil = field absent: leave the
	// current pin untouched. A non-nil pointer is the new value — pointing at ""
	// clears the pin back to inherit. A pin edit is a brief edit: 409 while leased.
	bridge_id: ^string,
}

Task_Comment_Input :: struct {
	delegated_client_id,delegated_grant_id:string,
	// The external instance the delegated client works as. The caller verified
	// that it holds the task's claim and is bound to that grant.
	delegated_agent_instance_id:string,
	task_id: domain.Task_ID,
	body: string,
	notify: []string,
}

Comment_Input :: struct {
	task_id: domain.Task_ID,
	body: string,
}

new_taskchain_service :: proc(repo: ^iface.Taskchain_Repository, agents: ^iface.Agent_Repository, clock: ^platform.Clock, ids: ^platform.ID_Generator) -> Taskchain_Service {
	return Taskchain_Service{repo = repo, agents = agents, clock = clock, ids = ids}
}

new_taskchain_service_with_runtime :: proc(repo: ^iface.Taskchain_Repository, agents: ^iface.Agent_Repository, bridge_command_sink: project.Bridge_Command_Sink, clock: ^platform.Clock, ids: ^platform.ID_Generator) -> Taskchain_Service {
	return Taskchain_Service{repo = repo, agents = agents, clock = clock, ids = ids, bridge_command_sink = bridge_command_sink}
}

set_agent_service :: proc(service: ^Taskchain_Service, agent_svc: ^agent.Agent_Service) {
	if service == nil do return
	service.agent_service = agent_svc
}

set_event_bus :: proc(service: ^Taskchain_Service, bus: ^events.User_Event_Bus) {
	if service == nil do return
	service.event_bus = bus
}

set_shell_session_service :: proc(service: ^Taskchain_Service, shell_svc: ^shell_session.Shell_Session_Service) {
	if service == nil do return
	service.shell_sessions = shell_svc
}

set_engine :: proc(service: ^Taskchain_Service, engine: ^taskv2.Service) {
	if service == nil do return
	service.engine = engine
}

// engine_actor maps the caller to the event actor recorded by the engine.
engine_actor :: proc(auth: contracts.Auth_Context) -> taskv2.Actor {
	return taskv2.actor_from_auth(auth)
}

// reap_chain_servers_on_close kills every live SERVER of a chain that has just reached a
// terminal status (REQ-SHELL-9 trigger A). It is a no-op for any other status and for a
// service with no shell-session service wired.
//
// WHY THIS PROC EXISTS RATHER THAN THREE INLINE CALLS: there are THREE paths that close a
// chain, and no single choke point that sees all three.
//   taskchain_service.odin:402  update_chain          — an explicit status in a PATCH
//   taskchain_service.odin:529  change_chain_status   — the dedicated verb
//   taskchain_service.odin:685  sync_chain_status_from_tasks — THE AUTO-COMPLETE
// The third is the one that matters: it is how a chain finishes in the normal case, when
// the last task reaches a terminal status. Hooking only the two manual paths — which is
// what REQ-SHELL-9's description originally prescribed — would have produced a feature
// that passes its tests and reaps nothing in production.
//
// CALLING ONE IDEMPOTENT PROC FROM EVERY CLOSE PATH IS NOT THE SAME AS HOPING PARTIAL
// COVERAGE ADDS UP. The reap refuses a server that is already terminal or already carries
// a kill intent (shell_session_reap.odin, _reap_kill_if_eligible), so running it twice is
// defined behaviour, not luck. That property is required by the task in its own right;
// this call pattern only depends on it.
//
// THE TERMINAL SET IS {Completed, Cancelled, Archived} — deliberately the SAME set
// broadcast_chain_status_notice follows below and fanout_chain_status_changed uses at
// subscription.odin:240, rather than a new narrower one. The user asked for "completes";
// cancelled must reap too, because the hub already tells every member "All task
// activities halted" on a cancel and a surviving server would make that a lie; archived
// must reap because valid_chain_transition allows Active -> Archived directly, so it is a
// real close path for a chain that was never completed. Reusing the existing set means
// this cannot drift from the hub's own notion of a closed chain.
//
// REOPENING (Completed -> Active) DOES NOT RESTART ANYTHING. The processes are gone and
// the hub cannot restart what it did not keep; whoever reopens a chain starts what they
// still need.
//
// Deliberately NOT hooked into fanout_chain_status_changed, which IS called by all three
// paths and already has the terminal test: it early-returns at subscription.odin:229 when
// no bridge command sink is configured, which would silently condition a lifecycle
// guarantee on a NOTIFICATION concern.
reap_chain_servers_on_close :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain, next: domain.Task_Chain_Status) {
	if service == nil || service.shell_sessions == nil do return
	if next != .Completed && next != .Cancelled && next != .Archived do return
	_ = shell_session.shell_session_reap_chain_servers(service.shell_sessions, string(chain.owner_user_id), string(chain.chain_id))
}

// is_instance_member_or_coordinator: membership OR coordinator authority, read
// from the SINGLE canonical source (H9) — the task_chain_members table. The
// coordinator is just a member whose role is "coordinator"; both notions live in
// one table, so there is no dual-source drift.
is_instance_member_or_coordinator :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain, instance_id: string) -> bool {
	if instance_id == "" do return false
	members, err := iface.taskchain_list_members_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
	if err.code != .None do return false
	for m in members {
		if m.agent_instance_id == instance_id do return true
	}
	return false
}

// is_chain_coordinator (H9): the SINGLE canonical source of who coordinates a
// chain is the task_chain_members table (a member with role == "coordinator").
// The task_chains.coordinator_agent_instance_id column is now only a DERIVED
// MIRROR kept for API/UI back-compat (stamped by coordinator_sync_mirror on
// write) and is NEVER consulted for authority here. This removes the dual-source
// drift where an empty column + a coordinator member locked the real coordinator
// out. Because it reads the members table, one agent can coordinate multiple
// chains and multiple agents could hold the coordinator role on a chain.
is_chain_coordinator :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain, instance_id: string) -> bool {
	if instance_id == "" do return false
	members, err := iface.taskchain_list_members_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
	if err.code != .None do return false
	for m in members {
		if m.agent_instance_id == instance_id && m.role == "coordinator" do return true
	}
	return false
}

// coordinator_primary_instance returns the current coordinator instance id from
// the canonical members table (the earliest-created coordinator member if more
// than one holds the role), or "" if the chain has no coordinator member. Used to
// stamp the derived mirror column and to serialize coordinator identity.
coordinator_primary_instance :: proc(service: ^Taskchain_Service, chain_id: domain.Task_Chain_ID, owner: domain.User_ID) -> string {
 id,_:=coordinator_primary_instance_checked(service,chain_id,owner)
 return id
}
coordinator_primary_instance_checked :: proc(service: ^Taskchain_Service, chain_id: domain.Task_Chain_ID, owner: domain.User_ID) -> (string,domain.Domain_Error) {
 members,err:=iface.taskchain_list_members_by_chain(service.repo,chain_id,owner)
 if err.code!=.None do return "",err
 for m in members do if m.role=="coordinator" do return m.agent_instance_id,{}
 return "",{}
}

// coordinator_sync_mirror recomputes the derived coordinator_agent_instance_id
// mirror column from the canonical members table and persists the chain if it
// changed. Call after any coordinator-member mutation so the back-compat column
// always reflects the single source (never independently authoritative).
coordinator_sync_mirror :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain) -> domain.Task_Chain {
	primary := coordinator_primary_instance(service, chain.chain_id, chain.owner_user_id)
	if chain.coordinator_agent_instance_id == primary do return chain
	updated := chain
	updated.coordinator_agent_instance_id = primary
	saved, ok, _ := save_chain_with_catalog(service, updated)
	if ok do return saved
	return updated
}

// set_chain_coordinator changes the coordinator via the canonical members table:
// demote any existing coordinator member(s) to "member", upsert the target as a
// "coordinator" member, then sync the derived mirror. An empty target clears the
// coordinator (all coordinators demoted). Returns the chain with the mirror
// stamped. Same-chain/same-owner validation of a non-empty target is the caller's
// responsibility (mirrors the existing agent_instance_same_chain check).
set_chain_coordinator :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain, target_instance_id: string) -> domain.Task_Chain {
	now := platform.clock_now(service.clock)
	members, err := iface.taskchain_list_members_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
	if err.code == .None {
		for m in members {
			if strings.has_prefix(m.agent_instance_id, "agt_") {
				// Clean up any legacy phantom agent_id member
				iface.taskchain_remove_member(service.repo, chain.chain_id, m.agent_instance_id, chain.owner_user_id)
				continue
			}
			if m.role == "coordinator" && m.agent_instance_id != target_instance_id {
				demoted := m
				demoted.role = "member"
				iface.taskchain_save_member(service.repo, demoted)
			}
		}
	}
	if target_instance_id != "" {
		coordinator := domain.Task_Chain_Member{
			chain_id = chain.chain_id,
			agent_instance_id = target_instance_id,
			owner_user_id = chain.owner_user_id,
			role = "coordinator",
			created_at = now,
		}
		iface.taskchain_save_member(service.repo, coordinator)
	}
	return coordinator_sync_mirror(service, chain)
}

list_chains :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context) -> ([]domain.Task_Chain, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return nil, err
	chains, list_err := iface.taskchain_list_chains_by_owner(service.repo, owner)
	if list_err.code != .None do return nil, list_err
	// READ (REQ-SEC-3): owner-scoped, not membership-scoped. Both a browser Session and
	// Instance_Token see ALL chains of their owner; an agent may list (and then
	// read) chains it is not a member of, as long as they belong to the same owner.
	// owner_from_auth above already guarantees cross-owner isolation.
	return chains, domain.Domain_Error{}
}

recall_feed_page :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, after_revision: i64, limit: int, extended := true) -> (contracts.Recall_Feed_Page, domain.Domain_Error) {
	if auth.kind != .Bridge_Token do return {}, domain.domain_error(.Forbidden, "bridge authentication is required")
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, err
	return iface.taskchain_recall_feed_page(service.repo, owner, after_revision, limit, extended)
}

search_feed_revision :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context) -> (i64, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return 0, err
	return iface.taskchain_search_latest_revision(service.repo, owner)
}

search_feed_changes :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, after_revision: i64, limit: int) -> ([]domain.Task_Chain_Search_Change, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return nil, err
	return iface.taskchain_search_list_changes(service.repo, owner, after_revision, limit)
}

// list_chains_coordinated_by (H9 R4): the chains an agent instance coordinates,
// from the single canonical source (members table, role='coordinator'). When the
// caller is an Instance_Token and no explicit target is given, defaults to the
// caller's own instance. Owner-scoped: an instance token can only ever see its
// own owner's chains.
list_chains_coordinated_by :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, agent_instance_id: string) -> ([]domain.Task_Chain, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return nil, err
	target := agent_instance_id
	if target == "" && auth.kind == .Instance_Token do target = auth.agent_instance_id
	if target == "" do return nil, domain.domain_error(.Validation_Failed, "agent_instance_id is required")
	return iface.taskchain_list_chains_by_coordinator(service.repo, target, owner)
}

get_chain :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	chain, ok, err := iface.taskchain_get_chain(service.repo, chain_id)
	if !ok do return domain.Task_Chain{}, false, err
	if owner_ok, owner_err := ownership.require_owner(auth, chain.owner_user_id); !owner_ok do return domain.Task_Chain{}, false, owner_err
	if auth.kind == .Instance_Token {
		if !is_instance_member_or_coordinator(service, chain, auth.agent_instance_id) {
			return domain.Task_Chain{}, false, domain.domain_error(.Forbidden, "agent instance is not a member or coordinator of this chain")
		}
	}
	return chain, true, domain.Domain_Error{}
}

// Owner-scoped orchestration validates the authenticated instance row as well
// as the target owner. Membership and coordinator identity remain separate.
require_orchestration_actor :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context) -> domain.Domain_Error {
	if auth.kind == .Instance_Token {
		if auth.agent_instance_id == "" || service.agents == nil do return domain.domain_error(.Forbidden, "known owner agent instance required")
		inst, found, err := iface.agent_get_instance(service.agents, auth.agent_instance_id)
		if err.code != .None do return err
		if !found || string(inst.owner_user_id) != auth.user_id do return domain.domain_error(.Forbidden, "known owner agent instance required")
	} else if !contracts.is_user_auth(auth) {
		return domain.domain_error(.Forbidden, "owner authentication required")
	}
	return {}
}

get_chain_for_owner_write :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	if err := require_orchestration_actor(service, auth); err.code != .None do return {}, false, err
	return get_chain_for_read(service, auth, chain_id)
}

// get_chain_for_read (REQ-SEC-3): the READ-ONLY authorizer. It enforces ONLY
// ownership (require_owner) — an Instance_Token may read ANY chain of its own
// owner, even one it does not belong to (e.g. the Curator or a worker inspecting
// another coordinator's chain). It deliberately DROPS the membership check that
// get_chain applies; owner isolation is untouched (cross-owner still 404s via
// require_owner). WRITES must NOT use this — they call the membership-gated
// get_chain (plus their own coordinator/assignee guards), or the explicitly
// owner-scoped get_chain_for_owner_write for the verbs listed there.
get_chain_for_read :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	chain, ok, err := iface.taskchain_get_chain(service.repo, chain_id)
	if !ok do return domain.Task_Chain{}, false, err
	if owner_ok, owner_err := ownership.require_owner(auth, chain.owner_user_id); !owner_ok do return domain.Task_Chain{}, false, owner_err
	return chain, true, domain.Domain_Error{}
}

list_tasks :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID) -> ([]domain.Task, domain.Domain_Error) {
	// READ: owner-scoped, not membership-scoped (REQ-SEC-3).
	chain, ok, err := get_chain_for_read(service, auth, chain_id)
	if !ok do return nil, err
	return iface.taskchain_list_tasks_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
}

// task_counts_by_chain returns chain_id -> task count for the authenticated owner
// in one query. The task-chains list uses it to show per-chain totals and to drop
// empty chains without reading every chain's tasks. Caller owns the map.
task_counts_by_chain :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context) -> (map[string]iface.Chain_Task_Rollup, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return make(map[string]iface.Chain_Task_Rollup), err
	return iface.taskchain_task_counts_by_chain(service.repo, owner)
}

create_chain :: proc(
	service: ^Taskchain_Service,
	auth: contracts.Auth_Context,
	input: Create_Chain_Input,
) -> (
	domain.Task_Chain,
	bool,
	domain.Domain_Error,
) {
	// Keep creation and its automatic bot watch atomic.
	if service.uow_factory == nil do return create_chain_impl(service, auth, input)
	uow, began, err := iface.unit_of_work_begin(service.uow_factory)
	if !began do return {}, false, err
	chain, ok, cerr := create_chain_impl(service, auth, input)
	if !ok {iface.unit_of_work_rollback(&uow); return {}, false, cerr}
	if committed, commit_err := iface.unit_of_work_commit(&uow); !committed do return {}, false, commit_err
	return chain, true, {}
}


create_chain_impl :: proc(
	service: ^Taskchain_Service,
	auth: contracts.Auth_Context,
	input: Create_Chain_Input,
) -> (
	domain.Task_Chain,
	bool,
	domain.Domain_Error,
) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return domain.Task_Chain{}, false, err
	if input.title == "" do return domain.Task_Chain{}, false, domain.domain_error(.Validation_Failed, "chain title is required")
	// Only mixed_work is accepted; an empty value uses that same default at this
	// boundary. Deprecated execution types fail validation.
	kind, kind_ok := domain.normalize_chain_kind(input.kind)
	if !kind_ok do return domain.Task_Chain{}, false, domain.domain_error(.Validation_Failed, "all task chains use kind mixed_work; ticket/workflow chain types are unsupported")
	now := platform.clock_now(service.clock)
	coordinator_id := input.coordinator_agent_id
	if auth.kind == .Instance_Token && coordinator_id == "" {
		coordinator_id = auth.agent_instance_id
	}
	chain := domain.Task_Chain {
		chain_id                      = domain.Task_Chain_ID(platform.generate_id(service.ids, "chain_")),
		owner_user_id                 = owner,
		title                         = input.title,
		description                   = input.description,
		publish_state                 = .Draft,
		status                        = .Active,
		kind                          = kind,
		// coordinator_agent_instance_id is a DERIVED MIRROR (H9): it is stamped from
		// the canonical members table below, never set as an independent authority.
		coordinator_agent_instance_id = "",
		defaults_json                 = "{}",
		created_at                    = now,
		updated_at                    = now,
	}
	saved_chain, save_ok, save_err := save_chain_with_catalog(service, chain)
	if !save_ok do return domain.Task_Chain{}, false, save_err

	// Write the coordinator to the SINGLE canonical source (members table), then
	// stamp the derived mirror column. An instance creator defaults to coordinator;
	// a user-token creator may name one via coordinator_agent_id.
	if coordinator_id != "" && !strings.has_prefix(coordinator_id, "agt_") {
		if e := promote_task_instance(service, owner, coordinator_id); e.code != .None do return {}, false, e
		member := domain.Task_Chain_Member {
			chain_id          = saved_chain.chain_id,
			agent_instance_id = coordinator_id,
			owner_user_id     = owner,
			role              = "coordinator",
			created_at        = now,
		}
		iface.taskchain_save_member(service.repo, member)
		saved_chain = coordinator_sync_mirror(service, saved_chain)
	}

	if auth.kind == .Instance_Token {
		inbox := eventinbox.Service {
			factory = service.uow_factory,
			ids     = service.ids,
		}
		if werr := eventinbox.auto_watch_bot(&inbox, string(owner), auth.agent_instance_id, string(saved_chain.chain_id), ""); werr.code != .None do return {}, false, werr
	}
	return saved_chain, true, domain.Domain_Error{}
}


update_chain :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, input: Update_Chain_Input) -> (domain.Task_Chain, bool, domain.Domain_Error) {
 v := verb_begin(service)
 if service.uow_factory != nil && !v.has do return {}, false, domain.domain_error(.Internal_Error, "could not begin chain update transaction")
 out, ok, err := update_chain_impl(service, auth, chain_id, input)
 if cerr := verb_end(&v, ok); cerr.code != .None do return {}, false, cerr
 return out, ok, err
}

update_chain_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, input: Update_Chain_Input) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	chain, ok, err := get_chain_for_owner_write(service, auth, chain_id)
	if !ok do return domain.Task_Chain{}, false, err
	if input.has_coordinator && auth.kind == .Instance_Token && !is_chain_coordinator(service, chain, auth.agent_instance_id) {
		return domain.Task_Chain{}, false, domain.domain_error(.Forbidden, "only chain coordinator can perform this action")
	}
	if input.status != "" && chain_status_from_string(input.status) == .Completed do return {}, false, domain.domain_error(.Validation_Failed, "use complete with expected_work_revision and final summary")
	if (input.has_max_parallel || input.has_review_reserve) && auth.kind == .Instance_Token && !is_chain_coordinator(service, chain, auth.agent_instance_id) {
		return domain.Task_Chain{}, false, domain.domain_error(.Forbidden, "only chain coordinator can change the chain caps")
	}
	if input.has_execution_mode {
		if !contracts.is_direct_user_auth(auth) do return domain.Task_Chain{}, false, domain.domain_error(.Forbidden, "only the user can change a chain's execution mode", `{"code":"user_only"}`)
		if input.execution_mode != domain.EXECUTION_MODE_INHERIT && !domain.execution_mode_valid(input.execution_mode) do return domain.Task_Chain{}, false, domain.domain_error(.Validation_Failed, "execution_mode must be \"\", \"host\" or \"sandbox\"")
		chain.execution_mode = input.execution_mode
	}
	caps_changed, caps_err := apply_chain_caps(&chain, input)
	if caps_err.code != .None do return {}, false, caps_err
	if input.title != "" do chain.title = input.title
	if input.title_source == "agent" || input.title_source == "user" || input.title_source == "default" do chain.title_source = input.title_source
	// has_description allows explicit clearing (pass ""); a bare non-empty
	// description also still sets it for existing callers that don't set the flag.
	if input.has_description || input.description != "" do chain.description = input.description
	if input.has_coordinator {
		// Setting/changing the coordinator goes through the SINGLE canonical source
		// (members table) via set_chain_coordinator; the column is only the derived
		// mirror. A non-empty target must belong to this chain (same-owner+membership).
		if input.coordinator_agent_instance_id != "" {
			if same, same_err := agent_instance_same_chain(service, input.coordinator_agent_instance_id, chain); !same do return domain.Task_Chain{}, false, same_err
			if e := promote_task_instance(service, chain.owner_user_id, input.coordinator_agent_instance_id); e.code != .None do return {}, false, e
		}
		chain = set_chain_coordinator(service, chain, input.coordinator_agent_instance_id)
		// MEM-6 #9: notify the newly-designated coordinator.
		if input.coordinator_agent_instance_id != "" do notify_coordinator_assigned(service, auth, chain, input.coordinator_agent_instance_id)
	}
	status_reopened := false
	status_closed := false
	closed_status: domain.Task_Chain_Status
	draft := chain.publish_state != .Published
	if input.status != "" {
		st := chain_status_from_string(input.status)
		// Same draft rule as change_chain_status_impl: only cancel or archive.
		if draft && st != chain.status && st != .Cancelled && st != .Archived do return domain.Task_Chain{}, false, domain.domain_error(.Conflict, "draft chain has no execution status", `{"code":"chain_draft"}`)
        if st == .Cancelled && service.engine != nil {
         if err := taskv2.work_require_chain_merges_settled(service.engine, chain); err.code != .None do return {}, false, err
        }
		if st != chain.status {
			if !valid_chain_transition(chain.status, st) do return domain.Task_Chain{}, false, domain.domain_error(.Conflict, "invalid chain status transition", `{"code":"invalid_transition"}`)
			status_reopened = st == .Active
			chain.status = st
			if st == .Completed || st == .Cancelled {
				chain.completed_at = platform.clock_now(service.clock)
			} else if st == .Active {
				// Reopening clears the terminal completion timestamp.
				chain.completed_at = ""
			}
			if st == .Completed || st == .Cancelled || st == .Archived {
				status_closed = true
				closed_status = st
			}
		}
	}
	if input.has_is_pinned {
		if input.is_pinned && !chain.is_pinned {
			pinned_count, count_err := iface.taskchain_count_pinned_chains(service.repo, chain.owner_user_id)
			if count_err.code == .None && pinned_count >= domain.TASK_CHAINS_MAX_PINNED {
				return domain.Task_Chain{}, false, domain.domain_error(.Validation_Failed, "maximum of 10 pinned task chains allowed; unpin an existing chain first")
			}
			chain.is_pinned = true
			chain.pinned_at = platform.clock_now(service.clock)
		} else if !input.is_pinned && chain.is_pinned {
			chain.is_pinned = false
			chain.pinned_at = ""
		}
	}
	chain.updated_at = platform.clock_now(service.clock)
	saved, save_ok, save_err := save_chain_with_catalog(service, chain)
	if save_ok && status_closed {
		// Task System v2: a closed chain reclaims every lease (stop[] the holders,
		// coordinator exempt); a CANCELLED chain also cancels its open tasks.
		engine_chain_closed(service, auth, saved, closed_status, cancel_tasks = draft)
		chain_status_effects_after_commit(service, auth, saved, closed_status)
	}
	if save_ok && status_reopened do chain_status_effects_after_commit(service, auth, saved, .Active)
	// A changed cap re-runs the matcher: a raised cap may admit queued grants.
	// A lowered cap evicts nothing (spec 12); grants stop until counts fall.
	if save_ok && caps_changed && !status_closed && service.engine != nil do _ = taskv2.fleet_changed(service.engine, saved)
	return saved, save_ok, save_err
}

pin_chain :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, pinned: bool) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	chain, ok, err := get_chain_for_read(service, auth, chain_id)
	if !ok do return domain.Task_Chain{}, false, err
	if owner_ok, owner_err := ownership.require_owner(auth, chain.owner_user_id); !owner_ok do return domain.Task_Chain{}, false, owner_err
	if pinned {
		if chain.is_pinned do return chain, true, domain.Domain_Error{}
		count, count_err := iface.taskchain_count_pinned_chains(service.repo, chain.owner_user_id)
		if count_err.code == .None && count >= domain.TASK_CHAINS_MAX_PINNED {
			return domain.Task_Chain{}, false, domain.domain_error(.Validation_Failed, "maximum of 10 pinned task chains allowed; unpin an existing chain first")
		}
		chain.is_pinned = true
		chain.pinned_at = platform.clock_now(service.clock)
	} else {
		if !chain.is_pinned do return chain, true, domain.Domain_Error{}
		chain.is_pinned = false
		chain.pinned_at = ""
	}
	chain.updated_at = platform.clock_now(service.clock)
	return save_chain_with_catalog(service, chain)
}

list_pinned_chains :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context) -> ([]domain.Task_Chain, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return nil, err
	return iface.taskchain_list_pinned_chains(service.repo, owner)
}

// set_own_chain_title lets an authenticated owner agent rename a chain,
// stamping title_source="agent" so the activity-gated nudge engine stops nudging.
set_own_chain_title :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id, title: string) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	if auth.kind != .Instance_Token || auth.agent_instance_id == "" do return domain.Task_Chain{}, false, domain.domain_error(.Forbidden, "instance token is required")
	next := strings.trim_space(title)
	if next == "" do return domain.Task_Chain{}, false, domain.domain_error(.Validation_Failed, "chain title is required")
	if err := domain.validate_capped_text("chain title", next, domain.CHAIN_TITLE_MAX_BYTES); err.code != .None do return domain.Task_Chain{}, false, err
	return update_chain(service, auth, domain.Task_Chain_ID(chain_id), Update_Chain_Input{title = next, title_source = "agent"})
}

// set_own_chain_description lets an authenticated agent instance set/clear the
// description of any chain of its owner. Pass "" to clear.
set_own_chain_description :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id, description: string) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	if auth.kind != .Instance_Token || auth.agent_instance_id == "" do return domain.Task_Chain{}, false, domain.domain_error(.Forbidden, "instance token is required")
	next := strings.trim_space(description)
	if err := domain.validate_capped_text("chain description", next, domain.CHAIN_DESCRIPTION_MAX_BYTES); err.code != .None do return domain.Task_Chain{}, false, err
	return update_chain(service, auth, domain.Task_Chain_ID(chain_id), Update_Chain_Input{description = next, has_description = true})
}

publish_chain_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	chain, ok, err := get_chain_for_owner_write(service, auth, chain_id)
	if !ok do return domain.Task_Chain{}, false, err
	if chain.publish_state != .Draft do return domain.Task_Chain{}, false, domain.domain_error(.Conflict, "chain is already published", `{"code":"already_published"}`)
	// A draft closed by cancel or archive stays closed.
	if chain.status != .Active do return domain.Task_Chain{}, false, domain.domain_error(.Conflict, "chain must be active", `{"code":"chain_inactive"}`)
	// Atomic: every task's brief must be publishable, or nothing is published.
	if drafts, derr := iface.taskchain_list_tasks_by_chain(service.repo, chain_id, chain.owner_user_id); derr.code == .None {
		problems := make(map[string][]string, context.temp_allocator)
		for t in drafts {
			// A cancelled task never runs, so its brief is not checked.
			if t.state == .Cancelled do continue
			if missing := brief_publish_problems(service, chain, t); len(missing) > 0 do problems[string(t.task_id)] = missing
		}
		if len(problems) > 0 do return domain.Task_Chain{}, false, publish_problems_error(problems)
	}
	now := platform.clock_now(service.clock)
	chain.publish_state = .Published
	chain.status = .Active
	chain.published_at = now
	chain.updated_at = now
	saved_chain, save_ok, save_err := save_chain_with_catalog(service, chain)
	if !save_ok do return domain.Task_Chain{}, false, save_err

	tasks, err_t := iface.taskchain_list_tasks_by_chain(service.repo, chain_id, chain.owner_user_id)
	if err_t.code == .None {
		for t in tasks {
			t_copy := t
			t_copy.publish_state = .Published
			if t_copy.published_at == "" do t_copy.published_at = now
			t_copy.updated_at = now
			_, _, _ = save_task(service, t_copy)
		}
	}
	// Publishing IS the kickoff: the engine records `published` for every task,
	// refolds the chain (entry tasks become ready) and runs the matcher.
	if service.engine != nil {
		if eng_err := taskv2.chain_published(service.engine, saved_chain, engine_actor(auth)); eng_err.code != .None do return domain.Task_Chain{}, false, eng_err
	}
	return saved_chain, true, domain.Domain_Error{}
}

change_chain_status_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, next: domain.Task_Chain_Status) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	if next == .Completed do return {}, false, domain.domain_error(.Validation_Failed, "use complete with expected_work_revision and final summary")
	// REQ-AUTHZ-1: any agent instance of the chain's owner may change its
	// status; membership and the coordinator role are not required. Owner
	// isolation stays (cross-owner is refused by require_owner).
	chain, ok, err := get_chain_for_owner_write(service, auth, chain_id)
	if !ok do return domain.Task_Chain{}, false, err
	// A draft can only be closed (cancel or archive), never completed or
	// reopened; closing it starts nothing and cancels its open tasks.
	draft := chain.publish_state != .Published
	if draft && next != .Cancelled && next != .Archived do return domain.Task_Chain{}, false, domain.domain_error(.Conflict, "draft chain has no execution status", `{"code":"chain_draft"}`)
	if next == .Cancelled && service.engine != nil {
		if err := taskv2.work_require_chain_merges_settled(service.engine, chain); err.code != .None do return {}, false, err
	}
	if !valid_chain_transition(chain.status, next) do return domain.Task_Chain{}, false, domain.domain_error(.Conflict, "invalid chain status transition", `{"code":"invalid_transition"}`)
	status_reopened := next == .Active && chain.status != .Active
	now := platform.clock_now(service.clock)
	chain.status = next
	chain.updated_at = now
	if next == .Completed || next == .Cancelled {
		chain.completed_at = now
	} else if next == .Active {
		chain.completed_at = ""
	}
	saved, save_ok, save_err := save_chain_with_catalog(service, chain)
	// MEM-6 (#10): on chain close, broadcast a wake to all live members so any
	// long-running loops/tasks halt. REQ-SHELL-9 trigger A reaps the servers too.
	if save_ok && (next == .Completed || next == .Cancelled || next == .Archived) {
		engine_chain_closed(service, auth, saved, next, cancel_tasks = draft)
		chain_status_effects_after_commit(service, auth, saved, next)
	}
	if save_ok && status_reopened do chain_status_effects_after_commit(service, auth, saved, .Active)
	if save_ok && next == .Active && service.engine != nil {
		// Reopening a chain re-evaluates it (nothing restarts by itself; the
		// matcher grants whatever is ready).
		_ = taskv2.fleet_changed(service.engine, saved)
	}
	return saved, save_ok, save_err
}

// engine_chain_closed forwards a chain close to the engine: leases reclaimed,
// holders stopped, open tasks cancelled on a cancel. Best-effort (the chain row
// is already saved); the engine logs its own failures.
// cancel_tasks also cancels them on archive (a closed draft keeps no open task).
engine_chain_closed :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain: domain.Task_Chain, next: domain.Task_Chain_Status, cancel_tasks := false) {
	// C4.2a: a closed (archived, cancelled, completed) chain launches nothing that was
	// waiting for a remote bridge. The launcher's CAS also refuses a closed chain.
	if service.agents != nil {
		if _, perr := iface.agent_pending_start_clear_chain(service.agents, string(chain.chain_id)); perr.code != .None {
			fmt.eprintfln("hub: chain %s closed: pending starts not cleared: %s", chain.chain_id, perr.message)
		}
	}
	if service.engine == nil do return
	_ = taskv2.chain_closed(service.engine, chain, engine_actor(auth), cancel_tasks || next == .Cancelled)
}

// broadcast_chain_status_notice wakes every live member of a just-closed or
// reopened chain with a human-readable [Chain Closed]/[Chain Reopened] notice.
// Current chain/lease state is authoritative; the actor is not woken. MEM-6 spec
// §4 #10. Call it only after commit (chain_status_effects_after_commit).
broadcast_chain_status_notice :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain: domain.Task_Chain, next: domain.Task_Chain_Status, automatic := false) {
	if service.bridge_command_sink.send_runtime_command == nil || service.agents == nil do return
	actor := auth.agent_instance_id if auth.kind == .Instance_Token else ""
	members, merr := iface.taskchain_list_members_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
	if merr.code != .None do return

	reopened := next == .Active
	action := "chain_reopened" if reopened else "chain_closed"
	label := "[Chain Reopened]" if reopened else "[Chain Closed]"
	verb := "reopened" if reopened else "completed" if next == .Completed else ("cancelled" if next == .Cancelled else "archived")
	actor_display := resolve_actor_display(service, actor)
	defer delete(actor_display)
	actor_label := "the automatic archive policy" if automatic else actor_display
	title := strings.trim_space(chain.title)
	if title == "" do title = string(chain.chain_id)
	title_disp := truncate_runes(title, NOTICE_TITLE_MAX_RUNES)
	defer delete(title_disp)
	human_message := strings.concatenate({label, ` Task chain "`, title_disp, `" (`, string(chain.chain_id), ") was marked ", verb, " by ", actor_label, ". This notice may be stale. Run ham-ctl task-chain show ", string(chain.chain_id), " and ham-ctl lease next; current chain status and lease state are authoritative. Halt task activities only while the chain is closed; if active, continue according to your current lease."})
	defer delete(human_message)

	seen := make(map[string]bool)
	defer delete(seen)
	for m in members {
		id := m.agent_instance_id
		if id == "" || id == actor || seen[id] do continue
		seen[id] = true
		inst, inst_ok, _ := iface.agent_get_instance(service.agents, id)
		if !inst_ok || inst.bridge_id == "" do continue
		cmd_id := platform.generate_id(service.ids, "cmd_")
		b := strings.builder_make()
		strings.write_string(&b, `{"type":"notify_task_nudge","origin":"`)
		contracts.write_json_string(&b, action)
		strings.write_string(&b, `","command_id":"`)
		contracts.write_json_string(&b, cmd_id)
		strings.write_string(&b, `","agent_instance_id":"`)
		contracts.write_json_string(&b, id)
		strings.write_string(&b, `","task_id":"","chain_id":"`)
		contracts.write_json_string(&b, string(chain.chain_id))
		strings.write_string(&b, `","target_instance_id":"`)
		contracts.write_json_string(&b, id)
		strings.write_string(&b, `","target_role":"member","action":"`)
		contracts.write_json_string(&b, action)
		strings.write_string(&b, `","message":"`)
		contracts.write_json_string(&b, human_message)
		strings.write_string(&b, `","human_message":"`)
		contracts.write_json_string(&b, human_message)
		strings.write_string(&b, `","created_at":"`)
		contracts.write_json_string(&b, chain.updated_at)
		strings.write_string(&b, `"}`)
		_, _ = project.bridge_command_send_runtime(service.bridge_command_sink, project.Runtime_Command{bridge_id = inst.bridge_id, command_id = cmd_id, body_json = strings.to_string(b)})
		strings.builder_destroy(&b)
	}
}

valid_chain_transition :: proc(current, next: domain.Task_Chain_Status) -> bool {
	if current == next do return true
	switch current {
	case .Active: return next == .Completed || next == .Cancelled || next == .Archived
	// Recovery path: a completed chain can be reopened to Active by its
	// coordinator so an accidental completion is not permanently terminal.
	// Cancelled remains terminal, except it can be archived.
	case .Completed: return next == .Active || next == .Archived
	case .Cancelled: return next == .Archived
	case .Archived: return next == .Active
	}
	return false
}

// validate_task_bridge (REQ-TB-1): a non-empty per-task bridge pin must reference
// an existing bridge owned by the chain owner; empty is always valid (inherit,
// resolved at promotion time). Unknown and foreign bridges both surface as
// Not_Found so another owner's bridge existence is never leaked (same idiom as
// agent_service.validate_support_input).
validate_task_bridge :: proc(service: ^Taskchain_Service, owner: domain.User_ID, bridge_id: string) -> domain.Domain_Error {
	if bridge_id == "" do return domain.Domain_Error{}
	if service.agent_service == nil || service.agent_service.bridges == nil do return domain.domain_error(.Internal_Error, "bridge store unavailable; cannot validate task bridge_id")
	bridge, bridge_ok, bridge_err := iface.bridge_get_bridge(service.agent_service.bridges, bridge_id)
	if !bridge_ok do return bridge_err
	if bridge.owner_user_id != owner do return domain.domain_error(.Not_Found, "bridge not found")
	return domain.Domain_Error{}
}

// sync_chain_status_from_tasks (REQ-CHAIN-AUTO-STATUS-1):
// Synchronizes the parent task chain's status based on the lifecycle of its tasks:
// - Transitions a Completed chain to Active when a task is created or moved to non-terminal status.
// - Transitions an Active chain to Completed when all tasks reach completed or cancelled (with >=1 completed).
sync_chain_status_from_tasks :: proc(service: ^Taskchain_Service, chain_id: domain.Task_Chain_ID, owner: domain.User_ID) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	if service == nil do return domain.Task_Chain{}, false, domain.domain_error(.Internal_Error, "taskchain service is nil")
	chain, chain_ok, chain_err := iface.taskchain_get_chain(service.repo, chain_id)
	if !chain_ok do return domain.Task_Chain{}, false, chain_err

	// Completion is explicit; an idle batch never closes the work container.
	if owner != "" && chain.owner_user_id != owner do return {}, false, domain.domain_error(.Not_Found, "chain not found")
	return chain, true, domain.Domain_Error{}
}

// --- Tasks ---------------------------------------------------------------------

// build_brief_json merges the convenience fields of a create/update into a
// brief object. An explicit brief_json wins; otherwise goal defaults to the
// description (or the title) and acceptance stays empty until the publish
// validator requires it. The removed verify keys are never carried over.
build_brief_json :: proc(existing_brief, title, description, assignee_agent_id: string, has_assignee: bool, reviewers: []string = nil, has_reviewers := false) -> string {
	goal := jsonx.extract_string(existing_brief, "goal", "", true)
	if goal == "" do goal = strings.trim_space(description)
	if goal == "" do goal = strings.trim_space(title)
	assignee := jsonx.extract_string(existing_brief, "assignee", "", true)
	if has_assignee do assignee = strings.trim_space(assignee_agent_id)
	acceptance, acc_ok := jsonx.extract_raw_array(existing_brief, "acceptance", true)
	if !acc_ok do acceptance = "[]"
	inputs, in_ok := jsonx.extract_raw_array(existing_brief, "inputs", true)
	if !in_ok do inputs = "[]"
	budget, b_ok := jsonx.extract_raw_object(existing_brief, "budget", true)

	o := taskv2.json_begin()
	taskv2.json_str(&o, "goal", goal)
	taskv2.json_raw(&o, "acceptance", acceptance)
	taskv2.json_raw(&o, "inputs", inputs)
	if assignee != "" do taskv2.json_str(&o, "assignee", assignee)
	// Reviewers: the agents (and optionally `user`) that must approve THIS task.
	listed := taskv2.brief_reviewer_entries(existing_brief, context.temp_allocator)
	if has_reviewers {
		clear(&listed)
		for r in reviewers {
			id := strings.trim_space(r)
			if id == "" do continue
			dup := false
			for l in listed do if l == id { dup = true; break }
			if !dup do append(&listed, id)
		}
	}
	if len(listed) > 0 {
		nb := strings.builder_make(context.temp_allocator)
		strings.write_byte(&nb, '[')
		for r, i in listed {
			if i > 0 do strings.write_byte(&nb, ',')
			strings.write_byte(&nb, '"'); contracts.write_json_string(&nb, r); strings.write_byte(&nb, '"')
		}
		strings.write_byte(&nb, ']')
		taskv2.json_raw(&o, "reviewers", strings.to_string(nb))
	}
	if focus, fok := jsonx.extract_raw_object(existing_brief, "review_focus", true); fok do taskv2.json_raw(&o, "review_focus", focus)
	if b_ok do taskv2.json_raw(&o, "budget", budget)
	if output, ook := jsonx.extract_raw_object(existing_brief, "output", true); ook {
		taskv2.json_raw(&o, "output", output)
	} else if output_str := jsonx.extract_string(existing_brief, "output", "", true); output_str != "" {
		taskv2.json_str(&o, "output", output_str)
	}
	if on_output, onok := jsonx.extract_raw_object(existing_brief, "on_output", true); onok do taskv2.json_raw(&o, "on_output", on_output)
	// Gate-policy keys are not convenience fields; carry them over untouched.
	if rua, present := jsonx.extract_bool_literal(existing_brief, "requires_user_approval", true); present do taskv2.json_raw(&o, "requires_user_approval", "true" if rua else "false")
	if approver := jsonx.extract_string(existing_brief, "approver", "", true); approver != "" do taskv2.json_str(&o, "approver", approver)
	if gate, gok := jsonx.extract_raw_object(existing_brief, "gate", true); gok do taskv2.json_raw(&o, "gate", gate)
	return taskv2.json_end(&o)
}

// ---- brief validation at publish (plan §2.4, REQ-TV2-2) ---------------------------

is_brief_armored :: proc(s: string) -> bool {
	t := strings.trim_space(s)
	return domain.is_vault_armored(t)
}

// brief_publish_problems lists what a task's brief is missing for publish. It
// is taskv2.brief_publish_missing — the single publish validator (goal, ≥1
// acceptance item, an assignee) — applied to a stored task.
brief_publish_problems :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain, task: domain.Task) -> []string {
	return taskv2.brief_publish_missing(service.repo, chain, task.kind, task.brief_json)
}

@(private = "package")
publish_problems_error :: proc(problems: map[string][]string) -> domain.Domain_Error {
	b := strings.builder_make(context.temp_allocator)
	assignee_missing := false
	for _, missing in problems do for m in missing do if m == "assignee" do assignee_missing = true
	// A missing assignee is reported under its own code (REQ-SCHED-3).
	strings.write_string(&b, `{"code":"assignee_required","tasks":[` if assignee_missing else `{"code":"brief_incomplete","tasks":[`)
	first := true
	for task_id, missing in problems {
		if !first do strings.write_byte(&b, ',')
		first = false
		strings.write_string(&b, `{"task_id":"`); contracts.write_json_string(&b, task_id); strings.write_string(&b, `","missing":[`)
		for m, i in missing {
			if i > 0 do strings.write_byte(&b, ',')
			strings.write_byte(&b, '"'); contracts.write_json_string(&b, m); strings.write_byte(&b, '"')
		}
		strings.write_string(&b, "]}")
	}
	strings.write_string(&b, "]}")
	return domain.domain_error(.Validation_Failed, "brief incomplete: every published task needs a goal (≤2k), ≥1 acceptance item (≤20×200) and an assignee agent", strings.to_string(b))
}

// ensure_fleet_row guarantees a fleet row (capacity 1, no roles — REQ-SCHED-1)
// for an assignee or reviewer agent the task names, so the matcher can place and
// launch it (REQ-FLEET-DISPATCHER-1). An existing row is left as it is. The
// coordinator's agent gets none: it pulls its own items (spec SCHED 6.1).
ensure_fleet_row :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain, agent_id: string) -> domain.Domain_Error {
	id := strings.trim_space(agent_id)
	if id == "" || id == taskv2.REVIEWER_USER do return domain.Domain_Error{}
	if service.agents != nil {
		if _, ok, _ := iface.agent_get(service.agents, id); !ok do return domain.domain_error(.Not_Found, strings.concatenate({"agent template not found: ", id}))
	}
	if coord := chain_coordinator_agent(service, chain); coord != "" && coord == id do return domain.Domain_Error{}
	now := platform.clock_now(service.clock)
	fleet := domain.Task_Chain_Fleet{task_chain_id = chain.chain_id, agent_id = id, capacity = 1, min_warm = 0, idle_ttl_seconds = 600, created_at = now, updated_at = now}
	return iface.taskchain_ensure_fleet(service.repo, fleet)
}

// chain_coordinator_agent: the durable agent behind the chain's coordinator
// instance ("" when unknown).
chain_coordinator_agent :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain) -> string {
	if service.agents == nil || chain.coordinator_agent_instance_id == "" do return ""
	inst, ok, _ := iface.agent_get_instance(service.agents, chain.coordinator_agent_instance_id)
	return inst.agent_id if ok else ""
}

require_manual_task :: proc(task: domain.Task) -> domain.Domain_Error {
	if task.workflow_run_id != "" do return domain.domain_error(.Forbidden, "workflow task is engine-managed; use the run controls", `{"code":"workflow_task_managed"}`)
	return domain.Domain_Error{}
}

create_task_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, input: Create_Task_Input) -> (domain.Task, bool, domain.Domain_Error) {
	// WRITE. REQ-SEC-3 (close the create_task hole): fetch owner-scoped, then
	// enforce membership EXPLICITLY here. Cross-owner is rejected as Not_Found by
	// get_chain_for_read (require_owner); a same-owner non-member is Forbidden.
	chain, ok, err := get_chain_for_read(service, auth, input.chain_id)
	if !ok do return domain.Task{}, false, err
	if chain.status != .Active do return {}, false, domain.domain_error(.Conflict, "chain must be active", `{"code":"chain_inactive"}`)
	// Task System v2: only the chain COORDINATOR (or the owner) shapes the
	// ticket board; workers work their lease. (Ticket chains only — M3b.)
	if auth.kind == .Instance_Token && !is_chain_coordinator(service, chain, auth.agent_instance_id) {
		return domain.Task{}, false, domain.domain_error(.Forbidden, "only the chain coordinator or the owner can create tasks")
	}
	requested_owner := domain.User_ID(input.owner_user_id)
	if requested_owner == "" do requested_owner = chain.owner_user_id
	if same_ok, same_err := ownership.require_same_owner(chain.owner_user_id, requested_owner); !same_ok do return domain.Task{}, false, same_err
	if input.title == "" do return domain.Task{}, false, domain.domain_error(.Validation_Failed, "task title is required")
	if br_err := validate_task_bridge(service, chain.owner_user_id, input.bridge_id); br_err.code != .None do return domain.Task{}, false, br_err

	if len(input.review_roles) > 0 do return domain.Task{}, false, taskv2.review_roles_removed_error()
	// Reviewer agent ids (or `user`) join the brief's own reviewers.
	listed := taskv2.brief_reviewer_entries(input.brief_json, context.temp_allocator)
	for rid in input.reviewer_agent_ids {
		id := strings.trim_space(rid)
		dup := id == ""
		for n in listed do if n == id { dup = true; break }
		if !dup do append(&listed, id)
	}
	has_listed := len(input.reviewer_agent_ids) > 0
	// M2: legacy verify keys are accepted and dropped (the handler warns).
	brief, _ := taskv2.strip_removed_verify_keys(input.brief_json)
	if serr := validate_brief_schema(brief); serr.code != .None do return domain.Task{}, false, serr
	if strings.trim_space(brief) == "" || strings.trim_space(brief) == "{}" {
		brief = build_brief_json("{}", input.title, input.description, input.assignee_agent_id, input.assignee_agent_id != "", listed[:], has_listed)
	} else if input.assignee_agent_id != "" || has_listed {
		brief = build_brief_json(brief, input.title, input.description, input.assignee_agent_id, input.assignee_agent_id != "", listed[:], has_listed)
	}
	// Every task names its assignee agent and reviewer agents (REQ-SCHED-3/4);
	// a gate is decided, not worked.
	if input.kind != .Gate {
		if aerr := taskv2.validate_brief_assignment(service.agents, brief); aerr.code != .None do return domain.Task{}, false, aerr
	} else if verr := validate_named_reviewers(service, taskv2.brief_reviewer_entries(brief, context.temp_allocator)[:]); verr.code != .None {
		return domain.Task{}, false, verr
	}
	// Fleet rows for every agent the task names (no roles).
	if ferr := ensure_fleet_row(service, chain, taskv2.brief_assignee(brief)); ferr.code != .None do return domain.Task{}, false, ferr
	for rid in taskv2.brief_reviewer_agents(brief, context.temp_allocator) {
		if ferr := ensure_fleet_row(service, chain, rid); ferr.code != .None do return domain.Task{}, false, ferr
	}

	now := platform.clock_now(service.clock)
	if rerr := create_task_repo_check(service, chain.owner_user_id, input); rerr.code != .None do return domain.Task{}, false, rerr
	task := domain.Task{
		task_id = domain.Task_ID(platform.generate_id(service.ids, "task_")),
		chain_id = chain.chain_id,
		owner_user_id = chain.owner_user_id,
		title = input.title,
		description = input.description,
		publish_state = chain.publish_state,
		state = .Backlog,
		kind = input.kind,
		priority = input.has_priority ? input.priority : .P2,
		brief_json = brief,
		// The user reviews when asked explicitly or listed in brief.reviewers;
		// there is no other default (spec SCHED 6.2).
		requires_user_approval = (input.requires_user_approval if input.has_requires_user_approval else false) || taskv2.brief_lists_user(brief),
		bridge_id = input.bridge_id,
		created_at = now,
		updated_at = now,
	}
	if task.publish_state == .Published {
		// A task created on a LIVE chain is published at once, so its brief
		// must be publishable now (the same rule publish applies to drafts).
		if missing := brief_publish_problems(service, chain, task); len(missing) > 0 {
			problems := make(map[string][]string, context.temp_allocator)
			problems["(new task)"] = missing
			return domain.Task{}, false, publish_problems_error(problems)
		}
		task.published_at = now
	}
	saved_task, save_ok, save_err := save_task(service, task, insert_only = true)
	if !save_ok do return domain.Task{}, false, save_err
	// The repo goes on before the engine sees the task (task_created below
	// can dispatch it at once), so the worker is placed in the repo.
	if input.repo_id != "" {
		dr := service.delivery_records
		if _, serr := dr.set_task_repo(dr.ctx, string(chain.owner_user_id), string(saved_task.task_id), input.repo_id, strings.trim_prefix(input.dest_ref, "refs/heads/")); serr.code != .None {
			return domain.Task{}, false, serr
		}
	} else {
		create_task_default_repo(service, chain, saved_task.task_id)
	}

	for dep_id in input.depends_on {
		if _, dep_ok, dep_err := add_task_dependency_row(service, auth, saved_task.task_id, dep_id); !dep_ok {
			return domain.Task{}, false, dep_err
		}
	}

	if updated_chain, sync_ok, _ := sync_chain_status_from_tasks(service, chain.chain_id, chain.owner_user_id); sync_ok {
		chain = updated_chain
	}

	// Engine: `created` (+ `published` on a live chain) → refold → match_chain.
	if service.engine != nil {
		if eng_err := taskv2.task_created(service.engine, saved_task, engine_actor(auth)); eng_err.code != .None do return domain.Task{}, false, eng_err
		if fresh, fresh_ok, _ := iface.taskchain_get_task(service.repo, saved_task.task_id); fresh_ok do saved_task = fresh
	}
	return saved_task, true, domain.Domain_Error{}
}

// create_task_default_repo (C12.4; plan docs/plans/c12-git-app-increments.md row 4,
// rule agreed with the reviewer): only the FIRST task of a new chain in a REPO-ONLY
// project gets a default repo. All must hold, else the task is left as the trigger
// (367_repo_clone_url.sql) left it:
//   - no explicit repo (the caller's branch) and the trigger inherited nothing;
//   - this task is the chain's only task (an older chain whose tasks have no repo keeps
//     working that way);
//   - the chain has no chain directory (a chain working in a Git directory keeps the
//     directory's destination; dr_adopt_folder applies a folder's repo later);
//   - the chain's project (its coordinator instance's project, as the brief names it)
//     is repo-only: no default_path folder.
// Then it attaches agent.project_primary_repo with dest_ref = that repo's default
// branch, as the trigger copies both. A chain without a coordinator, a coordinator
// without a project, or a project without repos leaves the task without one. Best
// effort: a failure never fails the create, but it is logged (no secrets involved).
@(private = "file")
create_task_default_repo :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain, task_id: domain.Task_ID) {
	dr := service.delivery_records
	if dr == nil || dr.task_repo == nil || dr.set_task_repo == nil do return
	owner := string(chain.owner_user_id)
	fail :: proc(task_id: domain.Task_ID, what: string, err: domain.Domain_Error) {
		log.warnf("taskchain: default repo for task %s not applied: %s: %s", string(task_id), what, err.message)
	}
	if _, has, err := dr.task_repo(dr.ctx, owner, string(task_id)); err.code != .None || has {
		if err.code != .None do fail(task_id, "task repo read", err)
		return // inherited, or unreadable
	}
	tasks, terr := iface.taskchain_list_tasks_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
	if terr.code != .None {fail(task_id, "chain tasks read", terr); return}
	if len(tasks) != 1 do return // not the first task of a new chain
	dirs, derr := iface.taskchain_list_directories_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
	if derr.code != .None {fail(task_id, "chain directories read", derr); return}
	if len(dirs) > 0 do return // the chain works in a directory
	as := service.agent_service
	if as == nil || as.projects == nil || service.agents == nil || chain.coordinator_agent_instance_id == "" do return
	inst, found, ierr := iface.agent_get_instance(service.agents, chain.coordinator_agent_instance_id)
	if ierr.code != .None {fail(task_id, "coordinator read", ierr); return}
	if !found || inst.owner_user_id != chain.owner_user_id || string(inst.project_id) == "" do return
	proj, pfound, perr := iface.project_get(as.projects, inst.project_id)
	if perr.code != .None {fail(task_id, "project read", perr); return}
	if !pfound || proj.owner_user_id != chain.owner_user_id do return
	if strings.trim_space(proj.default_path) != "" do return // a folder project: not repo-only
	repo, rfound, rerr := agent.project_primary_repo(as, chain.owner_user_id, proj)
	if rerr.code != .None {fail(task_id, "primary repo read", rerr); return}
	if !rfound do return
	if _, serr := dr.set_task_repo(dr.ctx, owner, string(task_id), repo.repo_id, repo.default_branch); serr.code != .None do fail(task_id, "set task repo", serr)
}

// create_task_repo_check validates Create_Task_Input.repo_id/dest_ref before
// the task is saved: the repo must be the owner's, and a destination needs a
// repo and a plain branch name.
create_task_repo_check :: proc(service: ^Taskchain_Service, owner: domain.User_ID, input: Create_Task_Input) -> domain.Domain_Error {
	dest := strings.trim_prefix(input.dest_ref, "refs/heads/")
	if input.repo_id == "" {
		if dest != "" do return domain.domain_error(.Validation_Failed, "dest_ref needs repo_id")
		return {}
	}
	dr := service.delivery_records
	if dr == nil || dr.list_repos == nil || dr.set_task_repo == nil do return domain.domain_error(.Validation_Failed, "repos are not available on this hub")
	if dest != "" && (strings.contains_any(dest, " ~^:?*[\\") || strings.contains(dest, "..") || strings.has_prefix(dest, "-") || len(dest) > 255) {
		return domain.domain_error(.Validation_Failed, "dest_ref must be a valid branch name")
	}
	repos, err := dr.list_repos(dr.ctx, string(owner), "")
	if err.code != .None do return err
	for r in repos do if r.repo_id == input.repo_id do return {}
	return domain.domain_error(.Not_Found, "repo not found")
}

// task_has_work_lease reports whether the engine holds a live work lease on the
// task (scope/placement edits are rejected while it does).
task_has_work_lease :: proc(service: ^Taskchain_Service, task_id: domain.Task_ID) -> bool {
	leases, err := iface.taskchain_list_leases_by_task(service.repo, task_id)
	if err.code != .None do return false
	for l in leases do if l.kind == domain.LEASE_KIND_WORK do return true
	return false
}

// task_leased_by reports whether instance_id holds any lease (work or review,
// active or waiting) on the task.
task_leased_by :: proc(service: ^Taskchain_Service, task_id: domain.Task_ID, instance_id: string) -> bool {
	if instance_id == "" do return false
	leases, err := iface.taskchain_list_leases_by_task(service.repo, task_id)
	if err.code != .None do return true // fail closed: an unreadable lease set is treated as held
	for l in leases do if l.holder_instance_id == instance_id do return true
	return false
}

update_task_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID, input: Update_Task_Input) -> (domain.Task, bool, domain.Domain_Error) {
	// REQ-AUTHZ-2: any agent instance of the task's owner may update it.
	task, ok, err := get_task_for_owner_write(service, auth, task_id)
	if !ok do return domain.Task{}, false, err
	if auth.kind == .Instance_Token {
		inst, present, ierr := iface.agent_get_instance(service.agents, auth.agent_instance_id)
		if !present do return {}, false, ierr
		if inst.owner_user_id != task.owner_user_id do return {}, false, domain.domain_error(.Not_Found, "instance not found")
		defer domain.agent_instance_destroy(&inst)
		if e := taskv2.attention_assignment_decision_guard(service.repo, task.owner_user_id, task_id, inst.agent_id); e.code != .None do return {}, false, e
	}
	if err := require_manual_task(task); err.code != .None do return {}, false, err
	chain, chain_ok, chain_err := iface.taskchain_get_chain(service.repo, task.chain_id)
	if !chain_ok do return domain.Task{}, false, chain_err
	// An instance holding a lease on this task (its worker or a reviewer) may not
	// rewrite the task it is being judged on — e.g. weaken its own acceptance or
	// swap its reviewers — unless it coordinates the chain. This invariant used to
	// ride on the coordinator-only gate; it is kept explicitly now that the gate
	// is gone.
	if auth.kind == .Instance_Token && task_leased_by(service, task.task_id, auth.agent_instance_id) && !is_chain_coordinator(service, chain, auth.agent_instance_id) {
		return domain.Task{}, false, domain.domain_error(.Forbidden, "a lease holder cannot update the task it holds; ask the coordinator or the owner")
	}

	changed := make([dynamic]string, context.temp_allocator)
	// M2: legacy verify keys are accepted and dropped (the handler warns). A
	// brief that carried nothing else (`task update --verify …` from an old
	// ham-ctl) is no brief edit at all — never a replacement with "{}".
	incoming_brief, dropped := taskv2.strip_removed_verify_keys(input.brief_json)
	if len(dropped) > 0 && strings.trim_space(incoming_brief) == "{}" do incoming_brief = ""
	if serr := validate_brief_schema(incoming_brief); serr.code != .None do return {}, false, serr
	// REQ-TV2-4: the brief is a top-level key merge (null removes a key) unless
	// the caller asked to replace it whole.
	new_brief := task.brief_json
	if incoming_brief != "" {
		if input.replace_brief {
			new_brief = incoming_brief
		} else {
			merged, merr := brief_merge_patch(task.brief_json, incoming_brief)
			if merr.code != .None do return {}, false, merr
			new_brief = merged
		}
	}
	new_title := input.title if input.title != "" else task.title
	new_description := input.description if input.description != "" else task.description
	if input.has_review_roles || len(input.review_roles) > 0 do return {}, false, taskv2.review_roles_removed_error()
	// `reviewers` REPLACES the task's reviewers (an empty list clears them).
	has_named := input.has_reviewers || len(input.reviewer_agent_ids) > 0
	// The convenience fields set their own keys on the merged brief and touch
	// nothing else: no create-time defaults (goal from title, empty
	// acceptance/inputs), so an explicit null clear in the same update stands.
	if input.has_assignee || has_named {
		applied, aerr := brief_apply_actor_fields(new_brief, input.assignee_agent_id, input.has_assignee, input.reviewer_agent_ids, has_named)
		if aerr.code != .None do return {}, false, aerr
		new_brief = applied
	}
	brief_keys := brief_changed_keys(task.brief_json, new_brief)
    if input.require_requirements_context && taskv2.requirements_differ(task.brief_json, new_brief) {
        if input.expected_requirements_revision < 1 || strings.trim_space(input.requirements_reason) == "" {
            return {}, false, domain.domain_error(.Validation_Failed, "requirement edits require expected_requirements_revision and an explicit requirements_reason")
        }
    }

	// Leased: requirements (and the title, a label) may change, but assignment
	// and execution settings may not. A refused title made `task update
	// --title --goal` look like the title was silently dropped (R7).
	if task_has_work_lease(service, task.task_id) {
		offending := make([dynamic]string, context.temp_allocator)
		if new_description != task.description do append(&offending, "description")
		for k in brief_keys {
			allowed := false
			for a in LEASED_BRIEF_EDIT_KEYS do if a == k { allowed = true; break }
			if !allowed do append(&offending, strings.concatenate({"brief.", k}, context.temp_allocator))
		}
		if input.bridge_id != nil && input.bridge_id^ != task.bridge_id do append(&offending, "bridge_id")
		if len(offending) > 0 do return {}, false, leased_edit_error(offending[:])
	}
	// REQ-SCHED-3/4: an assignee is never removed, reviewers are agent ids or
	// `user`, and the assignee is not a reviewer. A task that has no assignee
	// yet (held by the SCHED-0 migration) can still be edited until it gets one.
	if verr := validate_named_reviewers(service, taskv2.brief_reviewer_entries(new_brief, context.temp_allocator)[:]); verr.code != .None do return {}, false, verr
	if task.kind != .Gate {
		new_assignee := taskv2.brief_assignee(new_brief)
		if new_assignee == "" && taskv2.brief_assignee(task.brief_json) != "" do return {}, false, taskv2.assignee_required_error()
		if new_assignee != "" {
			for id in taskv2.brief_reviewer_agents(new_brief, context.temp_allocator) do if id == new_assignee do return {}, false, taskv2.reviewer_is_assignee_error(id)
		}
	}

	if new_title != task.title { task.title = new_title; append(&changed, "title") }
	if new_description != task.description { task.description = new_description; append(&changed, "description") }
	if len(brief_keys) > 0 {
		only_acceptance := len(brief_keys) == 1 && brief_keys[0] == "acceptance"
		append(&changed, "brief.acceptance" if only_acceptance else "brief")
		for k in brief_keys {
			if k == "assignee" do append(&changed, "assignee")
			if k == "reviewers" do append(&changed, "reviewers")
		}
	}
	if task.publish_state == .Published && taskv2.requirements_differ(task.brief_json, new_brief) {
		candidate := task
		candidate.brief_json = new_brief
		if missing := brief_publish_problems(service, chain, candidate); len(missing) > 0 {
			problems := make(map[string][]string, context.temp_allocator)
			problems[string(task.task_id)] = missing
			return {}, false, publish_problems_error(problems)
		}
	}
	if req_err := taskv2.requirements_record(service.repo, service.clock, task, new_brief,
		engine_actor(auth), input.expected_requirements_revision,
		input.requirements_reason, input.requirements_request_id); req_err.code != .None {
		return {}, false, req_err
	}
	old_brief := task.brief_json
	task.brief_json = new_brief
	if input.has_requires_user_approval {
		task.requires_user_approval = input.requires_user_approval
		append(&changed, "requires_user_approval")
	}
	// `user` in brief.reviewers is the same as requires_user_approval (6.2):
	// listing it turns approval on; removing it turns approval off unless the
	// same request set requires_user_approval explicitly.
	if taskv2.brief_lists_user(task.brief_json) && !task.requires_user_approval {
		task.requires_user_approval = true
		append(&changed, "requires_user_approval")
	} else if !input.has_requires_user_approval && task.requires_user_approval && taskv2.brief_lists_user(old_brief) && !taskv2.brief_lists_user(task.brief_json) {
		task.requires_user_approval = false
		append(&changed, "requires_user_approval")
	}
	if input.has_priority { task.priority = input.priority; append(&changed, "priority") }
	// bridge_id is presence-checked via the pointer: nil leaves the pin untouched,
	// a non-nil pointer (including "") repins — "" clears back to inherit.
	if input.bridge_id != nil {
		if br_err := validate_task_bridge(service, chain.owner_user_id, input.bridge_id^); br_err.code != .None do return domain.Task{}, false, br_err
		task.bridge_id = input.bridge_id^
		append(&changed, "bridge_id")
	}
	// Rows for newly named agents only; an update that leaves the assignee and
	// reviewers alone does not re-check them.
	named_changed := false
	for k in brief_keys do if k == "assignee" || k == "reviewers" { named_changed = true; break }
	if named_changed {
		if ferr := ensure_fleet_row(service, chain, taskv2.brief_assignee(task.brief_json)); ferr.code != .None do return domain.Task{}, false, ferr
		for rid in taskv2.brief_reviewer_agents(task.brief_json, context.temp_allocator) {
			if ferr := ensure_fleet_row(service, chain, rid); ferr.code != .None do return domain.Task{}, false, ferr
		}
	}
	task.updated_at = platform.clock_now(service.clock)
	saved, save_ok, save_err := save_task(service, task)
	if !save_ok do return domain.Task{}, false, save_err

	if input.has_depends_on {
		// clear existing deps and add new ones
		existing_deps, _ := list_chain_dependencies(service, auth, chain.chain_id)
		for ed in existing_deps {
			if ed.task_id == task.task_id {
				if _, rem_err := remove_task_dependency_impl(service, auth, task.task_id, ed.depends_on_task_id, reconcile = false); rem_err.code != .None {
					return domain.Task{}, false, rem_err
				}
			}
		}
		for dep_id in input.depends_on {
			if _, dep_ok, dep_err := add_task_dependency_row(service, auth, task.task_id, dep_id); !dep_ok {
				return domain.Task{}, false, dep_err
			}
		}
		append(&changed, "depends_on")
	}

	if service.engine != nil && len(changed) > 0 {
		if eng_err := taskv2.task_updated(service.engine, saved, engine_actor(auth), changed[:]); eng_err.code != .None do return domain.Task{}, false, eng_err
		if fresh, fresh_ok, _ := iface.taskchain_get_task(service.repo, saved.task_id); fresh_ok do saved = fresh
	}
	return saved, true, domain.Domain_Error{}
}

publish_task_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID) -> (domain.Task, bool, domain.Domain_Error) {
	task, ok, err := get_task_for_owner_write(service, auth, task_id)
	if !ok do return domain.Task{}, false, err
	if guard:=task_publish_precondition(service,auth,task);guard.code!=.None do return {},false,guard
	now := platform.clock_now(service.clock)
	task.publish_state = .Published
	task.published_at = now
	task.updated_at = now
	saved, save_ok, save_err := save_task(service, task)
	if !save_ok do return domain.Task{}, false, save_err
	// Publishing a task on a live chain is an engine event: it becomes ready as
	// soon as its dependencies allow and the matcher runs.
	if service.engine != nil {
		if eng_err := taskv2.task_published(service.engine, saved, engine_actor(auth)); eng_err.code != .None do return domain.Task{}, false, eng_err
		if fresh, fresh_ok, _ := iface.taskchain_get_task(service.repo, saved.task_id); fresh_ok do saved = fresh
	}
	return saved, true, domain.Domain_Error{}
}

create_comment :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, input: Comment_Input) -> (domain.Task_Comment, bool, domain.Domain_Error) {
	if strings.trim_space(input.body) == "" do return domain.Task_Comment{}, false, domain.domain_error(.Validation_Failed, "comment body is required")
	task, ok, err := get_task(service, auth, input.task_id)
	if !ok do return domain.Task_Comment{}, false, err
	chain, chain_ok, chain_err := get_chain(service, auth, task.chain_id)
	if !chain_ok do return domain.Task_Comment{}, false, chain_err
	if auth.kind == .Instance_Token {
		if auth.agent_instance_id == "" do return domain.Task_Comment{}, false, domain.domain_error(.Forbidden, "instance token is required")
		if same, same_err := agent_instance_same_chain(service, auth.agent_instance_id, chain); !same do return domain.Task_Comment{}, false, same_err
	}
	now := platform.clock_now(service.clock)
	comment := domain.Task_Comment{comment_id = platform.generate_id(service.ids, "cmt_"), task_id = task.task_id, chain_id = task.chain_id, owner_user_id = task.owner_user_id, author_agent_instance_id = auth.agent_instance_id, body = input.body, created_at = now, updated_at = now}
	return save_comment(service, comment)
}

list_comments :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID) -> ([]domain.Task_Comment, domain.Domain_Error) {
	// READ: owner-scoped (REQ-SEC-3).
	task, ok, err := get_task_for_read(service, auth, task_id)
	if !ok do return nil, err
	return iface.taskchain_list_comments_by_task(service.repo, task.task_id, task.owner_user_id)
}

// task_display_name returns the task's human title, falling back to its id when
// the title is empty, so notification messages are always readable.
task_display_name :: proc(task: domain.Task) -> string {
	t := strings.trim_space(task.title)
	if t != "" do return t
	return string(task.task_id)
}

comment_preview_safe :: proc(body: string) -> string {
	trimmed := strings.trim_space(body)
	if domain.contains_vault_token(trimmed) {
		return strings.clone(trimmed)
	}
	b := strings.builder_make()
	count := 0
	truncated := false
	for r in body {
		if count >= 30 {
			truncated = true
			break
		}
		strings.write_rune(&b, r)
		count += 1
	}
	if truncated {
		strings.write_string(&b, "...")
	}
	return strings.to_string(b)
}

// --- MEM-6: human-readable notification messages ---------------------------
// Every task/chain wake carries a `human_message` built here so the bridge can
// deliver a context-rich line instead of the legacy generic string. Format:
//   [<TAG>] @<Actor> <verb> "<title>" (<task-id>)[: "<excerpt>"]

// NOTICE_TITLE_MAX_RUNES caps a task/chain title rendered in a notice. User
// directive (2026-09-09): 20, matching the excerpt cap (spec §2 said 60).
NOTICE_TITLE_MAX_RUNES :: 20

// NOTICE_EXCERPT_MAX_RUNES caps inline free-text excerpts (comment bodies, review
// feedback, custom nudge messages). User directive (2026-09-09): 20, not the
// spec's 140.
NOTICE_EXCERPT_MAX_RUNES :: 20

// truncate_runes clamps s to max runes, appending an ellipsis when it had to cut.
// If s is an encrypted vault token (carries the "vault:v2:" marker), rune truncation
// is bypassed so complete ciphertext is preserved for downstream client decryption.
// Caller owns the returned string.
truncate_runes :: proc(s: string, max: int) -> string {
	trimmed := strings.trim_space(s)
	if domain.contains_vault_token(trimmed) {
		return strings.clone(trimmed)
	}
	b := strings.builder_make()
	count := 0
	truncated := false
	for r in trimmed {
		if count >= max { truncated = true; break }
		strings.write_rune(&b, r)
		count += 1
	}
	if truncated do strings.write_string(&b, "…")
	return strings.to_string(b)
}

// resolve_actor_display renders "@<display-name>" for an actor agent instance,
// falling back to "@<trimmed-id>" when the instance can't be resolved, and to
// "@User" for an empty actor (user-authored / system-with-user origin).
resolve_actor_display :: proc(service: ^Taskchain_Service, actor_instance_id: string) -> string {
	id := strings.trim_space(actor_instance_id)
	if id == "" do return strings.clone("@User")
	if service != nil && service.agents != nil {
		if inst, ok, _ := iface.agent_get_instance(service.agents, id); ok {
			dn := strings.trim_space(inst.display_name)
			if dn != "" do return strings.concatenate({"@", dn})
		}
	}
	return strings.concatenate({"@", id})
}

// notice_task_title returns the task title clamped to NOTICE_TITLE_MAX_RUNES
// (falling back to the task id when blank). Caller owns the returned string.
notice_task_title :: proc(task: domain.Task) -> string {
	return truncate_runes(task_display_name(task), NOTICE_TITLE_MAX_RUNES)
}

// send_chain_level_wake emits a chain-level notify_task_nudge (task_id empty) with
// a prebuilt human_message to one instance. Used for coordinator-assigned and
// member-removed notices (spec §4 #9/#11). MEM-6.
send_chain_level_wake :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain, target_instance_id, origin, human_message: string) -> bool {
	if service.bridge_command_sink.send_runtime_command == nil || service.agents == nil do return false
	tid := strings.trim_space(target_instance_id)
	if tid == "" do return false
	inst, inst_ok, _ := iface.agent_get_instance(service.agents, tid)
	if !inst_ok || inst.bridge_id == "" do return false
	now := platform.clock_now(service.clock)
	cmd_id := platform.generate_id(service.ids, "cmd_")
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, `{"type":"notify_task_nudge","origin":"`)
	contracts.write_json_string(&b, origin)
	strings.write_string(&b, `","command_id":"`)
	contracts.write_json_string(&b, cmd_id)
	strings.write_string(&b, `","agent_instance_id":"`)
	contracts.write_json_string(&b, tid)
	strings.write_string(&b, `","task_id":"","chain_id":"`)
	contracts.write_json_string(&b, string(chain.chain_id))
	strings.write_string(&b, `","target_instance_id":"`)
	contracts.write_json_string(&b, tid)
	strings.write_string(&b, `","target_role":"`)
	contracts.write_json_string(&b, origin)
	strings.write_string(&b, `","action":"`)
	contracts.write_json_string(&b, origin)
	strings.write_string(&b, `","message":"`)
	contracts.write_json_string(&b, human_message)
	strings.write_string(&b, `","human_message":"`)
	contracts.write_json_string(&b, human_message)
	strings.write_string(&b, `","created_at":"`)
	contracts.write_json_string(&b, now)
	strings.write_string(&b, `"}`)
	sent, _ := project.bridge_command_send_runtime(service.bridge_command_sink, project.Runtime_Command{bridge_id = inst.bridge_id, command_id = cmd_id, body_json = strings.to_string(b)})
	return sent
}

// comment_task records a comment. Task System v2: a comment is an audit event
// with no protocol meaning — nobody is woken by it (the pack carries the refs
// an agent may fetch). The returned `notified` list is always empty.
comment_task_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, input: Task_Comment_Input) -> (domain.Task_Comment, []string, bool, domain.Domain_Error) {
	if (input.delegated_client_id!="" || input.delegated_grant_id!="") && auth.kind!=.Internal_User do return {},nil,false,domain.domain_error(.Forbidden,"delegated provenance requires internal user authorization")
	if input.delegated_agent_instance_id!="" && input.delegated_grant_id=="" do return {},nil,false,domain.domain_error(.Forbidden,"an external author requires its grant")
	if strings.trim_space(input.body) == "" do return domain.Task_Comment{}, nil, false, domain.domain_error(.Validation_Failed, "comment body is required")
	task, ok, err := get_task(service, auth, input.task_id)
	if !ok do return domain.Task_Comment{}, nil, false, err
	if task.publish_state != .Published do return domain.Task_Comment{}, nil, false, domain.domain_error(.Conflict, "draft task cannot be commented on", `{"code":"task_draft"}`)
	if auth.kind == .Instance_Token && auth.agent_instance_id == "" do return domain.Task_Comment{}, nil, false, domain.domain_error(.Forbidden, "instance token is required")
	now := platform.clock_now(service.clock)
	comment := domain.Task_Comment{comment_id = platform.generate_id(service.ids, "cmt_"), task_id = task.task_id, chain_id = task.chain_id, owner_user_id = task.owner_user_id, author_agent_instance_id = auth.agent_instance_id, body = input.body, created_at = now, updated_at = now}
	comment.delegated_client_id=input.delegated_client_id;comment.delegated_grant_id=input.delegated_grant_id
	author:=engine_actor(auth)
	if input.delegated_agent_instance_id!="" {
		comment.author_agent_instance_id=input.delegated_agent_instance_id
		author={kind=taskv2.ACTOR_AGENT,id=input.delegated_agent_instance_id}
	}
	// M1.9: provenance comes from the hub's launch record for the author instance.
	if auth.kind == .Instance_Token do comment.content_origin = iface.agent_instance_id_content_origin(service.agents, auth.agent_instance_id)
	saved, ok2, err2 := save_comment(service, comment)
	if !ok2 do return saved, nil, ok2, err2
	if service.engine != nil {
		if eerr:=taskv2.task_comment(service.engine, task, author, saved.comment_id);eerr.code!=.None do return {},nil,false,eerr
	}
	return saved, nil, true, domain.Domain_Error{}
}

list_task_comments :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID) -> ([]domain.Task_Comment, domain.Domain_Error) {
	// READ: owner-scoped (REQ-SEC-3).
	task, ok, err := get_task_for_read(service, auth, task_id)
	if !ok do return nil, err
	return iface.taskchain_list_comments_by_task(service.repo, task.task_id, task.owner_user_id)
}

// task_comment_summary returns the compact comment rollup (count + last comment
// metadata + preview) for embedding on task objects. Owner-scoped via get_task.
task_comment_summary :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID) -> (domain.Task_Comment_Summary, domain.Domain_Error) {
	// READ: owner-scoped (REQ-SEC-3).
	task, ok, err := get_task_for_read(service, auth, task_id)
	if !ok do return domain.Task_Comment_Summary{}, err
	return iface.taskchain_comment_summary_by_task(service.repo, task.task_id, task.owner_user_id)
}

// list_recent_task_comments returns the newest `last` comments (ascending), or
// all when last <= 0. Owner-scoped via get_task.
list_recent_task_comments :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID, last: int) -> ([]domain.Task_Comment, domain.Domain_Error) {
	// READ: owner-scoped (REQ-SEC-3).
	task, ok, err := get_task_for_read(service, auth, task_id)
	if !ok do return nil, err
	return iface.taskchain_list_recent_comments_by_task(service.repo, task.task_id, task.owner_user_id, last)
}

// coordinator_chain_of_instance returns the chain_id this instance already
// coordinates (the first one found), or "" if none. Used to enforce invariant 2
// (a coordinator instance coordinates at most one chain).
coordinator_chain_of_instance :: proc(service: ^Taskchain_Service, owner: domain.User_ID, agent_instance_id: string) -> string {
	if service == nil || service.repo == nil || agent_instance_id == "" do return ""
	chains, err := iface.taskchain_list_chains_by_coordinator(service.repo, agent_instance_id, owner)
	if err.code != .None do return ""
	defer delete(chains)
	if len(chains) == 0 do return ""
	return string(chains[0].chain_id)
}

// --- Member Management ---

add_chain_member :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, agent_instance_id: string, role: string) -> (domain.Task_Chain_Member, bool, domain.Domain_Error) {
	chain, ok, err := get_chain(service, auth, chain_id)
	if !ok do return domain.Task_Chain_Member{}, false, err
	if auth.kind == .Instance_Token && !is_chain_coordinator(service, chain, auth.agent_instance_id) {
		return domain.Task_Chain_Member{}, false, domain.domain_error(.Forbidden, "only chain coordinator can add members")
	}
	if agent_instance_id == "" do return domain.Task_Chain_Member{}, false, domain.domain_error(.Validation_Failed, "agent_instance_id is required")
	if strings.has_prefix(agent_instance_id, "agt_") do return domain.Task_Chain_Member{}, false, domain.domain_error(.Validation_Failed, "agent_instance_id must be an instance ID, not an agent ID")

	agent_id := ""
	if service.agents != nil {
		inst, inst_ok, _ := iface.agent_get_instance(service.agents, agent_instance_id)
		if inst_ok {
			if inst.owner_user_id != chain.owner_user_id do return domain.Task_Chain_Member{}, false, domain.domain_error(.Conflict, "agent instance owner mismatch")
			// Invariant 1 (Option A): an instance belongs to exactly ONE chain for
			// its lifetime. Reject adding an instance whose own chain_id names a
			// different chain. (An unbound instance with empty chain_id is allowed;
			// membership in this chain is its binding.)
			if inst.chain_id != "" && inst.chain_id != string(chain.chain_id) {
				return domain.Task_Chain_Member{}, false, domain.domain_error(.Conflict, "an agent instance belongs to a single task chain; launch a new instance to join another chain")
			}
			agent_id = inst.agent_id
		}
	}

	member_role := role
	if member_role == "" do member_role = "worker"

	// Invariant 2 (Option A): a coordinator instance coordinates AT MOST ONE chain.
	// Reject making this instance a coordinator when it already coordinates another.
	if member_role == "coordinator" {
		if existing := coordinator_chain_of_instance(service, chain.owner_user_id, agent_instance_id); existing != "" && existing != string(chain.chain_id) {
			return domain.Task_Chain_Member{}, false, domain.domain_error(.Conflict, "an agent instance can coordinate only one task chain")
		}
	}
	now := platform.clock_now(service.clock)

	member := domain.Task_Chain_Member{
		chain_id = chain.chain_id,
		agent_instance_id = agent_instance_id,
		agent_id = agent_id,
		owner_user_id = chain.owner_user_id,
		role = member_role,
		created_at = now,
	}

	saved_member, saved_ok, save_err := iface.taskchain_save_member(service.repo, member)
	// If a coordinator member was added/updated, keep the derived mirror column in
	// sync with the canonical members table (H9).
	if saved_ok && member_role == "coordinator" do _ = coordinator_sync_mirror(service, chain)
	return saved_member, saved_ok, save_err
}

remove_chain_member :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, agent_instance_id: string) -> (bool, domain.Domain_Error) {
	chain, ok, err := get_chain(service, auth, chain_id)
	if !ok do return false, err
	if auth.kind == .Instance_Token && !is_chain_coordinator(service, chain, auth.agent_instance_id) {
		return false, domain.domain_error(.Forbidden, "only chain coordinator can remove members")
	}

	members, list_err := iface.taskchain_list_members_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
	if list_err.code != .None do return false, list_err

	// Disallow removing sole coordinator
	is_target_coordinator := false
	coordinator_count := 0
	for m in members {
		if m.role == "coordinator" {
			coordinator_count += 1
			if m.agent_instance_id == agent_instance_id do is_target_coordinator = true
		}
	}

	if is_target_coordinator && coordinator_count <= 1 {
		return false, domain.domain_error(.Conflict, "cannot remove sole coordinator from task chain")
	}

	removed, remove_err := iface.taskchain_remove_member(service.repo, chain.chain_id, agent_instance_id, chain.owner_user_id)
	// If a coordinator member was removed, resync the derived mirror column from
	// the canonical members table (H9).
	if removed && is_target_coordinator do _ = coordinator_sync_mirror(service, chain)

	// Task System v2: a removed member that still HOLDS a lease is treated like a
	// lost instance — the engine expires the lease and re-plans the chain.
	if removed && service.engine != nil do taskv2.on_instance_terminal(service.engine, agent_instance_id)
	return removed, remove_err
}

list_chain_members :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID) -> ([]domain.Task_Chain_Member, domain.Domain_Error) {
	// READ: owner-scoped (REQ-SEC-3).
	chain, ok, err := get_chain_for_read(service, auth, chain_id)
	if !ok do return nil, err
	members, list_err := iface.taskchain_list_members_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
	if list_err.code != .None do return nil, list_err
	valid_members := make([dynamic]domain.Task_Chain_Member, context.allocator)
	for m in members {
		if !strings.has_prefix(m.agent_instance_id, "agt_") {
			append(&valid_members, m)
		}
	}
	return valid_members[:], domain.Domain_Error{}
}

// --- Task Dependencies ---

// --- Task Dependencies ---

// add_task_dependency_row validates and writes the edge (no engine call). Used by
// create_task, whose engine notification covers the whole new task.
add_task_dependency_row :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id, depends_on_task_id: domain.Task_ID) -> (domain.Task_Dependency, bool, domain.Domain_Error) {
	task, ok, err := get_task_for_owner_write(service, auth, task_id)
	if !ok do return {}, false, err
	if service.engine == nil do return {}, false, domain.domain_error(.Internal_Error, "task engine unavailable")
	edge, saved, serr := taskv2.work_dependency_add(service.engine, task.owner_user_id, engine_actor(auth), task.chain_id,
		domain.Work_Item_Ref{kind = domain.WORK_ITEM_TASK,id = string(task_id)}, domain.Work_Item_Ref{kind = domain.WORK_ITEM_TASK,id = string(depends_on_task_id)}, reconcile = false)
	return domain.Task_Dependency{task_id = task_id, depends_on_task_id = depends_on_task_id, chain_id = task.chain_id, owner_user_id = task.owner_user_id, created_at = edge.created_at}, saved, serr
}

add_task_dependency_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id, depends_on_task_id: domain.Task_ID) -> (domain.Task_Dependency, bool, domain.Domain_Error) {
    edge, ok, err := add_task_dependency_row(service, auth, task_id, depends_on_task_id)
    if !ok do return {}, false, err
    task, _, _ := get_task_for_owner_write(service, auth, task_id)
    if err := taskv2.dep_added(service.engine, task, depends_on_task_id, engine_actor(auth)); err.code != .None do return {}, false, err
    return edge, true, domain.Domain_Error{}
}

remove_task_dependency_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id, depends_on_task_id: domain.Task_ID, reconcile := true) -> (bool, domain.Domain_Error) {
	task, ok, err := get_task_for_owner_write(service,auth,task_id)
	if !ok do return false, err
	if err := require_manual_task(task); err.code != .None do return false, err
	edges, eerr := iface.taskchain_list_work_dependencies(service.repo,task.chain_id,task.owner_user_id)
	if eerr.code != .None do return false,eerr
	for edge in edges {
		if edge.removed_at == "" && edge.dependent.kind == domain.WORK_ITEM_TASK && edge.dependent.id == string(task_id) && edge.prerequisite.kind == domain.WORK_ITEM_TASK && edge.prerequisite.id == string(depends_on_task_id) {
			return taskv2.work_dependency_remove(service.engine,task.owner_user_id,engine_actor(auth),task.chain_id,edge.dependency_id,"ticket dependency removed", reconcile = reconcile)
		}
	}
	return false,domain.domain_error(.Not_Found,"dependency not found")
}

list_chain_dependencies :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID) -> ([]domain.Task_Dependency, domain.Domain_Error) {
	chain,ok,err := get_chain_for_read(service,auth,chain_id)
	if !ok do return nil,err
	out, ierr := iface.taskchain_list_dependencies_by_chain(service.repo,chain.chain_id,chain.owner_user_id)
	if ierr.code != .None do return nil,ierr
	edges,eerr := iface.taskchain_list_work_dependencies(service.repo,chain.chain_id,chain.owner_user_id)
	if eerr.code != .None do return nil,eerr
	result := make([dynamic]domain.Task_Dependency,context.allocator)
	append(&result,..out)
	for edge in edges {
		if edge.removed_at == "" && edge.dependent.kind == domain.WORK_ITEM_TASK && edge.prerequisite.kind == domain.WORK_ITEM_TASK {
			append(&result,domain.Task_Dependency{task_id=domain.Task_ID(edge.dependent.id),depends_on_task_id=domain.Task_ID(edge.prerequisite.id),chain_id=chain.chain_id,owner_user_id=chain.owner_user_id,created_at=edge.created_at})
		}
	}
	return result[:],domain.Domain_Error{}
}

has_dependency_cycle :: proc(service: ^Taskchain_Service, chain_id: domain.Task_Chain_ID, owner: domain.User_ID, target_task_id, current_dep_id: domain.Task_ID) -> bool {
	if target_task_id == current_dep_id do return true
	deps, err := iface.taskchain_list_dependencies_by_chain(service.repo, chain_id, owner)
	if err.code != .None do return false
	for d in deps {
		if d.task_id == current_dep_id {
			if has_dependency_cycle(service, chain_id, owner, target_task_id, d.depends_on_task_id) do return true
		}
	}
	return false
}

// --- Reviewer Voting & Quorum ---

get_task :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID) -> (domain.Task, bool, domain.Domain_Error) {
	task, ok, err := iface.taskchain_get_task(service.repo, task_id)
	if !ok do return domain.Task{}, false, err
	if owner_ok, owner_err := ownership.require_owner(auth, task.owner_user_id); !owner_ok do return domain.Task{}, false, owner_err
	if auth.kind == .Instance_Token {
		chain, chain_ok, chain_err := iface.taskchain_get_chain(service.repo, task.chain_id)
		if !chain_ok do return domain.Task{}, false, chain_err
		if !is_instance_member_or_coordinator(service, chain, auth.agent_instance_id) {
			return domain.Task{}, false, domain.domain_error(.Forbidden, "agent instance is not a member or coordinator of this task's chain")
		}
	}
	return task, true, domain.Domain_Error{}
}

// get_task_for_read (REQ-SEC-3): the READ-ONLY task authorizer. Enforces ONLY
// ownership (require_owner) — an Instance_Token may read ANY task of its own
// owner regardless of chain membership. It drops the membership check that
// get_task applies. Owner isolation is preserved (cross-owner still 404s).
// WRITES must NOT use this — they call the membership-gated get_task.
get_task_for_read :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID) -> (domain.Task, bool, domain.Domain_Error) {
	task, ok, err := iface.taskchain_get_task(service.repo, task_id)
	if !ok do return domain.Task{}, false, err
	if owner_ok, owner_err := ownership.require_owner(auth, task.owner_user_id); !owner_ok do return domain.Task{}, false, owner_err
	return task, true, domain.Domain_Error{}
}

// get_task_for_owner_write (REQ-AUTHZ-2): the owner-scoped authorizer for the
// task writes any agent instance of the owner may perform without being a
// member or coordinator of the task's chain: update, cancel, hold, release,
// answer, reopen, recheck, publish and dependency writes. It validates the
// instance owner and target owner. Lease fencing, review eligibility and
// self-review protection are separate checks and are unaffected.
get_task_for_owner_write :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID) -> (domain.Task, bool, domain.Domain_Error) {
	if err := require_orchestration_actor(service, auth); err.code != .None do return {}, false, err
	return get_task_for_read(service, auth, task_id)
}

update_chain_coordinator :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, coordinator_agent_instance_id: string) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	chain, ok, err := get_chain(service, auth, chain_id)
	if !ok do return domain.Task_Chain{}, false, err
	if auth.kind == .Instance_Token && !is_chain_coordinator(service, chain, auth.agent_instance_id) {
		return domain.Task_Chain{}, false, domain.domain_error(.Forbidden, "only chain coordinator can change the coordinator")
	}
	if coordinator_agent_instance_id != "" {
		if same, same_err := agent_instance_same_chain(service, coordinator_agent_instance_id, chain); !same do return domain.Task_Chain{}, false, same_err
		if e := promote_task_instance(service, chain.owner_user_id, coordinator_agent_instance_id); e.code != .None do return {}, false, e
	}
	// Change the coordinator through the SINGLE canonical source (members table);
	// set_chain_coordinator demotes the old coordinator, promotes the target, and
	// stamps the derived mirror column.
	chain = set_chain_coordinator(service, chain, coordinator_agent_instance_id)
	chain.updated_at = platform.clock_now(service.clock)
	saved, save_ok, save_err := save_chain_with_catalog(service, chain)
	// MEM-6 #9: tell the new coordinator they now hold the role.
	if save_ok && coordinator_agent_instance_id != "" {
		notify_coordinator_assigned(service, auth, saved, coordinator_agent_instance_id)
	}
	return saved, save_ok, save_err
}

// notify_coordinator_assigned wakes the newly-designated coordinator with a
// human-readable [Coordinator Assigned] chain-level notice. MEM-6 spec §4 #9.
notify_coordinator_assigned :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain: domain.Task_Chain, new_coordinator: string) {
	if service.bridge_command_sink.send_runtime_command == nil || service.agents == nil do return
	actor := auth.agent_instance_id if auth.kind == .Instance_Token else ""
	if strings.trim_space(new_coordinator) == "" || new_coordinator == actor do return
	title := strings.trim_space(chain.title)
	if title == "" do title = string(chain.chain_id)
	title_disp := truncate_runes(title, NOTICE_TITLE_MAX_RUNES)
	defer delete(title_disp)
	human_message := strings.concatenate({`[Coordinator Assigned] You are now designated Coordinator for task chain "`, title_disp, `" (`, string(chain.chain_id), ")."})
	defer delete(human_message)
	_ = send_chain_level_wake(service, chain, new_coordinator, "coordinator_assigned", human_message)
}

agent_instance_same_chain :: proc(service: ^Taskchain_Service, instance_id: string, chain: domain.Task_Chain) -> (bool, domain.Domain_Error) {
	if service.agents == nil do return false, domain.domain_error(.Internal_Error, "agent repository is not configured")
	inst, ok, err := iface.agent_get_instance(service.agents, instance_id)
	if !ok do return false, err
	if inst.owner_user_id != chain.owner_user_id do return false, domain.domain_error(.Conflict, "agent instance ref must belong to the same chain owner")
	if inst.chain_id == string(chain.chain_id) || instance_id == chain.coordinator_agent_instance_id || is_instance_member_or_coordinator(service, chain, instance_id) {
		return true, domain.Domain_Error{}
	}
	return false, domain.domain_error(.Conflict, "agent instance ref must belong to the same chain")
}

// ensure_chain_member adds instance_id to the chain members with a worker role if not
// already present. Best-effort: failures are non-fatal because the ref will still be
// validated by agent_instance_same_chain (owner + chain checks).
//
// An EXISTING member is left untouched. taskchain_save_member is an upsert that does
// `SET role=excluded.role`, so writing the worker row unconditionally would rewrite the
// role of a member that already has one. That mattered most for the coordinator: since
// is_chain_coordinator (H9) reads this table as the single canonical authority, promoting
// the coordinator instance onto a planning or micro-task demoted its member row to
// "worker" and locked the real coordinator out of every coordinator-gated action
// (reconcile, update_chain/set-title/set-description/set-status, publish). Preserving ANY
// existing role — not just "coordinator" — is the invariant, so a reviewer member is not
// silently rewritten either.
ensure_chain_member :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain, instance_id, agent_id: string) {
	if members, err := iface.taskchain_list_members_by_chain(service.repo, chain.chain_id, chain.owner_user_id); err.code == .None {
		defer delete(members)
		for m in members {
			if m.agent_instance_id == instance_id do return
		}
	}
	now := platform.clock_now(service.clock)
	member := domain.Task_Chain_Member{
		chain_id = chain.chain_id,
		agent_instance_id = instance_id,
		agent_id = agent_id,
		owner_user_id = chain.owner_user_id,
		role = "worker",
		created_at = now,
	}
	_, _, _ = iface.taskchain_save_member(service.repo, member)
}

chain_status_from_string :: proc(status: string) -> domain.Task_Chain_Status {
	if status == "completed" do return .Completed
	if status == "cancelled" do return .Cancelled
	if status == "archived" do return .Archived
	return .Active
}

// --- Directory Management (REQ-BE-TASK-CHAIN-RELEVANT-DIRECTORIES) ---

Add_Directory_Input :: struct {
	chain_id:      domain.Task_Chain_ID,
	path:          string,
	bridge_id:     string,
	vcs_kind:      string,
	vcs_info_json: string,
	destination_ref: string,
}

Update_Directory_Input :: struct {
	directory_id:  string,
	chain_id:      domain.Task_Chain_ID,
	path:          string,
	bridge_id:     string,
	vcs_kind:      string,
	vcs_info_json: string,
	has_path:      bool,
	has_bridge_id: bool,
	has_vcs_kind:  bool,
	has_vcs_info:  bool,
	require_unmapped: bool,
}

list_chain_directories :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID) -> ([]domain.Task_Chain_Directory, domain.Domain_Error) {
	chain, ok, err := get_chain_for_read(service, auth, chain_id)
	if !ok do return nil, err
	return iface.taskchain_list_directories_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
}

get_chain_directory :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, directory_id: string) -> (domain.Task_Chain_Directory, bool, domain.Domain_Error) {
	if directory_id == "" do return domain.Task_Chain_Directory{}, false, domain.domain_error(.Validation_Failed, "directory_id is required")
	chain, ok, err := get_chain_for_owner_write(service, auth, chain_id)
	if !ok do return domain.Task_Chain_Directory{}, false, err
	return iface.taskchain_get_directory(service.repo, directory_id, chain.chain_id, chain.owner_user_id)
}

default_directory_bridge :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain: domain.Task_Chain) -> (string, domain.Domain_Error) {
	if service.agents != nil {
		for id in ([]string{chain.coordinator_agent_instance_id, auth.agent_instance_id}) {
			if id == "" do continue
			inst, found, err := iface.agent_get_instance(service.agents, id)
			if err.code != .None && err.code != .Not_Found do return "", err
			if found && inst.owner_user_id == chain.owner_user_id && inst.bridge_id != "" do return inst.bridge_id, {}
		}
	}
	return "", domain.domain_error(.Validation_Failed, "bridge_id is required when the chain has no coordinator or creating instance with a bridge")
}

add_chain_directory :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, input: Add_Directory_Input) -> (domain.Task_Chain_Directory, bool, domain.Domain_Error) {
	trimmed_path := strings.trim_space(input.path)
	if trimmed_path == "" do return domain.Task_Chain_Directory{}, false, domain.domain_error(.Validation_Failed, "directory path is required")
	chain, ok, err := get_chain_for_owner_write(service, auth, input.chain_id)
	if !ok do return domain.Task_Chain_Directory{}, false, err

	bridge_id := strings.trim_space(input.bridge_id)
	if bridge_id == "" {
		bridge_id, err = default_directory_bridge(service, auth, chain)
		if err.code != .None do return {}, false, err
		if err = project.validate_workspace_path((service.agent_service.bridges if service.agent_service != nil else nil), service.bridge_command_sink, service.ids, chain.owner_user_id, bridge_id, trimmed_path, strings.trim_space(input.vcs_kind)); err.code != .None do return {}, false, err
	} else if err = validate_task_bridge(service, chain.owner_user_id, bridge_id); err.code != .None do return {}, false, err

	destination := strings.trim_space(input.destination_ref)
	if destination!="" && !destination_ref_ok(destination) {
		return {},false,domain.domain_error(.Validation_Failed,"invalid destination ref")
	}
	now := platform.clock_now(service.clock)
	dir_id := platform.generate_id(service.ids, "dir_")
	vcs_json := input.vcs_info_json
	if vcs_json == "" || !strings.starts_with(vcs_json, "{") {
		vcs_json = "{}"
	}

	dir := domain.Task_Chain_Directory{
		directory_id  = dir_id,
		chain_id      = chain.chain_id,
		owner_user_id = chain.owner_user_id,
		path          = trimmed_path,
		bridge_id     = bridge_id,
		vcs_kind      = strings.trim_space(input.vcs_kind),
		vcs_info_json = vcs_json,
		destination_ref = destination,
		created_at    = now,
		updated_at    = now,
	}

	saved, save_ok, save_err := iface.taskchain_save_directory(service.repo, dir)
	if !save_ok do return domain.Task_Chain_Directory{}, false, save_err
	return saved, true, domain.Domain_Error{}
}

update_chain_directory :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, input: Update_Directory_Input) -> (domain.Task_Chain_Directory, bool, domain.Domain_Error) {
	if input.directory_id == "" do return domain.Task_Chain_Directory{}, false, domain.domain_error(.Validation_Failed, "directory_id is required")
	chain, ok, err := get_chain_for_owner_write(service, auth, input.chain_id)
	if !ok do return domain.Task_Chain_Directory{}, false, err

	existing, get_ok, get_err := iface.taskchain_get_directory(service.repo, input.directory_id, chain.chain_id, chain.owner_user_id)
	if !get_ok do return domain.Task_Chain_Directory{}, false, get_err
	original := existing
	if input.require_unmapped && (!input.has_bridge_id || input.has_path || input.has_vcs_kind || input.has_vcs_info || existing.bridge_id != "") {
		return {}, false, domain.domain_error(.Conflict, "workspace is no longer unmapped")
	}

	if input.has_bridge_id {
		if err := validate_task_bridge(service, chain.owner_user_id, strings.trim_space(input.bridge_id)); err.code != .None do return {}, false, err
	}

	if input.has_path {
		trimmed_path := strings.trim_space(input.path)
		if trimmed_path == "" do return domain.Task_Chain_Directory{}, false, domain.domain_error(.Validation_Failed, "directory path cannot be empty")
		existing.path = trimmed_path
	}
	if input.has_bridge_id {
		existing.bridge_id = strings.trim_space(input.bridge_id)
		if existing.bridge_id == "" do return {}, false, domain.domain_error(.Validation_Failed, "bridge_id cannot be cleared on a workspace")
	}
	if input.has_vcs_kind do existing.vcs_kind = strings.trim_space(input.vcs_kind)
	if input.has_vcs_info {
		vcs_json := input.vcs_info_json
		if vcs_json == "" || !strings.starts_with(vcs_json, "{") {
			vcs_json = "{}"
		}
		existing.vcs_info_json = vcs_json
	}
	if original.bridge_id == "" && existing.bridge_id != "" {
		if err = project.validate_workspace_path((service.agent_service.bridges if service.agent_service != nil else nil), service.bridge_command_sink, service.ids, chain.owner_user_id, existing.bridge_id, existing.path, existing.vcs_kind); err.code != .None do return {}, false, err
	}
	// Serialize the compare and write with dispatch's automatic mapper.
	tx: iface.Unit_Of_Work
	if service.uow_factory != nil {
		tx, ok, err = iface.unit_of_work_begin(service.uow_factory)
		if !ok do return {}, false, err
	}
	defer if service.uow_factory != nil && tx.ctx != nil { iface.unit_of_work_rollback(&tx) }
	current, current_ok, current_err := iface.taskchain_get_directory(service.repo, input.directory_id, chain.chain_id, chain.owner_user_id)
	if !current_ok do return {}, false, current_err
	if current != original do return {}, false, domain.domain_error(.Conflict, "workspace configuration changed, refresh and retry")
	existing.updated_at = platform.clock_now(service.clock)

	saved, save_ok, save_err := iface.taskchain_save_directory(service.repo, existing)
	if service.uow_factory != nil && save_ok {
		save_ok, save_err = iface.unit_of_work_commit(&tx)
		tx = {}
	}
	if !save_ok do return domain.Task_Chain_Directory{}, false, save_err
	return saved, true, domain.Domain_Error{}
}

remove_chain_directory :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, directory_id: string) -> (bool, domain.Domain_Error) {
	if directory_id == "" do return false, domain.domain_error(.Validation_Failed, "directory_id is required")
	chain, ok, err := get_chain_for_owner_write(service, auth, chain_id)
	if !ok do return false, err

	removed, rem_err := iface.taskchain_remove_directory(service.repo, directory_id, chain.chain_id, chain.owner_user_id)
	if rem_err.code != .None do return false, rem_err
	if !removed do return false, domain.domain_error(.Not_Found, "directory not found")
	return true, domain.Domain_Error{}
}

// --- Fleet Management (REQ-FLEET-SCHEMA-1, REQ-FLEET-API-CLI-1) ---

// --- Fleet Management (REQ-FLEET-SCHEMA-1, REQ-FLEET-API-CLI-1, Task System v2 §4a) ---

Upsert_Fleet_Input :: struct {
	has_runtime: bool,
	provider_profile: string,
	has_provider_profile:bool,
	bridge_models_json: string,
	chain_id:         domain.Task_Chain_ID,
	agent_id:         string,
	capacity:         int,
	min_warm:         int,
	idle_ttl_seconds: int,
	provider:         string,
	model:             string,
	// roles / has_roles: REMOVED (REQ-SCHED-1, a fleet row has no roles). Kept
	// only so a caller that still sends roles is refused, never ignored.
	roles:            []string,
	has_roles:        bool,
	// bridge_id: placement; nil leaves the row's bridge untouched, "" clears it.
	bridge_id:        ^string,
	// paused (REQ-SCHED-2): nil keeps the row's pause switch; set, it is saved
	// in the same write as the rest of the row.
	paused:           ^bool,
	// runner (docs/plans/external-agents.md 12.7 R1): nil keeps the row's runner;
	// set, "bridge" or "external".
	runner:           ^string,
	// provider_group_id (REQ-PG-5): nil keeps the row's group, unless the call
	// names a concrete provider/model (which clears it); set, the row launches
	// from that Provider Group ("" clears it) with provider_group_strategy.
	provider_group_id: ^string,
	provider_group_strategy: string,
}

list_fleets :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID) -> ([]domain.Task_Chain_Fleet, domain.Domain_Error) {
	chain, ok, err := get_chain_for_read(service, auth, chain_id)
	if !ok do return nil, err
	return iface.taskchain_list_fleets_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
}

list_chain_fleets :: list_fleets

// fleet_row_group is the Provider Group a fleet upsert saves: the input's when
// it names one, else the stored row's unless the call sets a concrete
// provider/model (choosing a runtime replaces the group).
fleet_row_group :: proc(existing: domain.Task_Chain_Fleet, input: Upsert_Fleet_Input) -> (string, string) {
	if input.provider_group_id != nil do return strings.trim_space(input.provider_group_id^), input.provider_group_strategy if input.provider_group_id^ != "" else ""
	if input.provider != "" || input.model != "" {
		if input.provider != existing.provider || input.model != existing.model do return "", ""
	}
	return existing.provider_group_id, existing.provider_group_strategy
}

upsert_fleet_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, input: Upsert_Fleet_Input, runtime_change: ^Fleet_Row_Change = nil) -> (domain.Task_Chain_Fleet, domain.Domain_Error) {
	input := input
	trimmed_agent := strings.trim_space(input.agent_id)
	if trimmed_agent == "" do return domain.Task_Chain_Fleet{}, domain.domain_error(.Validation_Failed, "agent_id is required")
	if input.has_roles || len(input.roles) > 0 do return domain.Task_Chain_Fleet{}, fleet_roles_removed_error()
	chain, ok, err := get_chain_for_owner_write(service, auth, input.chain_id)
	if !ok do return domain.Task_Chain_Fleet{}, err

	// Fleet identities are references to this owner's durable agents.
	if service.agents == nil do return {}, domain.domain_error(.Internal_Error, "agent store unavailable")
	fleet_agent, found, agent_err := iface.agent_get(service.agents, trimmed_agent)
	if agent_err.code != .None do return {}, agent_err
	if !found || fleet_agent.owner_user_id != chain.owner_user_id do return {}, domain.domain_error(.Not_Found, "agent not found")

	// REQ-TV2-5: no silent normalization. Stopping new dispatch is an explicit
	// pause, not capacity 0.
	capacity := input.capacity
	if capacity < 1 do return domain.Task_Chain_Fleet{}, domain.domain_error(.Validation_Failed, "capacity must be at least 1; to stop new dispatch to this agent use `task-chain fleet pause --agent <agent>`")
	min_warm := input.min_warm
	if min_warm < 0 do min_warm = 0
	prior, prior_err := iface.taskchain_list_fleets_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
	if prior_err.code != .None do return {}, prior_err
	defer delete(prior)
	existing := domain.Task_Chain_Fleet{}
	for row in prior { if row.agent_id == trimmed_agent { existing = row; break } }
	// An omitted idle limit keeps the row's own (a runner switch, say), and
	// only a new row gets the default.
	idle_ttl := input.idle_ttl_seconds
	if idle_ttl <= 0 do idle_ttl = existing.idle_ttl_seconds if existing.agent_id != "" && existing.idle_ttl_seconds > 0 else 600
	// Runtime kept from the stored row because the caller sent none.
	runtime_preserved := false
	if service.agent_service != nil {
		s := agent.fleet_service(service.agent_service)
		candidate := existing
		candidate.provider, candidate.provider_profile, candidate.model = input.provider, input.provider_profile, input.model
		candidate.provider_group_id, candidate.provider_group_strategy = fleet_row_group(existing, input)
		if input.provider_profile == "" && !input.has_provider_profile && input.provider == existing.provider do candidate.provider_profile = existing.provider_profile
		if input.bridge_models_json != "" do candidate.bridge_models_json = input.bridge_models_json
		// Omitted runtime fields on a staffing-only call preserve legacy audit
		// data after the bridge transitions to shared authority.
		if !input.has_runtime && !input.has_provider_profile && input.provider == "" && input.model == "" {
			managed, e := fleet_settings.owner_has_managed_bridge(&s, chain.owner_user_id)
			if e.code != .None do return {}, e
			if managed {
				runtime_preserved = true
				input.provider, input.provider_profile, input.model = existing.provider, existing.provider_profile, existing.model
				candidate.provider, candidate.provider_profile, candidate.model = existing.provider, existing.provider_profile, existing.model
				candidate.provider_group_id, candidate.provider_group_strategy = fleet_row_group(existing, input)
			}
		}
		if e := fleet_settings.guard_legacy_write(&s, chain.owner_user_id, existing, candidate); e.code != .None do return {}, e
	}
	bridge_models := input.bridge_models_json
	if bridge_models == "" {
		bridge_models = existing.bridge_models_json
	} else {
		entries: map[string]domain.Fleet_Bridge_Model
		if json.unmarshal((transmute([]u8) bridge_models), &entries, allocator = context.temp_allocator) != nil do return {}, domain.domain_error(.Validation_Failed, "invalid bridge_models")
		for bridge_id, selection in entries {
			if service.agent_service == nil do return {}, domain.domain_error(.Internal_Error, "agent service unavailable")
			bridge, found, _ := iface.bridge_get_bridge(service.agent_service.bridges, bridge_id)
			if !found || bridge.owner_user_id != chain.owner_user_id do return {}, domain.domain_error(.Not_Found, "bridge not found")
			if selection.provider == "" || selection.model == "" do return {}, domain.domain_error(.Validation_Failed, "bridge provider and model are required")
			// On a managed bridge the entry never launches; guard_legacy_write
			// already refused any change to it.
			s := agent.fleet_service(service.agent_service)
			managed, managed_err := fleet_settings.bridge_managed(&s, chain.owner_user_id, bridge_id)
			if managed_err.code != .None do return {}, managed_err
			if managed do continue
			_, valid, validation_err := agent.validate_provider_model_intersection(service.agent_service, bridge_id, selection.provider, selection.model,selection.provider_profile)
			if !valid do return {}, validation_err
		}
	}
	bridge_id := existing.bridge_id
	if input.bridge_id != nil {
		if br_err := validate_task_bridge(service, chain.owner_user_id, input.bridge_id^); br_err.code != .None do return {}, br_err
		bridge_id = input.bridge_id^
	}
 profile_id:=input.provider_profile
 if profile_id=="" && !input.has_provider_profile && input.provider==existing.provider do profile_id=existing.provider_profile
 if profile_id!="" && input.provider=="" do return {},domain.domain_error(.Validation_Failed,"profile requires a provider")
 // A preserved row profile that the target bridge does not launch is not checked
 // there: a managed bridge uses shared policy, a bridge_models entry its own.
 profile_unused:=false
 if runtime_preserved && bridge_id!="" {
  s:=agent.fleet_service(service.agent_service)
  managed,managed_err:=fleet_settings.bridge_managed(&s,chain.owner_user_id,bridge_id)
  if managed_err.code!=.None do return {},managed_err
  entries:map[string]domain.Fleet_Bridge_Model
  if bridge_models!="" do _=json.unmarshal_string(bridge_models,&entries,allocator=context.temp_allocator)
  profile_unused=managed || bridge_id in entries
 }
 // A save that repeats the row's stored runtime on the same bridge (a
 // capacity or runner change from the staffing modal) is not a new choice:
 // the profile was checked when it was chosen, and the bridge may be gone.
 if existing.agent_id!="" && bridge_id==existing.bridge_id && input.provider==existing.provider && input.model==existing.model && domain.profile_effective_id(input.provider,profile_id)==existing.provider_profile do profile_unused=true
 if profile_id!="" && profile_id!=input.provider && bridge_id!="" && service.agent_service!=nil && !profile_unused {
  if e:=provider_service.validate_profile(service.agent_service.providers,bridge_id,input.provider,profile_id);e.code!=.None do return {},e
 }
	group_id, group_strategy := fleet_row_group(existing, input)
	if group_id != "" && service.agent_service != nil {
		s := agent.fleet_service(service.agent_service)
		if e := fleet_settings.group_check(&s, chain.owner_user_id, bridge_id, trimmed_agent, {provider_group_id = group_id, provider_group_strategy = group_strategy}); e.code != .None do return {}, e
	}
	if input.runner != nil && !domain.fleet_runner_valid(input.runner^) do return {}, domain.domain_error(.Validation_Failed, "runner must be bridge or external")
	now := platform.clock_now(service.clock)
	fleet := domain.Task_Chain_Fleet{
		provider_group_id = group_id,
		provider_group_strategy = domain.provider_group_strategy_normalize(group_strategy),
		bridge_models_json = bridge_models,
		task_chain_id    = chain.chain_id,
		agent_id         = trimmed_agent,
		capacity         = capacity,
		min_warm         = min_warm,
		idle_ttl_seconds = idle_ttl,
		provider_profile = domain.profile_effective_id(input.provider,profile_id),
		provider         = input.provider,
		model             = input.model,
		bridge_id        = bridge_id,
		paused           = input.paused^ if input.paused != nil else existing.paused,
		runner           = input.runner^ if input.runner != nil else existing.runner,
		created_at       = existing.created_at if existing.created_at != "" else now,
		updated_at       = now,
	}

	saved, save_err := iface.taskchain_upsert_fleet(service.repo, fleet)
	if save_err.code != .None do return saved, save_err
	// Editing a row never touches live leases. A runtime change also updates
	// the agent's existing managed instances after commit, as Fleet Apply does
	// (upsert_fleet, agent.apply_chain_row_runtime). The engine re-evaluates
	// review gates and ready tasks against the new row.
	if runtime_change != nil {
		runtime_change.owner = string(chain.owner_user_id)
		runtime_change.changed = fleet_settings.legacy_runtime_changed(existing, saved)
	}
	if service.engine != nil {
		if eerr:=taskv2.fleet_changed(service.engine,chain,trimmed_agent);eerr.code!=.None do return {},eerr
	}
	return saved, domain.Domain_Error{}
}

upsert_chain_fleet :: upsert_fleet

// fleet_roles_removed_error (REQ-SCHED-1/8): fleet rows have no roles; work
// goes to a task's assignee and reviews to its listed reviewers.
fleet_roles_removed_error :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Validation_Failed, "fleet roles were removed: assign work with the task's assignee and reviews with its reviewers; pause a row with `task-chain fleet pause`", `{"code":"fleet_roles_removed","replacement":"assignee/reviewers"}`)
}

Fleet_Pause_Input :: struct {
	chain_id: domain.Task_Chain_ID,
	agent_id: string,
	// roles / has_roles: REMOVED (REQ-SCHED-2, pause is one boolean per row);
	// any roles key, even an empty list, is refused.
	roles:    []string,
	has_roles: bool,
	paused:   bool,
}

// set_fleet_pause_impl (REQ-SCHED-2): pause or resume new dispatch to a fleet
// row. Live leases are never touched; the matcher simply grants no new lease of
// any kind to a paused row.
set_fleet_pause_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, input: Fleet_Pause_Input) -> (domain.Task_Chain_Fleet, domain.Domain_Error) {
	trimmed_agent := strings.trim_space(input.agent_id)
	if trimmed_agent == "" do return {}, domain.domain_error(.Validation_Failed, "agent_id is required")
	if input.has_roles || len(input.roles) > 0 do return {}, domain.domain_error(.Validation_Failed, "per-role pause was removed: pause or resume the whole fleet row", `{"code":"fleet_roles_removed","replacement":"paused"}`)
	chain, ok, err := get_chain_for_owner_write(service, auth, input.chain_id)
	if !ok do return {}, err
	rows, rerr := iface.taskchain_list_fleets_by_chain(service.repo, chain.chain_id, chain.owner_user_id)
	if rerr.code != .None do return {}, rerr
	defer delete(rows)
	row := domain.Task_Chain_Fleet{}
	found := false
	for f in rows do if f.agent_id == trimmed_agent { row = f; found = true; break }
	if !found do return {}, domain.domain_error(.Not_Found, "fleet not found")
	row.paused = input.paused
	row.updated_at = platform.clock_now(service.clock)
	saved, save_err := iface.taskchain_upsert_fleet(service.repo, row)
	if save_err.code != .None do return saved, save_err
	// A resume may make ready work dispatchable again; a pause needs no
	// re-evaluation of live leases (they are untouched).
	if service.engine != nil do _ = taskv2.fleet_changed(service.engine, chain, trimmed_agent)
	return saved, domain.Domain_Error{}
}

set_fleet_pause :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, input: Fleet_Pause_Input) -> (domain.Task_Chain_Fleet, domain.Domain_Error) {
	v := verb_begin(service)
	out, err := set_fleet_pause_impl(service, auth, input)
	if cerr := verb_end(&v, err.code == .None); cerr.code != .None do return domain.Task_Chain_Fleet{}, cerr
	return out, err
}

delete_fleet_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, agent_id: string) -> (bool, domain.Domain_Error) {
	trimmed_agent := strings.trim_space(agent_id)
	if trimmed_agent == "" do return false, domain.domain_error(.Validation_Failed, "agent_id is required")
	chain, ok, err := get_chain_for_owner_write(service, auth, chain_id)
	if !ok do return false, err

	deleted, del_err := iface.taskchain_delete_fleet(service.repo, chain.chain_id, trimmed_agent, chain.owner_user_id)
	if del_err.code != .None do return false, del_err
	if !deleted do return false, domain.domain_error(.Not_Found, "fleet not found")
	if service.engine != nil do _ = taskv2.fleet_changed(service.engine, chain, trimmed_agent)
	return true, domain.Domain_Error{}
}

delete_chain_fleet :: delete_fleet

remove_chain_fleet :: delete_fleet

// --- Fleet placement helpers (shared with the engine's JIT provisioning) ---

fleet_model_on_bridge :: proc(fleet: domain.Task_Chain_Fleet, bridge_id: string) -> (string, string) {
	if fleet.bridge_models_json != "" {
		entries: map[string]domain.Fleet_Bridge_Model
		if json.unmarshal((transmute([]u8) fleet.bridge_models_json), &entries, allocator = context.temp_allocator) == nil {
			if selection, found := entries[bridge_id]; found { return selection.provider, selection.model }
		}
	}
	return fleet.provider, fleet.model
}

// Catalog order is rank then id, matching the bridge provider-status UI.
// Explicit selections are preserved: an unavailable selection must fail rather
// than silently launch a different provider or model.
resolve_fleet_launch_model :: proc(service: ^Taskchain_Service, bridge_id, provider, model: string,provider_profile:string = "") -> (string, string) {
	if provider != "" && model != "" do return strings.clone(provider), strings.clone(model)
	if service == nil || service.agent_service == nil do return strings.clone(provider), strings.clone(model)
	return taskv2.resolve_launch_model(service.agent_service, bridge_id, provider, model,provider_profile)
}

// Effective_Placement is the bridge / provider / model the matcher would apply
// to a fleet row (Task v2 plan REQ-UI-12), with where each value came from, so
// the UI shows real values instead of "inherit" / "default". Strings are
// temp-allocated.
Effective_Placement :: struct {
	runtime_error: string `json:"runtime_error,omitempty"`,
	provider_profile:string `json:"provider_profile"`,
	bridge_id:     string `json:"bridge_id"`,
	// task_pin | fleet | chain_directory | coordinator | none
	bridge_source: string `json:"bridge_source"`,
	provider:      string `json:"provider"`,
	model:         string `json:"model"`,
	// fleet | bridge_override | catalog_default | none
	model_source:  string `json:"model_source"`,
}

// effective_placement mirrors taskv2.resolve_placement (bridge: task pin, then
// fleet row, then the chain's first directory, then the coordinator's bridge)
// and the matcher's model resolution (the fleet row's model for that bridge,
// else the catalog default the bridge supports). `task_pin` is "" for a fleet
// row on its own.
effective_placement :: proc(service: ^Taskchain_Service, chain: domain.Task_Chain, fleet: domain.Task_Chain_Fleet, task_pin := "") -> Effective_Placement {
	out := Effective_Placement{bridge_source = "none", model_source = "none"}
	if pin := strings.trim_space(task_pin); pin != "" {
		out.bridge_id, out.bridge_source = strings.clone(pin, context.temp_allocator), "task_pin"
	} else if fb := strings.trim_space(fleet.bridge_id); fb != "" {
		out.bridge_id, out.bridge_source = strings.clone(fb, context.temp_allocator), "fleet"
	} else {
		if dirs, derr := iface.taskchain_list_directories_by_chain(service.repo, chain.chain_id, chain.owner_user_id); derr.code == .None {
			if len(dirs) > 0 && strings.trim_space(dirs[0].bridge_id) != "" {
				out.bridge_id, out.bridge_source = strings.clone(dirs[0].bridge_id, context.temp_allocator), "chain_directory"
			}
			delete(dirs)
		}
		if out.bridge_id == "" && chain.coordinator_agent_instance_id != "" && service.agents != nil {
			if inst, ok, _ := iface.agent_get_instance(service.agents, chain.coordinator_agent_instance_id); ok && inst.bridge_id != "" {
				out.bridge_id, out.bridge_source = strings.clone(inst.bridge_id, context.temp_allocator), "coordinator"
			}
		}
	}
	if out.bridge_id == "" do return out
	if service.agent_service != nil {
		s := agent.fleet_service(service.agent_service)
		r, err := fleet_settings.resolve(&s, chain.owner_user_id, out.bridge_id, fleet.agent_id, fleet_settings.legacy_runtime(fleet, out.bridge_id))
		if err.code != .None {out.runtime_error = err.message; return out}
		defer domain.fleet_runtime_destroy(r.runtime)
		out.provider, out.provider_profile, out.model = strings.clone(r.runtime.provider, context.temp_allocator), strings.clone(r.runtime.provider_profile, context.temp_allocator), strings.clone(r.runtime.model, context.temp_allocator)
		out.model_source = r.source
		// Preserve legacy source labels for clients until their Fleet migration.
		if r.source == "legacy" {
			out.model_source = "fleet"
			if r.runtime.provider != fleet.provider || r.runtime.model != fleet.model do out.model_source = "bridge_override"
		}
		return out
	}
	provider, model := fleet_model_on_bridge(fleet, out.bridge_id)
	out.provider_profile=domain.profile_effective_id(provider,fleet_profile_on_bridge(fleet,out.bridge_id))
	if provider != "" && model != "" {
		out.provider, out.model = strings.clone(provider, context.temp_allocator), strings.clone(model, context.temp_allocator)
		out.model_source = "fleet" if provider == fleet.provider && model == fleet.model else "bridge_override"
		return out
	}
	rp, rm := resolve_fleet_launch_model(service, out.bridge_id, provider, model,out.provider_profile)
	defer delete(rp)
	defer delete(rm)
	if rp != "" && rm != "" {
		out.provider_profile=domain.profile_effective_id(rp,out.provider_profile)
		out.provider, out.model, out.model_source = strings.clone(rp, context.temp_allocator), strings.clone(rm, context.temp_allocator), "catalog_default"
	}
	return out
}

// cancel_task is an owner-scoped verb (REQ-AUTHZ-2): the owner or any of the
// owner's agent instances. The engine records `cancelled`, reclaims any lease
// (stop[] the holder) and re-plans the chain. Dependents are not touched (a
// cancelled prerequisite unblocks them — the caller decided).
cancel_task_impl :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID, reason: string) -> (domain.Task, bool, domain.Domain_Error) {
	task, ok, err := get_task_for_owner_write(service, auth, task_id)
	if !ok do return domain.Task{}, false, err
	if err := require_manual_task(task); err.code != .None do return {}, false, err
	if service.engine == nil do return domain.Task{}, false, domain.domain_error(.Internal_Error, "task engine is not configured")
	if eng_err := taskv2.cancel_task(service.engine, task, engine_actor(auth), reason); eng_err.code != .None do return domain.Task{}, false, eng_err
	if fresh, fresh_ok, _ := iface.taskchain_get_task(service.repo, task.task_id); fresh_ok do task = fresh
	return task, true, domain.Domain_Error{}
}

// ---- one-UoW wrappers (review C1) --------------------------------------------------
// Each mutating verb runs entirely inside one unit of work; the *_impl bodies
// are unchanged and the engine calls inside them nest as SAVEPOINTs.

comment_task :: proc(service:^Taskchain_Service,auth:contracts.Auth_Context,input:Task_Comment_Input)->(domain.Task_Comment,[]string,bool,domain.Domain_Error) {
	v:=verb_begin(service)
	out,notified,ok,err:=comment_task_impl(service,auth,input)
	if cerr:=verb_end(&v,ok);cerr.code!=.None do return {},nil,false,cerr
	return out,notified,ok,err
}

publish_chain :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	v := verb_begin(service)
	out, ok, err := publish_chain_impl(service, auth, chain_id)
	if cerr := verb_end(&v, ok); cerr.code != .None do return domain.Task_Chain{}, false, cerr
	return out, ok, err
}

change_chain_status :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, next: domain.Task_Chain_Status) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	v := verb_begin(service)
	if service.uow_factory != nil && !v.has do return {}, false, domain.domain_error(.Internal_Error, "could not begin chain status transaction")
	out, ok, err := change_chain_status_impl(service, auth, chain_id, next)
	if cerr := verb_end(&v, ok); cerr.code != .None do return domain.Task_Chain{}, false, cerr
	return out, ok, err
}

create_task :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, input: Create_Task_Input) -> (domain.Task, bool, domain.Domain_Error) {
	v := verb_begin(service)
	out, ok, err := create_task_impl(service, auth, input)
	if cerr := verb_end(&v, ok); cerr.code != .None do return domain.Task{}, false, cerr
	return out, ok, err
}

update_task :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID, input: Update_Task_Input) -> (domain.Task, bool, domain.Domain_Error) {
	v := verb_begin(service)
	if service.uow_factory != nil && !v.has {
		return {}, false, domain.domain_error(.Internal_Error, "could not begin task update transaction")
	}
	before, had_before, _ := iface.taskchain_get_task(service.repo, task_id)
	out, ok, err := update_task_impl(service, auth, task_id, input)
	if cerr := verb_end(&v, ok); cerr.code != .None do return domain.Task{}, false, cerr
	// A user's requirement change (goal/acceptance) on a chain task is a user
	// event for the coordinator idle-stop stamp; an agent's edit is not.
	if ok && had_before && service.engine != nil && contracts.is_user_auth(auth) && taskv2.requirements_differ(before.brief_json, out.brief_json) {
		taskv2.note_chain_user_activity(service.engine, out.chain_id)
	}
	return out, ok, err
}

publish_task :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID) -> (domain.Task, bool, domain.Domain_Error) {
	v := verb_begin(service)
	out, ok, err := publish_task_impl(service, auth, task_id)
	if cerr := verb_end(&v, ok); cerr.code != .None do return domain.Task{}, false, cerr
	return out, ok, err
}

add_task_dependency :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id, depends_on_task_id: domain.Task_ID) -> (domain.Task_Dependency, bool, domain.Domain_Error) {
	v := verb_begin(service)
	out, ok, err := add_task_dependency_impl(service, auth, task_id, depends_on_task_id)
	if cerr := verb_end(&v, ok); cerr.code != .None do return domain.Task_Dependency{}, false, cerr
	return out, ok, err
}

remove_task_dependency :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id, depends_on_task_id: domain.Task_ID) -> (bool, domain.Domain_Error) {
	v := verb_begin(service)
	ok, err := remove_task_dependency_impl(service, auth, task_id, depends_on_task_id)
	if cerr := verb_end(&v, ok); cerr.code != .None do return false, cerr
	return ok, err
}

upsert_fleet :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, input: Upsert_Fleet_Input) -> (domain.Task_Chain_Fleet, domain.Domain_Error) {
	v := verb_begin(service)
	change: Fleet_Row_Change
	out, err := upsert_fleet_impl(service, auth, input, &change)
	if err.code == .None && change.changed && service.agent_service != nil {
		// Probes and relaunches run after commit, never inside the verb.
		hook := new(Fleet_Row_Applied)
		hook^ = {service, strings.clone(string(out.task_chain_id)), strings.clone(out.agent_id), strings.clone(change.owner)}
		if !v.has || !iface.unit_of_work_after_commit(&v.tx, {ctx = hook, run = fleet_row_applied_run, discard = fleet_row_applied_discard}) {
			defer fleet_row_applied_discard(hook)
			if !v.has do fleet_row_applied_apply(hook)
		}
	}
	if cerr := verb_end(&v, err.code == .None); cerr.code != .None do return domain.Task_Chain_Fleet{}, cerr
	return out, err
}

// Whether a saved fleet row changed its runtime, and the chain's owner.
Fleet_Row_Change :: struct {changed: bool, owner: string}

Fleet_Row_Applied :: struct {service: ^Taskchain_Service, chain_id, agent_id, owner: string}
fleet_row_applied_discard :: proc(ctx: rawptr) {
	h := (^Fleet_Row_Applied)(ctx)
	delete(h.chain_id); delete(h.agent_id); delete(h.owner); free(h)
}
fleet_row_applied_run :: proc(ctx: rawptr) {
	defer fleet_row_applied_discard(ctx)
	fleet_row_applied_apply((^Fleet_Row_Applied)(ctx))
}
// A saved fleet-row runtime change reaches the agent's existing managed
// instances (user decision 2026-11-28, Q1a); stopped ones get their new row
// published like Fleet Apply's (app fleet_on_instance_changed).
fleet_row_applied_apply :: proc(h: ^Fleet_Row_Applied) {
	saved, _ := agent.apply_chain_row_runtime(h.service.agent_service, domain.User_ID(h.owner), h.chain_id, h.agent_id)
	if e := h.service.engine; e != nil && e.on_instance_changed != nil do for id in saved do e.on_instance_changed(e.on_instance_changed_ctx, id, "config_changed")
}

delete_fleet :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, agent_id: string) -> (bool, domain.Domain_Error) {
	v := verb_begin(service)
	ok, err := delete_fleet_impl(service, auth, chain_id, agent_id)
	if cerr := verb_end(&v, ok); cerr.code != .None do return false, cerr
	return ok, err
}

cancel_task :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, task_id: domain.Task_ID, reason: string) -> (domain.Task, bool, domain.Domain_Error) {
	v := verb_begin(service)
	out, ok, err := cancel_task_impl(service, auth, task_id, reason)
	if cerr := verb_end(&v, ok); cerr.code != .None do return domain.Task{}, false, cerr
	return out, ok, err
}

complete_chain :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, revision: i64, summary: string) -> (domain.Task_Chain, bool, domain.Domain_Error) {
	if err := require_orchestration_actor(service, auth); err.code != .None do return {}, false, err
	if service.engine == nil do return {},false,domain.domain_error(.Internal_Error,"task engine unavailable")
	current, owned, ownership_err := get_chain_for_owner_write(service, auth, chain_id)
	if !owned do return {}, false, ownership_err
	if !taskseal.is_sealed(summary) {
		if current.publish_state != .Published do return {}, false, domain.domain_error(.Conflict, "draft chain has no execution status", `{"code":"chain_draft"}`)
		return {}, false, domain.domain_error(.Validation_Failed, "final acceptance summary must be one complete vault envelope")
	}
	chain,ok,err := taskv2.work_chain_complete(service.engine,domain.User_ID(auth.user_id),engine_actor(auth),chain_id,revision,summary)
	if !ok do return {},false,err
	engine_chain_closed(service,auth,chain,.Completed)
	chain_status_effects_after_commit(service,auth,chain,.Completed)
	return chain,true,domain.Domain_Error{}
}

fleet_profile_on_bridge :: taskv2.fleet_profile_on_bridge

recall_completion_digest :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain_id: string) -> (string, i64, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return "", 0, err
	if auth.kind != .Bridge_Token do return "", 0, domain.domain_error(.Forbidden, "bridge authentication is required")
	if service.repo.recall_completion_digest == nil do return "", 0, {}
	return service.repo.recall_completion_digest(service.repo.ctx, owner, chain_id)
}

// destination_ref_ok accepts a branch or ref name of at most 255 bytes with no
// control characters.
destination_ref_ok :: proc(value: string) -> bool {
	if len(value) == 0 || len(value) > 255 do return false
	for b in transmute([]u8)value do if b < 32 || b == 127 do return false
	return true
}
