// Package budgets declares the Hub's per-owner budget resources (design Q0,
// section 8.1) and turns budget decisions into the Hub's refusal shape
// (section 9). The mechanism lives in lib/budget; this is the catalog.
//
// To add a quota to a feature, see docs/budgets.md ("How to add a quota").
package budgets

import "core:encoding/json"
import "core:fmt"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import budget "odin_test:lib/budget"
import metrics "odin_test:lib/metrics"

MIB :: 1024 * 1024
GIB :: 1024 * MIB

// Catalog holds the registry and a stable handle per declared resource.
// Built-in values are the "Built-in" column of section 8.1 (Hobbyist equals
// them); Free values are plan rows (migration budgets_001). Rates ship in
// observe; the socket caps and ws.connect (it bounds reconnect and eviction
// loops, Q0 4.3) are enforced (section 8.1). ws_user.global is the size of the
// user socket table (events.user_ws_bus_configure).
Catalog :: struct {
	reg:            budget.Registry,
	// HTTP (Q1)
	http_ip:        ^budget.Resource,
	http_user_read: ^budget.Resource,
	http_user_write: ^budget.Resource,
	http_agent:     ^budget.Resource,
	http_bridge:    ^budget.Resource,
	http_heavy:     ^budget.Resource,
	http_inflight:  ^budget.Resource,
	http_longpoll:  ^budget.Resource,
	http_tunnel:    ^budget.Resource,
	// WebSockets (ws_admit, budget_tunnel_admit)
	ws_user:        ^budget.Resource,
	ws_connect:     ^budget.Resource,
	ws_tool:        ^budget.Resource,
	ws_lsp:         ^budget.Resource,
	ws_stream_view: ^budget.Resource,
	ws_tunnel:      ^budget.Resource,
	ws_pane:        ^budget.Resource,
	ws_voice:       ^budget.Resource,
	// Byte streams and bridge frames (wired in Q3)
	bridge_frames:  ^budget.Resource,
	bridge_events:  ^budget.Resource,
	relay_bytes:    ^budget.Resource,
	tunnel_bytes:   ^budget.Resource,
	// Stored bytes per owner (Q6, section 8.5; storage.odin)
	storage_artifacts: ^budget.Resource,
	storage_content:   ^budget.Resource,
	usage_repo:        ^iface.Usage_Repository, // totals for the account usage list
	// Client IPs are resolved behind these proxies (X-Forwarded-For).
	trusted_cidrs:  []string,
	// Test builds: a request that ends unmetered fails loudly (section 3.2).
	strict_unmetered: bool,
	unmetered_seen:   int, // atomic; counted even without a metrics registry
}

