package main

import natstest "odin_test:lib/natstest"

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import app "odin_test:hub/app"
import events "odin_test:hub/service/events"
import api_http "odin_test:hub/transport/http"
import budget "odin_test:lib/budget"

@(private = "file")
budget_test_graph :: proc(t: ^testing.T, graph: ^app.App_Graph, name: string) -> (db_path: string, ok: bool) {
	db_path = fmt.tprintf("/tmp/heimdall-hub-test-budget-%s-%d.db", name, os.get_pid())
	_ = os.remove(db_path)
	built, msg := app.build_graph(graph, app.Hub_Config{
		nats_url = natstest.testing_url(t),
		database_path = db_path,
		migrations_dir = "src/hub/repository/sqlite/migrations",
		auto_provision_users = true,
		paddle_environment = "sandbox",
	})
	testing.expect(t, built, msg)
	return db_path, built
}

// concrete_path turns a route pattern into a path it matches.
@(private = "file")
concrete_path :: proc(pattern: string) -> string {
	p, _ := strings.replace_all(pattern, "/**", "/x", context.temp_allocator)
	p, _ = strings.replace_all(p, "/*", "/x", context.temp_allocator)
	return p
}

@(private = "file")
SWEEP_BODY :: `{"path":"a","file":"a","content":"a","message":"m","files":[{"path":"a","content":"a"}]}`

// Design Q0 section 3.2: every route is metered by default. A route either
// reaches an auth helper (which charges its owner, or the IP when the sign-in
// fails) or is declared public or exempt in budget_routes.odin.
@(test)
test_budget_route_table_every_route_is_metered :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, ok := budget_test_graph(t, &graph, "routes")
	defer _ = os.remove(db_path)
	if !ok do return
	defer app.shutdown_graph(&graph)
	router := &graph.router
	testing.expect(t, router.budgets == &graph.budgets, "the router carries the budget catalog")

	// Every override names a registered route; every exemption has a reason.
	for entry in api_http.ROUTE_BUDGET_OVERRIDES {
		matched := false
		for route in router.routes {
			if (entry.method == "*" || entry.method == route.method) && api_http.route_matches(entry.path, route.path) { matched = true; break }
		}
		testing.expectf(t, matched, "override %s %s matches no registered route", entry.method, entry.path)
		if entry.class == .Exempt do testing.expectf(t, strings.trim_space(entry.reason) != "", "exempt route %s %s needs a reason", entry.method, entry.path)
	}
	// Every upgrade and raw route names a declared resource.
	for route in router.upgrade_routes {
		testing.expectf(t, route.budget_resource != "", "upgrade route %s %s names no budget resource (UPGRADE_ROUTE_BUDGETS)", route.method, route.path)
		if route.budget_resource != "" do testing.expectf(t, budget.find(&graph.budgets.reg, route.budget_resource) != nil, "upgrade route %s %s names undeclared resource %q", route.method, route.path, route.budget_resource)
	}
	// The user socket table is sized from ws.user's global ceiling (Q2a, Q0 4.4).
	testing.expect_value(t, events.user_ws_bus_slots(&graph.event_bus), graph.budgets.ws_user.global)
	for entry in api_http.UPGRADE_ROUTE_BUDGETS {
		found := false
		for route in router.upgrade_routes do if route.method == entry.method && route.path == entry.path do found = true
		testing.expectf(t, found, "UPGRADE_ROUTE_BUDGETS entry %s %s matches no upgrade route", entry.method, entry.path)
	}

	// Dispatch every plain route without credentials: none may end unmetered.
	// The IP bucket is turned off so the sweep itself is never refused.
	graph.budgets.http_ip.mode = .Off
	// Strict: an unmetered request panics with its route (Q0 3.2, test builds).
	graph.budgets.strict_unmetered = true
	unmetered := make([dynamic]string, context.temp_allocator)
	for route in router.routes {
		method := route.method
		if method == "ANY" do method = "GET"
		before := sync.atomic_load(&graph.budgets.unmetered_seen)
		// A body that passes the usual field checks, so handlers that validate
		// before they authenticate still reach their auth helper.
		resp, _ := api_http.router_dispatch_metered(router, api_http.Request{method = method, path = concrete_path(route.path), body = SWEEP_BODY, request_id = "req_budget_sweep", remote_addr = "192.0.2.10"})
		_ = resp
		if sync.atomic_load(&graph.budgets.unmetered_seen) != before do append(&unmetered, fmt.tprintf("%s %s", route.method, route.path))
		testing.expect(t, !budget.scope_active(), "the scope is closed after every request")
	}
	for entry in unmetered do testing.expectf(t, false, "route finished unmetered (authenticate first, or declare it public/exempt): %s", entry)
	testing.expect_value(t, len(unmetered), 0)

	graph.budgets.strict_unmetered = false

	// The guard itself: a route whose handler never authenticates is caught,
	// and the request is charged to the IP instead.
	api_http.router_add(router, "GET", "/api/v1/budget-test/forgot-auth", nil, proc(ctx: rawptr, req: api_http.Request) -> api_http.Response {
		return api_http.Response{status = 200, body = "{}"}
	})
	graph.budgets.http_ip.mode = .Enforce
	before := sync.atomic_load(&graph.budgets.unmetered_seen)
	_, _ = api_http.router_dispatch_metered(router, api_http.Request{method = "GET", path = "/api/v1/budget-test/forgot-auth", request_id = "req_forgot", remote_addr = "192.0.2.11"})
	testing.expect_value(t, sync.atomic_load(&graph.budgets.unmetered_seen), before + 1)
	top := budget.top_json(&graph.budgets.reg, 100)
	testing.expect(t, strings.contains(top, `"principal":"i:192.0.2.11","used":1`), top)

	// App hosts and the preview origin are not counted until Q2a meters them.
	for label in ([]string{api_http.BUDGET_ROUTE_APP_HOST, api_http.BUDGET_ROUTE_PREVIEW_ORIGIN}) {
		before = sync.atomic_load(&graph.budgets.unmetered_seen)
		api_http.budget_request_begin(&graph.budgets, api_http.Request{remote_addr = "192.0.2.12"}, long_lived = true)
		budget.scope_set_class(.Unset, label)
		api_http.budget_request_end(&graph.budgets)
		testing.expectf(t, sync.atomic_load(&graph.budgets.unmetered_seen) == before, "%s counted as unmetered", label)
	}
}

