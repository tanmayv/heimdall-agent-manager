package http

import "core:strings"
import "core:testing"
import virtual "core:mem/virtual"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"
import auth_service "odin_test:hub/service/auth"
import json "core:encoding/json"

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

// Seats (docs/plans/external-agents.md 11.2): the owner's session issues a
// join code, the join route exchanges it with no other credential, and the
// seat token authenticates agent routes as the instance with no bridge. It
// never reaches user APIs, never names another instance, and never rides
// with a bridge instance assertion.
@(test)
test_external_seat_routes_join_and_authenticate :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	f := wire_setup(t, "external_seat_routes")
	defer wire_teardown(f)
	externals := sqlite.new_external_agent_repository(&f.conn)
	f.ag_svc.externals = &externals
	h := Agent_Handlers{auth = &f.auth_svc, agents = &f.ag_svc}
	now := "2026-12-19T10:00:00Z"
	_, err := externals.create(externals.ctx,
		domain.Agent_Instance{agent_instance_id = "inst_ext_seat", owner_user_id = f.owner, agent_id = "agt_ext", chain_id = string(f.chain_id),
			runtime_status = domain.RUNTIME_STATUS_EXTERNAL, display_name = "Cloud", created_at = now, updated_at = now},
		domain.Agent_Instance_External{agent_instance_id = "inst_ext_seat", owner_user_id = string(f.owner), agent_id = "agt_ext", chain_id = string(f.chain_id),
			kind = domain.EXTERNAL_KIND_CLAUDE_CLOUD, label = "Cloud", conversation_url = "https://claude.ai/code/session_a",
			last_seen_at = now, created_at = now, updated_at = now}, "user")
	if !testing.expectf(t, err.code == .None, "create: %s", err.message) do return

	code_path := "/api/v1/agent-instances/inst_ext_seat/external/join-code"
	// Only the owner's person session issues a code.
	resp := external_agent_join_code_handler(&h, Request{method = "POST", path = code_path, request_id = "req", remote_addr = "127.0.0.1:4444", headers = f.agent_headers[:]})
	testing.expectf(t, resp.status == 403, "instance token: %d %s", resp.status, resp.body)
	resp = external_agent_join_code_handler(&h, wire_cookie_request(f, "POST", code_path, ""))
	if !testing.expectf(t, resp.status == 201, "issue: %d %s", resp.status, resp.body) do return
	issued: struct { data: contracts.External_Seat_Join_Code `json:"data"` }
	if !testing.expect(t, json.unmarshal_string(resp.body, &issued) == nil, resp.body) do return

	join :: proc(h: ^Agent_Handlers, body: string, headers: []contracts.HTTP_Header = nil) -> Response {
		return external_seat_join_handler(h, Request{method = "POST", path = "/api/v1/external-seats/join", request_id = "req_join", remote_addr = "198.51.100.7:1", body = body, headers = headers})
	}
	resp = join(&h, `{"join_code":"hjc_nope.AAAA"}`)
	testing.expectf(t, resp.status == 401, "bad code: %d %s", resp.status, resp.body)
	resp = join(&h, strings.concatenate({`{"join_code":"`, issued.data.join_code, `"}`}))
	if !testing.expectf(t, resp.status == 201, "join: %d %s", resp.status, resp.body) do return
	joined: struct { data: contracts.External_Seat_Joined `json:"data"` }
	if !testing.expect(t, json.unmarshal_string(resp.body, &joined) == nil, resp.body) do return
	testing.expect_value(t, joined.data.agent_instance_id, "inst_ext_seat")
	resp = join(&h, strings.concatenate({`{"join_code":"`, issued.data.join_code, `"}`}))
	testing.expectf(t, resp.status == 401, "a code works once: %d %s", resp.status, resp.body)

	bearer := []contracts.HTTP_Header{{name = "Authorization", value = strings.concatenate({"Bearer ", joined.data.seat_token})}}
	envelope := `{"method":"agent.context.get","agent_instance_id":"inst_ext_seat","params":{}}`
	// The agent-actions path (require_instance_action_auth) and shared routes.
	auth, ok, aerr := auth_service.resolve_bridge_instance_auth(&f.auth_svc, auth_service.Auth_Request{headers = bearer, body = envelope})
	if !testing.expect(t, ok, aerr.message) do return
	testing.expect_value(t, auth.kind, contracts.Auth_Kind.Instance_Token)
	testing.expect_value(t, auth.agent_instance_id, "inst_ext_seat")
	testing.expect_value(t, auth.bridge_id, "")
	auth, ok, aerr = auth_service.resolve_auth_any(&f.auth_svc, auth_service.Auth_Request{headers = bearer})
	testing.expect(t, ok && auth.agent_instance_id == "inst_ext_seat", aerr.message)
	auth, ok, aerr = auth_service.resolve_auth_or_bridge_token(&f.auth_svc, auth_service.Auth_Request{headers = bearer})
	testing.expect(t, ok && auth.agent_instance_id == "inst_ext_seat", aerr.message)
	testing.expect(t, auth.seat_id != "", "a seat context is marked")

	// The transport keeps a seat to the agent's own work routes: nothing that
	// creates agents, starts or stops instances, or launches work on a Bridge.
	seat_req :: proc(method, path: string, headers: []contracts.HTTP_Header) -> Request {
		return Request{method = method, path = path, request_id = "req_scope", remote_addr = "198.51.100.7:1", headers = headers}
	}
	_, ok, _ = require_auth_any(&f.auth_svc, seat_req("POST", "/api/v1/agent-actions/context", bearer))
	testing.expect(t, ok, "a seat reads its context")
	_, ok, _ = require_auth_any(&f.auth_svc, seat_req("GET", "/api/v1/agent-instances/inst_ext_seat", bearer))
	testing.expect(t, ok, "a seat reads an instance")
	for refused in ([?][2]string{
		{"POST", "/api/v1/agent-instances"}, {"POST", "/api/v1/agent-instances/inst_x/start"},
		{"POST", "/api/v1/agent-instances/inst_x/stop"}, {"POST", "/api/v1/agents"}, {"POST", "/api/v1/templates"},
		{"POST", "/api/v1/task-chains"}, {"POST", "/api/v1/agent-actions/workflow/run"},
		{"POST", "/api/v1/agent-actions/tasks/create"}, {"POST", "/api/v1/agent-actions/automations/create"},
		{"GET", "/api/v1/bridges"}, {"POST", "/api/v1/agent-actions/chain/set-status"},
		{"POST", "/api/v1/agent-actions/chain/update"}, {"POST", "/api/v1/agent-actions/chain/propose"},
		{"POST", "/api/v1/agent-actions/tasks/update"}, {"POST", "/api/v1/agent-actions/lease/transfer"},
		{"POST", "/api/v1/agent-actions/work/complete"}, {"POST", "/api/v1/agent-actions/start-success"},
	}) {
		_, ok, resp = require_auth_any(&f.auth_svc, seat_req(refused[0], refused[1], bearer))
		testing.expectf(t, !ok && resp.status == 403, "seat %s %s: %d", refused[0], refused[1], resp.status)
		_, ok, resp = require_auth_or_bridge_token(&f.auth_svc, seat_req(refused[0], refused[1], bearer))
		testing.expectf(t, !ok && resp.status == 403, "seat (or bridge) %s %s: %d", refused[0], refused[1], resp.status)
	}

	// Never a user API, never another instance, never with an assertion.
	_, ok, aerr = auth_service.resolve_auth(&f.auth_svc, auth_service.Auth_Request{headers = bearer})
	testing.expect(t, !ok && aerr.code == .Forbidden, "user APIs refuse a seat token")
	_, ok, _ = auth_service.resolve_bridge_instance_auth(&f.auth_svc, auth_service.Auth_Request{headers = bearer, body = strings.concatenate({`{"agent_instance_id":"`, f.instance_id, `"}`})})
	testing.expect(t, !ok, "a seat acts only for its own instance")
	with_assertion := []contracts.HTTP_Header{bearer[0], {name = "X-Heimdall-Instance-Token", value = "hit_x"}}
	_, ok, _ = auth_service.resolve_bridge_instance_auth(&f.auth_svc, auth_service.Auth_Request{headers = with_assertion})
	testing.expect(t, !ok, "a seat token carries no instance assertion")
	_, ok, _ = auth_service.resolve_bridge_instance_auth(&f.auth_svc, auth_service.Auth_Request{headers = bearer, query = "token=x"})
	testing.expect(t, !ok, "tokens in the query are refused")
	// The join route takes the code alone.
	resp = join(&h, `{"join_code":"hjc_a.b"}`, bearer)
	testing.expectf(t, resp.status == 400, "join with a bearer: %d %s", resp.status, resp.body)

	// Detach ends the seat.
	resp = external_agent_detach_handler(&h, wire_cookie_request(f, "POST", "/api/v1/agent-instances/inst_ext_seat/external/detach", `{"expected_revision":1}`))
	testing.expectf(t, resp.status == 200, "detach: %d %s", resp.status, resp.body)
	_, ok, _ = auth_service.resolve_auth_any(&f.auth_svc, auth_service.Auth_Request{headers = bearer})
	testing.expect(t, !ok, "a detached instance's seat is refused")
}

