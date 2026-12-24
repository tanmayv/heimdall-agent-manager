package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

// Direct mode (docs/plans/external-agents.md 11): with a seat and no Bridge,
// ham-ctl routes each agent request through the Bridge's own route table and
// calls the Hub with the seat token.

@(private = "file", thread_local) dm_status: int
@(private = "file", thread_local) dm_body: string
@(private = "file", thread_local) dm_calls: int
@(private = "file", thread_local) dm_last: httpc.Request
@(private = "file", thread_local) dm_last_body: string
@(private = "file", thread_local) dm_last_bearer: string
@(private = "file", thread_local) dm_last_assertion: bool

@(private = "file")
dm_send :: proc(req: httpc.Request, allocator: runtime.Allocator) -> (httpc.Response, httpc.Error) {
	dm_calls += 1
	dm_last = req
	dm_last_body = ""
	dm_last_bearer = ""
	dm_last_assertion = false
	// The request's slices live in the caller's frame: copy what is checked.
	for h in req.headers {
		if h.name == "Authorization" do dm_last_bearer = strings.clone(h.value, context.temp_allocator)
		if h.name == "X-Heimdall-Instance-Token" do dm_last_assertion = true
	}
	dm_last.relay_target = strings.clone(req.relay_target, context.temp_allocator)
	if target, err := httpc.build_target(req.path, req.query, context.temp_allocator); err == .None && req.relay_target == "" do dm_last.relay_target = target
	dm_last.path = nil
	dm_last.query = nil
	dm_last.headers = nil
	if req.body != nil {
		if text, ok := ctl_request_body_text(req.body); ok && text != "" do dm_last_body = strings.clone(text, context.temp_allocator)
		if rb, is_raw := req.body.(httpc.Raw_Body); is_raw do dm_last_body = strings.clone(string(rb.bytes), context.temp_allocator)
	}
	body := strings.clone(dm_body, allocator)
	return httpc.Response{status = dm_status, body = transmute([]byte)body, _allocator = allocator}, .None
}

@(private = "file")
dm_target :: proc() -> string {return dm_last.relay_target}

@(private = "file")
dm_bearer :: proc() -> string {return dm_last_bearer}

