package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import taskseal "odin_test:lib/taskseal"
import "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import taskv2 "odin_test:hub/service/taskv2"
import vault "odin_test:lib/vault"

// The wire fixture uses real vault envelopes. Legacy rows seeded directly in
// SQLite remain plaintext to exercise backward-compatible readers.
wire_task_prose_key :: proc() -> vault.Vault_Keyring {
	key: [32]byte
	key[0] = 17
	kr, _ := vault.keyring_from_single_key("wire-fixture", {1,2,3,4,5,6,7,8}, 1, key[:])
	return kr
}

wire_seal_task_prose :: proc(raw: string) -> string {
	kr := wire_task_prose_key()
	defer vault.keyring_wipe(&kr)
	doc, ok := taskseal.object(raw)
	assert(ok)
	params, envelope := doc["params"].(json.Object)
	item := params if envelope else doc
	if value, present := item["tasks"]; present {
		assert(taskseal.proposal(value, &kr))
	} else {
		if title, present := item["title"].(json.String); present {
			token, ok := vault.seal_string(string(title), &kr, context.temp_allocator)
			assert(ok)
			item["title"] = json.String(token)
		}
		assert(taskseal.lease(&item, &kr))
	}
	if envelope do doc["params"] = item
	body, err := json.marshal(doc, allocator=context.temp_allocator)
	assert(err == nil)
	return string(body)
}

@(test)
test_task_wire_prose_guard_accepts_only_vault_envelopes :: proc(t: ^testing.T) {
	unsealed := `{"summary":"legacy","handoff":{"decisions":["decision"],"dead_ends":["dead end"]}}`
	testing.expect(t, !task_handoff_sealed(unsealed))
	testing.expect(t, task_handoff_sealed(wire_seal_task_prose(unsealed)))
	testing.expect(t, !task_handoff_sealed(`{"summary":"vault:v2:prefix-only"}`))
	_, rejected := task_brief_from_body(`{"brief":{"goal":"legacy","acceptance":["legacy item"]}}`)
	testing.expect(t, rejected.code == .Validation_Failed && strings.contains(rejected.details_json, "task_prose_unsealed"))
}

@(test)
test_task_prose_maintenance_requires_bridge_and_seals_owner_row :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := wire_setup(t, "task_prose")
	defer wire_teardown(f)
	task := domain.Task{
		task_id="task_wire_prose", chain_id=f.chain_id, owner_user_id=f.owner, title="legacy title",
		brief_json=`{"goal":"legacy owner objective","acceptance":["legacy criterion"]}`,
	}
	_, saved, _ := iface.taskchain_save_task(&f.tc_repo, task)
	if !testing.expect(t, saved) do return

	h := Task_Prose_Handlers{auth=&f.auth_svc,db=&f.conn}
	router := new_router()
	defer router_free(&router)
	register_task_prose_routes(&router, &h)
	path := "/api/v1/bridge/task-prose/brief"
	cookie := router_dispatch(&router, wire_cookie_request(f,"GET",path,""))
	testing.expect(t, cookie.status == 403 && !strings.contains(cookie.body,"legacy owner objective"))
	req := wire_agent_request(f,"","")
	req.path, req.method, req.headers = path, "GET", f.agent_headers[:1]
	page := router_dispatch(&router, req)
	if !testing.expectf(t, page.status == 200, "%d %s", page.status, page.body) do return
	testing.expect(t, page.sensitive && header_value(page.headers,"Cache-Control") == "no-store")
	out: struct {data: struct {owner: string, rows: []contracts.Task_Prose_Row}}
	parsed := json.unmarshal_string(page.body, &out, .JSON, context.temp_allocator)
	if !testing.expect(t, parsed == nil && out.data.owner == string(f.owner) && len(out.data.rows) == 1) do return
	row := out.data.rows[0]
	prose, read := taskseal.object(row.fields)
	if !testing.expect(t, read) do return

	kr := wire_task_prose_key()
	defer vault.keyring_wipe(&kr)
	_, sealed := taskseal.transform(&prose, .Brief, &kr)
	if !testing.expect(t, sealed) do return
	fields, _ := json.marshal(prose, allocator=context.temp_allocator)
	patch, _ := json.marshal(contracts.Task_Prose_Patch{row.row,row.version,string(fields)}, allocator=context.temp_allocator)
	req.method, req.body = "POST", string(patch)
	reply := router_dispatch(&router, req)
	testing.expectf(t, reply.status == 200 && strings.contains(reply.body,`"changed":true`), "%s", reply.body)
	current, found, _ := iface.taskchain_get_task(&f.tc_repo, task.task_id)
	testing.expect(t, found && !strings.contains(current.brief_json,"legacy owner objective") && strings.contains(current.brief_json,"vault:v2:"))
}

