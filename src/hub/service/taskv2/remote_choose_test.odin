package taskv2

// C4.1 (plan docs/plans/c4-placement-increments.md rev 3 §3.1-§3.2, increment 4.1):
// choose_bridge picks an own live bridge first and the remote bridge otherwise, for new
// work with no resolved placement; admission gates every new remote placement; a
// resolved placement is honoured; bridge_eligible keeps the live-connection rule unless
// a caller passes allow_remote_waiting, and a draining remote bridge is never eligible.

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent "odin_test:hub/service/agent"
import placement_service "odin_test:hub/service/placement"
import rb "odin_test:hub/service/remote_bridge"

@(private = "file")
Choose_Fixture :: struct {
	impl: sqlite.Remote_Bridge_Repo_SQLite,
	repo: iface.Remote_Bridge_Repository,
	svc:  rb.Service,
}

@(private = "file")
choose_attach :: proc(fx: ^Fixture, log: ^Wake_Log) -> ^Choose_Fixture {
	r := new(Choose_Fixture)
	r.repo = sqlite.new_remote_bridge_repository(&r.impl, &fx.conn)
	r.svc = rb.new_service(&r.repo, &fx.clock)
	fx.svc.remote_bridges = &r.repo
	log.service.remote_bridges = &r.svc
	// Tests set states directly; the guard trigger is covered by the remote_bridge suite.
	_ = sqlite.exec(&fx.conn, "DROP TRIGGER IF EXISTS remote_bridges_transition_guard;")
	return r
}

@(private = "file")
choose_detach :: proc(fx: ^Fixture, log: ^Wake_Log, r: ^Choose_Fixture) {
	log.service.remote_bridges = nil
	fx.svc.remote_bridges = nil
	free(r)
}

@(private = "file")
remote_record :: proc(fx: ^Fixture, bridge_id, state: string, owner := "u1") {
	_ = sqlite.exec(&fx.conn, fmt.tprintf("INSERT INTO remote_bridges (owner_user_id, bridge_id, state, last_reason, created_at, updated_at) VALUES ('%s', '%s', '%s', 't', 't', 't') ON CONFLICT(owner_user_id) DO UPDATE SET bridge_id = excluded.bridge_id, state = excluded.state;", owner, bridge_id, state))
	_ = sqlite.exec(&fx.conn, fmt.tprintf("UPDATE bridges SET kind = 'remote' WHERE bridge_id = '%s';", bridge_id))
}

@(private = "file")
choose :: proc(log: ^Wake_Log, agent_id := "agt_w", provider := "", model := "") -> placement_service.Choice {
	ps := agent.agent_placement(&log.service)
	c, _ := placement_service.choose_bridge(&ps, "u1", agent_id, provider, model)
	return c
}

@(private = "file")
eligible_of :: proc(log: ^Wake_Log, bridge_id: string, waiting: bool) -> (bool, string) {
	ps := agent.agent_placement(&log.service)
	row, _, _ := iface.bridge_get_bridge(ps.bridges, bridge_id)
	defer domain.bridge_destroy(&row)
	return placement_service.bridge_eligible(&ps, row, {owner = "u1", allow_remote_waiting = waiting})
}

@(private = "file")
refuse_limit :: proc(ctx: rawptr, owner: domain.User_ID) -> rb.Admission {return {ok = false, reason = rb.ADMISSION_LIMIT_REACHED}}

// A chain with no coordinator, no directory and no fleet bridge: nothing resolves.
@(private = "file")
unplaced_chain :: proc(t: ^testing.T, fx: ^Fixture, id: string) -> domain.Task_Chain {
	seed_agent(fx, "agt_w")
	chain := seed_chain(t, fx, id, true)
	seed_fleet(fx, chain, "agt_w")
	return chain
}

@(private = "file")
reason_of :: proc(fx: ^Fixture, task_id: string) -> string {
	body := placement_body(fx, task_id)
	i := strings.index(body, `"reason":"`)
	if i < 0 do return ""
	rest := body[i + len(`"reason":"`):]
	return rest[:strings.index_byte(rest, '"')]
}

@(test)
test_c41_own_online_eligible_bridge_is_chosen_even_when_the_remote_is_connected :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_local_first")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	seed_agent(fx, "agt_w")
	seed_bridge(fx, "br_r")
	remote_record(fx, "br_r", "connected")
	seed_bridge(fx, "br_l")
	c := choose(log)
	testing.expect(t, c.bridge_id == "br_l" && !c.remote, c.bridge_id)
}

