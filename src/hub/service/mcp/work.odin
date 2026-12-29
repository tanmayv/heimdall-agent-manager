package mcp

import "core:encoding/json"
import "core:strings"
import auth "odin_test:hub/service/auth"

// work.start and work.finish (docs/plans/mcp-work-recording.md, scope
// mcp:claims). An agent Ninjy did not launch opens and closes a record of its
// own work: work.start attaches it as an external instance that holds the
// task's work claim, so nothing is launched for it; work.finish submits its
// report through the task's normal review gate and detaches it.

WORK_SUMMARY_MAX :: 8000
WORK_CHECK_MAX :: 2000
WORK_LINKS_MAX :: 10
WORK_LINK_BYTES_MAX :: 500

WORK_DONE :: "done"
WORK_STOPPED :: "stopped"
WORK_FAILED :: "failed"
// handoff: the caller stops, and the task stays open for another agent or
// provider to continue with work.start.
WORK_HANDOFF :: "handoff"

// WORK_CHAIN_CREATE is chains.create with runner external: the caller becomes
// the coordinator of a new live chain, and nothing is launched. It shares
// work.start's permissions and sealed fields (its description seals as goal),
// so devices and bridges released before it can serve it.
WORK_CHAIN_CREATE :: "chains.create.external"

Work_Arguments :: struct {
	request_id, task_id, agent_id, kind, outcome: string,
	// work.start with task_id: the session an earlier work.start returned;
	// only then does a task that session holds resume (one connection serves
	// many conversations, so the connection alone does not prove it).
	// work.finish: required, and it must be the holding session (N3). A
	// routing check between the connection's conversations, not a credential.
	agent_instance_id: string,
	user_review: bool,
	// work.start with task_id: continue a task another external session holds.
	// That session loses its claim and is detached.
	take_over: bool,
	// work.start: chain_id adds the new record to a live chain as a task;
	// project_id places a record's own new chain (or an external coordinator's)
	// under a project. One or the other.
	chain_id, project_id: string,
	// work.finish: the edited revision the caller has read; 0 when not sent.
	requirements_revision: i64,
	// fields: the plaintext to seal. work.start: label, conversation_url and,
	// for a new record, title and goal. work.finish: summary (work_report).
	fields: json.Object,
}

Work_Command :: struct {tool, digest: string, args: Work_Arguments, sealed: json.Object, replay_only: bool}
// Returns the tool result JSON, or a code ("receipt_missing" from a replay_only probe).
Work_Write_Proc :: proc(ctx: rawptr, raw: string, view: Access_View, command: Work_Command) -> (string, string)

work_tool :: proc(tool: string) -> bool {return tool == "work.start" || tool == "work.finish" || tool == WORK_CHAIN_CREATE}

// The tool whose fields the decrypting party seals for a work call.
work_seal_tool :: proc(tool: string) -> string {return "work.start" if tool == WORK_CHAIN_CREATE else tool}

// The result of chains.create with runner external, in chains.create's words.
Work_Chain_Result :: struct {
	chain_id, status, publish_state, runner, project_id, coordinator_agent_id, coordinator_agent_instance_id, conversation_id: string,
}

Work_Result :: struct {
	task_id, chain_id, agent_id, agent_instance_id: string,
	// task_state and chain_status as stored; outcome is the caller's own word.
	task_state, chain_status, outcome, reported_by: string,
	// new_record: work.start opened a chain for this work.
	new_record: bool,
	// The session work.start took the task over from; empty otherwise.
	taken_over_agent_instance_id: string,
	// resumed: work.start found the task held by a session of this
	// connection and returned it; nothing new was attached or claimed.
	resumed: bool,
	// requirements_changed: resumed, and the task was edited since this
	// session last acknowledged it; work.finish then needs requirements_revision.
	requirements_changed: bool,
	requirements_revision: i64,
	// session_last_seen_at: resumed, the session's last call to Ninjy before
	// this one (work.start, tasks.comment on its task, inbox). One connection
	// serves many conversations and Ninjy cannot tell a session that ended from
	// one still busy in another run; a recent time means it may still be busy (N6).
	session_last_seen_at: string `json:"session_last_seen_at,omitempty"`,
}