@(test)
test_task_prose_reseal_refreshes_mechanical_summary_atomically :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := wire_setup(t, "prose-summary")
	defer wire_teardown(f)
	engine := taskv2.new_service(&f.tc_repo, &f.ag_repo, &f.br_repo, &f.clock, &f.ids)
	repos := iface.Repositories{taskchains=f.tc_repo, agents=f.ag_repo, bridges=f.br_repo}
	uow_impl: sqlite.SQLite_Unit_Of_Work_Factory
	uow := sqlite.new_unit_of_work_factory(&uow_impl, &f.conn, &repos)
	engine.uow_factory = &uow
	h := Task_Prose_Handlers{auth=&f.auth_svc, db=&f.conn, engine=&engine}
	task_id: domain.Task_ID = "task_old_summary"
	_, saved, _ := iface.taskchain_save_task(&f.tc_repo, {
		task_id=task_id, chain_id=f.chain_id, owner_user_id=f.owner, title="Legacy ticket", state=.Done, attempt_no=1,
	})
	if !testing.expect(t, saved) do return
	facet_ok, _ := iface.taskchain_save_facet(&f.tc_repo, {
		task_id=task_id, chain_id=f.chain_id, owner_user_id=f.owner, attempt_no=1, kind="handoff", writer="agent",
		body_json=`{"summary":"private first line\nprivate continuation","dead_ends":["private pitfall\nprivate second pitfall"]}`,
	})
	if !testing.expect(t, facet_ok) do return
	legacy_body := "Curated note left by the owner\n## Completed\n- [x] task_old_summary (Legacy ticket): private first line\n## Dead Ends\n- [task_old_summary#1] private pitfall"
	_, summary_saved, _ := iface.taskchain_save_chain_summary(&f.tc_repo, {
		chain_id=f.chain_id, owner_user_id=f.owner, body=legacy_body, version=4,
	})
	if !testing.expect(t, summary_saved) do return

	rows, _, read_err := sqlite.task_prose_page(&f.conn, string(f.owner), .Handoff, 0)
	if !testing.expect(t, read_err.code == .None && len(rows) == 1) do return
	row := rows[0]
	prose, _ := taskseal.object(row.fields)
	kr := wire_task_prose_key()
	defer vault.keyring_wipe(&kr)
	n, sealed := taskseal.transform(&prose, .Handoff, &kr)
	if !testing.expect(t, n == 2 && sealed) do return
	fields, _ := json.marshal(prose, allocator=context.temp_allocator)
	patch := contracts.Task_Prose_Patch{row.row,row.version,string(fields)}
	changed, write_err := task_prose_apply_and_refresh(&h, string(f.owner), .Handoff, patch)
	if !testing.expect(t, changed && write_err.code == .None, write_err.message) do return
	summary, found, _ := iface.taskchain_get_chain_summary(&f.tc_repo, f.chain_id, f.owner)
	testing.expect(t, found && summary.curated_stored && summary.curated_body == "Curated note left by the owner")
	testing.expect(t, !strings.contains(summary.body,"private") && strings.contains(summary.body,taskseal.SUMMARY_FIRST_LINE))
	opened := taskseal.open_chain_summary(summary.body, &kr, "[Encrypted]", context.temp_allocator)
	testing.expect(t, strings.contains(opened, "private first line") && strings.contains(opened, "private pitfall") &&
		!strings.contains(opened, "private continuation") && !strings.contains(opened, "private second pitfall"))
	again, retry_err := task_prose_apply_and_refresh(&h, string(f.owner), .Handoff, patch)
	testing.expect(t, !again && retry_err.code == .None)
	after, after_found, _ := iface.taskchain_get_chain_summary(&f.tc_repo, f.chain_id, f.owner)
	testing.expect(t, after_found && after.version == summary.version && after.body == summary.body)
}
