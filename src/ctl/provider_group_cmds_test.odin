package main

import "core:encoding/json"
import "core:strings"
import "core:testing"
import httpc "odin_test:lib/httpc"

// REQ-PG-6: ham-ctl provider-group verbs map to /api/v1/provider-groups, and the
// --provider-group / --strategy flags reach reconfigure, fleets, chains and
// action rules without changing the plain provider/model wire shape.

@(private = "file")
pgc_path :: proc(req: Ctl_Request) -> string {
	return strings.join(req.path, "/", context.temp_allocator)
}

@(test)
test_ctl_provider_group_crud_requests :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	req, ok, message := ctl_provider_group_request("list", "", nil)
	testing.expect(t, ok, message)
	testing.expect_value(t, req.method, httpc.Method.GET)
	testing.expect(t, strings.has_suffix(pgc_path(req), "provider-groups"), pgc_path(req))

	req, ok, message = ctl_provider_group_request("show", "pg_1", nil)
	testing.expect(t, ok && strings.has_suffix(pgc_path(req), "provider-groups/pg_1"), message)

	req, ok, message = ctl_provider_group_request("create", "", []string{"--name", "Main", "--strategy", "ordered", "--entry", "provider=claude,profile=work,model=opus,transport=acp", "--entry", "codex"})
	if !testing.expect(t, ok, message) do return
	testing.expect_value(t, req.method, httpc.Method.POST)
	ctl_actions_test_json(t, req, `{"name":"Main","description":"","strategy":"ordered","entries":[{"position":0,"provider":"claude","provider_profile":"work","model":"opus","transport":"acp"},{"position":1,"provider":"codex","provider_profile":"","model":"","transport":""}]}`)

	req, ok, message = ctl_provider_group_request("update", "pg_1", []string{"--name", "Main", "--entry", "pi", "--expected-revision", "3"})
	if !testing.expect(t, ok, message) do return
	testing.expect_value(t, req.method, httpc.Method.PUT)
	ctl_actions_test_json(t, req, `{"name":"Main","description":"","entries":[{"position":0,"provider":"pi","provider_profile":"","model":"","transport":""}],"expected_revision":3}`)

	req, ok, message = ctl_provider_group_request("delete", "pg_1", []string{"--expected-revision", "2"})
	testing.expect(t, ok, message)
	testing.expect_value(t, req.method, httpc.Method.DELETE)
	testing.expect(t, len(req.query) == 1 && req.query[0].name == "expected_revision" && req.query[0].value == "2")

	req, ok, message = ctl_provider_group_request("preview", "pg_1", []string{"--bridge", "brg_1", "--strategy", "lru"})
	if !testing.expect(t, ok, message) do return
	testing.expect(t, strings.has_suffix(pgc_path(req), "provider-groups/pg_1/resolve-preview"), pgc_path(req))
	ctl_actions_test_json(t, req, `{"bridge_id":"brg_1","strategy":"lru"}`)

	req, ok, message = ctl_provider_group_request("clear-cooldowns", "", []string{"--bridge", "brg_1", "--provider", "claude", "--profile", "work"})
	if !testing.expect(t, ok, message) do return
	testing.expect(t, strings.has_suffix(pgc_path(req), "provider-groups/cooldowns/clear"), pgc_path(req))
	ctl_actions_test_json(t, req, `{"bridge_id":"brg_1","provider":"claude","provider_profile":"work"}`)

	// Refusals are local usage errors: no request is built.
	refused := [][]string{
		{"create"},                                            // no name
		{"create", "--name", "x"},                             // no entries
		{"create", "--name", "x", "--entry", "model=opus"},    // no provider
		{"create", "--name", "x", "--entry", "provider=a,colour=red"},
		{"create", "--name", "x", "--entry", "provider=a,transport=ssh"},
		{"create", "--name", "x", "--entry", "a", "--strategy", "random"},
		{"update", "--name", "x", "--entry", "a"},             // no revision
		{"preview"},                                           // no bridge
		{"clear-cooldowns"},
		{"wat"},
	}
	for args in refused {
		id := "pg_1" if args[0] == "update" || args[0] == "preview" else ""
		_, valid, _ := ctl_provider_group_request(args[0], id, args[1:])
		testing.expectf(t, !valid, "refused: %v", args)
	}
	_, valid, _ := ctl_provider_group_request("show", "", nil)
	testing.expect(t, !valid, "show needs an id")
}

