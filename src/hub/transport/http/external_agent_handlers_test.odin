package http

import "core:strings"
import "core:testing"
import virtual "core:mem/virtual"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"

// The owner's external-agent routes (docs/plans/external-agents.md 6.3): a
// session reads the stored (sealed or plain) link, edits it with the current
// revision and detaches; an instance token is refused; a bridge agent is not
// an external agent.
@(test)
test_external_agent_routes_read_edit_detach :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	f := wire_setup(t, "external_routes")
	defer wire_teardown(f)
	externals := sqlite.new_external_agent_repository(&f.conn)
	f.ag_svc.externals = &externals
	h := Agent_Handlers{auth = &f.auth_svc, agents = &f.ag_svc}
	now := "2026-12-19T10:00:00Z"
	_, err := externals.create(externals.ctx,
		domain.Agent_Instance{agent_instance_id = "inst_ext_route", owner_user_id = f.owner, agent_id = "agt_ext", chain_id = string(f.chain_id),
			runtime_status = domain.RUNTIME_STATUS_EXTERNAL, display_name = "Cloud", created_at = now, updated_at = now},
		domain.Agent_Instance_External{agent_instance_id = "inst_ext_route", owner_user_id = string(f.owner), agent_id = "agt_ext", chain_id = string(f.chain_id),
			kind = domain.EXTERNAL_KIND_CLAUDE_CLOUD, label = "Cloud", conversation_url = "https://claude.ai/code/session_a", mcp_connection_id = "grant_a",
			last_seen_at = now, created_at = now, updated_at = now}, "mcp:grant_a")
	if !testing.expectf(t, err.code == .None, "create: %s", err.message) do return

	path := "/api/v1/agent-instances/inst_ext_route/external"
	resp := external_agent_get_handler(&h, wire_cookie_request(f, "GET", path, ""))
	testing.expectf(t, resp.status == 200 && strings.contains(resp.body, `"conversation_url":"https://claude.ai/code/session_a"`) && strings.contains(resp.body, `"connection_bound":true`), "get: %d %s", resp.status, resp.body)
	testing.expect(t, !strings.contains(resp.body, "grant_a"), "the connection id stays private")

	// An instance token (relayed by a bridge) never reads or edits it.
	resp = external_agent_get_handler(&h, Request{method = "GET", path = path, request_id = "req", remote_addr = "127.0.0.1:4444", headers = f.agent_headers[:]})
	testing.expectf(t, resp.status == 403, "instance token: %d %s", resp.status, resp.body)

	// A stale revision conflicts; the current one applies.
	resp = external_agent_update_handler(&h, wire_cookie_request(f, "PATCH", path, `{"expected_revision":5,"label":"Day two","conversation_url":"https://claude.ai/code/session_b"}`))
	testing.expectf(t, resp.status == 409, "stale: %d %s", resp.status, resp.body)
	resp = external_agent_update_handler(&h, wire_cookie_request(f, "PATCH", path, `{"expected_revision":1,"label":"Day two","conversation_url":"http://claude.ai/x"}`))
	testing.expectf(t, resp.status == 400 || resp.status == 422, "plain http refused: %d %s", resp.status, resp.body)
	resp = external_agent_update_handler(&h, wire_cookie_request(f, "PATCH", path, `{"expected_revision":1,"label":"Day two","conversation_url":"https://claude.ai/code/session_b"}`))
	testing.expectf(t, resp.status == 200 && strings.contains(resp.body, `"revision":2`) && strings.contains(resp.body, "session_b"), "update: %d %s", resp.status, resp.body)

	resp = external_agent_detach_handler(&h, wire_cookie_request(f, "POST", strings.concatenate({path, "/detach"}), `{"expected_revision":2}`))
	testing.expectf(t, resp.status == 200 && strings.contains(resp.body, `"state":"detached"`) && strings.contains(resp.body, `"detached_reason":"user"`), "detach: %d %s", resp.status, resp.body)

	// A bridge agent has no external view.
	bridge_path := strings.concatenate({"/api/v1/agent-instances/", f.instance_id, "/external"})
	resp = external_agent_get_handler(&h, wire_cookie_request(f, "GET", bridge_path, ""))
	testing.expectf(t, resp.status == 404, "bridge agent: %d %s", resp.status, resp.body)
	_ = contracts.External_Agent_Wire{}
}
