package main

import "core:encoding/json"
import "core:testing"
import httpc "odin_test:lib/httpc"

// Regression: these bodies were built as JSON strings and then passed to
// httpc.json_body, which sent a JSON string literal the Hub rejected.
work_delivery_request_object :: proc(t: ^testing.T, req: Ctl_Request, loc := #caller_location) -> (json.Object, bool) {
	text, ok := ctl_request_body_text(req.body)
	if !testing.expect(t, ok, "request has a JSON body", loc = loc) do return nil, false
	value, parsed := ctl_parse_json_document(text)
	if !testing.expect(t, parsed, text, loc = loc) do return nil, false
	object, is_object := value.(json.Object)
	testing.expectf(t, is_object, "body must be a JSON object, got %s", text, loc = loc)
	return object, is_object
}

@(test)
test_ctl_task_integration_link_sends_a_json_object :: proc(t: ^testing.T) {
	req := ctl_task_integration_link_request("task_orig", "task_integrate")
	testing.expect_value(t, req.method, httpc.Method.PUT)
	testing.expect_value(t, ctl_test_target(t, req), "/api/v1/tasks/task_orig/delivery/integration")
	body, ok := work_delivery_request_object(t, req)
	if !ok do return
	testing.expect_value(t, body["integrate_task_id"].(json.String), json.String("task_integrate"))
}

@(test)
test_ctl_task_branch_register_by_directory_sends_a_json_object :: proc(t: ^testing.T) {
	req := ctl_task_branch_register_request("task_1", "dir_1", "heimdall/task_1", "abc123")
	testing.expect_value(t, req.method, httpc.Method.POST)
	testing.expect_value(t, ctl_test_target(t, req), "/api/v1/tasks/task_1/branch/register")
	body, ok := work_delivery_request_object(t, req)
	if !ok do return
	testing.expect_value(t, body["directory_id"].(json.String), json.String("dir_1"))
	testing.expect_value(t, body["branch"].(json.String), json.String("heimdall/task_1"))
	testing.expect_value(t, body["base_sha"].(json.String), json.String("abc123"))
}
