package http

// MCP connections are a Hobbyist feature (service/mcp/plan.odin): a free owner
// cannot approve a new connection or call a tool; listing, Disconnect,
// initialize and tools/list stay open; an upgrade works at once.

import "core:encoding/json"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import mcp "odin_test:hub/service/mcp"
import vd "odin_test:hub/service/vault_directory"

MCP_Plan_Fake :: struct {mcp_enabled, fail: bool, lookups: int}

mcp_plan_fake_lookup :: proc(fake: ^MCP_Plan_Fake) -> domain.Entitlement_Lookup {
	return {ctx = fake, lookup = proc(ctx: rawptr, user_id: string) -> (domain.User_Entitlements, domain.Domain_Error) {
		f := (^MCP_Plan_Fake)(ctx)
		f.lookups += 1
		if f.fail do return {}, domain.domain_error(.Internal_Error, "billing unavailable")
		return {max_bridges = 1, mcp_enabled = f.mcp_enabled}, {}
	}, limit_error = proc(ctx: rawptr, user_id, limit: string, allowed, current: int) -> domain.Domain_Error {
		return domain.plan_limit_error(limit, allowed, current, "Free")
	}}
}

@(test)
test_mcp_plan_gate_tool_calls_refused_for_free_and_allowed_after_upgrade :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := mcp_control_fixture(t); defer mcp_control_close(f)
	fake := MCP_Plan_Fake{}
	f.service.entitlements = mcp_plan_fake_lookup(&fake)
	read := `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"chains.get","arguments":{"chain_id":"chain_fixture"}}}`

	// Free: the session still opens (initialize, tools/list) so the client shows
	// the plan message on use rather than a broken sign-in.
	init := mcp_control_request(&f.h, f.token, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`)
	testing.expect(t, init.status == 200 && strings.contains(init.body, "2025-06-18"))
	list := mcp_control_request(&f.h, f.token, `{"jsonrpc":"2.0","id":2,"method":"tools/list"}`)
	testing.expect(t, list.status == 200 && strings.contains(list.body, "chains.get"))
	refused := mcp_control_request(&f.h, f.token, read)
	testing.expectf(t, refused.status == 200, "a tool error, not an auth failure: %d", refused.status)
	testing.expectf(t, strings.contains(refused.body, `"isError":true`) && strings.contains(refused.body, "plan_required") && strings.contains(refused.body, "Hobbyist plan"), "free call: %s", refused.body)
	testing.expect(t, !strings.contains(refused.body, "usr_alice_fixture secret"), "no data for a free owner")
	for slot in f.h.requests.slots do testing.expect(t, !slot.active, "a refused call holds no request slot")

	// A failed plan read fails closed without naming the plan.
	fake.fail = true
	failed := mcp_control_request(&f.h, f.token, read)
	testing.expect(t, strings.contains(failed.body, "request_failed") && !strings.contains(failed.body, "usr_alice_fixture secret"))
	fake.fail = false

	// Upgrade: the same token works at once; nothing was stored by the refusal.
	fake.mcp_enabled = true
	allowed := mcp_control_request(&f.h, f.token, read)
	testing.expectf(t, strings.contains(allowed.body, "usr_alice_fixture secret") && !strings.contains(allowed.body, "plan_required"), "hobbyist call: %s", allowed.body)
	testing.expect(t, fake.lookups >= 3)
}

@(test)
test_mcp_plan_gate_consent_refused_for_free_and_connections_stay_revocable :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := mcp_test_fixture(t)
	defer sqlite.close(&f.conn)
	state: MCP_HTTP_State
	testing.expect(t, json.unmarshal(transmute([]byte)string(#load("../../../../tests/fixtures/mcp_consent_v2.json", string)), &state.vector, .JSON, context.temp_allocator) == nil)
	v := &state.vector
	_, saved, _ := iface.user_save(&f.user_repo, domain.User{user_id = domain.User_ID(v.request.owner), name = v.request.owner, status = .Active, created_at = mcp_test_now(nil), updated_at = mcp_test_now(nil)})
	testing.expect(t, saved)
	impl: sqlite.MCP_Repo_SQLite
	repo, rerr := sqlite.open_mcp_repository(&impl, ":memory:")
	testing.expect(t, rerr.code == .None)
	defer sqlite.close(&impl.conn)
	testing.expect(t, sqlite.exec(&impl.conn, #load("../../repository/sqlite/migrations/175_mcp_delegated_credentials.sql", string)))
	testing.expect(t, sqlite.exec(&impl.conn, #load("../../repository/sqlite/migrations/176_mcp_epoch_wraps.sql", string)))
	testing.expect(t, sqlite.exec(&impl.conn, #load("../../repository/sqlite/migrations/mcp_revocations_001.sql", string)))
	testing.expect(t, iface.mcp_transaction(&repo, mcp_http_seed, &state).code == .None)
	keys: [1]mcp.Envelope_Key
	keys[0].id = "plan-test"; keys[0].bytes[0] = 5
	fake := MCP_Plan_Fake{}
	s := mcp.Delegation_Service{repo = &repo, keys = keys[:], issuer = "https://hub.example", resource = v.request.resource, entitlements = mcp_plan_fake_lookup(&fake), authority = proc(ctx: rawptr, g: domain.MCP_Record) -> (bool, domain.Domain_Error) {return true, {}}}
	vrepo := iface.Vault_Directory_Repository{ctx = &state, get_directory = mcp_http_directory, list_devices = mcp_http_devices, list_log = mcp_http_log}
	directory := vd.new_service(&vrepo, &f.clock)
	defer vd.service_free(&directory)
	login: mcp.Store; mcp.init(&login); defer mcp.free(&login)
	h := MCP_Delegation_Handlers{auth = &f.auth, directory = &directory, grant_directory = &directory, service = &s, login_requests = &login, origin = "https://hub.example"}
	cookie := http_test_login_cookie(t, &f.auth, v.request.owner)

	// Free: a correctly signed approval is refused with the plan-limit shape (the
	// UI's upgrade prompt) and no grant is made.
	refused := mcp_delegation_consent_handler(&h, {method = "POST", path = MCP_OAUTH + "/consent", body = strings.clone(v.consent_body, context.temp_allocator), headers = mcp_http_headers(cookie, v.consent_headers, h.origin)})
	testing.expectf(t, refused.status == 402, "free consent status %d: %s", refused.status, refused.body)
	testing.expectf(t, strings.contains(refused.body, "mcp_enabled") && strings.contains(refused.body, "plan_required") && strings.contains(refused.body, "Hobbyist plan") && strings.contains(refused.body, "/settings/account"), "free consent body: %s", refused.body)
	testing.expect(t, !strings.contains(refused.body, "code="), "no authorization code for a free owner")
	grants, gerr := mcp.delegation_grants(&s, v.request.owner)
	testing.expect(t, gerr.code == .None && len(grants) == 0, "no grant row after a refused consent")
	testing.expect(t, fake.lookups >= 1)

	// The connections list (Settings) is not gated: a downgraded account can still
	// see and disconnect what it has.
	listed := mcp_delegation_connections_handler(&h, {method = "GET", path = MCP_OAUTH + "/connections", headers = mcp_http_headers(cookie, nil, h.origin)})
	testing.expect(t, listed.status != 402, "listing connections never asks for the plan")
}