@(test)
test_c41_own_bridge_offline_remote_chosen_for_new_work_with_no_resolved_placement :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_offline_remote")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	chain := unplaced_chain(t, fx, "chain_c41_off")
	seed_bridge(fx, "br_l", false)
	seed_bridge(fx, "br_r", false)
	remote_record(fx, "br_r", "sleeping")
	c := choose(log)
	testing.expect(t, c.bridge_id == "br_r" && c.remote && c.waits_for_start && c.remote_state == "sleeping", c.bridge_id)
	// Task dispatch: the chosen sleeping remote bridge is placed and WAITS (4.2b starts it).
	task := publish_task(t, fx, chain, "task_c41_off")
	testing.expect_value(t, reason_of(fx, string(task.task_id)), REASON_REMOTE_SLEEPING)
	rows, _ := iface.agent_list_instances_by_bridge(&fx.agents, "br_l")
	testing.expect_value(t, len(rows), 0)
}

@(test)
test_c41_a_chain_that_resolves_to_an_offline_local_bridge_waits_for_it_and_is_not_sent_to_the_remote :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_resolved")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	chain := seed_live_chain(t, fx, "chain_c41_res") // coordinator on br_1
	seed_bridge(fx, "br_r")
	remote_record(fx, "br_r", "connected")
	set_bridge_status(fx, "br_1", false)
	seed_fleet(fx, chain, "agt_w")
	task := publish_task(t, fx, chain, "task_c41_res")
	testing.expect_value(t, reason_of(fx, string(task.task_id)), "bridge_offline")
	rows, _ := iface.agent_list_instances_by_bridge(&fx.agents, "br_r")
	testing.expect_value(t, len(rows), 0)
	testing.expect(t, !strings.contains(placement_body(fx, string(task.task_id)), "br_r"), "never placed on the remote bridge")
}

@(test)
test_c41_own_bridge_online_but_cannot_run_the_agent_remote_chosen :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_cannot_run")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	seed_agent(fx, "agt_w")
	seed_bridge(fx, "br_l")
	now := "2026-01-01T00:00:00Z"
	_, saved, serr := iface.agent_save_support(&fx.agents, domain.Agent_Bridge_Support{agent_id = "agt_w", bridge_id = "br_l", owner_user_id = "u1", enabled = false, kind = "manual", created_at = now, updated_at = now})
	testing.expect(t, saved, serr.message)
	seed_bridge(fx, "br_r", false)
	remote_record(fx, "br_r", "sleeping")
	c := choose(log)
	testing.expect(t, c.bridge_id == "br_r" && c.remote, c.bridge_id)
}

@(test)
test_c41_no_local_bridge_remote_chosen_while_sleeping_starting_connected_or_draining :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_states")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	seed_agent(fx, "agt_w")
	seed_bridge(fx, "br_r", false)
	for state in ([]string{"sleeping", "starting", "connected", "draining"}) {
		remote_record(fx, "br_r", state)
		c := choose(log)
		testing.expectf(t, c.bridge_id == "br_r" && c.remote && c.remote_state == state && c.waits_for_start, "%s: %s %s", state, c.bridge_id, c.reason)
	}
}

@(test)
test_c41_remote_launchable_by_the_image_seed_before_the_first_connect :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_seed")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	seed_agent(fx, "agt_w")
	seed_bridge(fx, "br_r", false) // never connected: only the seeded catalogue
	remote_record(fx, "br_r", "sleeping")
	c := choose(log, provider = "claude", model = "claude-opus-5-5")
	testing.expect(t, c.bridge_id == "br_r" && c.provider == "claude" && c.model == "claude-opus-5-5", c.reason)
	// A model the seed does not have is not launchable there.
	c = choose(log, provider = "claude", model = "no-such-model")
	testing.expect_value(t, c.reason, placement_service.REASON_NO_ELIGIBLE_BRIDGE)
}

