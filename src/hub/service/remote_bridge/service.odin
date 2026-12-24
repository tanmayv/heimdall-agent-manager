// Remote bridge lifecycle (C1, REQ-CLD-1/2): one per user, the ham-bridge in a
// per-user cloud container that the hub starts and stops on demand.
//
//   disabled ──enable+enrol──▶ sleeping ──start──▶ starting ──hello──▶ connected
//                                 ▲  ▲                  │                 │
//                                 │  └──── stopped ── draining ◀── idle ──┘
//   any state ─▶ needs_reenroll (lost or stale state) ─▶ sleeping (re-enrolled)
//   any state ─▶ disabled (the owner switches it off)
//
// ALLOWED_TRANSITIONS is the single list in Odin; migration 395 holds the same list
// for its guard trigger, and a test keeps the two equal. Every transition is one
// compare-and-set statement whose audit row a trigger writes.
package remote_bridge

import "core:sync"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import events "odin_test:hub/service/events"

Transition :: struct {
	from, to: domain.Remote_Bridge_State,
}

ALLOWED_TRANSITIONS :: [?]Transition{
	{.Disabled, .Sleeping},
	{.Sleeping, .Starting}, {.Sleeping, .Connected}, {.Sleeping, .Needs_Reenroll}, {.Sleeping, .Disabled},
	{.Starting, .Connected}, {.Starting, .Sleeping}, {.Starting, .Needs_Reenroll}, {.Starting, .Disabled},
	{.Connected, .Draining}, {.Connected, .Sleeping}, {.Connected, .Needs_Reenroll}, {.Connected, .Disabled},
	{.Draining, .Sleeping}, {.Draining, .Connected}, {.Draining, .Needs_Reenroll}, {.Draining, .Disabled},
	{.Needs_Reenroll, .Sleeping}, {.Needs_Reenroll, .Disabled},
}

transition_allowed :: proc(from, to: domain.Remote_Bridge_State) -> bool {
	for t in ALLOWED_TRANSITIONS do if t.from == from && t.to == to do return true
	return false
}

// RESOURCE is the resource_changed name UI subscribers listen on.
RESOURCE :: "remote_bridge"

Service :: struct {
	repo:  ^iface.Remote_Bridge_Repository,
	clock: ^platform.Clock,
	bus:   ^events.User_Event_Bus, // optional
	// Liveness source for sync_with_liveness (the runtime registry in production;
	// set with with_live_check). Without one, liveness syncs are no-ops.
	live:     Live_Check,
	live_ctx: rawptr,
	// Serializes liveness syncs so each reads liveness and moves the record as one step.
	sync_mu:  sync.Mutex,
	// Told after every committed transition (placement re-evaluates tasks on the
	// bridge, C1.4). Must not run inside a unit of work: transitions never do.
	on_changed:     proc(ctx: rawptr),
	on_changed_ctx: rawptr,
	// Start on demand (start.odin): owner -> the state_version its in-flight kick wrote
	// (0 while reserved). Heap-owned, guarded by start_mu.
	start_mu:        sync.Mutex,
	in_flight:       map[string]i64,
	start_spawn:     Start_Spawn, // nil: a new thread per kick
	start_spawn_ctx: rawptr,
	// Admission (admission.odin): nil answers ok (C4.1); tests install a refusal.
	admission_check: Admission_Check,
	admission_ctx:   rawptr,
	hold_clear:      Hold_Clear, // nil: clear_hold is a no-op (until C5.2)
	hold_clear_ctx:  rawptr,
	// The owner's plan entitlements (admission's plan check). Zero value: no lookup,
	// every owner allowed (domain.lookup_entitlements answers unlimited).
	entitlements:    domain.Entitlement_Lookup,
	// Worker status reads (status.odin): owner -> the times (unix ms) of its reads in
	// the last minute. Heap-owned (requests run on per-request arenas), guarded by
	// status_mu.
	status_mu:    sync.Mutex,
	status_reads: map[string][dynamic]i64,
	// Keepalive (keepalive.odin): owner -> when (unix ms) its last keepalive read was
	// made. Heap-owned, guarded by keepalive_mu.
	keepalive_mu: sync.Mutex,
	keepalive_at: map[string]i64,
	// Enable's rate limit (enable.odin): owner -> the times (unix ms) of its Enable
	// calls in the last hour. Heap-owned, guarded by enable_mu.
	enable_mu:    sync.Mutex,
	enable_calls: map[string][dynamic]i64,
}

with_on_changed :: proc(svc: ^Service, hook: proc(ctx: rawptr), ctx: rawptr) {
	svc.on_changed = hook
	svc.on_changed_ctx = ctx
}

with_live_check :: proc(svc: ^Service, live: Live_Check, ctx: rawptr) {
	svc.live = live
	svc.live_ctx = ctx
}

new_service :: proc(repo: ^iface.Remote_Bridge_Repository, clock: ^platform.Clock, bus: ^events.User_Event_Bus = nil) -> Service {
	return Service{repo = repo, clock = clock, bus = bus}
}

// get returns the owner's record, creating it as 'disabled' on first use.
get :: proc(svc: ^Service, owner: domain.User_ID) -> (domain.Remote_Bridge, domain.Domain_Error) {
	return iface.remote_bridge_ensure(svc.repo, owner, platform.clock_now(svc.clock))
}

Transition_Request :: struct {
	owner:      domain.User_ID,
	to:         domain.Remote_Bridge_State,
	reason:     string,
	actor_kind: domain.Remote_Bridge_Actor_Kind,
	actor_id:   string,
	last_error: string,
	bridge_id:  string, // set with this transition (enrolment); '' keeps the current one
	// When non-zero, the transition applies only from this exact version (callers
	// that decided on a state they read). Zero: from whatever the current state is,
	// still compare-and-set against the version just read.
	expected_version: i64,
	// Skip the on_changed hook (liveness syncs: the hello/disconnect paths already
	// re-run placement themselves, and the caller may hold sync_mu).
	quiet: bool,
}

// transition moves the owner's record to req.to. Refused (Validation_Failed, nothing
// written) when the move is not allowed from the current state; Conflict when the
// record changed since the caller's expected_version (or since it was read). A move
// to the current state is a no-op that writes nothing.
transition :: proc(svc: ^Service, req: Transition_Request) -> (domain.Remote_Bridge, domain.Domain_Error) {
	current, err := get(svc, req.owner)
	if err.code != .None do return {}, err
	if req.expected_version != 0 && current.state_version != req.expected_version {
		return current, domain.domain_error(.Conflict, "the remote bridge changed; reload and retry")
	}
	if current.state == req.to && req.bridge_id == "" do return current, {}
	if !transition_allowed(current.state, req.to) {
		return current, domain.domain_error(.Validation_Failed, "remote bridge cannot move from that state to the requested one")
	}
	row, changed, terr := iface.remote_bridge_transition(svc.repo, domain.Remote_Bridge_Change{
		owner_user_id = req.owner, expected_state = current.state, expected_version = current.state_version,
		to_state = req.to, reason = req.reason, actor_kind = req.actor_kind, actor_id = req.actor_id,
		last_error = req.last_error, bridge_id = req.bridge_id, now = platform.clock_now(svc.clock),
	})
	if terr.code != .None do return current, terr
	if !changed do return row, domain.domain_error(.Conflict, "the remote bridge changed; reload and retry")
	if svc.bus != nil {
		events.publish_resource_changed(svc.bus, string(req.owner), RESOURCE, string(req.owner), "state_changed", "{}")
	}
	if svc.on_changed != nil && !req.quiet do svc.on_changed(svc.on_changed_ctx)
	return row, {}
}
