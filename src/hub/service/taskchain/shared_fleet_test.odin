package taskchain

import "core:testing"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent "odin_test:hub/service/agent"

@(test)
test_shared_fleet_effective_display_and_staffing_only_write :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Brief_Contract_Fixture
	if !brief_contract_open(t, &f, "shared_fleet") do return
	defer brief_contract_close(&f)
	bi: sqlite.Bridge_Repo_SQLite
	br := sqlite.new_bridge_repository(&bi, &f.conn)
	_, _, _ = iface.bridge_save_bridge(&br, {bridge_id="fleet_bridge", owner_user_id="owner", created_at="now", updated_at="now"})
	_, _, _ = iface.taskchain_save_directory(&f.repo, {directory_id="fleet_dir", chain_id=f.chain.chain_id, owner_user_id="owner", bridge_id="fleet_bridge", path="/fixture", created_at="now", updated_at="now"})
	row, err := upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=1, provider="legacy", model="old-model"})
	if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
	as := agent.new_agent_service(&f.agents, &br, &f.clock, &f.ids)
	as.taskchains = &f.repo
	f.svc.agent_service = &as
	snapshot, changed, e := iface.fleet_settings_save(&br, "owner", "fleet_bridge", {default_runtime={"shared","shared-profile","default-model", "", ""}, overrides={{"agt_worker", {"override","override-profile","override-model", "", ""}}}})
	if !testing.expect(t, changed && e.code == .None, e.message) do return
	defer domain.fleet_settings_destroy(snapshot)
	effective := effective_placement(&f.svc, f.chain, row)
	testing.expect(t, effective.bridge_id == "fleet_bridge" && effective.bridge_source == "chain_directory" && effective.model_source == "agent_override")
	testing.expect_value(t, effective.provider_profile, "override-profile"); testing.expect_value(t, effective.model, "override-model")
	staffed, se := upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=3})
	testing.expect(t, se.code == .None && staffed.capacity == 3 && staffed.provider == "legacy" && staffed.model == "old-model", "managed staffing-only updates preserve audit runtime")
	_, conflict := upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=3, provider="legacy", model="different-model", has_runtime=true})
	testing.expect(t, conflict.code == .Conflict && strings.contains(conflict.details_json, "fleet_runtime_managed"))
	_, cleared := upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=3, has_runtime=true})
	testing.expect_value(t, cleared.code, domain.Error_Code.Conflict)
	new_row, ne := upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_rev", capacity=1})
	testing.expect(t, ne.code == .None && new_row.provider == "" && new_row.model == "", "fresh rows need no legacy runtime values")
	defaulted := effective_placement(&f.svc, f.chain, new_row)
	testing.expect(t, defaulted.model_source == "bridge_default" && defaulted.model == "default-model" && defaulted.provider_profile == "shared-profile")
	for scope in ([]string{"excluded", "manual"}) {
		id := strings.concatenate({"coordinator_", scope}, context.temp_allocator)
		inst, _, _ := iface.agent_save_instance(&f.agents, {agent_instance_id=id, owner_user_id="owner", agent_id="agt_worker", bridge_id="fleet_bridge", runtime_status="running", created_at="now", updated_at="now"})
		testing.expect_value(t, iface.fleet_scope_set(&br, inst, scope).code, domain.Error_Code.None)
		_, created, ce := create_chain(&f.svc, f.owner, {title="explicit orchestration", coordinator_agent_id=id})
		testing.expect(t, created && ce.code == .None, "excluded origins keep their coordinator orchestration contract")
		included, ie := iface.fleet_scope_get(&br, inst)
		testing.expect(t, ie.code == .None && included == (scope == "manual"))
	}
}