// catalog_init declares every resource. Call once at startup, before
// apply_settings and before the first request.
catalog_init :: proc(c: ^Catalog, lookup: budget.Limit_Lookup = {}) {
	budget.registry_init(&c.reg)
	c.reg.lookup = lookup
	r := &c.reg
	// Not per user, so not plan-driven: a Hub setting.
	c.http_ip = budget.declare(r, {name = "http.ip", kind = .Rate, unit = "request", scope = .IP, rate = 10, burst = 60, mode = .Observe})
	c.http_user_read = budget.declare(r, {name = "http.user.read", kind = .Rate, unit = "request", scope = .Owner, rate = 50, burst = 200, mode = .Observe})
	c.http_user_write = budget.declare(r, {name = "http.user.write", kind = .Rate, unit = "request", scope = .Owner, rate = 20, burst = 60, mode = .Observe})
	c.http_agent = budget.declare(r, {name = "http.agent", kind = .Rate, unit = "request", scope = .Owner, rate = 100, burst = 300, mode = .Observe})
	c.http_bridge = budget.declare(r, {name = "http.bridge", kind = .Rate, unit = "request", scope = .Owner, rate = 50, burst = 200, mode = .Observe})
	c.http_heavy = budget.declare(r, {name = "http.heavy", kind = .Rate, unit = "request", scope = .Owner, rate = 2, burst = 10, mode = .Observe})
	c.http_inflight = budget.declare(r, {name = "http.inflight", kind = .Concurrency, unit = "request", scope = .Owner, max = 32, mode = .Observe})
	// Long-poll routes (class Long_Poll, budget_routes.odin) block by design for
	// up to a minute; they hold this slot instead of an http.inflight one, so a
	// few waiting agents cannot starve the owner's ordinary requests.
	c.http_longpoll = budget.declare(r, {name = "http.longpoll", kind = .Concurrency, unit = "request", scope = .Owner, max = 64, mode = .Observe})
	// Secret-link visitors are charged to the app owner: consider a separate
	// visitor bucket before enforcing (reviewer note on Q0).
	c.http_tunnel = budget.declare(r, {name = "http.tunnel", kind = .Rate, unit = "request", scope = .Owner, rate = 100, burst = 400, mode = .Observe})
	c.ws_user = budget.declare(r, {name = "ws.user", kind = .Concurrency, unit = "socket", scope = .Owner, max = 8, global = 256, on_full = .Evict_Oldest, mode = .Enforce})
	c.ws_connect = budget.declare(r, {name = "ws.connect", kind = .Rate, unit = "connect", scope = .Owner, rate = 1, burst = 60, mode = .Enforce})
	c.ws_tool = budget.declare(r, {name = "ws.tool", kind = .Concurrency, unit = "socket", scope = .Owner, max = 4, mode = .Enforce})
	c.ws_lsp = budget.declare(r, {name = "ws.lsp", kind = .Concurrency, unit = "socket", scope = .Owner, max = 16, mode = .Enforce})
	c.ws_stream_view = budget.declare(r, {name = "ws.stream_view", kind = .Concurrency, unit = "socket", scope = .Owner, max = 16, mode = .Enforce})
	c.ws_tunnel = budget.declare(r, {name = "ws.tunnel", kind = .Concurrency, unit = "stream", scope = .Owner, max = 64, mode = .Observe})
	// Today the max_concurrent_streams entitlement column; it moves to rows in M1
	// (section 8.4). Declared so the terminal stream route names a resource.
	c.ws_pane = budget.declare(r, {name = "ws.pane", kind = .Concurrency, unit = "socket", scope = .Owner, max = budget.UNLIMITED, mode = .Off, legacy = "max_concurrent_streams"})
	// Voice call sockets (added on main after Q0): the voice service already
	// allows one live call per audio focus. Named so the socket is admitted
	// through a resource; off until a value is chosen (Q2a).
	c.ws_voice = budget.declare(r, {name = "ws.voice", kind = .Concurrency, unit = "socket", scope = .Owner, max = budget.UNLIMITED, mode = .Off})
	// POST /api/v1/bridge/events, per Bridge (principal "bridge:<id>"): 60/min, burst 32.
	c.bridge_events = budget.declare(r, {name = "bridge.events", kind = .Rate, unit = "event", scope = .Owner, rate = 1, burst = 32, mode = .Enforce})
	c.bridge_frames = budget.declare(r, {name = "bridge.frames", kind = .Rate, unit = "frame", scope = .Owner, rate = 5000, burst = 20000, on_full = .Delay, mode = .Observe})
	c.relay_bytes = budget.declare(r, {name = "relay.bytes", kind = .Rate, unit = "byte", scope = .Owner, rate = 32 * MIB, burst = 64 * MIB, on_full = .Delay, mode = .Observe})
	c.tunnel_bytes = budget.declare(r, {name = "tunnel.bytes", kind = .Rate, unit = "byte", scope = .Owner, rate = 16 * MIB, burst = 32 * MIB, on_full = .Delay, mode = .Observe})
	// Storage (section 8.5). Totals are kept by triggers (account_usage). Both
	// ship in observe (decision 12): an operator enforces storage.artifacts with a
	// '*' row after reading the first reconcile totals. storage.content is never
	// checked on a write path: users cannot delete that data yet (decision 11).
	c.storage_artifacts = budget.declare(r, {name = "storage.artifacts", kind = .Stock, unit = "byte", scope = .Owner, max = 5 * GIB, mode = .Observe})
	c.storage_content = budget.declare(r, {name = "storage.content", kind = .Stock, unit = "byte", scope = .Owner, max = 1 * GIB, mode = .Observe})
}

