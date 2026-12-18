package project

import "core:testing"
import domain "odin_test:hub/domain"

// REQ-CONN-1: bridge_is_connected is true only for a non-revoked, stored-online
// bridge that also holds a live registry connection. Every other combination,
// including the stale-online row a Hub restart leaves behind, is disconnected.
@(test)
bridge_is_connected_truth_table :: proc(t: ^testing.T) {
	r := new(Bridge_Runtime_Registry)
	defer { bridge_runtime_registry_destroy(r); free(r) }
	testing.expect(t, bridge_runtime_registry_mark_live(r, "brg_live", false, ""))

	Case :: struct {
		name:       string,
		bridge:     domain.Bridge,
		registry:   ^Bridge_Runtime_Registry,
		connected:  bool,
	}
	cases := []Case{
		{"online + live", {bridge_id = "brg_live", status = .Online}, r, true},
		{"online, no live connection (stale row)", {bridge_id = "brg_gone", status = .Online}, r, false},
		{"offline + live", {bridge_id = "brg_live", status = .Offline}, r, false},
		{"offline, no live connection", {bridge_id = "brg_gone", status = .Offline}, r, false},
		{"revoked status + live", {bridge_id = "brg_live", status = .Revoked}, r, false},
		// Launch restrictions are not connectivity (placement owns them).
		{"online + live + plan disabled", {bridge_id = "brg_live", status = .Online, plan_disabled_at = "2026-12-12T00:00:00Z"}, r, true},
		{"online + nil registry", {bridge_id = "brg_live", status = .Online}, nil, false},
		{"empty bridge id", {status = .Online}, r, false},
	}
	for c in cases {
		testing.expectf(t, bridge_is_connected(c.registry, c.bridge) == c.connected, "%s: want connected=%v", c.name, c.connected)
	}

	// The live half follows the registry: dropping the connection disconnects it.
	bridge_runtime_registry_mark_offline(r, "brg_live", 0)
	testing.expect(t, !bridge_is_connected(r, {bridge_id = "brg_live", status = .Online}))
}
