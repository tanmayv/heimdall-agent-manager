package taskv2

import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import jsonx "odin_test:lib/jsonx"

Gate_Plan_Pin :: struct {
	task_id: domain.Task_ID,
	attempt_no: int,
}

// The caller creates the gate in the same workflow transaction. Pins live
// in its stored brief and never contain plan text or change on re-projection.
workflow_gate_plan_pins :: proc(svc: ^Service, direct_ids: []domain.Task_ID, chain_id: domain.Task_Chain_ID, owner: domain.User_ID) -> (string, domain.Domain_Error) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '[')
	n := 0
	for id in direct_ids {
		source, found, err := iface.taskchain_get_task(svc.repo, id)
		if !found do return "", err
		if source.chain_id != chain_id || source.owner_user_id != owner do return "", domain.domain_error(.Internal_Error, "invalid gate plan source")
		_, has_plan, facet_err := read_attempt_facet(svc, source, source.attempt_no, FACET_PLAN)
		if facet_err.code != .None do return "", facet_err
		if !has_plan do continue
		if n > 0 do strings.write_byte(&b, ',')
		pin := json_begin()
		json_str(&pin, "task_id", string(id))
		json_int(&pin, "attempt_no", i64(source.attempt_no))
		strings.write_string(&b, json_end(&pin))
		n += 1
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b), {}
}

gate_plan_pins :: proc(task: domain.Task) -> []Gate_Plan_Pin {
	if task.kind != .Gate do return nil
	raw, found := jsonx.extract_raw_array(task.brief_json, "plan_pins", true, context.temp_allocator)
	if !found do return nil
	items := jsonx_top_level_array_items(raw)
	out := make([]Gate_Plan_Pin, len(items), context.temp_allocator)
	for item, i in items {
		out[i].task_id = domain.Task_ID(jsonx.extract_string(item, "task_id", "", true, context.temp_allocator))
		no, _ := jsonx.extract_int_found(item, "attempt_no", true)
		out[i].attempt_no = int(no)
	}
	return out
}

gate_plans_current :: proc(svc: ^Service, gate: domain.Task, pins: []Gate_Plan_Pin) -> (bool, domain.Domain_Error) {
	for pin in pins {
		task, found, err := iface.taskchain_get_task(svc.repo, pin.task_id)
		if !found && err.code != .Not_Found do return false, err
		if !found || task.owner_user_id != gate.owner_user_id || task.chain_id != gate.chain_id || task.attempt_no != pin.attempt_no do return false, {}
	}
	return true, {}
}
