#+private file
package sqlite

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// REQ-PG-5 storage adoption: the provider_group_id/strategy columns of
// provider_groups_002_attach.sql round-trip through the repositories that
// name a provider/model (Fleet settings, chain fleets, action target rules).
@(test)
test_provider_group_columns_round_trip :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	bi: Bridge_Repo_SQLite; br := new_bridge_repository(&bi, &conn)
	ai: Agent_Repo_SQLite; ar := new_agent_repository(&ai, &conn)
	_, saved, e := iface.bridge_save_bridge(&br, {bridge_id = "b1", owner_user_id = "owner", created_at = "now", updated_at = "now"})
	testing.expect(t, saved && e.code == .None)
	_, saved, e = iface.agent_save(&ar, {agent_id = "a1", owner_user_id = "owner", name = "a1", slug = "a1", created_at = "now", updated_at = "now"})
	testing.expect(t, saved && e.code == .None)

	// Fleet settings: a group default and a plain override; a strategy change
	// alone is a change.
	draft := domain.Fleet_Settings_Draft{default_runtime = {"pi", "pi", "m", "pg_1", "lru"}, overrides = {{"a1", {"claude", "claude", "m2", "", ""}}}}
	snap, changed, err := iface.fleet_settings_save(&br, "owner", "b1", draft)
	if !testing.expect(t, changed && err.code == .None, err.message) do return
	got, gerr := iface.fleet_settings_get(&br, "owner", "b1")
	testing.expect(t, gerr.code == .None && got.default_runtime.provider_group_id == "pg_1" && got.default_runtime.provider_group_strategy == "lru")
	testing.expect(t, len(got.overrides) == 1 && got.overrides[0].runtime.provider_group_id == "", "a plain override has no group")
	draft.expected_revision = snap.revision
	draft.default_runtime.provider_group_strategy = "mru"
	snap, changed, err = iface.fleet_settings_save(&br, "owner", "b1", draft)
	testing.expect(t, changed && err.code == .None && snap.default_runtime.provider_group_strategy == "mru", "a strategy change is saved")

	// Chain fleet rows: the group is written on upsert and read back.
	testing.expect(t, exec(&conn, `INSERT INTO task_chains (chain_id,owner_user_id,title,created_at,updated_at) VALUES ('chain_pg','owner','test','now','now');`))
	ti: Taskchain_Repo_SQLite; tr := new_taskchain_repository(&ti, &conn)
	_, ferr := iface.taskchain_upsert_fleet(&tr, {task_chain_id = "chain_pg", agent_id = "a1", capacity = 1, created_at = "now", updated_at = "now", provider_group_id = "pg_1", provider_group_strategy = "round_robin"})
	testing.expect(t, ferr.code == .None, ferr.message)
	rows, lerr := iface.taskchain_list_fleets_by_chain(&tr, "chain_pg", "owner")
	if testing.expect(t, lerr.code == .None && len(rows) == 1) {
		testing.expect_value(t, rows[0].provider_group_id, "pg_1")
		testing.expect_value(t, rows[0].provider_group_strategy, "round_robin")
	}
	_, ferr = iface.taskchain_upsert_fleet(&tr, {task_chain_id = "chain_pg", agent_id = "a1", capacity = 1, created_at = "now", updated_at = "now2", provider = "pi", model = "m"})
	rows, lerr = iface.taskchain_list_fleets_by_chain(&tr, "chain_pg", "owner")
	testing.expect(t, ferr.code == .None && len(rows) == 1 && rows[0].provider_group_id == "" && rows[0].provider == "pi", "an upsert without a group clears it")

	// Action target rules.
	testing.expect(t, exec(&conn, `INSERT INTO actions(action_id,owner_user_id,prompt_text,target_kind,created_at,updated_at) VALUES('act_pg','owner','p','agent','now','now');`))
	acti: Action_Repo_SQLite; actr := new_action_repository(&acti, &conn)
	rerr := actr.rules_replace(actr.ctx, "act_pg", []domain.Action_Target_Rule{{position = 0, bridge_id = "*", provider = "*", model = "*", provider_group_id = "pg_1", provider_group_strategy = "ordered"}, {1, "b1", "claude", "m", "", ""}})
	testing.expect(t, rerr.code == .None, rerr.message)
	rules, rlerr := actr.rules_list(actr.ctx, "act_pg")
	if testing.expect(t, rlerr.code == .None && len(rules) == 2) {
		testing.expect(t, rules[0].provider_group_id == "pg_1" && rules[0].provider_group_strategy == "ordered")
		testing.expect(t, rules[1].provider_group_id == "" && rules[1].provider == "claude")
	}
	owned, oerr := actr.rules_for_owner(actr.ctx, "owner")
	testing.expect(t, oerr.code == .None && len(owned) == 2 && owned[0].action_id == "act_pg" && owned[0].rule.provider_group_id == "pg_1", "owner listing reads the group and the action id")
}