@(test)
test_c41_no_remote_and_no_local_no_bridge_enable_remote_with_the_enable_card_tasks_and_instances :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_enable")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	chain := unplaced_chain(t, fx, "chain_c41_enable")
	c := choose(log)
	testing.expect(t, c.reason == placement_service.REASON_NO_BRIDGE_ENABLE_REMOTE && c.action == placement_service.ACTION_ENABLE_REMOTE_BRIDGE, c.reason)
	// Task: the reason and the card with its Enable option.
	task := publish_task(t, fx, chain, "task_c41_enable")
	testing.expect_value(t, reason_of(fx, string(task.task_id)), REASON_NO_BRIDGE_ENABLE_REMOTE)
	failures, _ := placement_failures(&fx.svc, get_task(fx, string(task.task_id)))
	card := fix_card_placement_for(&fx.svc, failures)
	testing.expect_value(t, card.sentence, "No bridge can run this.")
	found := false
	for o in card.options do if o.id == FIX_OPTION_ENABLE_REMOTE && o.label == "Enable remote bridge" do found = true
	testing.expect(t, found, "the card offers Enable remote bridge")
	// Instance: a user's launch with no bridge is refused with the same reason and action.
	_, created, err := agent.create_instance(&log.service, user_auth(), {agent_id = "agt_w"})
	testing.expect(t, !created && strings.contains(err.details_json, `"code":"no_bridge_enable_remote"`) && strings.contains(err.details_json, `"action":"enable_remote_bridge"`), err.details_json)
	// A disabled record is the same as none.
	seed_bridge(fx, "br_r", false)
	remote_record(fx, "br_r", "disabled")
	testing.expect_value(t, choose(log).reason, placement_service.REASON_NO_BRIDGE_ENABLE_REMOTE)
	// With a local bridge that cannot run it (offline), the reason is no_eligible_bridge.
	seed_bridge(fx, "br_l", false)
	testing.expect_value(t, choose(log).reason, placement_service.REASON_NO_ELIGIBLE_BRIDGE)
}

@(test)
test_c41_connected_remote_bridge_and_admission_says_no_remote_limit_reached_nothing_placed :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_admission")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	chain := unplaced_chain(t, fx, "chain_c41_adm")
	seed_bridge(fx, "br_r")
	remote_record(fx, "br_r", "connected")
	rb.with_admission_check(&r.svc, refuse_limit, nil)
	c := choose(log)
	testing.expect(t, c.bridge_id == "" && c.reason == "remote_limit_reached", c.reason)
	task := publish_task(t, fx, chain, "task_c41_adm")
	testing.expect_value(t, reason_of(fx, string(task.task_id)), REASON_REMOTE_LIMIT_REACHED)
	rows, _ := iface.agent_list_instances_by_bridge(&fx.agents, "br_r")
	testing.expect_value(t, len(rows), 0)
	testing.expect_value(t, attempts_count(fx, task), 0)
	_, created, err := agent.create_instance(&log.service, user_auth(), {agent_id = "agt_w"})
	testing.expect(t, !created && strings.contains(err.details_json, `"code":"remote_limit_reached"`), err.details_json)
}

@(private = "file")
attempts_count :: proc(fx: ^Fixture, task: domain.Task) -> int {
	rows, _ := iface.taskchain_list_attempts_by_task(&fx.repo, task.task_id, "u1")
	return len(rows)
}

@(test)
test_c41_a_running_task_is_not_affected_by_admission :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_running")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	chain := unplaced_chain(t, fx, "chain_c41_run")
	seed_bridge(fx, "br_r")
	remote_record(fx, "br_r", "connected")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_r", "idle")
	task := publish_task(t, fx, chain, "task_c41_run")
	confirm_holder(fx, "inst_w1")
	lease, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held, "the task runs on the remote bridge") do return
	testing.expect_value(t, lease.bridge_id, "br_r")
	// Admission now refuses: new work is refused, the running lease is untouched.
	rb.with_admission_check(&r.svc, refuse_limit, nil)
	for pass in 0 ..< 2 {
		fixture_advance(fx, 30)
		_, rok, _ := task_recheck(&fx.svc, get_task(fx, string(task.task_id)), actor_from_auth(user_auth()))
		testing.expectf(t, rok, "recheck %d", pass)
	}
	after, still := lease_of(fx, "inst_w1")
	testing.expect(t, still && after.lease_id == lease.lease_id && after.bridge_id == "br_r", "same lease, same bridge")
	testing.expect_value(t, get_task(fx, string(task.task_id)).state, domain.Task_State.In_Progress)
	testing.expect_value(t, choose(log).reason, "remote_limit_reached")
}

