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
import budgets "odin_test:hub/service/budgets"
import events "odin_test:hub/service/events"
import project_service "odin_test:hub/service/project"
import api_http "odin_test:hub/transport/http"
import budget "odin_test:lib/budget"
import metrics "odin_test:lib/metrics"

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
		if entry.class == .Exempt || entry.class == .Long_Poll do testing.expectf(t, strings.trim_space(entry.reason) != "", "%v route %s %s needs a reason", entry.class, entry.method, entry.path)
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

// lp2: long-poll routes (class Long_Poll) hold an http.longpoll slot, never an
// http.inflight one, and still pay the owner's rate bucket. A full
// http.inflight refuses a normal request while a long-poll is still admitted.
@(test)
test_budget_long_poll_routes_skip_http_inflight :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, ok := budget_test_graph(t, &graph, "longpoll")
	defer _ = os.remove(db_path)
	if !ok do return
	defer app.shutdown_graph(&graph)
	b := &graph.budgets
	testing.expect_value(t, b.http_longpoll.mode, budget.Mode.Observe)
	testing.expect_value(t, b.http_longpoll.max, 64)

	// Both long-polls are classed on the router itself.
	long_polls := 0
	for route in graph.router.routes {
		is_long_poll := route.method == "POST" && (route.path == "/api/v1/agent-actions/events/next" || route.path == "/api/v1/voice/providers/*/test")
		if is_long_poll do long_polls += 1
		testing.expectf(t, (route.budget_class == .Long_Poll) == is_long_poll, "%s %s has budget class %v", route.method, route.path, route.budget_class)
	}
	testing.expect_value(t, long_polls, 2)

	// Enforce small caps; one write token and no refill.
	b.http_inflight.mode, b.http_inflight.max = .Enforce, 2
	b.http_longpoll.mode, b.http_longpoll.max = .Enforce, 1
	b.http_user_write.mode, b.http_user_write.rate, b.http_user_write.burst = .Enforce, 0, 1
	addr := "198.51.100.60"
	probe :: proc(graph: ^app.App_Graph, headers: []contracts.HTTP_Header, addr: string) -> api_http.Response {
		resp, _ := api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "POST", path = "/api/v1/voice/providers/vp_missing/test", body = "{}", request_id = "req_probe", remote_addr = addr, headers = headers})
		return resp
	}

	// alice's http.inflight is full: a normal request is refused, a long-poll is not.
	alice := hub_test_user_headers(&graph, "alice")
	p := budget.owner("alice")
	held: [2]budget.Lease
	for &lease in held {
		d: budget.Decision
		lease, d = budget.acquire(b.http_inflight, p)
		testing.expect(t, d.ok)
	}
	me, _ := api_http.router_dispatch_metered(&graph.router, api_http.Request{method = "GET", path = "/api/v1/me", request_id = "req_me", remote_addr = addr, headers = alice[:]})
	testing.expect_value(t, me.status, 429)
	testing.expect(t, strings.contains(me.body, `"limit":"http.inflight"`), me.body)
	first := probe(&graph, alice[:], addr)
	testing.expect(t, first.status != 429, first.body)
	testing.expect(t, first.status >= 400, "the probe of an unknown provider fails after the charge")
	// The slot came back on the error path; http.inflight was never touched.
	testing.expect_value(t, budget.usage(b.http_longpoll, p), 0)
	testing.expect_value(t, budget.usage(b.http_inflight, p), 2)
	// The long-poll paid its rate bucket: the second one is refused by it.
	testing.expect(t, !budget.peek(b.http_user_write, p).ok, "the long-poll took http.user.write")
	second := probe(&graph, alice[:], addr)
	testing.expect_value(t, second.status, 429)
	testing.expect(t, strings.contains(second.body, `"limit":"http.user.write"`), second.body)
	for &lease in held do budget.release(&lease)

	// bob's http.longpoll is full: the long-poll is refused by it.
	bob := hub_test_user_headers(&graph, "bob")
	q := budget.owner("bob")
	waiting, d := budget.acquire(b.http_longpoll, q)
	testing.expect(t, d.ok)
	refused := probe(&graph, bob[:], addr)
	testing.expect_value(t, refused.status, 429)
	testing.expect(t, strings.contains(refused.body, `"limit":"http.longpoll"`), refused.body)
	testing.expect_value(t, budget.usage(b.http_longpoll, q), 1)
	testing.expect_value(t, budget.usage(b.http_inflight, q), 0)
	budget.release(&waiting)
	testing.expect(t, !budget.scope_active())

	// A request that never reaches scope_end (the thread unwound on a client
	// disconnect) gives its slot back when the thread's next scope opens.
	carol := contracts.Auth_Context{kind = .Session, user_id = "carol"}
	r := budget.owner("carol")
	req := api_http.Request{method = "POST", path = "/api/v1/agent-actions/events/next", request_id = "req_abandoned", remote_addr = addr}
	api_http.budget_request_begin(b, req)
	budget.scope_set_class(.Long_Poll, "/api/v1/agent-actions/events/next")
	charged, _ := api_http.budget_charge_owner(carol, req)
	testing.expect(t, charged)
	testing.expect_value(t, budget.usage(b.http_longpoll, r), 1)
	testing.expect_value(t, budget.usage(b.http_inflight, r), 0)
	api_http.budget_request_begin(b, req)
	testing.expect_value(t, budget.usage(b.http_longpoll, r), 0)
	api_http.budget_request_end(b)
	testing.expect(t, !budget.scope_active())
}