@(test)
test_ctl_direct_mode_routes_through_the_shared_table :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := fmt.tprintf("%s/.cache/heimdall-tests/ctl-direct-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	defer os.remove_all(dir)
	path := strings.concatenate({dir, "/seat.json"}, context.temp_allocator)
	args := []string{"ham-ctl", "--seat-file", path}

	// No seat: direct mode is off and a request says how to join.
	testing.expect(t, !ctl_direct_mode_available(args))
	reply, _ := ctl_direct_send(ctl_agent_jsonl_request("", "agent.context.get", "{}"), args)
	testing.expect(t, strings.contains(reply, `"code":"unavailable"`), reply)

	token := "hst_seat_1.QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo"
	seat := Ctl_Seat{hub_url = "http://127.0.0.1:1/heimdall", seat_token = token, agent_instance_id = "inst_ext", agent_id = "agt_x", chain_id = "chain_1"}
	testing.expect_value(t, ctl_seat_write(path, seat), "")
	info, serr := os.stat(path, context.temp_allocator)
	if testing.expect(t, serr == nil) do testing.expect(t, info.mode & {.Read_Group, .Read_Other, .Write_Group, .Write_Other} == {}, "the seat file is owner-only")
	loaded, ok := ctl_seat_load(args)
	testing.expect(t, ok)
	testing.expect_value(t, loaded.agent_instance_id, "inst_ext")
	testing.expect(t, ctl_direct_mode_available(args))
	testing.expect(t, ctl_agent_ready(CTL_DIRECT_ENDPOINT, ""))

	ctl_direct_send_seam = dm_send
	defer ctl_direct_send_seam = nil
	dm_status, dm_body, dm_calls = 200, `{"ok":true,"data":{"message_id":"msg_1"}}`, 0

	// Envelope route, with the Bridge's own param rewrite (to -> to_instance).
	reply, _ = ctl_direct_send(ctl_agent_jsonl_request("", "agent.chat.send", `{"to":"inst_peer","body":"hi"}`), args)
	testing.expect_value(t, dm_calls, 1)
	testing.expect_value(t, dm_last.method, httpc.Method.POST)
	testing.expect_value(t, dm_target(), "/api/v1/agent-actions/chat/send-to-agent")
	testing.expect_value(t, dm_bearer(), strings.concatenate({"Bearer ", token}, context.temp_allocator))
	testing.expect(t, strings.contains(dm_last_body, `"agent_instance_id":"inst_ext"`) && strings.contains(dm_last_body, `"to_instance":"inst_peer"`) && strings.contains(dm_last_body, `"method":"agent.chat.send"`), dm_last_body)
	testing.expect_value(t, reply, `{"v":1,"id":"ham-ctl-agent","ok":true,"data":{"ok":true,"data":{"message_id":"msg_1"}}}`)
	testing.expect(t, !dm_last_assertion, "no instance assertion in direct mode")

	// Raw route.
	reply, _ = ctl_direct_send(ctl_agent_jsonl_request("", "agent.agents.list", "{}"), args)
	testing.expect_value(t, dm_last.method, httpc.Method.GET)
	testing.expect_value(t, dm_target(), "/api/v1/agents")

	// Lease verbs reach the same Hub route the Bridge relays to.
	reply, _ = ctl_direct_send(ctl_agent_jsonl_request("", "agent.lease.next", "{}"), args)
	testing.expect_value(t, dm_target(), "/api/v1/agent-actions/lease/next")
	testing.expect(t, strings.contains(dm_last_body, `"method":"agent.lease.next"`), dm_last_body)

	// Bridge-local ops are refused without a call.
	before := dm_calls
	reply, _ = ctl_direct_send(ctl_agent_jsonl_request("", "agent.topic.list", "{}"), args)
	testing.expect(t, strings.contains(reply, `"code":"bridge_required"`), reply)
	reply, _ = ctl_direct_send(ctl_agent_jsonl_request("", "agent.vault.open", "{}"), args)
	testing.expect(t, strings.contains(reply, `"code":"bridge_required"`), reply)
	// Nothing launched this agent, so start-success is a local no-op.
	reply, _ = ctl_direct_send(ctl_agent_jsonl_request("", "agent.start_success", "{}"), args)
	testing.expect(t, strings.contains(reply, `"accepted":true`), reply)
	reply, _ = ctl_direct_send(ctl_agent_jsonl_request("", "agent.no.such", "{}"), args)
	testing.expect(t, strings.contains(reply, `"code":"bad_request"`), reply)
	testing.expect_value(t, dm_calls, before)

	// A Hub refusal comes back as the Bridge's hub_error.
	dm_status, dm_body = 403, `{"error":{"code":"forbidden","message":"no"}}`
	reply, _ = ctl_direct_send(ctl_agent_jsonl_request("", "agent.context.get", "{}"), args)
	testing.expect(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, `"code":"hub_error"`), reply)

	// agent.rest.request keeps the Hub target verbatim under the base URL.
	dm_status, dm_body = 200, `{"ok":true}`
	reply, _ = ctl_direct_send(ctl_agent_jsonl_request("", "agent.rest.request", `{"http_method":"GET","path":"/api/v1/projects?limit=5"}`), args)
	testing.expect_value(t, dm_target(), "/api/v1/projects?limit=5")
	reply, _ = ctl_direct_send(ctl_agent_jsonl_request("", "agent.rest.request", `{"http_method":"GET","path":"https://evil.example/x"}`), args)
	testing.expect(t, strings.contains(reply, `"code":"bad_request"`), reply)
	for bad_target in ([?]string{"//evil.example/x", "/api/../x", "/api//x", "/api/v1/x#f", "/api/%zz"}) {
		_, _, split_ok := ctl_direct_split_target(bad_target)
		testing.expectf(t, !split_ok, "target %s is refused", bad_target)
	}
	seg, q, split_ok := ctl_direct_split_target("/api/v1/a%2Fb?x=1&y=two%20words")
	testing.expect(t, split_ok && len(seg) == 3 && seg[2] == "a/b" && len(q) == 2 && q[1].value == "two words")

	// A join code is never accepted as a seat token.
	bad := seat
	bad.seat_token = "hjc_seat_1.QUJD"
	testing.expect_value(t, ctl_seat_write(path, bad), "")
	_, ok = ctl_seat_load(args)
	testing.expect(t, !ok)
	_ = contracts.SEAT_TOKEN_PREFIX
}
