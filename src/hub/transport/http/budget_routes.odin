package http

import budget "odin_test:lib/budget"

// The only place a route can leave the default budget class (design Q0 3.2).
//
// router_add assigns `read` to GET and HEAD and `write` to every other method,
// so a new route is metered the moment it is added. An entry here changes that:
//   heavy  - also charged to http.heavy (search relay, file and VCS relay, uploads)
//   public - no sign-in: charged to http.ip only
//   exempt - charged to nothing; needs a reason
//   long_poll - blocks by design (a long-poll, a slow probe): charged to its
//            rate bucket as usual, but holds an http.longpoll slot instead of
//            an http.inflight one; needs a reason
// `path` is a route pattern; a trailing "/**" covers every route below it, and
// method "*" covers every method. The first matching entry wins. The router
// test (test_budget_route_table_every_route_is_metered, src/hub/budget_http_test.odin) checks that every entry matches a registered route,
// every exempt and long-poll entry has a reason, and every route either authenticates or is
// listed here as public or exempt.
Route_Budget :: struct {
	method: string,
	path:   string,
	class:  budget.Route_Class,
	reason: string,
}

ROUTE_BUDGET_OVERRIDES := [?]Route_Budget{
	// Exempt: must answer when the Hub is saturated.
	{"GET", "/api/v1/health", .Exempt, "liveness probe; must answer when the Hub is saturated"},

	// Long-poll: wait by design; http.longpoll instead of http.inflight.
	{"POST", "/api/v1/agent-actions/events/next", .Long_Poll, "event inbox long-poll: waits up to wait_ms (30 s) for the next event"},
	{"POST", "/api/v1/voice/providers/*/test", .Long_Poll, "voice provider probe: waits on the bridge's connect and request timeouts, up to 60 s"},

	// Heavy: search relay, file and VCS relay, artifact upload.
	{"GET", "/api/v1/search", .Heavy, ""},
	{"POST", "/api/v1/task-chains/search/relay", .Heavy, ""},
	{"POST", "/api/v1/artifacts", .Heavy, ""},
	{"POST", "/api/v1/artifacts/*/versions", .Heavy, ""}, // a new version is a full upload
	{"*", "/api/v1/projects/*/fs/**", .Heavy, ""},
	{"*", "/api/v1/projects/*/fs", .Heavy, ""},
	{"*", "/api/v1/projects/*/vcs/**", .Heavy, ""},
	{"*", "/api/v1/task-chains/*/directories/*/fs/**", .Heavy, ""},
	{"*", "/api/v1/task-chains/*/directories/*/fs", .Heavy, ""},
	{"*", "/api/v1/task-chains/*/directories/*/vcs/**", .Heavy, ""},
	{"*", "/api/v1/agent-instances/*/fs/**", .Heavy, ""},
	{"*", "/api/v1/agent-instances/*/fs", .Heavy, ""},
	{"*", "/api/v1/bridges/*/fs/**", .Heavy, ""},
	{"*", "/api/v1/bridges/*/fs", .Heavy, ""},

	// Public: no sign-in, charged to the client IP (and their own limiters).
	// Only routes that carry no credential; signed-in routes under the same
	// prefixes (device/approve, device/pair-salts) keep their default class.
	{"GET", "/api/v1/auth/config", .Public, ""},
	{"GET", "/api/v1/auth/login", .Public, ""},
	{"GET", "/api/v1/auth/callback", .Public, ""},
	{"POST", "/api/v1/device/authorize", .Public, ""},
	{"GET", "/api/v1/device", .Public, ""},
	{"GET", "/api/v1/device/add", .Public, ""},
	{"POST", "/api/v1/device/verify", .Public, ""},
	{"POST", "/api/v1/device/token", .Public, ""},
	// The one-time join code is the credential (docs/plans/external-agents.md 11.2).
	{"POST", "/api/v1/external-seats/join", .Public, ""},
	// Signed in, but with no single owner to charge: charged to the IP.
	{"GET", "/api/v1/auth/sessions", .Public, "session ring: reads every account signed in on this browser, no single owner"},
	{"POST", "/api/v1/auth/switch", .Public, "session ring: moves between accounts signed in on this browser, no single owner"},
	{"POST", "/api/v1/auth/logout", .Public, "session ring: may sign out several accounts, no single owner"},
	{"POST", "/api/v1/device/bridge-refresh", .Public, "the refresh credential names no owner before rotation, and refusing after rotation would strand the bridge's new token"},
	{"POST", "/api/v1/billing/paddle/webhook", .Public, ""},
	{"POST", "/api/v1/forge/github/webhook", .Public, ""},
	// C3.2: a cloud container whose state does not decrypt has no credential; the boot
	// token of its current start is checked by the handler.
	{"POST", "/api/v1/remote-bridge/report", .Public, ""},
	{"*", "/api/v1/channels/whatsapp/webhook", .Public, ""},
	{"*", "/api/v1/hooks/**", .Public, ""},
	{"GET", "/api/v1/push/vapid-public-key", .Public, ""},
	{"GET", "/api/v1/app-auth/start", .Public, ""},
	{"GET", "/api/v1/preview-auth/start", .Public, ""},
}

// Upgrade and raw routes hold a socket or a tunnel for a long time; each names
// the resource that admits it (declared in the catalog). Browser sockets take it
// in ws_admit (budget_ws.odin), tunnels in budget_tunnel_admit, and the bridge
// socket meters its frames in the bridge read loop (Q3).
Upgrade_Budget :: struct {
	method:   string,
	path:     string,
	resource: string,
}

UPGRADE_ROUTE_BUDGETS := [?]Upgrade_Budget{
	{"GET", "/api/v1/user-ws", "ws.user"},
	// An agent's terminal stream is a pane (shell_session_attach), not a screencast view.
	{"GET", "/api/v1/agent-instances/*/stream", "ws.pane"},
	{"GET", "/api/v1/bridge-ws", "bridge.frames"},
	{"GET", "/api/v1/tool-activity/stream", "ws.tool"},
	{"GET", "/api/v1/shells/*/stream", "ws.pane"},
	{"GET", "/api/v1/lsp/*/stream", "ws.lsp"},
	{"ANY", "/api/v1/preview/**", "ws.tunnel"},
	{"GET", "/api/v1/streams/*/view", "ws.stream_view"},
	// The shared-browser viewer admits with ws_admit(.Stream_View).
	{"GET", "/api/v1/browser/sessions/*/view", "ws.stream_view"},
	{"GET", "/api/v1/voice/sessions/*", "ws.voice"},
}

route_budget_override :: proc(method, path: string) -> (Route_Budget, bool) {
	for entry in ROUTE_BUDGET_OVERRIDES {
		if entry.method != "*" && entry.method != method do continue
		if route_matches(entry.path, path) do return entry, true
	}
	return {}, false
}

route_budget_class :: proc(method, path: string) -> budget.Route_Class {
	if entry, found := route_budget_override(method, path); found do return entry.class
	return budget_default_class(method)
}

upgrade_route_budget_resource :: proc(method, path: string) -> string {
	for entry in UPGRADE_ROUTE_BUDGETS {
		if entry.method == method && entry.path == path do return entry.resource
	}
	return ""
}
