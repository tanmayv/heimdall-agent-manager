package http

// C5.2 (plan §3.3): an agent instance's call relayed by its bridge is activity that keeps
// a remote bridge from idling. Driven through the real auth paths an instance's relayed
// calls take (require_instance_action_auth for agent actions, require_auth_any for the
// shared instance routes), not by calling note_activity.

import "core:strings"
import "core:testing"
import virtual "core:mem/virtual"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import rb "odin_test:hub/service/remote_bridge"

@(private = "file")
rba_now :: proc(ctx: rawptr) -> string {return (^string)(ctx)^}

@(test)
test_a_relayed_instance_call_moves_the_remote_bridge_activity_clock :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	f := wire_setup(t, "rb_activity")
	defer wire_teardown(f)

	impl: sqlite.Remote_Bridge_Repo_SQLite
	repo := sqlite.new_remote_bridge_repository(&impl, &f.conn)
	now := "2026-12-24T08:00:00Z"
	clock := platform.Clock{ctx = rawptr(&now), now = rba_now}
	svc := rb.new_service(&repo, &clock)
	defer rb.activity_state_destroy(&svc)
	set_instance_activity_bridges(&svc)
	defer set_instance_activity_bridges(nil)

	// The fixture owner's bridge is their connected remote bridge.
	testing.expect_value(t, rb.on_enrolled(&svc, f.owner, f.bridge_pin).code, domain.Error_Code.None)
	for to in ([]domain.Remote_Bridge_State{.Starting, .Connected}) {
		_, err := rb.transition(&svc, {owner = f.owner, to = to, reason = "test", actor_kind = .System})
		testing.expectf(t, err.code == .None, "move %v: %s", to, err.message)
	}
	busy_at :: proc(repo: ^iface.Remote_Bridge_Repository, owner: domain.User_ID) -> string {
		r, _, _ := iface.remote_bridge_get(repo, owner)
		return r.last_busy_at
	}
	testing.expect_value(t, busy_at(&repo, f.owner), "2026-12-24T08:00:00Z")

	// An agent action (chat send, lease verbs, every agent REST relay call).
	now = "2026-12-24T08:10:00Z"
	req := Request{method = "POST", path = "/api/v1/agent/chat/send", request_id = "req_rba", remote_addr = "127.0.0.1:4444", headers = f.agent_headers[:]}
	_, _, ok, resp := require_instance_action_auth(&f.ah, req)
	testing.expectf(t, ok, "instance action auth: %d %s", resp.status, resp.body)
	testing.expect_value(t, busy_at(&repo, f.owner), "2026-12-24T08:10:00Z")

	// A shared instance route (require_auth_any).
	now = "2026-12-24T08:20:00Z"
	h := Agent_Handlers{auth = &f.auth_svc, agents = &f.ag_svc}
	detail := strings.concatenate({"/api/v1/agent-instances/", f.instance_id})
	resp = agent_instance_detail_handler(&h, Request{method = "GET", path = detail, request_id = "req_rba2", remote_addr = "127.0.0.1:4444", headers = f.agent_headers[:]})
	testing.expectf(t, resp.status == 200, "detail: %d %s", resp.status, resp.body)
	testing.expect_value(t, busy_at(&repo, f.owner), "2026-12-24T08:20:00Z")

	// A user's own call is not instance activity.
	now = "2026-12-24T08:30:00Z"
	resp = agent_instance_detail_handler(&h, Request{method = "GET", path = detail, request_id = "req_rba3", remote_addr = "127.0.0.1:4444", headers = f.user_headers})
	testing.expectf(t, resp.status == 200, "user detail: %d %s", resp.status, resp.body)
	testing.expect_value(t, busy_at(&repo, f.owner), "2026-12-24T08:20:00Z")
	_ = contracts.Auth_Kind.Instance_Token
}
