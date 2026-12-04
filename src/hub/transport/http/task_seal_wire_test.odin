package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import taskseal "odin_test:lib/taskseal"
import "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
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
	path := "/api/v1/bridge/task-prose/brief"
	cookie := task_prose_maintenance_handler(&h, wire_cookie_request(f,"GET",path,""))
	testing.expect(t, cookie.status == 403 && !strings.contains(cookie.body,"legacy owner objective"))
	req := wire_agent_request(f,"","")
	req.path, req.method, req.headers = path, "GET", f.agent_headers[:1]
	page := task_prose_maintenance_handler(&h, req)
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
	reply := task_prose_maintenance_handler(&h, req)
	testing.expectf(t, reply.status == 200 && strings.contains(reply.body,`"changed":true`), "%s", reply.body)
	current, found, _ := iface.taskchain_get_task(&f.tc_repo, task.task_id)
	testing.expect(t, found && !strings.contains(current.brief_json,"legacy owner objective") && strings.contains(current.brief_json,"vault:v2:"))
}
