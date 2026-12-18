package http

import "core:sync"
import "core:testing"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import events "odin_test:hub/service/events"
import project "odin_test:hub/service/project"

STALE_HEAL_TEST_MS :: i64(90_000)

// REQ-CONN-4 decision table: only a stored-online row with no live
// connection whose last_seen_at is at least stale_ms old is stale.
@(test)
test_bridge_online_is_stale_decision :: proc(t: ^testing.T) {
	seen := "2026-12-12T16:57:58Z"
	seen_ms, ok := platform.rfc3339_to_unix_ms(seen)
	if !testing.expect(t, ok) do return
	online := domain.Bridge{bridge_id = "brg", status = .Online, last_seen_at = seen}
	testing.expect(t, bridge_online_is_stale(online, false, seen_ms + STALE_HEAL_TEST_MS, STALE_HEAL_TEST_MS), "exactly 90 s unheard: stale")
	testing.expect(t, bridge_online_is_stale(online, false, seen_ms + 3 * 86_400_000, STALE_HEAL_TEST_MS), "days unheard (dawnstar): stale")
	testing.expect(t, !bridge_online_is_stale(online, false, seen_ms + STALE_HEAL_TEST_MS - 1, STALE_HEAL_TEST_MS), "seen < 90 s ago: not stale")
	testing.expect(t, !bridge_online_is_stale(online, true, seen_ms + 3 * 86_400_000, STALE_HEAL_TEST_MS), "live connection: never stale")
	testing.expect(t, !bridge_online_is_stale(online, false, seen_ms - 60_000, STALE_HEAL_TEST_MS), "future-dated last_seen_at: not stale")
	offline := online; offline.status = .Offline
	testing.expect(t, !bridge_online_is_stale(offline, false, seen_ms + 3 * 86_400_000, STALE_HEAL_TEST_MS), "already offline")
	revoked := online; revoked.status = .Revoked
	testing.expect(t, !bridge_online_is_stale(revoked, false, seen_ms + 3 * 86_400_000, STALE_HEAL_TEST_MS), "revoked")
	unparseable := online; unparseable.last_seen_at = ""
	testing.expect(t, !bridge_online_is_stale(unparseable, false, seen_ms + 3 * 86_400_000, STALE_HEAL_TEST_MS), "empty last_seen_at")
}

@(private = "file")
stale_heal_row :: proc(f: ^Runtime_Persist_Test) -> (status: domain.Bridge_Status, seen_ms: i64, runtime_status: string) {
	row, found, _ := iface.bridge_get_bridge(&f.fixture.br_repo, f.fixture.bridge_pin)
	defer domain.bridge_destroy(&row)
	if !found do return .Revoked, 0, ""
	seen_ms, _ = platform.rfc3339_to_unix_ms(row.last_seen_at)
	inst, got, _ := iface.agent_get_instance(&f.fixture.ag_repo, f.fixture.instance_id)
	defer domain.agent_instance_destroy(&inst)
	if got do runtime_status = string_clone_temp(inst.runtime_status)
	return row.status, seen_ms, runtime_status
}

@(private = "file")
string_clone_temp :: proc(s: string) -> string {
	b := make([]u8, len(s), context.temp_allocator)
	copy(b, s)
	return string(b)
}

// A live bridge is left alone no matter how old its last_seen_at reads, and the
// sweep returns nothing to heal.
@(test)
test_stale_heal_leaves_live_bridge_unchanged :: proc(t: ^testing.T) {
	f := runtime_persist_test_open(t)
	defer runtime_persist_test_close(f)
	status, seen_ms, runtime_before := stale_heal_row(f)
	if !testing.expect(t, status == .Online && seen_ms > 0) do return
	far := seen_ms + 3 * 86_400_000
	testing.expect(t, !bridge_heal_stale_online(&f.handlers, f.fixture.bridge_pin, far, STALE_HEAL_TEST_MS))
	testing.expect_value(t, bridge_heal_stale_online_all(&f.handlers, far, STALE_HEAL_TEST_MS), 0)
	after, _, runtime_after := stale_heal_row(f)
	testing.expect(t, after == .Online, "live bridge stays online")
	testing.expect_value(t, runtime_after, runtime_before)
}

