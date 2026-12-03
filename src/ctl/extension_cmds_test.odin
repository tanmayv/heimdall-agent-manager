package main

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import ext "extension"

@(test)
test_ctl_extension_hook_long_edits_release_scratch :: proc(t: ^testing.T) {
	ctl_actions_test_tracked(t, proc(t: ^testing.T) {
		Capture :: struct { t: ^testing.T, calls: int }
		send :: proc(endpoint, token, method, params: string, timeout_ms: int) -> (string, bool) {
			c := cast(^Capture)context.user_ptr
			c.calls += 1
			testing.expect_value(c.t, method, "agent.extension.event")
			value, _ := json.parse_string(params, allocator = context.temp_allocator)
			root, _ := value.(json.Object)
			events, _ := root["events"].(json.Array)
			edits := 0
			for item in events {
				event, _ := item.(json.Object)
				kind, _ := event["event"].(json.String)
				if kind != "file.edit" do continue
				edits += 1
				payload, _ := event["payload"].(json.Object)
				flag, _ := payload["diff_truncated"].(json.Boolean)
				diff, _ := payload["diff"].(json.String)
				testing.expect(c.t, bool(flag))
				testing.expect(c.t, strings.has_suffix(string(diff), contracts.EXT_TRUNCATED_MARKER))
				testing.expect_value(c.t, len(diff), contracts.EXT_DIFF_MAX_BYTES + len(contracts.EXT_TRUNCATED_MARKER))
			}
			testing.expect_value(c.t, edits, 1)
			return "", true
		}

		large := strings.repeat("x", contracts.EXT_DIFF_MAX_BYTES + 128, context.temp_allocator)
		claude := strings.concatenate({
			`{"session_id":"s","hook_event_name":"PostToolUse","tool_name":"Write","tool_use_id":"t","tool_input":{"file_path":"a.txt","content":"`,
			large, `"},"tool_response":{"type":"create"}}`,
		}, context.temp_allocator)
		codex := strings.concatenate({
			`{"session_id":"s","hook_event_name":"PostToolUse","tool_name":"apply_patch","tool_use_id":"t","tool_input":{"command":"*** Begin Patch\n*** Update File: a.txt\n-old\n+`,
			large, `\n*** End Patch"},"tool_response":"Exit code: 0\nWall time: 0 seconds\nOutput:\nSuccess. Updated the following files:\nM a.txt\n"}`,
		}, context.temp_allocator)
		capture := Capture{t = t}
		context.user_ptr = &capture
		env := ext.Hook_Env{endpoint = "test", token = "test", ts = "2026-12-03T12:00:00Z"}
		testing.expect_value(t, ctl_extension_run_hook("claude", claude, env, send), "")
		testing.expect_value(t, ctl_extension_run_hook("codex", codex, env, send), "")
		testing.expect_value(t, capture.calls, 2)
	})
}

@(test)
test_ctl_extension_hook_permission_stdout_outlives_scratch :: proc(t: ^testing.T) {
	ctl_actions_test_tracked(t, proc(t: ^testing.T) {
		send :: proc(endpoint, token, method, params: string, timeout_ms: int) -> (string, bool) {
			t := cast(^testing.T)context.user_ptr
			testing.expect_value(t, method, "agent.extension.permission")
			return `{"ok":true,"data":{"decision":"deny","message":"denied by test"}}`, true
		}
		context.user_ptr = t
		env := ext.Hook_Env{endpoint = "test", token = "test", ts = "2026-12-03T12:00:00Z"}
		out := ctl_extension_run_hook("claude", #load("extension/testdata/claude/permission_request.json", string), env, send)
		defer delete(out)
		testing.expect(t, strings.contains(out, `"behavior":"deny","message":"denied by test"`))
	})
}