// lp2: http.longpoll is configurable like every resource: HEIMDALL_BUDGETS_JSON
// sets the Hub default, and a plan_quotas row (through billing's lookup) the
// account's value.
@(test)
test_budget_http_longpoll_is_configurable :: proc(t: ^testing.T) {
	c: budgets.Catalog
	budgets.catalog_init(&c)
	defer budgets.catalog_destroy(&c)
	ok, msg := budgets.apply_settings(&c, `{"http.longpoll": {"max": 16, "mode": "enforce"}}`)
	testing.expect(t, ok, msg)
	testing.expect_value(t, c.http_longpoll.max, 16)
	testing.expect_value(t, c.http_longpoll.mode, budget.Mode.Enforce)

	lookup :: proc(ctx: rawptr, owner: string) -> ([]budget.Quota_Row, string, i64, bool) {
		rows := make([]budget.Quota_Row, 1, context.temp_allocator)
		rows[0] = {.Hub, "http.longpoll", `{"max": 3, "mode": "enforce"}`}
		return rows, "", 0, true
	}
	d: budgets.Catalog
	budgets.catalog_init(&d, budget.Limit_Lookup{lookup = lookup})
	defer budgets.catalog_destroy(&d)
	limit, mode := budget.stock_limit(d.http_longpoll, budget.owner("alice"))
	testing.expect_value(t, limit, 3)
	testing.expect_value(t, mode, budget.Mode.Enforce)
}

