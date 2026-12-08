package main

import "base:runtime"
import json "core:encoding/json"
import "core:strings"
import "core:testing"
import vault "odin_test:lib/vault"

// Phase 4 of the agent-only shell redesign: run/status/log/list/kill on an agent run
// go to the local Bridge's agent.run.* RPCs; session ids keep the Hub session path.

SHELL_TEST_RUN_ID :: "run_0123456789abcdef_0a1b2c3d4e5f"

// shell_test_request decodes one recorded JSONL request line into method + params.
Shell_Test_Request :: struct {
	method: string,
	params: json.Object,
}

shell_test_request :: proc(t: ^testing.T, fb: ^Fake_Bridge, i: int) -> (Shell_Test_Request, bool) {
	line := strings.trim_space(fake_bridge_request(fb, i))
	parsed, err := json.parse_string(line, parse_integers = true, allocator = context.temp_allocator)
	if !testing.expectf(t, err == nil, "request %d is JSON: %s", i, line) do return {}, false
	obj := parsed.(json.Object) or_else nil
	method := obj["method"].(json.String) or_else ""
	params := obj["params"].(json.Object) or_else nil
	return Shell_Test_Request{method = string(method), params = params}, true
}

shell_test_fake :: proc(t: ^testing.T, responses: []string) -> ^Fake_Bridge {
	context.allocator = runtime.heap_allocator()
	return fake_bridge_start(t, responses)
}

@(test)
test_shell_run_start_params_local_and_cross_bridge :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	testing.expect_value(t, ctl_shell_run_start_params({"--cwd", "/tmp"}), "")
	testing.expect_value(t, ctl_shell_run_start_params({"--cmd", "   "}), "")

	// Local: only cmd (and what was given) is sent; no bridge_id, no background.
	local := ctl_shell_run_start_params({"--cmd", `echo "hi"`, "--cwd", "~/proj"})
	testing.expect_value(t, local, `{"cmd":"echo \"hi\"","cwd":"~/proj"}`)

	// Cross-bridge + background + label.
	remote := ctl_shell_run_start_params({"--cmd", "make", "--bridge", " brg_remote ", "--bg", "--label", "build"})
	testing.expect_value(t, remote, `{"cmd":"make","label":"build","bridge_id":"brg_remote","background":true}`)
}

@(test)
test_shell_run_id_routing :: proc(t: ^testing.T) {
	testing.expect(t, ctl_shell_is_run_id(SHELL_TEST_RUN_ID))
	testing.expect(t, !ctl_shell_is_run_id("sh_0123"))
	testing.expect(t, !ctl_shell_is_run_id(""))

	context.allocator = context.temp_allocator
	testing.expect_value(t, ctl_shell_run_id_from_response(`{"v":1,"id":"x","ok":true,"data":{"run_id":"run_a_b","status":"running"}}`), "run_a_b")
	testing.expect_value(t, ctl_shell_run_id_from_response(`{"v":1,"ok":true,"data":{"data":{"run_id":"run_c_d"}}}`), "run_c_d")
	testing.expect_value(t, ctl_shell_run_id_from_response(`{"v":1,"ok":false,"error":{"code":"invalid_cwd","message":"no such dir"}}`), "")
	testing.expect_value(t, ctl_shell_run_id_from_response(`not json`), "")
}

@(test)
test_shell_list_mode :: proc(t: ^testing.T) {
	testing.expect(t, !ctl_shell_list_wants_sessions({}))
	testing.expect(t, !ctl_shell_list_wants_sessions({"--limit", "5"}))
	testing.expect(t, ctl_shell_list_wants_sessions({"--sessions"}))
	// scripts/dev-preview* list their server with --status running (and maybe --bridge).
	testing.expect(t, ctl_shell_list_wants_sessions({"--status", "running"}))
	testing.expect(t, ctl_shell_list_wants_sessions({"--bridge", "brg_x"}))
	testing.expect(t, ctl_shell_list_wants_sessions({"--chain", "chain_x"}))
}

