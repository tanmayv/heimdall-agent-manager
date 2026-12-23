package http

import "core:encoding/json"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import taskv2 "odin_test:hub/service/taskv2"

// Request-local projection. Build it only after an owner-scoped chain or task
// read has succeeded. None of the wire builders issue SQL with a batch present.
Chain_Task_Read :: struct {
	rows: []domain.Task,
	graph: taskv2.Task_Read_Graph,
	dependency_ids: map[domain.Task_ID][dynamic]string,
	events: map[domain.Task_ID][dynamic]domain.Task_Event,
	leases: map[domain.Task_ID][dynamic]domain.Task_Lease,
	reviews: map[domain.Task_ID][dynamic]domain.Task_Review,
	comments: map[domain.Task_ID]domain.Task_Comment_Summary,
}

load_chain_task_read :: proc(repo: ^iface.Taskchain_Repository, chain_id: domain.Task_Chain_ID, owner: domain.User_ID,
	dirs: []domain.Task_Chain_Directory, full: bool, focus: domain.Task_ID = "") -> (out: Chain_Task_Read, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	rows, row_err := iface.taskchain_list_tasks_by_chain(repo, chain_id, owner)
	if row_err.code != .None do return {}, row_err
	deps, dep_err := iface.taskchain_list_dependencies_by_chain(repo, chain_id, owner)
	if dep_err.code != .None do return {}, dep_err
	edges, edge_err := iface.taskchain_list_work_dependencies(repo, chain_id, owner)
	if edge_err.code != .None do return {}, edge_err
	events: []domain.Task_Event
	if full && focus == "" {
		events, err = iface.taskchain_list_fold_events_by_chain(repo, chain_id, owner)
	} else {
		events, err = iface.taskchain_list_task_read_events(repo, chain_id, owner, focus)
	}
	if err.code != .None do return {}, err
	leases: []domain.Task_Lease
	reviews: []domain.Task_Review
	comments: map[domain.Task_ID]domain.Task_Comment_Summary
	if focus != "" {
		// Opened ticket: only its own comment preview, reviews, and leases.
		// Prerequisites are resolved from the same chain-wide batch graph.
		leases, err = iface.taskchain_list_leases_by_task(repo, focus)
		if err.code != .None do return {}, err
		reviews, err = iface.taskchain_list_reviews_by_task(repo, focus, owner)
		if err.code != .None do return {}, err
		comment, comment_err := iface.taskchain_comment_summary_by_task(repo, focus, owner)
		if comment_err.code != .None do return {}, comment_err
		comments = make(map[domain.Task_ID]domain.Task_Comment_Summary)
		comments[focus] = comment
	} else {
		leases, err = iface.taskchain_list_leases_by_chain(repo, chain_id)
		if err.code != .None do return {}, err
		reviews, err = iface.taskchain_list_reviews_by_chain(repo, chain_id, owner, !full)
		if err.code != .None do return {}, err
		comments, err = iface.taskchain_comment_rollups(repo, chain_id, owner, full)
		if err.code != .None do return {}, err
	}
	runs, run_err := iface.taskchain_workflow_current_states(repo, chain_id, owner)
	if run_err.code != .None do return {}, run_err

	out = {
		rows = rows,
		graph = {
			tasks = make(map[domain.Task_ID]domain.Task),
			parents = make(map[domain.Task_ID][dynamic]domain.Task_ID),
			incoming = make(map[domain.Work_Item_Ref][dynamic]domain.Work_Dependency),
			merges = make(map[domain.Task_ID]taskv2.Merge_Status),
			workflow_states = runs,
		},
		dependency_ids = make(map[domain.Task_ID][dynamic]string),
		events = make(map[domain.Task_ID][dynamic]domain.Task_Event),
		leases = make(map[domain.Task_ID][dynamic]domain.Task_Lease),
		reviews = make(map[domain.Task_ID][dynamic]domain.Task_Review),
		comments = comments,
	}
	for event in events do batch_append(&out.events, event.task_id, event)
	for lease in leases {
		if lease.owner_user_id == owner do batch_append(&out.leases, lease.task_id, lease)
	}
	for review in reviews do batch_append(&out.reviews, review.task_id, review)
	for task in rows {
		out.graph.tasks[task.task_id] = task
		out.graph.merges[task.task_id] = taskv2.task_merge_status_from_rows(nil, task, batch_slice(out.events, task.task_id), dirs)
	}
	for dep in deps {
		batch_append(&out.graph.parents, dep.task_id, dep.depends_on_task_id)
		batch_append(&out.dependency_ids, dep.task_id, string(dep.depends_on_task_id))
	}
	for edge in edges {
		if edge.removed_at != "" do continue
		batch_append(&out.graph.incoming, edge.dependent, edge)
		if edge.dependent.kind == domain.WORK_ITEM_TASK && edge.prerequisite.kind == domain.WORK_ITEM_TASK {
			batch_append(&out.dependency_ids, domain.Task_ID(edge.dependent.id), edge.prerequisite.id)
		}
	}
	return out, {}
}