@(test)
test_c41_remote_disabled_or_needs_reenroll_give_their_reasons :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_off_reenroll")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	seed_agent(fx, "agt_w")
	seed_bridge(fx, "br_r", false)
	remote_record(fx, "br_r", "needs_reenroll")
	testing.expect_value(t, choose(log).reason, placement_service.REASON_REMOTE_REENROLL)
	e, why := eligible_of(log, "br_r", true)
	testing.expect(t, !e && why == placement_service.REASON_REMOTE_REENROLL, why)
	remote_record(fx, "br_r", "disabled")
	e, why = eligible_of(log, "br_r", true)
	testing.expect(t, !e && why == placement_service.REASON_REMOTE_DISABLED, why)
	testing.expect_value(t, choose(log).reason, placement_service.REASON_NO_BRIDGE_ENABLE_REMOTE)
}

@(test)
test_c41_bridge_eligible_without_the_option_still_requires_a_live_connection :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_eligible")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	seed_bridge(fx, "br_r", false)
	remote_record(fx, "br_r", "sleeping")
	// Reconfiguration, sandbox start, restart, failover and matcher launches pass no
	// option: a sleeping remote bridge is offline to them.
	e, why := eligible_of(log, "br_r", false)
	testing.expect(t, !e && why == placement_service.REASON_OFFLINE, why)
	e, why = eligible_of(log, "br_r", true)
	testing.expect(t, e && why == placement_service.REASON_WAITS_FOR_START, why)
	// The option never makes an offline LOCAL bridge eligible.
	seed_bridge(fx, "br_l", false)
	e, why = eligible_of(log, "br_l", true)
	testing.expect(t, !e && why == placement_service.REASON_OFFLINE, why)
	// Draining is never eligible, even while connected, with or without the option.
	seed_bridge(fx, "br_r", true)
	remote_record(fx, "br_r", "draining")
	for waiting in ([]bool{false, true}) {
		e, why = eligible_of(log, "br_r", waiting)
		testing.expectf(t, !e && why == placement_service.REASON_REMOTE_DRAINING, "waiting=%v: %s", waiting, why)
	}
	// Connected and live: eligible either way, with no waits marker.
	remote_record(fx, "br_r", "connected")
	e, why = eligible_of(log, "br_r", false)
	testing.expect(t, e && why == "", why)
}

@(test)
test_c41_a_named_sleeping_remote_bridge_is_accepted_bridge_and_instance_tokens_unchanged :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_named")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	seed_agent(fx, "agt_w")
	seed_bridge(fx, "br_r", false)
	remote_record(fx, "br_r", "sleeping")
	// A user naming it: the instance is created (it starts on launch, 4.2a).
	inst, created, err := agent.create_instance_stopped(&log.service, user_auth(), {agent_id = "agt_w", bridge_id = "br_r", provider = "claude", model = "claude-opus-5-5"})
	testing.expect(t, created && inst.bridge_id == "br_r", err.message)
	// Bridge and instance tokens keep the live-connection rule.
	seed_bridge(fx, "br_1")
	for kind in ([]contracts.Auth_Kind{.Bridge_Token, .Instance_Token}) {
		auth := contracts.Auth_Context{kind = kind, user_id = "u1", bridge_id = "br_1", agent_instance_id = "inst_x"}
		_, made, terr := agent.create_instance_stopped(&log.service, auth, {agent_id = "agt_w", bridge_id = "br_r", provider = "claude", model = "claude-opus-5-5"})
		testing.expectf(t, !made && strings.contains(terr.message, "offline"), "%v: %s", kind, terr.message)
	}
	// A hub-internal launch (Internal_User with no MCP grant: the matcher's JIT launch,
	// bots, automations) keeps the live-connection rule and never uses choose_bridge.
	internal := contracts.Auth_Context{kind = .Internal_User, user_id = "u1", bridge_id = "br_r"}
	_, made, ierr := agent.create_instance_stopped(&log.service, internal, {agent_id = "agt_w", bridge_id = "br_r", provider = "claude", model = "claude-opus-5-5"})
	testing.expect(t, !made && strings.contains(ierr.message, "offline"), ierr.message)
	_, made, ierr = agent.create_instance_stopped(&log.service, contracts.Auth_Context{kind = .Internal_User, user_id = "u1"}, {agent_id = "agt_w", provider = "claude", model = "claude-opus-5-5"})
	testing.expect(t, !made && strings.contains(ierr.message, "bridge_id is required"), ierr.message)
	// An MCP call through the user's grant is the user's request.
	mcp := contracts.Auth_Context{kind = .Internal_User, user_id = "u1", mcp_grant_id = "grant_1"}
	_, made, ierr = agent.create_instance_stopped(&log.service, mcp, {agent_id = "agt_w", bridge_id = "br_r", provider = "claude", model = "claude-opus-5-5"})
	testing.expect(t, made, ierr.message)
}