Refusal_Body :: struct {
	error: struct {
		code:           string,
		class:          string,
		retry_after_ms: int,
		details:        struct {
			limit:          string,
			allowed:        int,
			current:        int,
			unit:           string,
			plan_label:     string,
			upgrade_path:   string,
			retry_after_ms: int,
		},
	},
}

@(private = "file")
header :: proc(resp: api_http.Response, name: string) -> string {
	for h in resp.headers do if strings.equal_fold(h.name, name) do return h.value
	return ""
}

// Section 9: a rate refusal is 429 rate_limited with Retry-After and the
// resource in the details; signed-in traffic never spends the IP budget; an IP
// in debt is refused before the handler; exempt routes still answer.
@(test)
test_budget_http_refusal_shape_and_ip_charging :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, ok := budget_test_graph(t, &graph, "refusal")
	defer _ = os.remove(db_path)
	if !ok do return
	defer app.shutdown_graph(&graph)
	b := &graph.budgets
	// Enforce small buckets (rates ship in observe; a '*' row or the startup
	// settings switch them; here the declarations are edited directly).
	b.http_user_write.mode, b.http_user_write.rate, b.http_user_write.burst = .Enforce, 0.5, 1
	b.http_ip.mode, b.http_ip.rate, b.http_ip.burst = .Enforce, 0.001, 2
	alice := hub_test_user_headers(&graph, "alice")
	addr := "198.51.100.7"

	// Signed-in reads never spend http.ip (burst 2): five in a row pass stage 1.
	for _ in 0 ..< 5 {
		resp, _ := api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "GET", path = "/api/v1/me", request_id = "req_me", remote_addr = addr, headers = alice[:]})
		testing.expect_value(t, resp.status, 200)
	}
	testing.expect(t, budget.peek(b.http_ip, budget.ip(addr)).ok, "the IP bucket is untouched by signed-in traffic")

	// http.user.write burst 1: the second write is refused with the full shape.
	write :: proc(graph: ^app.App_Graph, headers: []contracts.HTTP_Header, addr: string) -> api_http.Response {
		resp, _ := api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "POST", path = "/api/v1/me/ws-ticket", body = "{}", request_id = "req_ticket", remote_addr = addr, headers = headers})
		return resp
	}
	first := write(&graph, alice[:], addr)
	testing.expect(t, first.status != 429, first.body)
	second := write(&graph, alice[:], addr)
	testing.expect_value(t, second.status, 429)
	testing.expect_value(t, header(second, "Retry-After"), "2")
	body: Refusal_Body
	testing.expect(t, json.unmarshal_string(second.body, &body) == nil, second.body)
	testing.expect_value(t, body.error.code, "rate_limited")
	testing.expect_value(t, body.error.class, "retriable")
	testing.expect_value(t, body.error.retry_after_ms, 2000)
	testing.expect_value(t, body.error.details.limit, "http.user.write")
	testing.expect_value(t, body.error.details.unit, "request/s")
	testing.expect_value(t, body.error.details.allowed, 1)
	testing.expect_value(t, body.error.details.retry_after_ms, 2000)
	// No plan limits on this Hub: no plan to upgrade, so no label or upgrade path.
	testing.expect_value(t, body.error.details.plan_label, "")
	testing.expect_value(t, body.error.details.upgrade_path, "")
	// Reads are a separate bucket: the UI keeps working while writes wait.
	me, _ := api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "GET", path = "/api/v1/me", request_id = "req_me", remote_addr = addr, headers = alice[:]})
	testing.expect_value(t, me.status, 200)

	// Anonymous requests (failed sign-ins) spend the IP budget; once it is in
	// debt, stage 1 refuses before any handler runs.
	anon := "203.0.113.9"
	for _ in 0 ..< 2 {
		resp, _ := api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "GET", path = "/api/v1/me", request_id = "req_anon", remote_addr = anon})
		testing.expect_value(t, resp.status, 401)
	}
	refused, _ := api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "GET", path = "/api/v1/me", request_id = "req_anon", remote_addr = anon})
	testing.expect_value(t, refused.status, 429)
	testing.expect(t, strings.contains(refused.body, `"limit":"http.ip"`), refused.body)
	// Exempt: liveness answers even for an IP in debt.
	health, _ := api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "GET", path = "/api/v1/health", request_id = "req_health", remote_addr = anon})
	testing.expect_value(t, health.status, 200)
	// Another address is unaffected.
	other, _ := api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "GET", path = "/api/v1/me", request_id = "req_other", remote_addr = "203.0.113.10"})
	testing.expect_value(t, other.status, 401)
	testing.expect(t, !budget.scope_active())
}

