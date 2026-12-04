package http

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import taskv2 "odin_test:hub/service/taskv2"
import jsonx "odin_test:lib/jsonx"

@(test)
test_lease_withdraw_wire_returns_active_replacement_pack :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := wire_setup(t, "lease_withdraw")
	defer wire_teardown(f)
	engine := taskv2.new_service(&f.tc_repo, &f.ag_repo, &f.br_repo, &f.clock, &f.ids)
	repos := iface.Repositories{taskchains = f.tc_repo, agents = f.ag_repo, bridges = f.br_repo}
	uow_impl: sqlite.SQLite_Unit_Of_Work_Factory
	uow := sqlite.new_unit_of_work_factory(&uow_impl, &f.conn, &repos)
	engine.uow_factory = &uow
	f.ah.task_engine = &engine
	chain, found, _ := iface.taskchain_get_chain(&f.tc_repo, f.chain_id)
	if !testing.expect(t, found) do return
	chain.publish_state = .Published
	chain.coordinator_agent_instance_id = f.instance_id
	_, saved_chain, ce := iface.taskchain_save_chain(&f.tc_repo, chain)
	if !testing.expect(t, saved_chain, ce.message) do return
	bridge, found_bridge, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_pin)
	if !testing.expect(t, found_bridge) do return
	bridge.status = .Online
	_, saved_bridge, be := iface.bridge_save_bridge(&f.br_repo, bridge)
	if !testing.expect(t, saved_bridge, be.message) do return

	task := domain.Task{
		task_id = "task_wire_withdraw", chain_id = f.chain_id, owner_user_id = f.owner,
		title = "Wire plan", publish_state = .Published, state = .In_Progress, kind = .Task, attempt_no = 1,
		requires_user_approval = true, brief_json = `{"assignee":"agt_wire_tb2","goal":"Plan","acceptance":["Review"],"reviewers":["user"]}`,
		created_at = "2026-10-01T00:00:00Z", updated_at = "2026-10-01T00:00:00Z",
	}
	_, saved, te := iface.taskchain_save_task(&f.tc_repo, task)
	if !testing.expect(t, saved, te.message) do return
	_, migrated, event_err := iface.taskchain_append_event(&f.tc_repo, {
		task_id = task.task_id, chain_id = f.chain_id, owner_user_id = f.owner, kind = taskv2.EV_MIGRATED,
		payload_json = `{"state":"in_progress","published":true,"attempt_no":1}`,
	})
	if !testing.expect(t, migrated, event_err.message) do return
	_, claimed, le := iface.taskchain_save_lease(&f.tc_repo, {
		lease_id = "lease_wire_withdraw", task_id = task.task_id, chain_id = f.chain_id, owner_user_id = f.owner,
		attempt_no = 1, holder_instance_id = f.instance_id, kind = domain.LEASE_KIND_WORK,
		phase = domain.LEASE_PHASE_ACTIVE, confirmed_at = "2026-10-01T00:00:00Z",
	})
	if !testing.expect(t, claimed, le.message) do return
	submit := agent_action_lease_submit_handler(&f.ah, wire_agent_request(f, "lease/submit", wire_seal_task_prose(`{"params":{"summary":"Ready for approval"}}`)))
	if !testing.expect(t, submit.status == 200, submit.body) do return

	path := "/api/v1/agent-actions/lease/withdraw"
	req := wire_agent_request(f, "lease/withdraw", `{"params":{"task_id":"task_wire_withdraw","reason":"Revise the plan"}}`)
	req.path = path
	user_req := req
	user_req.headers = f.user_headers
	denied := agent_action_lease_withdraw_handler(&f.ah, user_req)
	testing.expect(t, denied.status == 401 || denied.status == 403, denied.body)

	missing_reason := req
	missing_reason.body = `{"params":{"task_id":"task_wire_withdraw"}}`
	invalid := agent_action_lease_withdraw_handler(&f.ah, missing_reason)
	testing.expect_value(t, invalid.status, 400)

	resp := agent_action_lease_withdraw_handler(&f.ah, req)
	if !testing.expectf(t, resp.status == 200, "withdraw: %d %s", resp.status, resp.body) do return
	data, has_data := jsonx.extract_raw_object(resp.body, "data", true, context.temp_allocator)
	lease, has_lease := jsonx.extract_raw_object(data, "lease", true, context.temp_allocator)
	pack, has_pack := jsonx.extract_raw_object(data, "pack", true, context.temp_allocator)
	testing.expect(t, has_data && has_lease && has_pack)
	testing.expect_value(t, jsonx.extract_string(lease, "phase", "", true), domain.LEASE_PHASE_ACTIVE)
	testing.expect_value(t, jsonx.extract_int(lease, "attempt_no", 0, true), 2)
	testing.expect_value(t, jsonx.extract_string(pack, "task_id", "", true), string(task.task_id))
}
