package taskv2

// C1.4: placement of a remote (cloud) bridge by its lifecycle record. A sleeping or
// starting remote bridge is placeable with its stored catalogue: dispatch WAITS
// (remote_bridge_sleeping: no instance, no grant), a user's choice in placement
// recovery accepts it. Draining waits; disabled and needs_reenroll are the user's
// (their own reasons and card sentence, never a recovery task). Live-RPC callers keep
// refusing it as offline (bridge_eligible is unchanged). Local bridges are unchanged.

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import contracts "odin_test:contracts"
import agent "odin_test:hub/service/agent"
import fleet "odin_test:hub/service/fleet_settings"
import placement_service "odin_test:hub/service/placement"
import rb "odin_test:hub/service/remote_bridge"

@(private = "file")
Remote_Fixture :: struct {
	impl: sqlite.Remote_Bridge_Repo_SQLite,
	repo: iface.Remote_Bridge_Repository,
}

@(private = "file")
remote_attach :: proc(fx: ^Fixture) -> ^Remote_Fixture {
	r := new(Remote_Fixture)
	r.repo = sqlite.new_remote_bridge_repository(&r.impl, &fx.conn)
	fx.svc.remote_bridges = &r.repo
	// Tests set states directly; the guard trigger is covered by the remote_bridge suite.
	_ = sqlite.exec(&fx.conn, "DROP TRIGGER IF EXISTS remote_bridges_transition_guard;")
	return r
}

@(private = "file")
set_remote :: proc(fx: ^Fixture, bridge_id, state: string, owner := "u1") {
	_ = sqlite.exec(&fx.conn, fmt.tprintf("INSERT INTO remote_bridges (owner_user_id, bridge_id, state, last_reason, created_at, updated_at) VALUES ('%s', '%s', '%s', 't', 't', 't') ON CONFLICT(owner_user_id) DO UPDATE SET bridge_id = excluded.bridge_id, state = excluded.state;", owner, bridge_id, state))
	_ = sqlite.exec(&fx.conn, fmt.tprintf("UPDATE bridges SET kind = 'remote' WHERE bridge_id = '%s';", bridge_id))
}

@(private = "file")
instances_on :: proc(fx: ^Fixture, bridge_id: string) -> int {
	rows, _ := iface.agent_list_instances_by_bridge(&fx.agents, bridge_id)
	return len(rows)
}

@(private = "file")
attempts_of :: proc(fx: ^Fixture, task: domain.Task) -> int {
	rows, _ := iface.taskchain_list_attempts_by_task(&fx.repo, task.task_id, "u1")
	return len(rows)
}

@(test)
test_remote_sleeping_bridge_waits_with_no_instance_and_no_grant :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "remote_sleep_wait")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := remote_attach(fx)
	defer free(r)
	chain := seed_live_chain(t, fx, "chain_remote_sleep")
	seed_bridge(fx, "br_r", false) // claude present (the seeded image catalogue)
	set_remote(fx, "br_r", "sleeping")
	seed_fleet(fx, chain, "agt_w", bridge_id = "br_r")
	task := publish_task(t, fx, chain, "task_remote_sleep", bridge_pin = "br_r")
	body := placement_body(fx, string(task.task_id))
	testing.expect(t, strings.contains(body, `"reason":"remote_bridge_sleeping"`), body)
	testing.expect(t, task.blocked_on_json == "" && task.state == .Ready, "waiting, not blocked")
	for pass in 0 ..< 3 {
		fixture_advance(fx, 30)
		_, rok, _ := task_recheck(&fx.svc, get_task(fx, string(task.task_id)), actor_from_auth(user_auth()))
		testing.expectf(t, rok, "recheck %d", pass)
	}
	testing.expect_value(t, instances_on(fx, "br_r"), 0)
	testing.expect_value(t, attempts_of(fx, get_task(fx, string(task.task_id))), 0)
	failures, _ := placement_failures(&fx.svc, get_task(fx, string(task.task_id)))
	testing.expect(t, placement_offline(&fx.svc, failures), "a sleeping remote bridge counts as away (no recovery task)")
	// A starting record waits the same way.
	set_remote(fx, "br_r", "starting")
	_, _, _ = task_recheck(&fx.svc, get_task(fx, string(task.task_id)), actor_from_auth(user_auth()))
	testing.expect(t, strings.contains(placement_body(fx, string(task.task_id)), `"reason":"remote_bridge_sleeping"`))
	testing.expect_value(t, instances_on(fx, "br_r"), 0)
}

