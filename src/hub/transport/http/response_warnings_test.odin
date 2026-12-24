package http

import "core:strings"
import "core:fmt"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import taskv2 "odin_test:hub/service/taskv2"
import jsonx "odin_test:lib/jsonx"

// M2: an old ham-ctl may still send verify / skip_verify / skip_verify_reason /
// auto on submit. The submit succeeds, nothing is gated or executed, and the
// removed params are silently ignored (the one-release warning is gone).
@(test)
test_legacy_submit_verify_params_are_ignored :: proc(t: ^testing.T) {
	f := wire_setup(t, "legacy_submit_params")
	defer wire_teardown(f)
	engine := taskv2.new_service(&f.tc_repo, &f.ag_repo, &f.br_repo, &f.clock, &f.ids)
	f.ah.task_engine = &engine
	task := domain.Task{task_id = "wire_legacy", chain_id = f.chain_id, owner_user_id = f.owner, title = "work", publish_state = .Published, state = .In_Progress, attempt_no = 1, brief_json = `{"goal":"g","acceptance":["a"]}`, created_at = "2026-10-01T00:00:00Z", updated_at = "2026-10-01T00:00:00Z"}
	_, _, _ = iface.taskchain_save_task(&f.tc_repo, task)
	_, _, _ = iface.taskchain_save_lease(&f.tc_repo, domain.Task_Lease{lease_id = "wire_legacy_lease", task_id = task.task_id, chain_id = f.chain_id, owner_user_id = f.owner, attempt_no = 1, holder_instance_id = f.instance_id, kind = domain.LEASE_KIND_WORK, confirmed_at = "2026-10-01T00:00:00Z", expires_at = "2099-01-01T00:00:00Z"})
	plaintext := agent_action_lease_submit_handler(&f.ah, wire_agent_request(f, "lease/submit", `{"params":{"summary":"private summary","handoff":{"decisions":["private decision"]}}}`))
	testing.expect(t, plaintext.status == 400 && strings.contains(plaintext.body, "task_prose_unsealed"))
	_, persisted_plaintext := taskv2.get_facet(&engine, task, 1, taskv2.FACET_HANDOFF)
	testing.expect(t, !persisted_plaintext, "rejected request did not persist a handoff")

	resp := agent_action_lease_submit_handler(&f.ah, wire_agent_request(f, "lease/submit", wire_seal_task_prose(`{"params":{"summary":"done; ran the unit tests","handoff":{"decisions":["private decision"],"dead_ends":["private dead end"]},"verify":"none","skip_verify":true,"skip_verify_reason":"  ","auto":true}}`)))
	if !testing.expectf(t, resp.status == 200, "legacy submit accepted: %s", resp.body) do return
	data, _ := jsonx.extract_raw_object(resp.body, "data", true, context.temp_allocator)
	_, has_warnings := jsonx.extract_raw_array(data, "warnings", true, context.temp_allocator)
	testing.expectf(t, !has_warnings, "no warnings member: %s", resp.body)
	handoff, ok := taskv2.get_facet(&engine, task, 1, taskv2.FACET_HANDOFF)
	testing.expect(t, ok && task_handoff_sealed(fmt.tprintf(`{{"handoff":%s}}`, handoff.body_json)) &&
		!strings.contains(handoff.body_json, "ran the unit tests") && !strings.contains(handoff.body_json, "private") &&
		!strings.contains(handoff.body_json, "skip_verify"), "encrypted summary, decisions and dead ends stored; no skip reason recorded")
	_, has_verify := taskv2.get_facet(&engine, task, 1, taskv2.FACET_VERIFY)
	testing.expect(t, !has_verify, "no verify facet")
}

@(test)
test_with_response_warnings :: proc(t: ^testing.T) {
	testing.expect_value(t, with_response_warnings(`{}`, `"a"`), `{"warnings":["a"]}`)
	testing.expect_value(t, with_response_warnings(`{"x":1}`, "", `{"code":"c"}`), `{"x":1,"warnings":[{"code":"c"}]}`)
	testing.expect_value(t, with_response_warnings(`{"x":1}`, ""), `{"x":1}`)
	testing.expect_value(t, with_response_warnings(`{"x":1}`), `{"x":1}`)
}
