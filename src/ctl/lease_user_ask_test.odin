package main

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import jsonx "odin_test:lib/jsonx"

@(test)
test_lease_user_ask_cli_gates_and_flags :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	peek, found := ctl_lease_peek_parse(`{"data":{"status":"current","task":{"task_id":"task_a","brief":{"reviewers":["agt_r","user"]}}}}`)
	testing.expect(t, found && peek.requires_user_approval)
	testing.expect(t, ctl_lease_submit_ask_error(peek, found, "") != "")
	peek, found = ctl_lease_peek_parse(`{"data":{"status":"current","task":{"task_id":"task_a","requires_user_approval":true}}}`)
	testing.expect(t, found && ctl_lease_submit_ask_error(peek, found, "") != "")
	peek, found = ctl_lease_peek_parse(`{"data":{"status":"current","task":{"task_id":"task_a","requires_user_approval":false}}}`)
	testing.expect_value(t, ctl_lease_submit_ask_error(peek, found, ""), "")

	ask, why := ctl_lease_user_ask({"--headline", "Choose a target", "--gist", "Ready to run.", "--option", "stage=Use staging", "--option", `{"id":"prod","label":"Use production","hint":"Runs for everyone"}`, "--recommended", "stage", "--link", "Current plan=artifact://art_plan", "--shot", "art_shot"}, true)
	if !testing.expect_value(t, why, "") do return
	parsed, why2 := contracts.user_ask_parse(ask)
	testing.expect_value(t, why2, "")
	if !testing.expect_value(t, len(parsed.options), 2) do return
	testing.expect_value(t, parsed.options[1].hint, "Runs for everyone")
	testing.expect_value(t, ctl_lease_block_ask_error("user", ask, false), "")
	testing.expect(t, ctl_lease_block_ask_error("human", "", false) != "")
	testing.expect_value(t, ctl_lease_block_ask_error("user", "", true), "")
	testing.expect_value(t, ctl_lease_block_ask_error("coordinator", "", false), "")
	_, bad := ctl_lease_user_ask({"--headline", "Read task_abc", "--gist", "One line"}, true)
	testing.expect(t, strings.contains(bad, "task_abc"))
	_, bad = ctl_lease_user_ask({"--headline", strings.repeat("é", 91, context.temp_allocator), "--gist", "One line"}, true)
	testing.expect(t, strings.contains(bad, "90 characters"))
}

@(test)
test_lease_user_ask_cli_plan_facet_decrypts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	kr := tkr(CTL_TEST_WRITE_KEY)
	md := "# Private plan\n\nUse the staged data."
	token, sealed := ctl_vault_seal(md, kr, context.temp_allocator)
	if !testing.expect(t, sealed) do return
	ask, why := ctl_lease_user_ask({"--headline", "Approve the plan", "--gist", "Use staged data."}, true)
	if !testing.expect_value(t, why, "") do return
	wire, ok := ctl_v2_lease_submit_params({"--summary", "For the audit log"}, cwd_override = "/work", user_ask_json = ask, plan = token)
	testing.expect(t, ok && !strings.contains(wire, md))
	testing.expect_value(t, jsonx.extract_string(wire, "plan", "", true, context.temp_allocator), token)
	testing.expect(t, strings.contains(wire, "Approve the plan"))

	reply := json_object(json_kv_raw("data", json_object(json_kv("kind", "plan"), json_kv_raw("body", json_object(json_kv("content", token))))))
	opened := ctl_decrypt_json_string(reply, kr, true, context.temp_allocator)
	testing.expect_value(t, jsonx.extract_string(opened, "content", "", false, context.temp_allocator), md)
	testing.expect(t, !strings.contains(opened, token))
}
