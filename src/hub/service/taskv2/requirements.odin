package taskv2

import "core:encoding/json"
import taskseal "odin_test:lib/taskseal"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import jsonx "odin_test:lib/jsonx"

// Requirements use the existing append-only, owner-scoped event log. A change
// event is also the durable pending-delivery record: delivery is not read
// acknowledgement. Lease-scoped acknowledgement events retire that obligation.
// Legacy tasks have revision 1 without a migration or synthetic history.
EV_REQUIREMENTS_CHANGED :: "requirements_changed"
EV_REQUIREMENTS_ACKNOWLEDGED :: "requirements_acknowledged"

Requirements_State :: struct {
	revision: i64,
	event_id: i64,
	request_id: string,
}

requirements_state :: proc(events: []domain.Task_Event) -> Requirements_State {
	out := Requirements_State{revision = 1}
	for event in events {
		if event.kind != EV_REQUIREMENTS_CHANGED do continue
		revision := i64(jsonx.extract_int(event.payload_json, "revision", 0, true))
		if revision > out.revision {
			out = {revision = revision, event_id = event.event_id,
				   request_id = jsonx.extract_string(event.payload_json, "request_id", "", true, context.temp_allocator)}
		}
	}
	return out
}

requirements_read :: proc(repo: ^iface.Taskchain_Repository, task: domain.Task) -> (Requirements_State, domain.Domain_Error) {
	events, err := iface.taskchain_list_events_by_task(repo, task.task_id, task.owner_user_id)
	if err.code != .None do return {}, err
	return requirements_state(events), {}
}

// Legacy fields remain readable on their original rows and on old history.
// A new audit event must never create another plaintext copy. Retain any
// sealed values and explicitly mark when this snapshot omitted legacy prose.
requirements_snapshot :: proc(brief: string, system_brief := false) -> string {
	out := json_begin()
	obj, parsed := taskseal.object(brief)
	omitted := false
	goal, typed := obj["goal"].(json.String)
	if parsed && typed && (system_brief || taskseal.is_sealed(string(goal))) {
		json_str(&out, "goal", string(goal))
	} else {
		json_raw(&out, "goal", "null")
		omitted = typed && goal != ""
	}
	if values, has := obj["acceptance"].(json.Array); parsed && has {
		items := make([dynamic]string, context.temp_allocator)
		for value in values {
			text, valid := value.(json.String)
			if valid && (system_brief || taskseal.is_sealed(string(text))) {
				append(&items, string(text))
			} else {
				omitted = true
			}
		}
		json_str_array(&out, "acceptance", items[:])
	} else {
		json_raw(&out, "acceptance", "null")
	}
	if omitted do json_bool(&out, "legacy_plaintext_omitted", true)
	return json_end(&out)
}

requirements_system_brief :: proc(task: domain.Task) -> bool {
	kind := jsonx.extract_string(task.generated_by_json, "kind", "", true, context.temp_allocator)
	return task.workflow_run_id != "" || kind == "attention_recommendation" || kind == RECOVERY_BLOCK_KIND
}

requirements_differ :: proc(before, after: string) -> bool {
	before_goal := jsonx.extract_string(before, "goal", "", true, context.temp_allocator)
	after_goal := jsonx.extract_string(after, "goal", "", true, context.temp_allocator)
	if before_goal != after_goal do return true
	a := jsonx.extract_string_array(before, "acceptance", true)
	b := jsonx.extract_string_array(after, "acceptance", true)
	if len(a) != len(b) do return true
	for value, i in a do if value != b[i] do return true
	return false
}

// Called inside the taskchain mutation's UOW, after validation and before the
// brief is saved. A failure rolls back the history, pending notice and brief.
requirements_record :: proc(repo: ^iface.Taskchain_Repository, clock: ^platform.Clock,
	before: domain.Task, after_brief: string, actor: Actor, expected: i64,
	reason, request_id: string) -> domain.Domain_Error {
	if expected < 0 || len(request_id) > 200 || len(reason) > 256 * 1024 {
		return domain.domain_error(.Validation_Failed, "invalid requirements revision, request id or change reason")
	}
	sealed_goal := jsonx.extract_string(before.brief_json, "goal", "", true, context.temp_allocator)
	if domain.is_vault_armored(sealed_goal) && reason != "" && !domain.is_vault_armored(reason) {
		return domain.domain_error(.Validation_Failed, "requirements change reason must be vault encrypted")
	}
	state, err := requirements_read(repo, before)
	if err.code != .None do return err
	if expected > 0 && expected != state.revision {
		return domain.domain_error(.Conflict, "requirements changed; reload the task before editing")
	}
	if !requirements_differ(before.brief_json, after_brief) do return {}
	if before.state == .Done || before.state == .Cancelled {
		return domain.domain_error(.Conflict, "reopen the task before changing requirements", `{"code":"task_terminal"}`)
	}
	payload := json_begin()
	json_int(&payload, "revision", state.revision + 1)
	json_int(&payload, "previous_revision", state.revision)
	json_raw(&payload, "before", requirements_snapshot(before.brief_json, requirements_system_brief(before)))
	json_raw(&payload, "after", requirements_snapshot(after_brief, requirements_system_brief(before)))
	json_str(&payload, "reason", reason)
	json_str(&payload, "request_id", request_id)
	// Requirement changes are authoring (task.update), never available to a
	// sandboxed box (spec §5.3), so the row is host provenance.
	_, ok, append_err := append_event(repo, clock, before, actor, EV_REQUIREMENTS_CHANGED, json_end(&payload), domain.CONTENT_ORIGIN_HOST)
	if !ok do return append_err
	return {}
}
