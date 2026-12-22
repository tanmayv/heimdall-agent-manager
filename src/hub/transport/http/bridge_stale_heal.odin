package http

import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import project_service "odin_test:hub/service/project"

// Stale-online self-heal (REQ-CONN-4). bridges.status is moved to offline only by
// a live disconnect (bridge_ws_disconnect). A Hub restart or crash, a retired
// connection or a failed commit skips that path and leaves the row online forever
// (dawnstar, 2026-12-12). The reaper repairs such rows here, through the SAME
// offline cascade a live disconnect runs (bridge_offline_persist), so the durable
// status, the instances and the UI events cannot diverge between the two paths.

// bridge_online_is_stale is the pure decision: the row says online, no live
// connection backs it, and the bridge has not been heard from for stale_ms.
// last_seen_at is refreshed on every current-generation heartbeat and frozen by a
// disconnect, so it is the absence clock (see bridge_service.bridge_absence_marker).
// An empty or unparseable last_seen_at, or one in the future (clock skew), is NOT
// stale: the predicate already reports such a bridge disconnected, and guessing
// would run the cascade on evidence we could not read.
bridge_online_is_stale :: proc(bridge: domain.Bridge, live: bool, now_ms, stale_ms: i64) -> bool {
	if live || bridge.status != .Online do return false
	seen_ms, ok := platform.rfc3339_to_unix_ms(bridge.last_seen_at)
	if !ok do return false
	return now_ms - seen_ms >= stale_ms
}

@(private = "file")
Stale_Heal_Guard :: struct {
	now_ms, stale_ms: i64,
}

// bridge_heal_stale_online runs the offline cascade for one bridge if it is still
// stale when re-read inside the unit of work. The re-read and the registry check
// share the UoW that runtime admission also takes, so a reconnect either commits
// first (live: skipped) or after (it sets online again over our offline).
// Returns whether the row was moved to offline.
bridge_heal_stale_online :: proc(h: ^Bridge_Handlers, bridge_id: string, now_ms, stale_ms: i64) -> bool {
	if h == nil || h.bridges == nil || h.bridges.repo == nil do return false
	guard := Stale_Heal_Guard{now_ms, stale_ms}
	bridge, changed, cleared, committed := bridge_offline_persist(h, bridge_id, proc(h: ^Bridge_Handlers, bridge_id: string, ctx: rawptr) -> bool {
		g := (^Stale_Heal_Guard)(ctx)
		row, found, err := iface.bridge_get_bridge(h.bridges.repo, bridge_id)
		if !found || err.code != .None do return false
		defer domain.bridge_destroy(&row)
		live := project_service.bridge_runtime_registry_has_live(h.bridge_runtime_registry, bridge_id)
		return bridge_online_is_stale(row, live, g.now_ms, g.stale_ms)
	}, &guard)
	defer domain.bridge_destroy(&bridge)
	defer domain.agent_instances_destroy(cleared)
	if !committed do return false
	bridge_offline_notify_terminal(h, bridge_id, cleared, true)
	bridge_offline_publish(h, bridge_id, bridge, changed, cleared)
	bridge_remote_lifecycle_sync(h, bridge_id, .Disconnect)
	return changed
}

// bridge_heal_stale_online_all walks every owner's bridges and heals the stale
// online ones. Returns how many rows moved to offline. Every heap allocation is
// freed: the caller is the reaper's process-scoped thread.
bridge_heal_stale_online_all :: proc(h: ^Bridge_Handlers, now_ms, stale_ms: i64) -> int {
	if h == nil || h.bridges == nil || h.bridges.repo == nil || h.bridges.repo.list_owners == nil do return 0
	repo := h.bridges.repo
	owners, err := repo.list_owners(repo.ctx)
	defer {
		for owner in owners do delete(owner)
		delete(owners)
	}
	if err.code != .None do return 0
	healed := 0
	for owner in owners {
		bridges, list_err := iface.bridge_list_by_owner(repo, domain.User_ID(owner))
		if list_err.code != .None do continue
		for &bridge in bridges {
			// Cheap pre-filter outside the UoW; the guard re-checks inside it.
			live := project_service.bridge_runtime_registry_has_live(h.bridge_runtime_registry, bridge.bridge_id)
			if bridge_online_is_stale(bridge, live, now_ms, stale_ms) && bridge_heal_stale_online(h, bridge.bridge_id, now_ms, stale_ms) do healed += 1
			domain.bridge_destroy(&bridge)
		}
		delete(bridges)
	}
	return healed
}
