package http

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import taskv2 "odin_test:hub/service/taskv2"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

@(test)
test_user_ask_submit_wire_rejects_invalid_and_stores_valid_ask :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := wire_setup(t, "ask_wire")
	defer wire_teardown(f)
	engine := taskv2.new_service(&f.tc_repo, &f.ag_repo, &f.br_repo, &f.clock, &f.ids)
	f.ah.task_engine = &engine
	task := domain.Task{task_id = "wire_ask", chain_id = f.chain_id, owner_user_id = f.owner,
		title = "Work", publish_state = .Published, state = .In_Progress, attempt_no = 1,
		brief_json = `{"goal":"Review work","acceptance":["Done"]}`,
		created_at = "2026-10-01T00:00:00Z", updated_at = "2026-10-01T00:00:00Z"}
	_, saved, _ := iface.taskchain_save_task(&f.tc_repo, task)
	if !testing.expect(t, saved) do return
	_, _, _ = iface.taskchain_append_event(&f.tc_repo, {task_id = task.task_id, chain_id = f.chain_id,
		owner_user_id = f.owner, kind = taskv2.EV_MIGRATED,
		payload_json = `{"state":"in_progress","published":true,"attempt_no":1}`})
	_, leased, _ := iface.taskchain_save_lease(&f.tc_repo, {
		lease_id = "wire_ask_lease", task_id = task.task_id, chain_id = f.chain_id, owner_user_id = f.owner,
		attempt_no = 1, holder_instance_id = f.instance_id, kind = domain.LEASE_KIND_WORK, phase = domain.LEASE_PHASE_ACTIVE,
		confirmed_at = "2026-10-01T00:00:00Z", expires_at = "2099-01-01T00:00:00Z"})
	if !testing.expect(t, leased) do return

	null_ask := agent_action_lease_submit_handler(&f.ah, wire_agent_request(f, "lease/submit", wire_seal_task_prose(`{"params":{"summary":"Ready","user_ask":null}}`)))
	testing.expectf(t, null_ask.status == 400 && strings.contains(null_ask.body, "user_ask"), "null ask: %s", null_ask.body)
	bad_plan := agent_action_lease_submit_handler(&f.ah, wire_agent_request(f, "lease/submit", wire_seal_task_prose(`{"params":{"summary":"Ready","plan":{"content":"Unsealed plan"}}}`)))
	testing.expectf(t, bad_plan.status == 400 && strings.contains(bad_plan.body, "sealed Markdown"), "invalid plan: %s", bad_plan.body)

	key: [32]byte
	key[0] = 2
	keyring, key_ok := vault.keyring_from_single_key(string(f.owner), {1, 2, 3, 4, 5, 6, 7, 8}, 1, key[:])
	if !testing.expect(t, key_ok) do return
	plan, sealed := vault.seal(transmute([]byte)string("# Private wire plan"), &keyring, context.temp_allocator)
	if !testing.expect(t, sealed) do return
	body := fmt.tprintf(`{{"params":{{"summary":"Ready","user_ask":{{"v":1,"headline":"Approve the rollout","gist":["The changes are ready."]}},"plan":"%s"}}}}`, plan)
	valid := agent_action_lease_submit_handler(&f.ah, wire_agent_request(f, "lease/submit", wire_seal_task_prose(body)))
	if !testing.expectf(t, valid.status == 200, "valid submit: %s", valid.body) do return
	facet, found := taskv2.get_facet(&engine, task, 1, taskv2.FACET_USER_ASK)
	testing.expect(t, found && strings.contains(facet.body_json, "Approve the rollout"))
	plan_facet, found_plan := taskv2.get_facet(&engine, task, 1, taskv2.FACET_PLAN)
	testing.expect(t, found_plan)
	testing.expect_value(t, jsonx.extract_string(plan_facet.body_json, "content", "", true, context.temp_allocator), plan)
}
