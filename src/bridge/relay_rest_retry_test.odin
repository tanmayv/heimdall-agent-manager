package main

import "core:strings"
import "core:testing"
import httpc "odin_test:lib/httpc"

@(private = "file", thread_local) relay_calls: int

// Budgets Q1: agent.rest.request (ham-ctl's agent transport) waits out a 429
// like the envelope relays do, instead of handing the refusal to the agent.
@(test)
test_bridge_local_relay_rest_request_retries_rate_limited :: proc(t: ^testing.T) {
	relay_calls = 0
	fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
		relay_calls += 1
		text := `{"error":{"code":"rate_limited","class":"retriable","retry_after_ms":20}}` if relay_calls == 1 else `{"data":{"ok":true}}`
		body := strings.clone(text)
		return httpc.Response{status = 429 if relay_calls == 1 else 200, body = transmute([]byte)body}, .None
	}
	result := bridge_local_relay_rest_request(`{"http_method":"POST","path":"/api/v1/tasks/x/comments","body":{"body":"hi"}}`, Bridge_Local_Agent_Token_Record{instance_token = "hit_test"}, fetch)
	defer delete(result.body)
	testing.expect(t, result.ok)
	testing.expect_value(t, result.status, 200)
	testing.expect_value(t, relay_calls, 2)
	testing.expect(t, strings.contains(result.body, `"ok":true`), result.body)
}
