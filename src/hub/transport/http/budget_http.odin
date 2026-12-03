package http

import "core:fmt"
import "core:net"
import "core:sync"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import bridge_service "odin_test:hub/service/bridge"
import budgets "odin_test:hub/service/budgets"
import device_auth "odin_test:hub/service/device_auth"
import budget "odin_test:lib/budget"
import metrics "odin_test:lib/metrics"

// HTTP metering (design Q0, section 3). Two stages, no handler changes:
//
//   1. At dispatch (handle_client): open the budget scope with the client IP;
//      after the route is matched, refuse at once when that IP is in debt.
//      At the end of the request, charge http.ip only if no owner was charged:
//      signed-in traffic never spends IP budget.
//   2. In the auth helpers (require_auth and its siblings): set the owner and
//      take the bucket for the actor kind and route class, plus one
//      http.inflight slot (http.longpoll for a long-poll route). A refusal
//      returns through the helper's existing (ctx, false, Response) path.
//
// Every route is metered by default (budget_routes.odin): a request that ends
// without an owner charge and without an auth attempt, on a route that is not
// declared public or exempt, counts in heimdall_budget_unmetered_total{route}.

Budget_Http_Metrics :: struct {
	unmetered: ^metrics.Family, // {route}
}

budget_http_metrics: Budget_Http_Metrics

budget_http_metrics_init :: proc(reg: ^metrics.Registry) {
	if reg == nil do return
	budget_http_metrics.unmetered = metrics.new_counter(reg, "heimdall_budget_unmetered_total",
		"Requests that finished without an owner charge or auth attempt on a route not declared public or exempt. Must stay at zero.", {"route"})
}

// Dispatch labels for requests that never reach the router (section 3.2).
BUDGET_ROUTE_APP_HOST :: "app-host"
BUDGET_ROUTE_PREVIEW_ORIGIN :: "preview-origin"

// budget_request_begin opens the scope for one request on this thread.
budget_request_begin :: proc(c: ^budgets.Catalog, req: Request, long_lived := false) {
	if c == nil {
		// Lock scheduling still needs HTTP dispatch labelled anonymous.
		budget.scope_begin(nil, "", long_lived)
		return
	}
	client_ip := device_auth.resolve_client_ip(req.remote_addr, header_value(req.headers, "X-Forwarded-For"), c.trusted_cidrs)
	budget.scope_begin(c, client_ip, long_lived)
}

// budget_request_end closes the scope: charges http.ip when no owner paid,
// counts unmetered requests and releases the in-flight slot.
budget_request_end :: proc(c: ^budgets.Catalog) {
	s := budget.scope()
	// A scope that matched no route did no work: handle_client probes the
	// upgrade and raw routes before the plain dispatch, and a probe that falls
	// through must charge nothing (the plain dispatch opens its own scope).
	if c == nil || !s.active || s.ctx != rawptr(c) || s.route == "" {
		_ = budget.scope_end()
		return
	}
	if s.class != .Exempt && !s.owner_charged {
		budget.charge(c.http_ip, budget.ip(budget.scope_ip()))
		// App hosts and the preview origin charge the owner's http.tunnel in
		// tunnel_relay; their other answers (sign-in redirects, link refusals,
		// unknown apps) have no owner and are charged to the IP, not counted.
		pre_router := s.route == BUDGET_ROUTE_APP_HOST || s.route == BUDGET_ROUTE_PREVIEW_ORIGIN
		if s.class != .Public && !s.auth_attempted && s.route != ROUTE_UNMATCHED && !pre_router {
			if f := budget_http_metrics.unmetered; f != nil do metrics.counter_inc(metrics.with(f, s.route))
			sync.atomic_add(&c.unmetered_seen, 1)
			if c.strict_unmetered do panic(fmt.tprintf("budget: request on %q finished unmetered (no owner charge, no auth attempt); declare it public or exempt in budget_routes.odin", s.route))
		}
	}
	_ = budget.scope_end()
}

// router_dispatch_metered is the plain HTTP dispatch with its budget scope:
// what handle_client runs for every non-upgrade request (tests call it too).
router_dispatch_metered :: proc(router: ^Router, req: Request) -> (Response, string) {
	c := router.budgets if router != nil else nil
	budget_request_begin(c, req)
	defer budget_request_end(c)
	return router_dispatch_matched(router, req)
}

Long_Lived_Dispatch :: enum { Upgrade, Raw }

// router_dispatch_long_lived is handle_client's probe of the upgrade or raw
// routes, inside its own budget scope (no http.inflight: these hold their
// thread for hours). False means no route matched and nothing was charged.
router_dispatch_long_lived :: proc(router: ^Router, req: Request, client: net.TCP_Socket, kind: Long_Lived_Dispatch) -> bool {
	c := router.budgets if router != nil else nil
	budget_request_begin(c, req, long_lived = true)
	defer budget_request_end(c)
	switch kind {
	case .Upgrade: return router_dispatch_upgrade(router, req, client)
	case .Raw: return router_dispatch_raw_upgrade(router, req, client)
	}
	return false
}