// Observe mode (how every rate ships): nothing is refused, would_refuse is counted.
@(test)
test_budget_http_observe_mode_refuses_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, ok := budget_test_graph(t, &graph, "observe")
	defer _ = os.remove(db_path)
	if !ok do return
	defer app.shutdown_graph(&graph)
	b := &graph.budgets
	testing.expect_value(t, b.http_user_read.mode, budget.Mode.Observe)
	b.http_user_read.rate, b.http_user_read.burst = 0.001, 1
	alice := hub_test_user_headers(&graph, "alice")
	for _ in 0 ..< 5 {
		resp, _ := api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "GET", path = "/api/v1/me", request_id = "req_me", remote_addr = "198.51.100.8", headers = alice[:]})
		testing.expect_value(t, resp.status, 200)
	}
	top := budget.top_json(&b.reg, 10)
	testing.expect(t, strings.contains(top, `"used":1,"refused":4`), top)
}

// handle_client's sequence (server.odin): probe the upgrade routes (for an
// Upgrade request) and the raw routes, each in its own scope, then the plain
// dispatch. Probes that match nothing must charge nothing.
@(private = "file")
dispatch_like_handle_client :: proc(router: ^api_http.Router, req: api_http.Request, upgrade := false) -> api_http.Response {
	client := net.TCP_Socket(0) // never touched: no upgrade or raw route matches these paths
	if upgrade && api_http.router_dispatch_long_lived(router, req, client, .Upgrade) do return {}
	if api_http.router_dispatch_long_lived(router, req, client, .Raw) do return {}
	resp, _ := api_http.router_dispatch_metered(router, req)
	return resp
}