// apply_settings applies HEIMDALL_BUDGETS_JSON (section 8.3). Startup only.
apply_settings :: proc(c: ^Catalog, raw: string) -> (bool, string) {
	if raw == "" do return true, ""
	return budget.apply_settings_json(&c.reg, raw)
}

metrics_init :: proc(c: ^Catalog, mreg: ^metrics.Registry) {
	budget.metrics_init(&c.reg, mreg)
}

catalog_destroy :: proc(c: ^Catalog) {
	budget.registry_destroy(&c.reg)
}

// invalidate_quotas is billing's on_quotas_invalidated hook.
invalidate_quotas :: proc(ctx: rawptr, user_id: string) {
	c := (^Catalog)(ctx)
	if c == nil do return
	budget.invalidate(&c.reg, user_id)
}

UPGRADE_PATH :: "/settings/account"

// refusal_error turns a refused decision into the Hub error (section 9):
//   - a rate: 429 rate_limited, retry_after_ms, the limit, and the plan label
//     and upgrade path when plan limits are on;
//   - a per-user cap on a Hub with plan limits: 402 plan_limit_reached;
//   - a per-user cap without plan limits, or a global ceiling: 429;
//   - migrated caps keep their status (409 conflict, 503 bridge_busy).
refusal_error :: proc(d: budget.Decision) -> domain.Domain_Error {
	r := d.resource
	if r == nil do return domain.domain_error(.Rate_Limited, "Too many requests.")
	name := budget.limit_name(d)
	switch r.refusal {
	case .Conflict:
		return domain.domain_error(.Conflict, fmt.tprintf("limit reached (%s: %d allowed)", name, d.allowed), details_json(d, name, false))
	case .Busy:
		return domain.domain_error(.Bridge_Busy, fmt.tprintf("capacity reached (%s); retry later", name), details_json(d, name, true))
	case .Default:
	}
	if r.kind != .Rate && d.plan_label != "" && !d.global {
		// Today's plan_limit_error body (domain/errors.odin) plus the unit, so a
		// storage refusal says its values are bytes (section 8.5).
		message := fmt.tprintf("%s plan limit reached (%s: %d allowed, %d current). Upgrade your plan to continue.", d.plan_label, name, d.allowed, d.current)
		return domain.domain_error(.Plan_Limit_Reached, message, details_json(d, name, false))
	}
	seconds := max((d.retry_after_ms + 999) / 1000, 1)
	unit := "second" if seconds == 1 else "seconds"
	message := fmt.tprintf("Too many requests. Retry in %d %s.", seconds, unit)
	if r.kind != .Rate do message = fmt.tprintf("Limit reached (%s: %d allowed). Retry in %d %s.", name, d.allowed, seconds, unit)
	return domain.domain_error(.Rate_Limited, message, details_json(d, name, true))
}

Refusal_Details :: struct {
	limit:          string `json:"limit"`,
	allowed:        int    `json:"allowed"`,
	current:        int    `json:"current"`,
	unit:           string `json:"unit"`,
	plan_label:     string `json:"plan_label,omitempty"`,
	upgrade_path:   string `json:"upgrade_path,omitempty"`,
	retry_after_ms: int    `json:"retry_after_ms,omitempty"`,
}

@(private)
details_json :: proc(d: budget.Decision, name: string, retry: bool) -> string {
	r := d.resource
	unit := r.unit
	if r.kind == .Rate do unit = fmt.tprintf("%s/s", r.unit)
	details := Refusal_Details{limit = name, allowed = d.allowed, current = d.current, unit = unit}
	// plan_label and upgrade_path only when plan limits are enabled.
	if d.plan_label != "" {
		details.plan_label = d.plan_label
		details.upgrade_path = UPGRADE_PATH
	}
	if retry do details.retry_after_ms = max(d.retry_after_ms, 1)
	encoded, err := json.marshal(details, allocator = context.temp_allocator)
	if err != nil do return ""
	return string(encoded)
}
