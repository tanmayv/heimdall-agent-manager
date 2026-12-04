package http

import "core:fmt"
import "core:encoding/json"
import "odin_test:contracts"
import taskseal "odin_test:lib/taskseal"
import vault "odin_test:lib/vault"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import taskv2 "odin_test:hub/service/taskv2"

@(test)
test_proposal_publication_returns_task_key_mapping :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := wire_setup(t, "proposal_keys")
	defer wire_teardown(f)
	engine := taskv2.new_service(&f.tc_repo, &f.ag_repo, &f.br_repo, &f.clock, &f.ids)
	repos := iface.Repositories{taskchains = f.tc_repo, agents = f.ag_repo, bridges = f.br_repo}
	uow_impl: sqlite.SQLite_Unit_Of_Work_Factory
	uow := sqlite.new_unit_of_work_factory(&uow_impl, &f.conn, &repos)
	engine.uow_factory = &uow
	f.tc_svc.engine, f.th.task_engine, f.ah.task_engine = &engine, &engine, &engine
	_, saved, _ := iface.agent_save(&f.ag_repo, domain.Agent{agent_id = "agt_wire_tb2", owner_user_id = f.owner, name = "Wire Worker", slug = "wire-worker", template_id = domain.TEMPLATE_EMPTY_ID, state = .Active})
	if !testing.expect(t, saved) do return

	propose := fmt.tprintf("/api/v1/task-chains/%s/propose", f.chain_id)
	decide := fmt.tprintf("/api/v1/task-chains/%s/proposal/decide", f.chain_id)
	plan :: `{"kind":"task","tasks":[{"id":"review","title":"Review plan","goal":null,"assignee":"agt_wire_tb2"}]}`
	bad := propose_task_chain_handler(&f.th, wire_cookie_request(f, "POST", propose,
		`{"tasks":[{"id":"bad","title":"private implicit goal","goal":null,"assignee":"agt_wire_tb2"}]}`))
	testing.expect(t, bad.status == 400 && strings.contains(bad.body, "task_prose_unsealed"))

	pending := propose_task_chain_handler(&f.th, wire_cookie_request(f, "POST", propose, wire_seal_task_prose(plan)))
	if !testing.expectf(t, pending.status == 200, "%s", pending.body) do return
	approved := decide_task_chain_proposal_handler(&f.th, wire_cookie_request(f, "POST", decide, `{"decision":"approve"}`))
	if !testing.expectf(t, approved.status == 200, "%s", approved.body) do return
	mapped := json_string(json_object_raw(json_object_raw(approved.body, "data"), "task_ids_by_key"), "review")
	row, found, _ := iface.taskchain_get_task(&f.tc_repo, domain.Task_ID(mapped))
	testing.expect(t, strings.has_prefix(mapped, "task_") && found && row.task_key == "review", approved.body)
	testing.expect(t, strings.contains(row.brief_json,"vault:v2:") && !strings.contains(row.brief_json,"Review plan"), row.brief_json)
	testing.expect(t, !strings.contains(row.brief_json, "Review plan") && strings.contains(row.brief_json, "vault:v2:"), "derived goal and acceptance are stored only as armor")

	duplicate := propose_task_chain_handler(&f.th, wire_cookie_request(f, "POST", propose, wire_seal_task_prose(plan)))
	testing.expect(t, duplicate.status == 409 && strings.contains(duplicate.body, "duplicate_task_key"), duplicate.body)

	req := wire_agent_request(f, "propose", wire_seal_task_prose(`{"params":{"kind":"task","auto_approve":true,"tasks":[{"id":"ship","title":"Ship plan","assignee":"agt_wire_tb2"}]}}`))
	req.path = "/api/v1/agent-actions/chain/propose"
	auto := agent_action_chain_propose_handler(&f.ah, req)
	if !testing.expectf(t, auto.status == 200, "%s", auto.body) do return
	auto_mapped := json_string(json_object_raw(json_object_raw(auto.body, "data"), "task_ids_by_key"), "ship")
	testing.expect(t, strings.has_prefix(auto_mapped, "task_") && auto_mapped != mapped, auto.body)
	// A legacy pending proposal with an explicitly null shorthand goal is
	// initially blocked. The maintenance projector seals its effective goal
	// and publication then derives its default acceptance from that envelope.
	current, has_chain, _ := iface.taskchain_get_chain(&f.tc_repo, f.chain_id)
	if !testing.expect(t, has_chain) do return
	current.defaults_json = `{"proposal":{"status":"pending","kind":"task","tasks":[{"id":"legacy","title":"Legacy implicit goal","goal":null,"assignee":"agt_wire_tb2"}]}}`
	_, saved_legacy, _ := iface.taskchain_save_chain(&f.tc_repo, current)
	if !testing.expect(t, saved_legacy) do return
	legacy_bad := decide_task_chain_proposal_handler(&f.th, wire_cookie_request(f,"POST",decide,`{"decision":"approve"}`))
	testing.expect(t, legacy_bad.status == 400 && strings.contains(legacy_bad.body,"task_prose_unsealed"))
	rows, _, re_err := sqlite.task_prose_page(&f.conn, string(f.owner), .Proposal, 0)
	if !testing.expect(t, re_err.code == .None && len(rows) == 1) do return
	entry := rows[0]
	projected, _ := taskseal.object(entry.fields)
	kr := wire_task_prose_key()
	defer vault.keyring_wipe(&kr)
	n, sealed := taskseal.transform(&projected, .Proposal, &kr)
	if !testing.expect(t, n == 1 && sealed) do return
	data, _ := json.marshal(projected, allocator=context.temp_allocator)
	changed, apply_err := sqlite.task_prose_apply(&f.conn, string(f.owner), .Proposal, contracts.Task_Prose_Patch{entry.row,entry.version,string(data)})
	if !testing.expect(t, changed && apply_err.code == .None, apply_err.message) do return
	legacy_ok := decide_task_chain_proposal_handler(&f.th, wire_cookie_request(f,"POST",decide,`{"decision":"approve"}`))
	if !testing.expectf(t, legacy_ok.status == 200, "%s", legacy_ok.body) do return
	legacy_id := json_string(json_object_raw(json_object_raw(legacy_ok.body,"data"),"task_ids_by_key"),"legacy")
	legacy_task, found_legacy, _ := iface.taskchain_get_task(&f.tc_repo, domain.Task_ID(legacy_id))
	testing.expect(t, found_legacy && strings.contains(legacy_task.brief_json,"vault:v2:") && !strings.contains(legacy_task.brief_json,"Legacy implicit goal"))

}
