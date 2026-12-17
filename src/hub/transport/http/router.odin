package http

import "core:net"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import budgets "odin_test:hub/service/budgets"
import budget "odin_test:lib/budget"

Handler_Proc :: proc(ctx: rawptr, req: Request) -> Response
Upgrade_Handler_Proc :: proc(ctx: rawptr, req: Request, client: net.TCP_Socket)

Request :: struct {
	hook_token: string `json:"-"`, // Private ingress credential; never log Request.
 hook_redacted: bool,
 method:     string,
	path:       string,
	query:      string,
	// Exact HTTP request target, including an empty '?' and original percent encoding.
	raw_target: string,
	body:       string,
	request_id: string,
	remote_addr: string,
	headers:    []contracts.HTTP_Header,
}

Route :: struct {
	method:  string,
	path:    string,
	ctx:     rawptr,
	handler: Handler_Proc,
	// Which bucket a request is charged to (budget_routes.odin); assigned at
	// router_add from the method unless the override table names the route.
	budget_class: budget.Route_Class,
}

Upgrade_Route :: struct {
	method:  string,
	path:    string,
	ctx:     rawptr,
	handler: Upgrade_Handler_Proc,
	// raw=false (default): dispatched only for Upgrade: websocket requests (WS-gated).
	// raw=true: dispatched for ALL request methods — use for raw-socket handlers that
	// must also handle plain HTTP (e.g. the preview tunnel proxy).
	raw:     bool,
	// The budget resource that admits this socket or tunnel (budget_routes.odin).
	budget_resource: string,
}

Router :: struct {
	routes: [dynamic]Route,
	upgrade_routes: [dynamic]Upgrade_Route,
	// Per-owner budgets; nil disables metering (isolated tests).
	budgets: ^budgets.Catalog,
}

new_router :: proc() -> Router {
	return Router{routes = make([dynamic]Route), upgrade_routes = make([dynamic]Upgrade_Route)}
}

router_free :: proc(router: ^Router) {
	for route in router.routes {
		delete(route.method)
		delete(route.path)
	}
	delete(router.routes)
	for route in router.upgrade_routes { delete(route.method); delete(route.path) }
	delete(router.upgrade_routes)
}

router_add :: proc(router: ^Router, method, path: string, ctx: rawptr, handler: Handler_Proc) {
	append(&router.routes, Route{method = strings.clone(method), path = strings.clone(path), ctx = ctx, handler = handler, budget_class = route_budget_class(method, path)})
}

router_add_upgrade :: proc(router: ^Router, method, path: string, ctx: rawptr, handler: Upgrade_Handler_Proc) {
	append(&router.upgrade_routes, Upgrade_Route{method = strings.clone(method), path = strings.clone(path), ctx = ctx, handler = handler, raw = false, budget_resource = upgrade_route_budget_resource(method, path)})
}

// router_add_raw_upgrade registers a raw-socket route that is dispatched for ALL request
// methods, not just WebSocket upgrades.  Use this when the handler must serve plain HTTP
// requests as well as (future) WS upgrades on the same path.
router_add_raw_upgrade :: proc(router: ^Router, method, path: string, ctx: rawptr, handler: Upgrade_Handler_Proc) {
	append(&router.upgrade_routes, Upgrade_Route{method = strings.clone(method), path = strings.clone(path), ctx = ctx, handler = handler, raw = true, budget_resource = upgrade_route_budget_resource(method, path)})
}

route_matches :: proc(pattern, path: string) -> bool {
	if pattern == path do return true
	// Trailing /** matches any number of remaining path segments.
	if strings.has_suffix(pattern, "/**") {
		prefix := pattern[:len(pattern) - 3]
		if strings.has_prefix(path, prefix) && (len(path) == len(prefix) || path[len(prefix)] == '/') do return true
	}
	pattern_parts := strings.split(pattern, "/")
	defer delete(pattern_parts)
	path_parts := strings.split(path, "/")
	defer delete(path_parts)
	if len(pattern_parts) != len(path_parts) do return false
	for part, i in pattern_parts {
		if part == "*" do continue
		if part != path_parts[i] do return false
	}
	return true
}

// router_dispatch_upgrade handles WebSocket-gated upgrade routes (raw=false).
// Called only when the request carries Upgrade: websocket.
router_dispatch_upgrade :: proc(router: ^Router, req: Request, client: net.TCP_Socket) -> bool {
 safe := event_webhook_redact(req)
 return router_dispatch_upgrade_safe(router,safe,client)
}
router_dispatch_upgrade_safe :: proc(router: ^Router, req: Request, client: net.TCP_Socket) -> bool {
	if router == nil || !strings.has_prefix(req.path, contracts.API_V1_BASE_PATH) do return false
	for route in router.upgrade_routes {
		if !route.raw && (route.method == req.method || route.method == "ANY") && route.handler != nil && route_matches(route.path, req.path) {
			if !budget_upgrade_matched(router, route, req, client) do return true
			route.handler(route.ctx, req, client)
			return true
		}
	}
	return false
}