// work_digest binds every argument, so a reused request_id with different
// arguments is an idempotency_conflict. Plaintext is hashed, never stored.
work_digest :: proc(tool: string, a: Work_Arguments) -> string {
	if a.agent_instance_id != "" && tool == "work.finish" {
		finish, _ := json.marshal(struct {v: int, tool, task_id, agent_instance_id, outcome: string, requirements_revision: i64, summary: string}{
			3, tool, a.task_id, a.agent_instance_id, a.outcome, a.requirements_revision, resource_text(a.fields, "summary")}, allocator = context.temp_allocator)
		return auth.sha256_hex(string(finish))
	}
	if a.agent_instance_id != "" {
		// v2 only when the session is named, so receipts stored before it stay valid.
		resumed, _ := json.marshal(struct {v: int, tool, task_id, agent_instance_id, kind, label, conversation_url: string}{
			2, tool, a.task_id, a.agent_instance_id, a.kind, resource_text(a.fields, "label"), resource_text(a.fields, "conversation_url")}, allocator = context.temp_allocator)
		return auth.sha256_hex(string(resumed))
	}
	if a.chain_id != "" || a.project_id != "" || tool == WORK_CHAIN_CREATE {
		placed, _ := json.marshal(struct {v: int, tool, chain_id, project_id, agent_id, kind: string, user_review: bool, title, goal, label, conversation_url: string}{
			5, tool, a.chain_id, a.project_id, a.agent_id, a.kind, a.user_review, resource_text(a.fields, "title"), resource_text(a.fields, "goal"),
			resource_text(a.fields, "label"), resource_text(a.fields, "conversation_url")}, allocator = context.temp_allocator)
		return auth.sha256_hex(string(placed))
	}
	if a.take_over {
		taken, _ := json.marshal(struct {v: int, tool, task_id: string, take_over: bool, kind, label, conversation_url: string}{
			4, tool, a.task_id, true, a.kind, resource_text(a.fields, "label"), resource_text(a.fields, "conversation_url")}, allocator = context.temp_allocator)
		return auth.sha256_hex(string(taken))
	}
	encoded, _ := json.marshal(struct {
		v: int,
		tool, task_id, agent_id, kind, outcome: string,
		user_review: bool,
		requirements_revision: i64,
		title, goal, label, conversation_url, summary: string,
	}{1, tool, a.task_id, a.agent_id, a.kind, a.outcome, a.user_review, a.requirements_revision,
		resource_text(a.fields, "title"), resource_text(a.fields, "goal"), resource_text(a.fields, "label"),
		resource_text(a.fields, "conversation_url"), resource_text(a.fields, "summary")}, allocator = context.temp_allocator)
	return auth.sha256_hex(string(encoded))
}

// work_report is the one text stored for a finished record. It opens with the
// outcome and who reported it, so every reader of the task (UI, reviewer,
// another agent) sees that Ninjy did not check it.
work_report :: proc(outcome, summary, checked, not_checked: string, links: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "Outcome: ");strings.write_string(&b, outcome)
	strings.write_string(&b, ". Reported by an external agent; Ninjy did not check it.\n\n")
	strings.write_string(&b, strings.trim_space(summary))
	strings.write_string(&b, "\n\nChecked: ")
	strings.write_string(&b, strings.trim_space(checked) if strings.trim_space(checked) != "" else "nothing reported")
	if strings.trim_space(not_checked) != "" {strings.write_string(&b, "\n\nNot checked: ");strings.write_string(&b, strings.trim_space(not_checked))}
	if len(links) > 0 {
		strings.write_string(&b, "\n\nLinks:")
		for link in links {strings.write_string(&b, "\n- ");strings.write_string(&b, link)}
	}
	return strings.to_string(b)
}

// work.pending (docs/plans/external-agents.md 12.7 R3, scope mcp:tasks:read):
// the work waiting for an external agent, for a scheduled pull loop. A task is
// listed when its assignee works in its chain only as an external agent
// (fleet runner external) or an external agent already holds its work claim.
// It is read-only: nothing is claimed, marked or woken.
WORK_PENDING_LIMIT_DEFAULT :: 50
WORK_PENDING_LIMIT_MAX :: 100

WORK_PENDING_UNCLAIMED :: "unclaimed"
WORK_PENDING_CLAIMED :: "claimed"
// yours: a session of the calling connection holds it; work.start with its
// task_id resumes it in that session, so a later run can finish it.
WORK_PENDING_YOURS :: "yours"
WORK_PENDING_CHANGES_REQUESTED :: "changes_requested"
WORK_PENDING_IN_REVIEW :: "in_review"
WORK_PENDING_BLOCKED :: "blocked"
// queued: unclaimed work, or rework whose session left, while another session
// of the same agent is attached in the chain: work.start allows one at a time.
WORK_PENDING_QUEUED :: "queued"
// takeover_pending: a work.start took the task from a Ninjy agent on a bridge,
// whose stop is not confirmed yet (it waits while that bridge is offline).
// work.start refuses it with the same code until then.
WORK_PENDING_TAKEOVER_PENDING :: "takeover_pending"

Work_Pending_Arguments :: struct {
	// Filters, all optional. agent_instance_id: only the work a row names that
	// session for (it holds it, last worked on it, or is attached ahead of it).
	// unclaimed_only: only work work.start can take or resume now
	// (unclaimed, and yours).
	chain_id, project_id, agent_id, agent_instance_id: string,
	unclaimed_only: bool,
	limit: int,
	// cursor: the offset next_cursor named.
	cursor: string,
}

// Lists pending_work records for the decrypting party to open; an empty list
// needs no decryption.
Work_Pending_Proc :: proc(ctx: rawptr, raw: string, view: Access_View, args: Work_Pending_Arguments) -> (Control_Data, string)

// work_pending_status says where one open task stands for an external agent,
// or "" when there is nothing to do for it (done, cancelled, or a backlog task
// still waiting on its dependencies). held: some agent holds the work claim.
// changes_requested: the last review asked for changes. blocked: a human
// block or a hold is open; a blocked task is stored as backlog (taskv2
// derive_state) unless a claim is live.
work_pending_status :: proc(state: string, held, changes_requested, blocked: bool) -> string {
	switch state {
	case "in_review": return WORK_PENDING_IN_REVIEW
	case "in_progress": return WORK_PENDING_BLOCKED if blocked else WORK_PENDING_CLAIMED
	case "backlog": return WORK_PENDING_BLOCKED if blocked else ""
	case "ready":
		if changes_requested do return WORK_PENDING_CHANGES_REQUESTED
		return WORK_PENDING_UNCLAIMED
	}
	return ""
}