// budget_pre_router handles the dispatches that never reach the router (app
// hosts, the preview origin): label the scope and refuse an IP in debt.
budget_pre_router :: proc(c: ^budgets.Catalog, label: string, req: Request, client: net.TCP_Socket) -> bool {
	ok, refusal := budget_route_matched(c, .Unset, label, req.request_id)
	if !ok do write_http_response(client, refusal)
	return ok
}

// budget_route_matched records the class and refuses an IP in debt. Exempt
// routes (liveness) answer even when the Hub is saturated.
budget_route_matched :: proc(c: ^budgets.Catalog, class: budget.Route_Class, route: string, request_id: string) -> (bool, Response) {
	if c == nil || !budget.scope_active() do return true, {}
	budget.scope_set_class(class, route)
	if class == .Exempt do return true, {}
	d := budget.peek(c.http_ip, budget.ip(budget.scope_ip()))
	if !d.ok do return false, respond_error(budgets.refusal_error(d), request_id)
	return true, {}
}

// budget_auth_attempted marks that an auth helper ran, before it resolves the
// credential: a failed sign-in is still "metered" (it is charged to the IP).
budget_auth_attempted :: proc() {
	if budget.scope_active() do budget.scope().auth_attempted = true
}

budget_actor :: proc(ctx: contracts.Auth_Context) -> budget.Actor {
	#partial switch ctx.kind {
	case .Instance_Token:
		return .Agent
	case .Bridge_Token, .Enrollment_Token:
		// A bridge credential relaying an agent call carries the instance.
		return .Agent if ctx.agent_instance_id != "" else .Bridge
	case .Internal_User:
		return .System
	}
	return .User
}

// budget_charge_owner is stage 2: called by every auth helper on success.
budget_charge_owner :: proc(ctx: contracts.Auth_Context, req: Request) -> (bool, Response) {
	s := budget.scope()
	if !s.active do return true, {}
	s.auth_attempted = true
	c := (^budgets.Catalog)(s.ctx)
	if ctx.user_id == "" || s.owner_charged do return true, {}
	actor := budget_actor(ctx)
	if actor == .System do return true, {}
	budget.scope_set_owner(ctx.user_id, actor)
	if c == nil do return true, {}
	class := s.class
	if class == .Unset do class = budget_default_class(req.method)
	// Public and exempt routes are not charged to the owner; public ones pay
	// with the IP at the end of the request.
	if class == .Public || class == .Exempt do return true, {}
	s.owner_charged = true
	p := budget.owner(budget.scope_owner())
	bucket: ^budget.Resource
	switch actor {
	case .Agent: bucket = c.http_agent
	case .Bridge: bucket = c.http_bridge
	case .User, .Visitor, .Unknown, .System:
		// Heavy is charged in addition to the method's own class (Q0 3.2);
		// a long-poll is charged to the method's own class.
		rw := budget_default_class(req.method) if class == .Heavy || class == .Long_Poll else class
		bucket = c.http_user_read if rw == .Read else c.http_user_write
	}
	if d := budget.take(bucket, p); !d.ok do return false, respond_error(budgets.refusal_error(d), req.request_id)
	if class == .Heavy {
		if d := budget.take(c.http_heavy, p); !d.ok do return false, respond_error(budgets.refusal_error(d), req.request_id)
	}
	// Upgraded and tunnelled connections hold their thread for hours; they are
	// bounded by their socket resources, not by http.inflight. Long-poll routes
	// wait by design: they take an http.longpoll slot instead, so they never
	// fill the owner's http.inflight. scope_end releases either lease.
	if !s.long_lived && !s.inflight.held {
		slot := c.http_longpoll if class == .Long_Poll else c.http_inflight
		lease, d := budget.acquire(slot, p)
		if !d.ok do return false, respond_error(budgets.refusal_error(d), req.request_id)
		s.inflight = lease
	}
	return true, {}
}

budget_default_class :: proc(method: string) -> budget.Route_Class {
	if method == "GET" || method == "HEAD" do return .Read
	return .Write
}

// require_bridge_bearer is the auth helper of the bridge-only routes that take a
// bare bridge bearer token (bootstrap, blobs, self-revoke, update catalog, bot
// switch): it verifies the token and charges the bridge's owner (http.bridge).
require_bridge_bearer :: proc(h: ^Bridge_Handlers, req: Request) -> (contracts.Auth_Context, bool, Response) {
	budget_auth_attempted()
	token, token_ok := bearer_token(req)
	if !token_ok do return {}, false, respond_error(domain.domain_error(.Unauthenticated, "bridge bearer token is required"), req.request_id)
	auth, ok, err := bridge_service.verify_bridge_token(h.bridges, token)
	if !ok do return {}, false, respond_error(err, req.request_id)
	if charged, refusal := budget_charge_owner(auth, req); !charged do return {}, false, refusal
	return auth, true, {}
}