// User decision 2026-11-28 (Q1a): on a bridge without Fleet settings, saving a
// fleet row whose runtime changed acts as a Fleet Apply for that agent. Its
// existing stopped managed instances get the new runtime saved for their next
// start; manual instances and other agents are untouched, and a staffing-only
// edit changes no instance.
@(test)
test_fleet_row_runtime_edit_updates_existing_managed_instances :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Brief_Contract_Fixture
	if !brief_contract_open(t, &f, "fleet_row_apply") do return
	defer brief_contract_close(&f)
	bi: sqlite.Bridge_Repo_SQLite
	br := sqlite.new_bridge_repository(&bi, &f.conn)
	_, _, _ = iface.bridge_save_bridge(&br, {bridge_id="row_bridge", owner_user_id="owner", created_at="now", updated_at="now"})
	as := agent.new_agent_service(&f.agents, &br, &f.clock, &f.ids)
	as.taskchains = &f.repo
	f.svc.agent_service = &as
	_, err := upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=1, provider="claude", model="claude-opus-5-5", has_runtime=true})
	if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
	seed :: proc(f: ^Brief_Contract_Fixture, br: ^iface.Bridge_Repository, id, agent_id, scope: string) {
		inst, _, _ := iface.agent_save_instance(&f.agents, {agent_instance_id=id, owner_user_id="owner", agent_id=agent_id, bridge_id="row_bridge", chain_id=string(f.chain.chain_id), provider="claude", model="claude-opus-5-5", runtime_status="stopped", created_at="now", updated_at="now"})
		_ = iface.fleet_scope_set(br, inst, scope)
	}
	seed(&f, &br, "row_managed", "agt_worker", "chain")
	seed(&f, &br, "row_manual", "agt_worker", "manual")
	seed(&f, &br, "row_other_agent", "agt_rev", "chain")
	before, _, _ := iface.agent_get_instance(&f.agents, "row_managed")
	_, err = upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=1, provider="claude", model="claude-sonnet-5-5", has_runtime=true})
	if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
	model_of :: proc(f: ^Brief_Contract_Fixture, id: string) -> (string, int) {
		inst, _, _ := iface.agent_get_instance(&f.agents, id)
		return inst.model, inst.configuration_revision
	}
	model, revision := model_of(&f, "row_managed")
	testing.expect_value(t, model, "claude-sonnet-5-5")
	testing.expect_value(t, revision, before.configuration_revision + 1)
	model, _ = model_of(&f, "row_manual"); testing.expect_value(t, model, "claude-opus-5-5")
	model, _ = model_of(&f, "row_other_agent"); testing.expect_value(t, model, "claude-opus-5-5")
	// A runtime picked for the instance survives a staffing-only edit.
	picked, _, _ := iface.agent_get_instance(&f.agents, "row_managed")
	picked.model = "claude-fable-5-1"
	_, _, _ = iface.agent_save_instance(&f.agents, picked)
	_, err = upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=2})
	testing.expect_value(t, err.code, domain.Error_Code.None)
	model, _ = model_of(&f, "row_managed"); testing.expect_value(t, model, "claude-fable-5-1")
}

// A row keeps its legacy runtime as audit data after a bridge's first Apply. That
// data neither blocks staffing writes nor counts as a runtime change, and a
// bridge without Fleet settings still has its own selection checked.
@(test)
test_shared_fleet_audit_runtime_does_not_block_staffing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Brief_Contract_Fixture
	if !brief_contract_open(t, &f, "shared_fleet_audit") do return
	defer brief_contract_close(&f)
	bi: sqlite.Bridge_Repo_SQLite
	br := sqlite.new_bridge_repository(&bi, &f.conn)
	pi: sqlite.Provider_Repo_SQLite
	providers := sqlite.new_provider_repository(&pi, &f.conn)
	for id in ([]string{"managed", "plain"}) do _, _, _ = iface.bridge_save_bridge(&br, {bridge_id=id, owner_user_id="owner", created_at="now", updated_at="now"})
	as := agent.new_agent_service(&f.agents, &br, &f.clock, &f.ids)
	as.taskchains = &f.repo
	as.providers = &providers
	legacy := domain.Task_Chain_Fleet{task_chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=1, idle_ttl_seconds=600, provider="claude", provider_profile="retired-profile", model="retired", bridge_id="plain", bridge_models_json=`{"managed":{"provider":"claude","model":"retired"}}`, created_at="now", updated_at="now"}
	_, uerr := iface.taskchain_upsert_fleet(&f.repo, legacy)
	testing.expect_value(t, uerr.code, domain.Error_Code.None)
	_, saved, serr := iface.fleet_settings_save(&br, "owner", "managed", {default_runtime={"claude","claude","claude-opus-5-5", "", ""}})
	if !testing.expect(t, saved && serr.code == .None) do return
	f.svc.agent_service = &as
	bridge := "managed"
	change: Fleet_Row_Change
	row, err := upsert_fleet_impl(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=2, bridge_id=&bridge, bridge_models_json=`{"managed":{"provider":"claude","model":"retired","provider_profile":"claude"}}`}, &change)
	testing.expectf(t, err.code == .None && row.capacity == 2 && row.bridge_id == "managed" && row.provider_profile == "retired-profile", "%s", err.message)
	testing.expect(t, !change.changed, "the same runtime written differently is not a change")
	// Changing audit data is still refused; so is an unavailable selection elsewhere.
	_, err = upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=2, bridge_models_json=`{"managed":{"provider":"claude","model":"other"}}`})
	testing.expect(t, err.code == .Conflict && strings.contains(err.details_json, "fleet_runtime_managed"))
	_, err = upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=2, bridge_models_json=`{"managed":{"provider":"claude","model":"retired"},"plain":{"provider":"claude","model":"retired"}}`})
	testing.expect(t, err.code != .None)
	bridge = "plain"
	_, err = upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=2, bridge_id=&bridge})
	testing.expect(t, err.code != .None, "the row profile would launch on a bridge without Fleet settings")
}