// router_dispatch_raw_upgrade handles raw-socket routes (raw=true) for ALL request methods.
// Called unconditionally; the heap allocator must be set by the caller before this call.
router_dispatch_raw_upgrade :: proc(router: ^Router, req: Request, client: net.TCP_Socket) -> bool {
 safe := event_webhook_redact(req)
 return router_dispatch_raw_upgrade_safe(router,safe,client)
}
router_dispatch_raw_upgrade_safe :: proc(router: ^Router, req: Request, client: net.TCP_Socket) -> bool {
	if router == nil || !strings.has_prefix(req.path, contracts.API_V1_BASE_PATH) do return false
	for route in router.upgrade_routes {
		if route.raw && (route.method == req.method || route.method == "ANY") && route.handler != nil && route_matches(route.path, req.path) {
			if !budget_upgrade_matched(router, route, req, client) do return true
			route.handler(route.ctx, req, client)
			return true
		}
	}
	return false
}

router_dispatch :: proc(router: ^Router, req: Request) -> Response {
	resp, _ := router_dispatch_matched(router, req)
	return resp
}

// ROUTE_UNMATCHED is the `route` label used for every request that did not
// match a registered pattern (incl. non-/api/v1 paths). The raw request path is
// NEVER used as a label: it is attacker-controlled and unbounded.
ROUTE_UNMATCHED :: "unmatched"

// router_dispatch_matched is router_dispatch plus the matched route PATTERN
// (e.g. "/api/v1/bridges/*/heartbeat"), for the HTTP metrics `route` label.
router_dispatch_matched :: proc(router: ^Router, req: Request) -> (Response, string) {
 safe := event_webhook_redact(req)
 return router_dispatch_matched_safe(router,safe)
}
router_dispatch_matched_safe :: proc(router: ^Router, req: Request) -> (Response, string) {
	if router == nil {
		return respond_error(domain.domain_error(.Internal_Error, "router is not configured"), req.request_id), ROUTE_UNMATCHED
	}
	// Non-/api/v1 paths are CLOSED except exact GET-only MCP discovery metadata
	// paths, whose handlers are registered only by the opt-in synthetic probe.
	// There was previously an
	// allowlist escape hatch here (PUBLIC_PAGE_PATHS, admitting /policy and /toc
	// for Google's OAuth consent-screen verifier); the legal pages now live as
	// static files on www.brolabs.ai/heimdall/{toc,privacy} and the allowlist,
	// its handlers, and the pages were removed with them.
	//
	// Do not reintroduce a non-/api/v1 route without reading this: anything
	// admitted here bypasses the /api/v1 prefix gate, and the handlers behind it
	// were deliberately unauthenticated. Re-adding one widens the hub's
	// anonymous surface and is a security-significant change, not a routing
	// convenience. The two upgrade dispatchers above keep their own
	// unconditional /api/v1 gate regardless.
	//
	// The optional static Web UI (--static-ui-dir, static_ui.odin) is NOT an
	// exception to this gate: it is not a route, runs in handle_client only
	// after this returns ROUTE_UNMATCHED, and serves files only, never a handler.
	if !strings.has_prefix(req.path, contracts.API_V1_BASE_PATH) && !(req.method == "GET" && mcp_discovery_path(req.path)) {
		budget.scope_set_class(.Unset, ROUTE_UNMATCHED)
		return respond_error(domain.domain_error(.Not_Found, "route not found"), req.request_id), ROUTE_UNMATCHED
	}
	for route in router.routes {
		if (route.method == req.method || route.method == "ANY") && route.handler != nil && route_matches(route.path, req.path) {
			if ok, refusal := budget_route_matched(router.budgets, route.budget_class, route.path, req.request_id); !ok do return refusal, route.path
			return route.handler(route.ctx, req), route.path
		}
	}
	budget.scope_set_class(.Unset, ROUTE_UNMATCHED)
	return respond_error(domain.domain_error(.Not_Found, "route not found"), req.request_id), ROUTE_UNMATCHED
}

router_add_streams :: proc(router: ^Router, h: ^Bridge_Handlers, tickets: ^User_WS_Ticket_Store) {
	h.stream_tickets = tickets
	router_add(router, "GET", STREAM_API_PATH + "/*/secure-forms", h, stream_secure_forms_handler)
	router_add(router, "GET", STREAM_API_PATH, h, stream_list_handler)
	router_add(router, "GET", STREAM_API_PATH + "/*", h, stream_metadata_handler)
	router_add_upgrade(router, "GET", STREAM_API_PATH + "/*/view", h, stream_view_handler)
}

router_add_secure_forms :: proc(router: ^Router, h: ^Bridge_Handlers) {
	router_add(router, "GET", contracts.SECURE_FORM_API_PATH, h, secure_form_http_handler)
	router_add(router, "GET", contracts.SECURE_FORM_API_PATH + "/*", h, secure_form_http_handler)
	router_add(router, "POST", contracts.SECURE_FORM_API_PATH + "/*/submit", h, secure_form_http_handler)
	router_add(router, "POST", contracts.SECURE_FORM_API_PATH + "/*/decline", h, secure_form_http_handler)
}

// budget_upgrade_matched records the matched upgrade or raw route on the scope
// and refuses an IP in debt with a plain 429 before the handler takes the socket.
budget_upgrade_matched :: proc(router: ^Router, route: Upgrade_Route, req: Request, client: net.TCP_Socket) -> bool {
	ok, refusal := budget_route_matched(router.budgets, route_budget_class(route.method, route.path), route.path, req.request_id)
	if !ok do write_http_response(client, refusal)
	return ok
}