// Review finding (attempt 1): the probe scopes charged http.ip on every request.
@(test)
test_budget_handle_client_probes_charge_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, ok := budget_test_graph(t, &graph, "probes")
	defer _ = os.remove(db_path)
	if !ok do return
	defer app.shutdown_graph(&graph)
	b := &graph.budgets
	// One token and no refill: a single stray charge would show.
	b.http_ip.mode, b.http_ip.rate, b.http_ip.burst = .Enforce, 0, 1
	alice := hub_test_user_headers(&graph, "alice")
	addr := "198.51.100.20"
	for upgrade in ([]bool{false, true, false}) {
		me := dispatch_like_handle_client(&graph.router, api_http.Request{method = "GET", path = "/api/v1/me", request_id = "req_me", remote_addr = addr, headers = alice[:]}, upgrade)
		testing.expect_value(t, me.status, 200)
		health := dispatch_like_handle_client(&graph.router, api_http.Request{method = "GET", path = "/api/v1/health", request_id = "req_health", remote_addr = addr}, upgrade)
		testing.expect_value(t, health.status, 200)
	}
	testing.expect(t, budget.peek(b.http_ip, budget.ip(addr)).ok, "signed-in and exempt requests left the IP bucket untouched")
	testing.expect(t, !budget.scope_active())
	// An anonymous request pays once, not once per probe.
	anon := "203.0.113.30"
	first := dispatch_like_handle_client(&graph.router, api_http.Request{method = "GET", path = "/api/v1/me", request_id = "req_anon", remote_addr = anon}, true)
	testing.expect_value(t, first.status, 401)
	top := budget.top_json(&b.reg, 100)
	testing.expect(t, strings.contains(top, `"principal":"i:203.0.113.30","used":1,`), top)
	second := dispatch_like_handle_client(&graph.router, api_http.Request{method = "GET", path = "/api/v1/me", request_id = "req_anon", remote_addr = anon})
	testing.expect_value(t, second.status, 429)
}

// Review round 2: heavy is charged on top of the method's own class, and a
// signed-in route under /api/v1/device is charged to its owner, not the IP.
@(test)
test_budget_heavy_get_and_signed_in_device_routes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, ok := budget_test_graph(t, &graph, "heavy")
	defer _ = os.remove(db_path)
	if !ok do return
	defer app.shutdown_graph(&graph)
	b := &graph.budgets
	// One token each, no refill, enforcing: one charge empties a bucket.
	for r in ([]^budget.Resource{b.http_user_read, b.http_user_write, b.http_heavy, b.http_ip}) {
		r.mode, r.rate, r.burst = .Enforce, 0, 1
	}
	alice := hub_test_user_headers(&graph, "alice")
	addr := "198.51.100.40"
	p := budget.owner("alice")
	_, _ = api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "GET", path = "/api/v1/search", query = "q=x", request_id = "req_search", remote_addr = addr, headers = alice[:]})
	testing.expect(t, !budget.peek(b.http_user_read, p).ok, "a heavy GET takes http.user.read")
	testing.expect(t, !budget.peek(b.http_heavy, p).ok, "and http.heavy")
	testing.expect(t, budget.peek(b.http_user_write, p).ok, "and leaves http.user.write untouched")

	bob := hub_test_user_headers(&graph, "bob")
	_, _ = api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "POST", path = "/api/v1/device/approve", body = `{"user_code":"ABCD-EFGH"}`, request_id = "req_approve", remote_addr = addr, headers = bob[:]})
	testing.expect(t, !budget.peek(b.http_user_write, budget.owner("bob")).ok, "device/approve is charged to its signed-in owner")
	testing.expect(t, budget.peek(b.http_ip, budget.ip(addr)).ok, "and not to the IP")
	// The anonymous device flow still pays with the IP.
	_, _ = api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "POST", path = "/api/v1/device/authorize", body = "{}", request_id = "req_authorize", remote_addr = addr})
	testing.expect(t, !budget.peek(b.http_ip, budget.ip(addr)).ok, "device/authorize is public: charged to the IP")
}