@(test)
test_remote_sleeping_bridge_dispatch_waits_choose_accepts :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "remote_choose")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := remote_attach(fx)
	defer free(r)
	chain := seed_live_chain(t, fx, "chain_remote_choose")
	seed_bridge(fx, "br_r", false)
	set_remote(fx, "br_r", "sleeping")
	ctx, loaded, ce := load_match_context(&fx.svc, chain)
	if !testing.expect(t, loaded && ce.code == .None) do return
	defer destroy_match_context(&ctx)
	p, resolved := resolve_placement(&ctx, {}, domain.Task_Chain_Fleet{agent_id = "agt_w", bridge_id = "br_r"}, true)
	reason, _ := placement_problem(&fx.svc, &ctx, p, resolved, "agt_w")
	testing.expect_value(t, reason, REASON_REMOTE_SLEEPING)
	reason, _ = placement_problem(&fx.svc, &ctx, p, resolved, "agt_w", .Choose)
	testing.expect_value(t, reason, "")
	// Live-RPC callers (agent launch, coordinator creation) still refuse it as offline.
	ps := placement_service.Service{bridges = &fx.bridges, agents = &fx.agents, registry = log.service.bridge_runtime_registry}
	row, _, _ := iface.bridge_get_bridge(&fx.bridges, "br_r")
	defer domain.bridge_destroy(&row)
	eligible, why := placement_service.bridge_eligible(&ps, row, {owner = "u1"})
	testing.expect(t, !eligible && why == placement_service.REASON_OFFLINE, why)
	// Agent launch on it is refused as offline...
	_, launched, lerr := agent.create_instance(&log.service, contracts.Auth_Context{user_id = "u1"}, {agent_id = "agt_w", bridge_id = "br_r"})
	testing.expect(t, !launched && strings.contains(lerr.message, "offline"), lerr.message)
	// ...and so is a coordinator on it (C4 owns coordinators on a sleeping bridge).
	_, coord, cerr := agent.create_instance(&log.service, contracts.Auth_Context{user_id = "u1"}, {agent_id = "agt_c", bridge_id = "br_r", chain_id = string(chain.chain_id), member_role = "coordinator"})
	testing.expect(t, !coord && strings.contains(cerr.message, "offline"), cerr.message)
	// Fleet settings accept the sleeping remote bridge (catalogue only, no liveness).
	s := agent.fleet_service(&log.service)
	snapshot, _, se := fleet.save(&s, "u1", "br_r", {default_runtime = {"claude", "claude", "claude-sonnet-5-5", "", ""}})
	testing.expect_value(t, se.code, domain.Error_Code.None)
	domain.fleet_settings_destroy(snapshot)

	// change_bridge (placement recovery) moves a stuck ticket onto it.
	seed_bridge(fx, "br_off", false)
	seed_fleet(fx, chain, "agt_w", bridge_id = "br_off")
	task := publish_task(t, fx, chain, "task_remote_choose", bridge_pin = "br_off")
	input := recovery_input(t, fx, task)
	input.bridge_id = "br_r"
	_, fixed, ferr := recover_placement(&fx.svc, user_auth(), task.task_id, input)
	testing.expect(t, fixed, ferr.message)
	after := get_task(fx, string(task.task_id))
	testing.expect_value(t, after.bridge_id, "br_r")
	testing.expect(t, strings.contains(placement_body(fx, string(task.task_id)), `"reason":"remote_bridge_sleeping"`), "then it waits for the bridge")

	// change_assignee onto an agent whose fleet row is on the sleeping remote bridge.
	seed_agent(fx, "agt_x")
	seed_fleet(fx, chain, "agt_x", bridge_id = "br_r")
	seed_fleet(fx, chain, "agt_w", bridge_id = "br_off")
	task2 := publish_task(t, fx, chain, "task_remote_assignee")
	input2 := recovery_input(t, fx, task2)
	input2.action, input2.replacement_agent_id, input2.bridge_id = "change_assignee", "agt_x", ""
	_, reassigned, rerr := recover_placement(&fx.svc, user_auth(), task2.task_id, input2)
	testing.expect(t, reassigned, rerr.message)
	testing.expect_value(t, brief_assignee(get_task(fx, string(task2.task_id)).brief_json), "agt_x")
}