// The matcher's JIT launch on a remote bridge whose row still says Online but has no
// live connection (record connected) is refused as before: no instance, no lease.
@(test)
test_c41_matcher_jit_launch_keeps_the_live_connection_rule_on_a_remote_bridge :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_jit")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	chain := unplaced_chain(t, fx, "chain_c41_jit")
	seed_bridge(fx, "br_r", false) // no live WS
	testing.expect(t, exec_ok(t, fx, "UPDATE bridges SET status = 'online' WHERE bridge_id = 'br_r';"), "row still says online")
	for state in ([]string{"connected", "sleeping", "starting"}) {
		remote_record(fx, "br_r", state)
		seed_fleet(fx, chain, "agt_w", bridge_id = "br_r")
		task := publish_task(t, fx, chain, fmt.tprintf("task_c41_jit_%s", state))
		for pass in 0 ..< 2 {
			fixture_advance(fx, 30)
			_, _, _ = task_recheck(&fx.svc, get_task(fx, string(task.task_id)), actor_from_auth(user_auth()))
		}
		rows, _ := iface.agent_list_instances_by_bridge(&fx.agents, "br_r")
		testing.expectf(t, len(rows) == 0, "%s: no instance on a bridge that is not connected (%d)", state, len(rows))
		testing.expectf(t, attempts_count(fx, get_task(fx, string(task.task_id))) == 0, "%s: no lease", state)
	}
}

@(test)
test_c41_choose_and_preview_have_no_side_effects :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c41_no_side_effects")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	seed_agent(fx, "agt_w")
	seed_bridge(fx, "br_r", false)
	remote_record(fx, "br_r", "sleeping")
	before, _, _ := iface.remote_bridge_get(&r.repo, "u1")
	for _ in 0 ..< 3 do _ = choose(log)
	after, _, _ := iface.remote_bridge_get(&r.repo, "u1")
	testing.expect(t, after.state == .Sleeping && after.state_version == before.state_version && after.updated_at == before.updated_at, "the record is untouched: no start, no hold change")
	testing.expect(t, !rb.start_in_flight(&r.svc, "u1"), "nothing kicked")
}

// C5.3 (plan §4 row 5.3, "placement on a connected bridge over the limit is refused"):
// a chain already placed on the cloud bridge (its fleet row names it) with a live,
// reusable instance there gets no grant while admission says limit_reached, and is
// granted on the same bridge once the limit is raised. Choose_bridge is never asked:
// the matcher's placement check and the grant's re-read refuse it.
@(private = "file")
limit_over :: proc(ctx: rawptr, owner: domain.User_ID) -> rb.Admission {
	if (^bool)(ctx)^ do return {ok = false, reason = rb.ADMISSION_LIMIT_REACHED}
	return {ok = true}
}

@(test)
test_c53_placement_on_a_connected_bridge_over_the_limit_is_refused :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c53_connected_limit")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	over := true
	rb.with_admission_check(&r.svc, limit_over, &over)
	seed_agent(fx, "agt_w")
	chain := seed_chain(t, fx, "chain_c53_lim", true)
	seed_bridge(fx, "br_r")
	remote_record(fx, "br_r", "connected")
	seed_fleet(fx, chain, "agt_w", bridge_id = "br_r")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_r", "idle")
	task := publish_task(t, fx, chain, "task_c53_lim")
	for pass in 0 ..< 2 {
		fixture_advance(fx, 30)
		_, rok, _ := task_recheck(&fx.svc, get_task(fx, string(task.task_id)), actor_from_auth(user_auth()))
		testing.expectf(t, rok, "recheck %d", pass)
	}
	confirm_holder(fx, "inst_w1")
	_, held := lease_of(fx, "inst_w1")
	testing.expect(t, !held, "no grant on a connected bridge over the limit")
	testing.expect_value(t, attempts_count(fx, get_task(fx, string(task.task_id))), 0)
	testing.expect_value(t, reason_of(fx, string(task.task_id)), REASON_REMOTE_LIMIT_REACHED)
	// The grant's own re-read refuses too (a reused live instance never reaches the
	// matcher's placement check).
	testing.expect_value(t, remote_bridge_grant_refusal(&fx.svc, "br_r").code, domain.Error_Code.Conflict)

	// A raise: admission says yes, the next pass grants on the same bridge.
	over = false
	testing.expect_value(t, remote_bridge_grant_refusal(&fx.svc, "br_r").code, domain.Error_Code.None)
	fixture_advance(fx, 30)
	_, rok, _ := task_recheck(&fx.svc, get_task(fx, string(task.task_id)), actor_from_auth(user_auth()))
	testing.expect(t, rok, "recheck after the raise")
	confirm_holder(fx, "inst_w1")
	lease, now_held := lease_of(fx, "inst_w1")
	testing.expect(t, now_held && lease.bridge_id == "br_r", "granted on the cloud bridge after the raise")
}