// Voice WS 401 loop (chain_18ee9c8d1598161e): an expired or invalid ?ticket= on a
// user WebSocket upgrade is a failed sign-in charged to the IP, never an unmetered
// request; browser voice sockets authenticate with the session cookie and
// expected_user, exactly like /api/v1/user-ws.
@(test)
test_budget_user_ws_invalid_ticket_is_metered_and_cookie_auth_gates_expected_user :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, ok := budget_test_graph(t, &graph, "wsticket")
	defer _ = os.remove(db_path)
	if !ok do return
	defer app.shutdown_graph(&graph)
	graph.budgets.http_ip.mode = .Off

	listener, listen_err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, listen_err == nil, "listen_tcp must succeed")
	if listen_err != nil do return
	defer net.close(listener)
	bound, _ := net.bound_endpoint(listener)
	browser, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = bound.port})
	testing.expect(t, dial_err == nil, "dial_tcp must succeed")
	if dial_err != nil do return
	defer net.close(browser)
	hub_sock, _, accept_err := net.accept_tcp(listener)
	testing.expect(t, accept_err == nil, "accept_tcp must succeed")
	if accept_err != nil do return
	defer net.close(hub_sock)

	upgrade_headers := []contracts.HTTP_Header{{name = "Upgrade", value = "websocket"}, {name = "Sec-WebSocket-Key", value = "dGhlIHNhbXBsZSBub25jZQ=="}}
	for path in ([]string{"/api/v1/voice/sessions/vc_18eea004995a35d0", "/api/v1/user-ws"}) {
		before := sync.atomic_load(&graph.budgets.unmetered_seen)
		req := api_http.Request{method = "GET", path = path, query = "device_id=tab&epoch=1&ticket=uwst_expired", request_id = "req_ws_ticket", remote_addr = "192.0.2.40", headers = upgrade_headers}
		matched := api_http.router_dispatch_long_lived(&graph.router, req, hub_sock, .Upgrade)
		testing.expectf(t, matched, "%s is an upgrade route", path)
		buf: [512]u8
		n, _ := net.recv_tcp(browser, buf[:])
		reply := string(buf[:n])
		testing.expectf(t, strings.has_prefix(reply, "HTTP/1.1 401"), "%s: expired ticket is refused with 401, got %q", path, reply)
		testing.expectf(t, strings.contains(reply, "websocket ticket is invalid or expired"), "%s: refusal names the ticket, got %q", path, reply)
		testing.expectf(t, sync.atomic_load(&graph.budgets.unmetered_seen) == before, "%s: invalid ticket counted as unmetered", path)
		testing.expect(t, !budget.scope_active(), "the scope is closed after the upgrade probe")
	}

	// Cookie auth on the voice path: the session cookie authenticates, and
	// expected_user must name the signed-in user (REQ-SWFIX-STALE-1).
	alice := hub_test_user_headers(&graph, "alice")
	voice := "/api/v1/voice/sessions/vc_18eea004995a35d0"
	principal, authed, _ := api_http.user_ws_authenticate(&graph.user_handlers, api_http.Request{method = "GET", path = voice, query = "device_id=tab&epoch=1&expected_user=alice", request_id = "req_ws_cookie", headers = alice[:]})
	testing.expect(t, authed, "session cookie + matching expected_user authenticates the voice socket")
	testing.expect_value(t, principal.user_id, "alice")
	testing.expect_value(t, principal.kind, contracts.Auth_Kind.Session)
	_, mismatched, refusal := api_http.user_ws_authenticate(&graph.user_handlers, api_http.Request{method = "GET", path = voice, query = "device_id=tab&epoch=1&expected_user=bob", request_id = "req_ws_cookie_mismatch", headers = alice[:]})
	testing.expect(t, !mismatched, "expected_user for another account is refused")
	testing.expect(t, strings.contains(refusal.body, "signed-in account changed"), refusal.body)
	_, anonymous, _ := api_http.user_ws_authenticate(&graph.user_handlers, api_http.Request{method = "GET", path = voice, query = "device_id=tab&epoch=1&expected_user=alice", request_id = "req_ws_anon"})
	testing.expect(t, !anonymous, "no cookie and no ticket is refused")
}

@(private = "file")
User_WS_Route :: struct {
	path, kind: string,
}