// The seat allowlist is closed by default: unknown or launching routes refuse.
@(test)
test_seat_route_allowlist :: proc(t: ^testing.T) {
	testing.expect(t, seat_route_allowed("POST", "/api/v1/agent-actions/lease/submit"))
	testing.expect(t, seat_route_allowed("POST", "/api/v1/agent-actions/chat/read"))
	testing.expect(t, seat_route_allowed("GET", "/api/v1/task-chains"))
	testing.expect(t, seat_route_allowed("GET", "/api/v1/agent-instances/inst_a"))
	testing.expect(t, !seat_route_allowed("GET", "/api/v1/agent-instances/inst_a/reconfigurations"))
	testing.expect(t, !seat_route_allowed("POST", "/api/v1/agent-instances/inst_a/restart"))
	testing.expect(t, !seat_route_allowed("POST", "/api/v1/agent-actions/workflow/retry"))
	testing.expect(t, !seat_route_allowed("POST", "/api/v1/agent-actions/chain/set-status"))
	testing.expect(t, !seat_route_allowed("POST", "/api/v1/agent-actions/tasks/update"))
	testing.expect(t, !seat_route_allowed("POST", "/api/v1/agent-actions/lease/transfer"))
	testing.expect(t, !seat_route_allowed("POST", "/api/v1/agent-actions/not-a-route"))
	testing.expect(t, !seat_route_allowed("GET", "/api/v1/agent-actions/context"))
	testing.expect(t, !seat_route_allowed("DELETE", "/api/v1/agents"))
}