@(test)
test_remote_draining_disabled_and_needs_reenroll_reasons :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "remote_reasons")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := remote_attach(fx)
	defer free(r)
	fx.svc.recovery_tasks = true // recovery on: the user reasons must never become recovery tasks
	chain := seed_live_chain(t, fx, "chain_remote_reasons")
	seed_bridge(fx, "br_r", false)
	seed_fleet(fx, chain, "agt_w", bridge_id = "br_r")
	task := publish_task(t, fx, chain, "task_remote_reasons", bridge_pin = "br_r")
	cases := []struct {
		state, reason: string,
		waits:         bool,
		sentence:      string,
	} {
		{"draining", REASON_REMOTE_DRAINING, true, "Its machine is offline."},
		{"disabled", REASON_REMOTE_DISABLED, false, "Its cloud bridge is turned off."},
		{"needs_reenroll", REASON_REMOTE_REENROLL, false, "Its cloud bridge must be set up again."},
	}
	for c in cases {
		set_remote(fx, "br_r", c.state)
		_, _, _ = task_recheck(&fx.svc, get_task(fx, string(task.task_id)), actor_from_auth(user_auth()))
		body := placement_body(fx, string(task.task_id))
		testing.expectf(t, strings.contains(body, fmt.tprintf(`"reason":"%s"`, c.reason)), "%s: %s", c.state, body)
		failures, _ := placement_failures(&fx.svc, get_task(fx, string(task.task_id)))
		testing.expectf(t, placement_offline(&fx.svc, failures) == c.waits, "%s waits=%v", c.state, c.waits)
		testing.expect_value(t, fix_card_placement_for(&fx.svc, failures).sentence, c.sentence)
		// Inside the grace the card is held back, then shown; never a recovery task.
		testing.expectf(t, recovery_hides_placement(&fx.svc, get_task(fx, string(task.task_id))), "%s hidden inside the grace", c.state)
		fixture_advance(fx, RECOVERY_GRACE_SECONDS + 5)
		_, _, _ = task_recheck(&fx.svc, get_task(fx, string(task.task_id)), actor_from_auth(user_auth()))
		after := get_task(fx, string(task.task_id))
		testing.expectf(t, !recovery_hides_placement(&fx.svc, after), "%s card shown after the grace", c.state)
		testing.expectf(t, after.blocked_on_json == "" && after.state == .Ready, "%s: no recovery task, no block: %s", c.state, after.blocked_on_json)
		testing.expect_value(t, instances_on(fx, "br_r"), 0)
		testing.expect_value(t, attempts_of(fx, get_task(fx, string(task.task_id))), 0)
		// A user's choice refuses these too.
		ctx, _, _ := load_match_context(&fx.svc, chain)
		p, resolved := resolve_placement(&ctx, {}, domain.Task_Chain_Fleet{agent_id = "agt_w", bridge_id = "br_r"}, true)
		reason, _ := placement_problem(&fx.svc, &ctx, p, resolved, "agt_w", .Choose)
		testing.expect_value(t, reason, c.reason)
		destroy_match_context(&ctx)
	}
	// Back to sleeping: it waits again.
	set_remote(fx, "br_r", "sleeping")
	_, _, _ = task_recheck(&fx.svc, get_task(fx, string(task.task_id)), actor_from_auth(user_auth()))
	testing.expect(t, strings.contains(placement_body(fx, string(task.task_id)), `"reason":"remote_bridge_sleeping"`))
}