@(test)
test_shell_run_foreground_starts_then_waits :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	fb := shell_test_fake(t, {
		`{"v":1,"id":"ham-ctl-agent","ok":true,"data":{"run_id":"` + SHELL_TEST_RUN_ID + `","status":"running"}}` + "\n",
		`{"v":1,"id":"ham-ctl-agent","ok":true,"data":{"run_id":"` + SHELL_TEST_RUN_ID + `","status":"exited","exit_code":0}}` + "\n",
	})
	if fb == nil do return
	defer fake_bridge_stop(fb)

	ctl_shell_run(fb.endpoint, "hlat_test", {"run"}, {"--cmd", "go test ./...", "--cwd", "/src"})
	testing.expect_value(t, fb.served, 2)
	start, ok := shell_test_request(t, fb, 0)
	if !ok do return
	testing.expect_value(t, start.method, "agent.run.start")
	testing.expect_value(t, start.params["cmd"].(json.String) or_else "", "go test ./...")
	testing.expect_value(t, start.params["cwd"].(json.String) or_else "", "/src")
	_, has_bridge := start.params["bridge_id"]
	_, has_bg := start.params["background"]
	testing.expect(t, !has_bridge && !has_bg, "a local foreground run names no bridge and is not background")

	wait, ok2 := shell_test_request(t, fb, 1)
	if !ok2 do return
	testing.expect_value(t, wait.method, "agent.run.wait")
	testing.expect_value(t, wait.params["run_id"].(json.String) or_else "", SHELL_TEST_RUN_ID)
	testing.expect(t, !strings.contains(fake_bridge_request(fb, 0), "agent.rest.request"), "no Hub session path")
}

@(test)
test_shell_run_bg_cross_bridge_does_not_wait :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	fb := shell_test_fake(t, {
		`{"v":1,"id":"ham-ctl-agent","ok":true,"data":{"run_id":"` + SHELL_TEST_RUN_ID + `","status":"running"}}` + "\n",
	})
	if fb == nil do return
	defer fake_bridge_stop(fb)

	ctl_shell_run(fb.endpoint, "hlat_test", {"run"}, {"--cmd", "nix build", "--bridge", "brg_remote", "--bg"})
	testing.expect_value(t, fb.served, 1)
	start, ok := shell_test_request(t, fb, 0)
	if !ok do return
	testing.expect_value(t, start.method, "agent.run.start")
	testing.expect_value(t, start.params["bridge_id"].(json.String) or_else "", "brg_remote")
	testing.expect_value(t, start.params["background"].(json.Boolean) or_else false, true)
}

@(test)
test_shell_run_failed_start_is_not_waited_on :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	fb := shell_test_fake(t, {`{"v":1,"id":"ham-ctl-agent","ok":false,"error":{"code":"invalid_cwd","message":"no such directory"}}` + "\n"})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	ctl_shell_run(fb.endpoint, "hlat_test", {"run"}, {"--cmd", "ls", "--cwd", "/nope"})
	testing.expect_value(t, fb.served, 1)
}

@(test)
test_shell_run_id_verbs_use_agent_run_rpcs :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	ok_line :: `{"v":1,"id":"ham-ctl-agent","ok":true,"data":{}}` + "\n"
	fb := shell_test_fake(t, {ok_line, ok_line, ok_line, ok_line, ok_line})
	if fb == nil do return
	defer fake_bridge_stop(fb)

	ctl_agentmode_shell(fb.endpoint, "hlat_test", {"status", SHELL_TEST_RUN_ID}, {})
	ctl_agentmode_shell(fb.endpoint, "hlat_test", {"log", SHELL_TEST_RUN_ID}, {"--tail", "50"})
	ctl_agentmode_shell(fb.endpoint, "hlat_test", {"log", SHELL_TEST_RUN_ID}, {"--offset", "10", "--limit", "20", "--grep", "err"})
	ctl_agentmode_shell(fb.endpoint, "hlat_test", {"kill", SHELL_TEST_RUN_ID}, {})
	ctl_agentmode_shell(fb.endpoint, "hlat_test", {"list"}, {"--limit", "7"})
	testing.expect_value(t, fb.served, 5)

	want := [5]string{"agent.run.status", "agent.run.log", "agent.run.log", "agent.run.kill", "agent.run.list"}
	reqs: [5]Shell_Test_Request
	for i in 0 ..< 5 {
		r, ok := shell_test_request(t, fb, i)
		if !ok do return
		reqs[i] = r
		testing.expect_value(t, r.method, want[i])
		if i < 4 do testing.expect_value(t, r.params["run_id"].(json.String) or_else "", SHELL_TEST_RUN_ID)
	}
	// status/kill carry the run id and nothing else; no --bridge is ever needed.
	testing.expect_value(t, len(reqs[0].params), 1)
	testing.expect_value(t, len(reqs[3].params), 1)
	testing.expect_value(t, reqs[1].params["tail"].(json.Integer) or_else 0, 50)
	_, tail_on_page := reqs[2].params["tail"]
	testing.expect(t, !tail_on_page, "a paged read sends no tail")
	testing.expect_value(t, reqs[2].params["offset"].(json.Integer) or_else 0, 10)
	testing.expect_value(t, reqs[2].params["limit"].(json.Integer) or_else 0, 20)
	testing.expect_value(t, reqs[2].params["grep"].(json.String) or_else "", "err")
	testing.expect_value(t, reqs[4].params["limit"].(json.Integer) or_else 0, 7)
}