@(test)
test_ctl_provider_group_flags_reach_placement_commands :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// Tokenizer: the new value flags keep their values out of the positionals.
	tokens := command_tokens([]string{"ham-ctl", "provider-group", "create", "--name", "n", "--entry", "codex", "--strategy", "lru", "--provider-group", "pg_1"})
	testing.expect_value(t, len(tokens), 2)

	// Reconfigure onto a group: provider/model come from the selected entry.
	current := Ctl_Instance_Config{bridge_id = "brg_a", project_id = "proj_a", provider = "claude", provider_profile = "claude_work", model = "opus", configuration_revision = 4}
	params, ok, message := ctl_reconfigure_params("inst_a", current, []string{"--provider-group", "pg_1", "--strategy", "ordered"}, "key_g")
	if !testing.expect(t, ok, message) do return
	testing.expect_value(t, params, `{"instance_id":"inst_a","reconfiguration":{"bridge_id":"brg_a","project_id":"proj_a","provider":"","model":"","provider_group_id":"pg_1","provider_group_strategy":"ordered","expected_revision":4,"idempotency_key":"key_g"}}`)
	// "" moves the instance off its group, keeping the concrete runtime.
	params, ok, message = ctl_reconfigure_params("inst_a", current, []string{"--provider-group", ""}, "key_h")
	testing.expect(t, ok, message)
	testing.expect(t, strings.contains(params, `"provider":"claude","provider_profile":"claude_work","model":"opus","provider_group_id":""`), params)
	// Plain reconfigure keeps the old wire shape (no group key).
	params, ok, _ = ctl_reconfigure_params("inst_a", current, []string{"--model", "sonnet"}, "key_i")
	testing.expect(t, ok && !strings.contains(params, "provider_group"), params)
	for args in ([][]string{{"--strategy", "lru"}, {"--provider-group", "", "--strategy", "lru"}, {"--provider-group", "pg_1", "--strategy", "random"}}) {
		_, valid, _ := ctl_reconfigure_params("inst_a", current, args, "key_j")
		testing.expectf(t, !valid, "refused: %v", args)
	}

	// Chain fleet rows: the group is sent only when named; "" clears it.
	body, body_ok := ctl_v2_fleet_set_body([]string{"--capacity", "2", "--provider-group", "pg_1", "--strategy", "mru"})
	testing.expect(t, body_ok)
	text := ctl_json_text(body)
	testing.expect(t, strings.contains(text, `"provider_group_id":"pg_1","provider_group_strategy":"mru"`), text)
	body, body_ok = ctl_v2_fleet_set_body([]string{"--provider-group", ""})
	testing.expect(t, body_ok && strings.contains(ctl_json_text(body), `"provider_group_id":""`))
	body, body_ok = ctl_v2_fleet_set_body([]string{"--capacity", "2"})
	testing.expect(t, body_ok && !strings.contains(ctl_json_text(body), "provider_group"))
	_, body_ok = ctl_v2_fleet_set_body([]string{"--capacity", "2", "--strategy", "lru"})
	testing.expect(t, !body_ok, "a strategy without a group is a usage error")

	// Action rules: a group rule mixes with plain rules in placement order.
	req, rule_ok := ctl_automation_request({"create"}, {"--prompt", "P", "--agent-id", "agt_1", "--provider-group", "brg_1:pg_1", "--strategy", "lru", "--rule", "*:claude"})
	if !testing.expect(t, rule_ok) do return
	ctl_actions_test_json(t, req, `{"prompt_text":"P","target":{"kind":"agent","agent_id":"agt_1","rules":[{"bridge_id":"brg_1","provider_group_id":"pg_1","provider_group_strategy":"lru"},{"bridge_id":"*","provider":"claude","model":"*"}]}}`)
	for args in ([][]string{{"--prompt", "P", "--agent-id", "agt_1", "--strategy", "lru"}, {"--prompt", "P", "--agent-id", "agt_1", "--rule", "*:claude", "--strategy", "lru"}, {"--prompt", "P", "--agent-id", "agt_1", "--provider-group", "pg_1", "--strategy", "random"}}) {
		_, valid := ctl_automation_request({"create"}, args)
		testing.expectf(t, !valid, "refused: %v", args)
	}
	_ = json.Value{}
}