@(test)
test_remote_bridge_discovery_dropping_the_model_refuses_placement :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "remote_model_drop")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := remote_attach(fx)
	defer free(r)
	chain := seed_live_chain(t, fx, "chain_remote_model")
	seed_bridge(fx, "br_r", false)
	set_remote(fx, "br_r", "sleeping")
	ctx, _, _ := load_match_context(&fx.svc, chain)
	defer destroy_match_context(&ctx)
	p, resolved := resolve_placement(&ctx, {}, domain.Task_Chain_Fleet{agent_id = "agt_w", bridge_id = "br_r", provider = "claude", model = "claude-opus-5-5"}, true)
	reason, _ := placement_problem(&fx.svc, &ctx, p, resolved, "agt_w", .Choose)
	testing.expect_value(t, reason, "") // the seeded catalogue (global Claude models) allows it
	// A recorded discovery snapshot that still has the model: placeable while asleep.
	_ = iface.bridge_provider_models_upsert(log.service.providers, {bridge_id = "br_r", provider = "claude", has_snapshot = true, models_json = `[{"model_id":"claude-opus-5-5","label":"Opus"},{"model_id":"claude-sonnet-5-5","label":"Sonnet"}]`, models_source = "claude_cli", models_state = "success", models_checked_at = "now", models_attempted_at = "now"})
	reason, _ = placement_problem(&fx.svc, &ctx, p, resolved, "agt_w", .Choose)
	testing.expect_value(t, reason, "")
	reason, _ = placement_problem(&fx.svc, &ctx, p, resolved, "agt_w")
	testing.expect_value(t, reason, REASON_REMOTE_SLEEPING)
	// The first connect's discovery reports a snapshot without that model.
	merr := iface.bridge_provider_models_upsert(log.service.providers, {bridge_id = "br_r", provider = "claude", has_snapshot = true, models_json = `[{"model_id":"claude-sonnet-5-5","label":"Sonnet"}]`, models_source = "claude_cli", models_state = "success", models_checked_at = "now", models_attempted_at = "now"})
	testing.expect_value(t, merr.code, domain.Error_Code.None)
	set_remote(fx, "br_r", "connected")
	set_bridge_status(fx, "br_r", true)
	reason, _ = placement_problem(&fx.svc, &ctx, p, resolved, "agt_w")
	testing.expect_value(t, reason, "provider_ineligible")
	// Asleep again: still refused for that model, before any waiting.
	set_bridge_status(fx, "br_r", false)
	set_remote(fx, "br_r", "sleeping")
	reason, _ = placement_problem(&fx.svc, &ctx, p, resolved, "agt_w")
	testing.expect_value(t, reason, "provider_ineligible")
}

@(test)
test_local_bridge_placement_unchanged_by_remote_records :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "remote_local_same")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := remote_attach(fx)
	defer free(r)
	chain := seed_live_chain(t, fx, "chain_remote_local")
	seed_bridge(fx, "br_off", false)
	set_remote(fx, "br_other", "sleeping") // the owner's record names another bridge
	ctx, _, _ := load_match_context(&fx.svc, chain)
	defer destroy_match_context(&ctx)
	p, resolved := resolve_placement(&ctx, {}, domain.Task_Chain_Fleet{agent_id = "agt_w", bridge_id = "br_off"}, true)
	reason, _ := placement_problem(&fx.svc, &ctx, p, resolved, "agt_w")
	testing.expect_value(t, reason, "bridge_offline")
	reason, _ = placement_problem(&fx.svc, &ctx, p, resolved, "agt_w", .Choose)
	testing.expect_value(t, reason, "bridge_offline")
	// Without the remote repository (no remote bridges configured) nothing changes either.
	fx.svc.remote_bridges = nil
	set_remote(fx, "br_off", "sleeping")
	reason, _ = placement_problem(&fx.svc, &ctx, p, resolved, "agt_w", .Choose)
	testing.expect_value(t, reason, "bridge_offline")
}