// Every user-facing WebSocket upgrade authenticates through user_ws_authenticate_with:
// an invalid ?ticket= is a metered failed sign-in counted as auth_failed for its kind,
// no credential is refused, and the session cookie works with ?expected_user= gating
// (REQ-SWFIX-STALE-1). Dispatched through the real router over loopback.
@(test)
test_budget_user_ws_routes_share_cookie_and_ticket_auth :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	app.init_metrics()
	graph: app.App_Graph
	db_path, ok := budget_test_graph(t, &graph, "wsroutes")
	defer _ = os.remove(db_path)
	if !ok do return
	defer app.shutdown_graph(&graph)
	graph.budgets.http_ip.mode = .Off

	listener, listen_err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, listen_err == nil, "listen_tcp must succeed")
	if listen_err != nil do return
	defer net.close(listener)
	bound, _ := net.bound_endpoint(listener)
	browser, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = bound.port})
	testing.expect(t, dial_err == nil, "dial_tcp must succeed")
	if dial_err != nil do return
	defer net.close(browser)
	hub_sock, _, accept_err := net.accept_tcp(listener)
	testing.expect(t, accept_err == nil, "accept_tcp must succeed")
	if accept_err != nil do return
	defer net.close(hub_sock)

	routes := []User_WS_Route{
		{"/api/v1/user-ws", project_service.WS_KIND_USER},
		{"/api/v1/voice/sessions/vc_18eea004995a35d0", project_service.WS_KIND_VOICE},
		{"/api/v1/browser/sessions/bs_x/view", project_service.WS_KIND_BROWSER_VIEW},
		{"/api/v1/lsp/main/stream", project_service.WS_KIND_LSP},
		{"/api/v1/streams/st_x/view", project_service.WS_KIND_STREAM_VIEW},
		{"/api/v1/agent-instances/inst_x/stream", project_service.WS_KIND_AGENT_STREAM},
		{"/api/v1/shells/sh_x/stream", project_service.WS_KIND_SHELL},
		{"/api/v1/tool-activity/stream", project_service.WS_KIND_TOOL},
	}
	with_key := []contracts.HTTP_Header{{name = "Upgrade", value = "websocket"}, {name = "Sec-WebSocket-Key", value = "dGhlIHNhbXBsZSBub25jZQ=="}}
	alice := hub_test_user_headers(&graph, "alice")
	// No Sec-WebSocket-Key on the cookie probes: an authenticated request stops at a
	// route-specific refusal (missing key, experiment off, not found) instead of upgrading.
	cookie := []contracts.HTTP_Header{{name = "Upgrade", value = "websocket"}, alice[0]}

	dispatch :: proc(t: ^testing.T, graph: ^app.App_Graph, hub_sock, browser: net.TCP_Socket, path, query: string, headers: []contracts.HTTP_Header) -> string {
		req := api_http.Request{method = "GET", path = path, query = query, request_id = "req_ws_routes", remote_addr = "192.0.2.41", headers = headers}
		matched := api_http.router_dispatch_long_lived(&graph.router, req, hub_sock, .Upgrade)
		testing.expectf(t, matched, "%s is an upgrade route", path)
		testing.expect(t, !budget.scope_active(), "the scope is closed after the upgrade probe")
		if !matched do return ""
		buf: [2048]u8
		n, _ := net.recv_tcp(browser, buf[:])
		return strings.clone(string(buf[:n]))
	}

	for route in routes {
		// Invalid ticket: 401, metered (no unmetered count), auth_failed for its kind.
		rejected := metrics.with(project_service.fleet_metrics.ws_connections_total, route.kind, "auth_failed")
		rejected_before := metrics.counter_value(rejected)
		before := sync.atomic_load(&graph.budgets.unmetered_seen)
		reply := dispatch(t, &graph, hub_sock, browser, route.path, "device_id=tab&epoch=1&ticket=uwst_expired", with_key)
		testing.expectf(t, strings.has_prefix(reply, "HTTP/1.1 401"), "%s: invalid ticket is refused with 401, got %q", route.path, reply)
		testing.expectf(t, strings.contains(reply, "websocket ticket is invalid or expired"), "%s: refusal names the ticket, got %q", route.path, reply)
		testing.expectf(t, sync.atomic_load(&graph.budgets.unmetered_seen) == before, "%s: invalid ticket counted as unmetered", route.path)
		testing.expectf(t, metrics.counter_value(rejected) - rejected_before == 1, "%s: auth_failed counted once for kind %s", route.path, route.kind)

		// No credential at all: 401 and metered.
		before = sync.atomic_load(&graph.budgets.unmetered_seen)
		reply = dispatch(t, &graph, hub_sock, browser, route.path, "device_id=tab&epoch=1", with_key)
		testing.expectf(t, strings.has_prefix(reply, "HTTP/1.1 401"), "%s: anonymous upgrade is refused with 401, got %q", route.path, reply)
		testing.expectf(t, sync.atomic_load(&graph.budgets.unmetered_seen) == before, "%s: anonymous upgrade counted as unmetered", route.path)

		// Session cookie naming another account: 409 account_mismatch.
		reply = dispatch(t, &graph, hub_sock, browser, route.path, "device_id=tab&epoch=1&expected_user=bob", cookie)
		testing.expectf(t, strings.has_prefix(reply, "HTTP/1.1 409") && strings.contains(reply, "signed-in account changed"), "%s: expected_user mismatch is refused, got %q", route.path, reply)

		// Session cookie for the signed-in account: authenticated (past 401/account_mismatch).
		reply = dispatch(t, &graph, hub_sock, browser, route.path, "device_id=tab&epoch=1&expected_user=alice", cookie)
		testing.expectf(t, strings.has_prefix(reply, "HTTP/1.1 4") && !strings.has_prefix(reply, "HTTP/1.1 401") && !strings.contains(reply, "signed-in account changed"), "%s: cookie + matching expected_user authenticates, got %q", route.path, reply)
	}
}