// The dawnstar case: the registry lost the connection but the disconnect cascade
// never ran (Hub restart, retired connection, failed commit). A bridge seen less
// than 90 s ago is left for its reconnect; past 90 s the reaper runs the live
// disconnect cascade: row offline, instances unreachable, events published.
@(test)
test_stale_heal_moves_stale_online_bridge_offline :: proc(t: ^testing.T) {
	f := runtime_persist_test_open(t)
	defer runtime_persist_test_close(f)
	bus: events.User_Event_Bus
	defer events.user_ws_bus_destroy(&bus)
	f.handlers.event_bus = &bus
	// Drop the registry entry WITHOUT the durable cascade: the stale-online row.
	project.bridge_runtime_registry_mark_offline(&f.registry, f.fixture.bridge_pin, f.generation)
	status, seen_ms, runtime_before := stale_heal_row(f)
	if !testing.expect(t, status == .Online && seen_ms > 0) do return
	testing.expect(t, runtime_before != "unreachable", runtime_before)

	recent := seen_ms + STALE_HEAL_TEST_MS - 1
	testing.expect_value(t, bridge_heal_stale_online_all(&f.handlers, recent, STALE_HEAL_TEST_MS), 0)
	unchanged, _, runtime_unchanged := stale_heal_row(f)
	testing.expect(t, unchanged == .Online, "seen < 90 s ago: unchanged")
	testing.expect_value(t, runtime_unchanged, runtime_before)
	testing.expect_value(t, sync.atomic_load(&bus.event_seq), 0)

	stale := seen_ms + STALE_HEAL_TEST_MS
	testing.expect_value(t, bridge_heal_stale_online_all(&f.handlers, stale, STALE_HEAL_TEST_MS), 1)
	healed, _, runtime_healed := stale_heal_row(f)
	testing.expect(t, healed == .Offline, "stale online row healed to offline")
	testing.expect_value(t, runtime_healed, "unreachable")
	// bridge status_changed + one status_changed per cleared instance.
	testing.expect(t, sync.atomic_load(&bus.event_seq) >= 2, "status_changed and instance events published")

	// Idempotent: a second sweep finds nothing.
	seq := sync.atomic_load(&bus.event_seq)
	testing.expect_value(t, bridge_heal_stale_online_all(&f.handlers, stale + 20_000, STALE_HEAL_TEST_MS), 0)
	testing.expect_value(t, sync.atomic_load(&bus.event_seq), seq)

	// A reconnect after the heal owns the durable state again.
	testing.expect(t, runtime_persist_test_reconnect(f))
	runtime_persist_expect_newest(t, f)
}

// A reconnect that lands before the heal's unit of work wins: the guard re-reads
// the registry inside the UoW, so a bridge listed as stale but live by then is
// left online.
@(test)
test_stale_heal_guard_rechecks_live_connection_inside_uow :: proc(t: ^testing.T) {
	f := runtime_persist_test_open(t)
	defer runtime_persist_test_close(f)
	project.bridge_runtime_registry_mark_offline(&f.registry, f.fixture.bridge_pin, f.generation)
	_, seen_ms, _ := stale_heal_row(f)
	testing.expect(t, runtime_persist_test_reconnect(f))
	// The reconnect refreshed last_seen_at; judge it against the old clock so only
	// the live check can stop the heal.
	testing.expect(t, !bridge_heal_stale_online(&f.handlers, f.fixture.bridge_pin, seen_ms + 3 * 86_400_000, STALE_HEAL_TEST_MS))
	runtime_persist_expect_newest(t, f)
}
