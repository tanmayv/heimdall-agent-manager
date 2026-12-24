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

Work_Arguments :: struct {
	request_id, task_id, agent_id, kind, outcome: string,
	user_review: bool,
	// work.finish: the edited revision the caller has read; 0 when not sent.
	requirements_revision: i64,
	// fields: the plaintext to seal. work.start: label, conversation_url and,
	// for a new record, title and goal. work.finish: summary (work_report).
	fields: json.Object,
}

Work_Command :: struct {tool, digest: string, args: Work_Arguments, sealed: json.Object, replay_only: bool}
// Returns the tool result JSON, or a code ("receipt_missing" from a replay_only probe).
Work_Write_Proc :: proc(ctx: rawptr, raw: string, view: Access_View, command: Work_Command) -> (string, string)

work_tool :: proc(tool: string) -> bool {return tool == "work.start" || tool == "work.finish"}

Work_Result :: struct {
	task_id, chain_id, agent_id, agent_instance_id: string,
	// task_state and chain_status as stored; outcome is the caller's own word.
	task_state, chain_status, outcome, reported_by: string,
	// new_record: work.start opened a chain for this work.
	new_record: bool,
	requirements_revision: i64,
}

// work_digest binds every argument, so a reused request_id with different
// arguments is an idempotency_conflict. Plaintext is hashed, never stored.
work_digest :: proc(tool: string, a: Work_Arguments) -> string {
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