// Exactly what bridge_seed_remote_catalog writes at enrolment (one provider status row,
// no setting, no capabilities): the sleeping bridge is placeable before discovery.
@(test)
test_remote_bridge_with_only_the_seeded_status_row_is_placeable :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "remote_seed_only")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := remote_attach(fx)
	defer free(r)
	chain := seed_live_chain(t, fx, "chain_remote_seed")
	now := "2026-12-22T00:00:00Z"
	_, _, _ = iface.bridge_save_bridge(&fx.bridges, domain.Bridge{bridge_id = "br_seed", owner_user_id = "u1", machine_hostname = "cloud", status = .Offline, created_at = now, updated_at = now})
	_, _ = iface.bridge_provider_status_upsert(log.service.providers, {bridge_id = "br_seed", provider = "claude", state = "present"})
	set_remote(fx, "br_seed", "sleeping")
	ctx, _, _ := load_match_context(&fx.svc, chain)
	defer destroy_match_context(&ctx)
	p, resolved := resolve_placement(&ctx, {}, domain.Task_Chain_Fleet{agent_id = "agt_w", bridge_id = "br_seed", provider = "claude", model = "claude-opus-5-5"}, true)
	reason, msg := placement_problem(&fx.svc, &ctx, p, resolved, "agt_w", .Choose)
	testing.expectf(t, reason == "", "%s: %s", reason, msg)
	reason, _ = placement_problem(&fx.svc, &ctx, p, resolved, "agt_w")
	testing.expect_value(t, reason, REASON_REMOTE_SLEEPING)
}

@(test)
test_remote_lifecycle_read_error_fails_closed :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "remote_read_error")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_remote_read_error")
	broken := iface.Remote_Bridge_Repository{
		find_by_bridge = proc(ctx: rawptr, bridge_id: string) -> (domain.Remote_Bridge, bool, domain.Domain_Error) {
			return {}, false, domain.domain_error(.Internal_Error, "disk I/O error")
		},
	}
	fx.svc.remote_bridges = &broken
	ctx, _, _ := load_match_context(&fx.svc, chain)
	defer destroy_match_context(&ctx)
	// br_1 is online: a fail-open read would place on it.
	p, resolved := resolve_placement(&ctx, {}, domain.Task_Chain_Fleet{agent_id = "agt_w", bridge_id = "br_1"}, true)
	reason, _ := placement_problem(&fx.svc, &ctx, p, resolved, "agt_w")
	testing.expect_value(t, reason, "bridge_ineligible")
	reason, _ = placement_problem(&fx.svc, &ctx, p, resolved, "agt_w", .Choose)
	testing.expect_value(t, reason, "bridge_ineligible")
}

// The lifecycle hook (rb.with_on_changed -> on_bridge_placement_changed, as app
// wiring sets it) re-runs placement on a transition: no manual recheck.
@(test)
test_remote_lifecycle_transition_reruns_placement :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "remote_hook")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := remote_attach(fx)
	defer free(r)
	chain := seed_live_chain(t, fx, "chain_remote_hook")
	seed_bridge(fx, "br_r", false)
	set_remote(fx, "br_r", "sleeping")
	seed_fleet(fx, chain, "agt_w", bridge_id = "br_r")
	task := publish_task(t, fx, chain, "task_remote_hook", bridge_pin = "br_r")
	testing.expect(t, strings.contains(placement_body(fx, string(task.task_id)), `"reason":"remote_bridge_sleeping"`))
	svc := rb.new_service(&r.repo, &fx.clock)
	rb.with_on_changed(&svc, proc(ctx: rawptr) { on_bridge_placement_changed((^Service)(ctx)) }, &fx.svc)
	testing.expect_value(t, rb.mark_needs_reenroll(&svc, "br_r", "token_family_revoked").code, domain.Error_Code.None)
	testing.expect(t, strings.contains(placement_body(fx, string(task.task_id)), `"reason":"remote_needs_reenroll"`), "re-placed by the hook")
	cur, _, _ := iface.remote_bridge_find_by_bridge(&r.repo, "br_r")
	_, terr := rb.transition(&svc, rb.Transition_Request{owner = cur.owner_user_id, to = .Sleeping, reason = "reenrolled", actor_kind = .System, expected_version = cur.state_version})
	testing.expect_value(t, terr.code, domain.Error_Code.None)
	testing.expect(t, strings.contains(placement_body(fx, string(task.task_id)), `"reason":"remote_bridge_sleeping"`), "back to waiting")
}