// Review of C5 (umbrella): start_begin on a CONNECTED cloud bridge admits every start
// reason that begins new work (a message, a restart, a coordinator dispatch or wake,
// an event wake, a bridge wake): over the limit or paused it is refused with the
// admission reason, and admitted again after a raise or a resume. Continuations of
// admitted work (a lease holder's wake, a context rollover, a provider failover, a
// reconfiguration) are not gated.
@(private = "file")
Adm_Answer :: struct {reason: string}

@(private = "file")
adm_answer :: proc(ctx: rawptr, owner: domain.User_ID) -> rb.Admission {
	a := (^Adm_Answer)(ctx)
	if a.reason != "" do return {ok = false, reason = a.reason}
	return {ok = true}
}

@(private = "file")
stop_s1 :: proc(fx: ^Fixture) {
	_ = sqlite.exec(&fx.conn, "UPDATE agent_instances SET runtime_status = 'stopped', startup_status = 'stopped' WHERE agent_instance_id = 'inst_s1';")
}

@(test)
test_c5_new_work_starts_on_a_connected_bridge_pass_admission :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c5_start_admission")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := choose_attach(fx, log); defer choose_detach(fx, log, r)
	answer := Adm_Answer{}
	rb.with_admission_check(&r.svc, adm_answer, &answer)
	seed_agent(fx, "agt_w")
	chain := seed_chain(t, fx, "chain_c5_start", true)
	seed_bridge(fx, "br_r")
	remote_record(fx, "br_r", "connected")
	seed_instance(fx, chain, "inst_s1", "agt_w", "br_r", "stopped")
	gated := []agent.Start_Reason{.User_Restart, .User_Message, .Chain_Message, .Coordinator_Wake, .Coordinator_Dispatch, .Event_Wake, .Bridge_Wake}
	continuing := []agent.Start_Reason{.Lease_Wake, .Context_Rollover, .Provider_Failover, .Reconfiguration}
	for why in ([]string{rb.ADMISSION_LIMIT_REACHED, rb.ADMISSION_PAUSED}) {
		answer.reason = why
		want := placement_service.admission_reason(why)
		for reason in gated {
			ticket, err := agent.start_begin(&log.service, user_auth(), "inst_s1", {reason = reason, if_live = .Keep})
			agent.start_ticket_destroy(&ticket)
			testing.expectf(t, err.code == .Conflict && strings.contains(err.details_json, want), "%v %s: refused with %s, got %v %s", reason, why, want, err.code, err.details_json)
		}
		for reason in continuing {
			ticket, err := agent.start_begin(&log.service, user_auth(), "inst_s1", {reason = reason, if_live = .Keep})
			agent.start_ticket_destroy(&ticket)
			testing.expectf(t, !strings.contains(err.details_json, want), "%v %s: not gated, got %s", reason, why, err.details_json)
			stop_s1(fx) // a continuation may have launched it: stopped again for the next start
		}
	}
	// A raise (or a resume): admission says yes and nothing is refused for it.
	answer.reason = ""
	for reason in gated {
		ticket, err := agent.start_begin(&log.service, user_auth(), "inst_s1", {reason = reason, if_live = .Keep})
		agent.start_ticket_destroy(&ticket)
		testing.expectf(t, !strings.contains(err.details_json, "remote_limit_reached") && !strings.contains(err.details_json, "remote_paused"), "%v admitted, got %s", reason, err.details_json)
		stop_s1(fx)
	}
}