// The staffing modal repeats the row's runtime on every save. Repeating a
// stored profile the bridge no longer reports is not a new choice, so a
// capacity or runner change still saves; a new profile is still checked.
@(test)
test_fleet_row_repeated_runtime_skips_profile_check :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Brief_Contract_Fixture
	if !brief_contract_open(t, &f, "fleet_repeat_runtime") do return
	defer brief_contract_close(&f)
	bi: sqlite.Bridge_Repo_SQLite
	br := sqlite.new_bridge_repository(&bi, &f.conn)
	pi: sqlite.Provider_Repo_SQLite
	providers := sqlite.new_provider_repository(&pi, &f.conn)
	_, _, _ = iface.bridge_save_bridge(&br, {bridge_id="plain", owner_user_id="owner", created_at="now", updated_at="now"})
	as := agent.new_agent_service(&f.agents, &br, &f.clock, &f.ids)
	as.taskchains = &f.repo
	as.providers = &providers
	legacy := domain.Task_Chain_Fleet{task_chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=1, idle_ttl_seconds=6001, provider="claude", provider_profile="retired-profile", model="retired", bridge_id="plain", created_at="now", updated_at="now"}
	_, uerr := iface.taskchain_upsert_fleet(&f.repo, legacy)
	if !testing.expect_value(t, uerr.code, domain.Error_Code.None) do return
	f.svc.agent_service = &as
	external := domain.FLEET_RUNNER_EXTERNAL
	row, err := upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=2, provider="claude", provider_profile="retired-profile", has_provider_profile=true, model="retired", has_runtime=true, runner=&external})
	testing.expectf(t, err.code == .None && row.runner == domain.FLEET_RUNNER_EXTERNAL && row.provider_profile == "retired-profile" && row.model == "retired", "%s", err.message)
	testing.expect_value(t, row.idle_ttl_seconds, 6001) // an omitted idle limit keeps the row's
	_, err = upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=2, provider="claude", provider_profile="other-profile", has_provider_profile=true, model="retired", has_runtime=true})
	testing.expect(t, err.code != .None, "a new profile is still checked on the bridge")
}

// A fleet row's runner (docs/plans/external-agents.md 12.7 R1) is saved,
// kept by edits that do not name it, read back, and refused when unknown.
@(test)
test_fleet_row_runner_saved_kept_and_validated :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Brief_Contract_Fixture
	if !brief_contract_open(t, &f, "fleet_runner") do return
	defer brief_contract_close(&f)
	external := domain.FLEET_RUNNER_EXTERNAL
	row, err := upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=1, provider="legacy", model="m", runner=&external})
	if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
	testing.expect_value(t, row.runner, domain.FLEET_RUNNER_EXTERNAL)
	kept, ke := upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=2})
	testing.expect(t, ke.code == .None && kept.runner == domain.FLEET_RUNNER_EXTERNAL, "an edit that does not name runner keeps it")
	rows, le := list_fleets(&f.svc, f.owner, f.chain.chain_id)
	testing.expect(t, le.code == .None && len(rows) == 1 && rows[0].runner == domain.FLEET_RUNNER_EXTERNAL, "the runner reads back")
	bad := "laptop"
	_, be := upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=1, runner=&bad})
	testing.expect_value(t, be.code, domain.Error_Code.Validation_Failed)
	bridge := domain.FLEET_RUNNER_BRIDGE
	back, bk := upsert_fleet(&f.svc, f.owner, {chain_id=f.chain.chain_id, agent_id="agt_worker", capacity=1, runner=&bridge})
	testing.expect(t, bk.code == .None && back.runner == domain.FLEET_RUNNER_BRIDGE, "runner switches back to bridge")
}