batch_append :: proc(groups: ^map[$K][dynamic]$V, key: K, value: V) {
	if values, found := &groups^[key]; found {
		append(values, value)
	} else {
		list := make([dynamic]V, context.temp_allocator)
		append(&list, value)
		groups^[key] = list
	}
}

batch_slice :: proc(groups: map[$K][dynamic]$V, key: K) -> []V {
	list := groups[key] or_else nil
	return list[:]
}

batch_task_blocked :: proc(h: ^Taskchain_Handlers, batch: ^Chain_Task_Read, task: domain.Task) -> bool {
	if h.task_engine != nil {
		if ready, err := taskv2.task_dependencies_ready(h.task_engine, task, read_graph = &batch.graph); err.code == .None do return !ready
	}
	// Match the old wire on legacy deployments and malformed work dependencies.
	for id in batch_slice(batch.dependency_ids, task.task_id) {
		if parent, found := batch.graph.tasks[domain.Task_ID(id)]; found && !domain.task_state_unblocks_dependents(parent.state) do return true
	}
	return false
}

batch_member_wires :: proc(h: ^Taskchain_Handlers, chain: domain.Task_Chain) -> []Task_Chain_Member_Wire {
	rows, _ := iface.taskchain_read_members(h.taskchains.repo, chain.chain_id, chain.owner_user_id)
	out := make([dynamic]Task_Chain_Member_Wire, 0, len(rows), context.temp_allocator)
	for r in rows {
		m := r.member
		if strings.has_prefix(m.agent_instance_id, "agt_") do continue
		wire := Task_Chain_Member_Wire{
			chain_id = string(m.chain_id), agent_instance_id = m.agent_instance_id, agent_id = m.agent_id,
			role = m.role, created_at = m.created_at,
		}
		if h.agents != nil && strings.trim_space(m.agent_instance_id) != "" {
			wire.display_name = r.instance_name
			wire.runtime_status = r.runtime_status
			wire.activity_status = r.activity_status
			if strings.trim_space(wire.display_name) == "" && strings.trim_space(m.agent_id) != "" do wire.display_name = r.agent_name
		}
		append(&out, wire)
	}
	return out[:]
}

Task_Claim_Summary_Wire :: struct {
	holder_instance_id, bridge_id, phase, kind, granted_at, confirmed_at: string,
}

// The listing exposes current claims and a few scalars the board needs, but
// never lease rows, review history, requirements, merge details or prose.
// In-review rows add the submitted attempt's review binding (requirements
// revision and head) so an inline verdict carries the same context as the
// opened ticket; see make_task_summary_wire.
Task_List_Summary_Wire :: struct {
	task_id, chain_id, title, state, priority, assignee, publish_state, kind: string,
	reviewers, depends_on: []string,
	blocked, unblocks_dependents, requires_user_approval, user_approved: bool,
	worker: Maybe(Task_Claim_Summary_Wire),
	review_claims: []Task_Claim_Summary_Wire,
	comment_count, attempt_no, max_attempts, workflow_execution_no, stage_index: int,
	workflow_run_id, stage_key, bridge_id, ready_since, created_at, updated_at, completed_at: string,
	blocked_on: json.Value,
	// Maybe: core:encoding/json omitempty never omits a zero integer.
	submitted_revision: Maybe(i64) `json:"submitted_revision,omitempty"`,
	submitted_head: string `json:"submitted_head,omitempty"`,
}

