package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import taskv2 "odin_test:hub/service/taskv2"
import jsonx "odin_test:lib/jsonx"

memory_test_citation_receipt :: proc(t: ^testing.T, response: Response) -> (contracts.Memory_Citation_Receipt, bool) {
	if !testing.expectf(t, response.status == 200, "HTTP %d: %s", response.status, response.body) do return {}, false
	reply: struct {data: struct {memory_citation_receipt: contracts.Memory_Citation_Receipt}}
	if !testing.expect(t, json.unmarshal_string(response.body, &reply, allocator=context.temp_allocator) == nil) do return {}, false
	return reply.data.memory_citation_receipt, true
}

@(test)
test_memory_waiting_handoff_receipt_excludes_discarded_decision :: proc(t: ^testing.T) {
	_, _, ok := memory_waiting_citation_fixture(t)
	testing.expect(t, ok)
}

memory_waiting_citation_fixture :: proc(t: ^testing.T) -> (params: string, relay: Response, ok: bool) {
	context.allocator = context.temp_allocator
	f := wire_setup(t, "memory_waiting_receipt")
	defer wire_teardown(f)
	engine := taskv2.new_service(&f.tc_repo, &f.ag_repo, &f.br_repo, &f.clock, &f.ids)
	repos := iface.Repositories{taskchains=f.tc_repo, agents=f.ag_repo, bridges=f.br_repo}
	uow_impl: sqlite.SQLite_Unit_Of_Work_Factory
	uow := sqlite.new_unit_of_work_factory(&uow_impl, &f.conn, &repos)
	engine.uow_factory = &uow
	f.ah.task_engine = &engine
	task := claim_wire_seed_task(f, "task_memory_waiting", "agt_wire_tb2")
	_, saved, err := iface.taskchain_save_lease(&f.tc_repo, {
		lease_id="lease_memory_waiting", task_id=task.task_id, chain_id=f.chain_id, owner_user_id=f.owner,
		attempt_no=1, holder_instance_id=f.instance_id, kind=domain.LEASE_KIND_WORK, phase=domain.LEASE_PHASE_WAITING,
	})
	if !testing.expect(t, saved, err.message) do return "", {}, false
	old_body := `{"summary":"existing attempt body"}`
	_, save_err := taskv2.save_facet_verbatim(&engine, task, 1, taskv2.FACET_HANDOFF, old_body, taskv2.FACET_WRITER_AGENT)
	if !testing.expect(t, save_err.code == .None) do return "", {}, false
	body := wire_seal_task_prose(`{"params":{"summary":"  Saved mem_summary  ","handoff":{"decisions":["Use mem_discarded"]}}}`)
	response := agent_action_lease_handoff_handler(&f.ah, wire_agent_request(f, "lease/handoff", body))
	receipt, received := memory_test_citation_receipt(t, response)
	if !received do return "", {}, false
	testing.expect(t, receipt.summary_trimmed && receipt.summary_bytes == len(json_string(verbatim_params(body), "summary")) && !receipt.details_saved)
	testing.expect(t, !strings.contains(response.body, "mem_summary") && !strings.contains(response.body, "mem_discarded"), "tracking receipt contains only metadata")
	previous, found := taskv2.get_facet(&engine, task, 1, taskv2.FACET_HANDOFF)
	testing.expect(t, found && previous.body_json == old_body)
	_, held, _ := iface.taskchain_get_lease_by_holder(&f.tc_repo, f.instance_id)
	testing.expect(t, !held)
	return verbatim_params(body), response, true
}

@(test)
test_memory_switch_receipt_tracks_only_canonical_handoff_fields :: proc(t: ^testing.T) {
	_, _, ok := memory_switch_citation_fixture(t)
	testing.expect(t, ok)
}

memory_switch_citation_fixture :: proc(t: ^testing.T) -> (params: string, relay: Response, ok: bool) {
	context.allocator = context.temp_allocator
	f := wire_setup(t, "memory_switch_receipt")
	defer wire_teardown(f)
	engine := taskv2.new_service(&f.tc_repo, &f.ag_repo, &f.br_repo, &f.clock, &f.ids)
	repos := iface.Repositories{taskchains=f.tc_repo, agents=f.ag_repo, bridges=f.br_repo}
	uow_impl: sqlite.SQLite_Unit_Of_Work_Factory
	uow := sqlite.new_unit_of_work_factory(&uow_impl, &f.conn, &repos)
	engine.uow_factory = &uow
	f.ah.task_engine = &engine
	chain, found, _ := iface.taskchain_get_chain(&f.tc_repo, f.chain_id)
	if !testing.expect(t, found) do return "", {}, false
	chain.publish_state = .Published
	chain.coordinator_agent_instance_id = f.instance_id
	_, saved_chain, _ := iface.taskchain_save_chain(&f.tc_repo, chain)
	testing.expect(t, saved_chain)
	bridge, found_bridge, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_pin)
	if !testing.expect(t, found_bridge) do return "", {}, false
	bridge.status = .Online
	_, _, _ = iface.bridge_save_bridge(&f.br_repo, bridge)
	left := claim_wire_seed_task(f, "task_memory_left", "agt_wire_tb2")
	right := claim_wire_seed_task(f, "task_memory_right", "agt_wire_tb2")
	_, saved, _ := iface.taskchain_save_lease(&f.tc_repo, {
		lease_id="lease_memory_left", task_id=left.task_id, chain_id=f.chain_id, owner_user_id=f.owner,
		attempt_no=1, holder_instance_id=f.instance_id, kind=domain.LEASE_KIND_WORK, phase=domain.LEASE_PHASE_ACTIVE,
	})
	if !testing.expect(t, saved) do return "", {}, false
	submitted_next := strings.repeat("x", taskv2.HANDOFF_NEXT_STEPS_MAX, context.temp_allocator)
	body := wire_seal_task_prose(fmt.tprintf(`{{"params":{{"task_id":"%s","summary":"Pick mem_visible","handoff":{{"summary":"Ignore mem_overwritten","decisions":["Keep mem_decision"],"next_steps":"%s mem_next"}}}}}}`, right.task_id, submitted_next))
	response := agent_action_lease_switch_handler(&f.ah, wire_agent_request(f, "lease/switch", body))
	receipt, received := memory_test_citation_receipt(t, response)
	if !received do return "", {}, false
	params = verbatim_params(body)
	top_summary := json_string(params, "summary")
	request_handoff := verbatim_field(params, "handoff")
	nested_summary := json_string(request_handoff, "summary")
	next := json_string(request_handoff, "next_steps")
	testing.expect(t, receipt.details_saved && !receipt.summary_trimmed &&
		receipt.summary_bytes == len(top_summary) && receipt.next_steps_bytes == len(next) && len(next) > taskv2.HANDOFF_NEXT_STEPS_MAX)
	facet, found_facet := taskv2.get_facet(&engine, left, 1, taskv2.FACET_HANDOFF)
	testing.expect(t, found_facet && json_string(facet.body_json, "summary") == top_summary && !strings.contains(facet.body_json, nested_summary))
	testing.expect(t, json_string(facet.body_json, "next_steps") == next && !strings.contains(facet.body_json, "mem_next"))
	testing.expect_value(t, verbatim_field(facet.body_json, "decisions"), verbatim_field(request_handoff, "decisions"))

	return verbatim_params(body), response, true
}
