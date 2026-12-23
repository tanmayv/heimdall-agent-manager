package skill

import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Per-bridge delivery flags for the Installs tab (§4.3, ticket T9): rows carry
// the bridge label, and a catalog skill lists every non-revoked owner bridge
// without catalog_skill_v1 as needs_update.

@(private = "file")
DELIVERY_FEATURES :: `{"features":["dynamic_skill_v2","catalog_skill_v1"]}`
@(private = "file")
DELIVERY_OLD_FEATURES :: `{"features":["dynamic_skill_v2"]}`

@(private = "file")
delivery_bridges :: proc(ctx: rawptr, owner: domain.User_ID) -> ([]domain.Bridge, domain.Domain_Error) {
	out := make([]domain.Bridge, 4)
	out[0] = {bridge_id = "brg_new", owner_user_id = owner, label = "Studio Mac", capabilities_json = DELIVERY_FEATURES}
	out[1] = {bridge_id = "brg_old", owner_user_id = owner, label = "Old box", capabilities_json = DELIVERY_OLD_FEATURES}
	out[2] = {bridge_id = "brg_quiet", owner_user_id = owner, label = "Quiet box", capabilities_json = DELIVERY_OLD_FEATURES}
	out[3] = {bridge_id = "brg_gone", owner_user_id = owner, label = "Gone", status = .Revoked}
	return out, {}
}

@(private = "file")
delivery_rows :: proc(ctx: rawptr, owner, kind, ref: string) -> ([]iface.Skill_Bridge_Delivery_Row, domain.Domain_Error) {
	out := make([]iface.Skill_Bridge_Delivery_Row, 2)
	out[0] = {bridge_id = "brg_new", delivered = 2, revision = 3, last_reported_at = "2026-12-21T10:00:00Z"}
	out[1] = {bridge_id = "brg_old", skipped = 1, reason = "invalid", last_reported_at = "2026-12-21T09:00:00Z"}
	return out, {}
}

@(test)
test_skill_deliveries_carry_labels_and_needs_update :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	bridges := iface.Bridge_Repository{list_by_owner = delivery_bridges}
	usage := iface.Skill_Usage_Repository{bridge_deliveries = delivery_rows}
	s := Skill_Service{bridges = &bridges, usage = &usage}

	got, err := bridge_deliveries_for(&s, "owner", contracts.SKILL_KIND_WIRE[.Catalog], "skl_1")
	testing.expect_value(t, err.code, domain.Error_Code.None)
	if !testing.expect_value(t, len(got), 3) do return
	testing.expect(t, got[0].bridge_id == "brg_new" && got[0].bridge_label == "Studio Mac" && !got[0].needs_update && got[0].delivered == 2, "capable bridge with rows")
	testing.expect(t, got[1].bridge_id == "brg_old" && got[1].bridge_label == "Old box" && got[1].needs_update && got[1].reason == "invalid", "old bridge with rows is flagged")
	testing.expect(t, got[2].bridge_id == "brg_quiet" && got[2].bridge_label == "Quiet box" && got[2].needs_update && got[2].delivered == 0 && got[2].skipped == 0, "old bridge without rows gets its own row")
	for d in got do testing.expect(t, d.bridge_id != "brg_gone", "revoked bridges are left out")

	// Built-in and memory skills reach older bridges too: no update flag.
	mem, mem_err := bridge_deliveries_for(&s, "owner", contracts.SKILL_KIND_WIRE[.Memory], "mem_1")
	testing.expect_value(t, mem_err.code, domain.Error_Code.None)
	testing.expect_value(t, len(mem), 2)
	for d in mem do testing.expect(t, !d.needs_update, "no update flag for memory skills")
	testing.expect_value(t, mem[0].bridge_label, "Studio Mac")

	// Without repositories nothing breaks.
	bare := Skill_Service{}
	none, none_err := bridge_deliveries_for(&bare, "owner", contracts.SKILL_KIND_WIRE[.Catalog], "skl_1")
	testing.expect(t, none_err.code == .None && len(none) == 0, "no repos, no rows")
}