make_task_summary_wire :: proc(h: ^Taskchain_Handlers, task: domain.Task, batch: ^Chain_Task_Read) -> Task_List_Summary_Wire {
	reviewers := taskv2.brief_reviewer_entries(task.brief_json, context.temp_allocator)
	review_claims := make([dynamic]Task_Claim_Summary_Wire, context.temp_allocator)
	worker: Maybe(Task_Claim_Summary_Wire)
	for lease in batch_slice(batch.leases, task.task_id) {
		claim := Task_Claim_Summary_Wire{holder_instance_id = lease.holder_instance_id, bridge_id = lease.bridge_id,
			phase = lease.phase, kind = lease.kind, granted_at = lease.granted_at, confirmed_at = lease.confirmed_at}
		if lease.kind == domain.LEASE_KIND_WORK do worker = claim
		else if lease.kind == domain.LEASE_KIND_REVIEW do append(&review_claims, claim)
	}
	user_approved := false
	for r in batch_slice(batch.reviews, task.task_id) {
		if r.attempt_no == task.attempt_no && r.reviewer_kind == "user" && r.verdict == "approve" do user_approved = true
	}
	merge := batch.graph.merges[task.task_id]
	submitted_revision: Maybe(i64)
	submitted_head: string
	if task.state == .In_Review {
		// The summary batch (task_read_event_list_sqlite) loads only
		// MERGE_EVENT_KINDS: no submission_withdrawn or requirements_changed.
		// Only the submitted event's revision and head are reliable here;
		// never derive the current revision or replaces_withdrawn from it.
		// requirements_review_guard still compares them with the full history.
		submitted := taskv2.requirements_submission(batch_slice(batch.events, task.task_id), task.attempt_no)
		submitted_revision, submitted_head = submitted.revision, submitted.head
	}
	return Task_List_Summary_Wire{
		task_id = string(task.task_id), chain_id = string(task.chain_id), title = task.title,
		state = domain.task_state_string(task.state), priority = domain.task_priority_string(task.priority),
		assignee = taskv2.brief_assignee(task.brief_json), reviewers = reviewers[:],
		publish_state = publish_state_http(task.publish_state), kind = domain.task_kind_string(task.kind),
		blocked = batch_task_blocked(h, batch, task), unblocks_dependents = taskv2.task_unblocks_with_merge(task, merge),
		depends_on = batch_slice(batch.dependency_ids, task.task_id), worker = worker, review_claims = review_claims[:],
		comment_count = batch.comments[task.task_id].count, user_approved = user_approved,
		requires_user_approval = task.requires_user_approval, attempt_no = task.attempt_no, max_attempts = taskv2.brief_max_attempts(task.brief_json),
		workflow_run_id = string(task.workflow_run_id), workflow_execution_no = task.workflow_execution_no,
		stage_key = task.stage_key, stage_index = task.stage_index, bridge_id = task.bridge_id, ready_since = task.ready_since,
		created_at = task.created_at, updated_at = task.updated_at, completed_at = task.completed_at,
		blocked_on = task_summary_block(task.blocked_on_json),
		submitted_revision = submitted_revision, submitted_head = submitted_head,
	}
}

task_summary_block :: proc(raw: string) -> json.Value {
	block, ok := json_value_or_null(raw).(json.Object)
	if !ok do return nil
	// Preserve board status and placement/hold indicators without including
	// the answer prompt, payload or review diagnostics.
	out := make(json.Object, context.temp_allocator)
	keys := []string{"kind", "reason", "ref", "agent_id", "bridge_id", "held", "recovery_task_id", "escalation"}
	for key in keys {
		if value, found := block[key]; found do out[key] = value
	}
	if hold, found := block["hold"].(json.Object); found {
		out["hold"] = hold
	}
	return out
}