@(test)
test_shell_session_ids_keep_the_hub_session_path :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	ok_line :: `{"v":1,"id":"ham-ctl-agent","ok":true,"data":{}}` + "\n"
	fb := shell_test_fake(t, {ok_line, ok_line, ok_line})
	if fb == nil do return
	defer fake_bridge_stop(fb)

	ctl_agentmode_shell(fb.endpoint, "hlat_test", {"kill", "sh_123"}, {})
	ctl_agentmode_shell(fb.endpoint, "hlat_test", {"log", "sh_123"}, {"--limit", "5"})
	ctl_agentmode_shell(fb.endpoint, "hlat_test", {"list"}, {"--status", "running"})
	testing.expect_value(t, fb.served, 3)
	for i in 0 ..< 3 {
		r, ok := shell_test_request(t, fb, i)
		if !ok do return
		testing.expect_value(t, r.method, "agent.rest.request")
	}
	testing.expect(t, strings.contains(fake_bridge_request(fb, 0), `/api/v1/shells/sh_123`) && strings.contains(fake_bridge_request(fb, 0), `DELETE`))
	testing.expect(t, strings.contains(fake_bridge_request(fb, 1), `/api/v1/shells/sh_123/log`))
	testing.expect(t, strings.contains(fake_bridge_request(fb, 2), `status=running`))
}

@(test)
test_shell_help_documents_runs_and_preview_path :: proc(t: ^testing.T) {
	text := strings.join(CTL_SHELL_HELP[:], "\n", context.temp_allocator)
	for want in ([?]string{
		"run   --cmd '<command>' [--cwd <dir>] [--label <lbl>] [--bg] [--bridge <id>]",
		"status <run_id>",
		"log   <run_id> [--tail N]",
		"kill  <run_id>",
		"list  [--limit N]",
		"never take --bridge",
		"RECOVERY",
		"shell_run",
		"failed_bridge_restart",
		"serve --cmd '<command>' [--port <n>] [--cwd <dir>] [--label <lbl>] [--bridge <id>]",
		"set-port <session_id> --port <n> | --clear",
		"preview_url",
		"list  --sessions",
	}) {
		testing.expectf(t, strings.contains(text, want), "help is missing %q", want)
	}
	// The legacy Hub-session `shell background` verb is gone with POST /shells/{id}/background.
	testing.expect(t, !strings.contains(text, "background <session_id>"), "help must not document the removed shell background verb")
}

// F1: set-port seals its port; the bridge id comes from the shell show answer.
@(test)
test_shell_set_port_seal_doc_and_bridge_lookup :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, ctl_shell_bridge_id_from_response(`{"data":{"data":{"ok":true,"session":{"bridge_id":"brg_a"}}}}`), "brg_a")
	testing.expect_value(t, ctl_shell_bridge_id_from_response(`{"data":{"ok":true,"session":{"bridge_id":"brg_b"}}}`), "brg_b")
	testing.expect_value(t, ctl_shell_bridge_id_from_response(`{"ok":false}`), "")

	doc := Ctl_Set_Port_Seal{bridge_id = "brg_a", session_id = "sh_1", kind = "shell_set_port", boot_id = "b", nonce = "n", timestamp = 7}
	doc.params.server_port = 8080
	text, ok := vault.wire_encode(doc, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, text, `{"bridge_id":"brg_a","session_id":"sh_1","kind":"shell_set_port","boot_id":"b","nonce":"n","timestamp":7,"params":{"server_port":8080}}`)
}
