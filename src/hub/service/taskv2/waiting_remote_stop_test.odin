package taskv2

// C9 9.2: a holder on a cloud bridge whose lease becomes a waiting claim (submit
// or block) keeps its process for a grace window, then is stopped (reason
// waiting_remote, not a user stop). A grant inside the grace reuses the live
// process; a grant while the stop is in flight waits for it to land, then
// relaunches the holder. A sleeping holder is relaunched by rework the same way.
// Local bridges are unchanged. New work never reuses an instance that recorded
// `agent sleep` (it is going to sleep).

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import agent "odin_test:hub/service/agent"

@(private = "file")
WR_BRIEF :: `{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r"]}`

@(private = "file")
WR_WAKE_ON :: `["task.review_verdict"]`

@(private = "file")
Wr_Remote :: struct {
	impl: sqlite.Remote_Bridge_Repo_SQLite,
	repo: iface.Remote_Bridge_Repository,
}

// wr_attach: a sqlite remote_bridges repository whose (single) record names
// `cloud_bridge` as the owner's connected cloud bridge.
@(private = "file")
wr_attach :: proc(fx: ^Fixture, cloud_bridge: string) -> ^Wr_Remote {
	r := new(Wr_Remote)
	r.repo = sqlite.new_remote_bridge_repository(&r.impl, &fx.conn)
	fx.svc.remote_bridges = &r.repo
	// Tests set states directly; the guard trigger is covered by the remote_bridge suite.
	_ = sqlite.exec(&fx.conn, "DROP TRIGGER IF EXISTS remote_bridges_transition_guard;")
	seed_bridge(fx, cloud_bridge)
	_ = sqlite.exec(&fx.conn, fmt.tprintf("INSERT INTO remote_bridges (owner_user_id, bridge_id, state, last_reason, created_at, updated_at) VALUES ('u1', '%s', 'connected', 't', 't', 't') ON CONFLICT(owner_user_id) DO UPDATE SET bridge_id = excluded.bridge_id, state = excluded.state;", cloud_bridge))
	_ = sqlite.exec(&fx.conn, fmt.tprintf("UPDATE bridges SET kind = 'remote' WHERE bridge_id = '%s';", cloud_bridge))
	return r
}

@(private = "file")
wr_detach :: proc(fx: ^Fixture, r: ^Wr_Remote) {
	fx.svc.remote_bridges = nil
	free(r)
}

// wr_setup: coordinator on br_1, worker inst_w1 (agt_w) on `worker_bridge`,
// reviewer inst_r1 (agt_r) on br_1; task_1 granted to and confirmed by inst_w1.
@(private = "file")
wr_setup :: proc(t: ^testing.T, fx: ^Fixture, chain_id, worker_bridge: string) -> domain.Task_Chain {
	chain := seed_live_chain(t, fx, chain_id)
	seed_fleet(fx, chain, "agt_w", bridge_id = worker_bridge)
	seed_fleet(fx, chain, "agt_r")
	seed_instance(fx, chain, "inst_w1", "agt_w", worker_bridge, "idle")
	seed_instance(fx, chain, "inst_r1", "agt_r", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1", brief = WR_BRIEF)
	confirm_holder(fx, "inst_w1")
	return chain
}

@(private = "file")
wr_fire :: proc(fx: ^Fixture, seconds: i64) {
	fixture_advance(fx, seconds)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
}

@(private = "file")
wr_inst :: proc(fx: ^Fixture, id: string) -> domain.Agent_Instance {
	inst, _, _ := iface.agent_get_instance(&fx.agents, id)
	return inst
}

@(private = "file")
wr_submit :: proc(t: ^testing.T, fx: ^Fixture, summary: string) -> bool {
	_, ok, err := lease_submit(&fx.svc, inst_auth("inst_w1"), Submit_Input{summary = summary, vcs_json = `{"head":"h1","dirty":false}`})
	return testing.expectf(t, ok, "submit: %s", err.message)
}

@(private = "file")
wr_request_changes :: proc(t: ^testing.T, fx: ^Fixture) -> bool {
	confirm_holder(fx, "inst_r1")
	_, ok, err := review_post(&fx.svc, inst_auth("inst_r1"), Review_Input{verdict = "request_changes", findings_json = `[{"path":"a.odin","line":1,"severity":"major","text":"fix"}]`})
	return testing.expectf(t, ok, "request_changes: %s", err.message)
}

@(private = "file")
wr_expect_waiting :: proc(t: ^testing.T, fx: ^Fixture, what: string, loc := #caller_location) {
	claim, held := lease_of(fx, "inst_w1")
	testing.expectf(t, held && claim.phase == domain.LEASE_PHASE_WAITING, "%s: inst_w1 keeps its waiting claim (%v %s)", what, held, claim.phase, loc = loc)
}

@(private = "file")
wr_expect_active :: proc(t: ^testing.T, fx: ^Fixture, what: string, loc := #caller_location) {
	claim, held := lease_of(fx, "inst_w1")
	testing.expectf(t, held && claim.phase == domain.LEASE_PHASE_ACTIVE && claim.task_id == "task_1", "%s: inst_w1 holds an active lease on task_1 (%v %s)", what, held, claim.phase, loc = loc)
}

// wr_stop_lands plays the bridge reporting the stopped child's exit (a waiting
// holder keeps its task pointer, so the run-fenced stop receipt does not settle
// it; the pty host's exit report does, bridge_handlers.odin), then the
// process-stopped rematch it queues.
@(private = "file")
wr_stop_lands :: proc(t: ^testing.T, fx: ^Fixture, inst_id: string, loc := #caller_location) -> bool {
	if !testing.expect(t, exec_ok(t, fx, fmt.tprintf("UPDATE agent_instances SET runtime_status='stopped', startup_status='stopped', status_message='pty_child_exited', stopped_at='%s' WHERE agent_instance_id='%s';", platform.clock_now(&fx.clock), inst_id)), loc = loc) do return false
	row, found, _ := iface.agent_get_instance(&fx.agents, inst_id)
	if !testing.expect(t, found, loc = loc) do return false
	defer domain.agent_instance_destroy(&row)
	on_match_process_stopped(&fx.svc, row)
	for len(fx.svc.pending_match_probes) > 0 do drain_match_probe(&fx.svc)
	return true
}

// rematch_due_within: a Rematch for the task is pending within `ms` of now.
@(private = "file")
rematch_due_within :: proc(fx: ^Fixture, task_id: string, ms: i64) -> bool {
	now := now_ms(&fx.clock)
	for timer in fx.svc.timers.heap do if timer.kind == .Rematch && timer.key == task_id && timer.due_ms <= now + ms do return true
	return false
}

@(test)
test_remote_holder_stops_after_the_grace_on_submit_and_block :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c92_grace")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := wr_attach(fx, "br_r")
	defer wr_detach(fx, r)
	_ = wr_setup(t, fx, "chain_c92_grace", "br_r")
	wr_expect_active(t, fx, "first grant on the cloud bridge")

	// Submit: kept through the grace, stopped once it ends; the claim stays.
	if !wr_submit(t, fx, "v1") do return
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.In_Review)
	submitted, _ := lease_of(fx, "inst_w1")
	wake_log_reset(log)
	wr_fire(fx, WAITING_REMOTE_STOP_SECONDS - 1)
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "inside the grace the holder keeps its process")
	wr_fire(fx, 2)
	testing.expect(t, wake_log_has_stop(log, "inst_w1"), "the grace ended: the cloud holder is stopped")
	inst := wr_inst(fx, "inst_w1")
	testing.expect_value(t, inst.stop_reason, string(STOP_REASON_WAITING_REMOTE))
	testing.expect_value(t, inst.stopped_by, "")
	testing.expect(t, !agent.stop_reason_is_user(STOP_REASON_WAITING_REMOTE), "waiting_remote is not a user stop")
	testing.expect(t, lease_stop_reason(inst.stop_reason), "a grant supersedes waiting_remote")
	wr_expect_waiting(t, fx, "after the stop")
	still, _ := lease_of(fx, "inst_w1")
	testing.expect_value(t, still.lease_id, submitted.lease_id)

	// Rework after the stop landed relaunches it and clears the reason.
	if !wr_stop_lands(t, fx, "inst_w1") do return
	generation := wr_inst(fx, "inst_w1").run_count
	wake_log_reset(log)
	if !wr_request_changes(t, fx) do return
	wr_expect_active(t, fx, "rework")
	testing.expect(t, wake_log_has_run(log, "inst_w1"), "rework wakes the stopped holder")
	relaunched := wr_inst(fx, "inst_w1")
	testing.expect_value(t, relaunched.run_count, generation + 1)
	testing.expect_value(t, relaunched.stop_reason, "")
	confirm_holder(fx, "inst_w1")

	// Block: the same grace, then the same stop.
	_, blocked, berr := lease_block(&fx.svc, inst_auth("inst_w1"), Block_Input{waiting_on_json = `{"kind":"human","reason":"which option?"}`})
	if !testing.expectf(t, blocked, "block: %s", berr.message) do return
	wake_log_reset(log)
	wr_fire(fx, WAITING_REMOTE_STOP_SECONDS - 1)
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "inside the grace after a block the holder keeps its process")
	wr_fire(fx, 2)
	testing.expect(t, wake_log_has_stop(log, "inst_w1"), "the grace after a block ended: stopped")
	testing.expect_value(t, wr_inst(fx, "inst_w1").stop_reason, string(STOP_REASON_WAITING_REMOTE))
	wr_expect_waiting(t, fx, "after the block stop")
}

@(test)
test_answer_inside_the_grace_keeps_the_live_holder :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c92_answer")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := wr_attach(fx, "br_r")
	defer wr_detach(fx, r)
	_ = wr_setup(t, fx, "chain_c92_answer", "br_r")
	generation := wr_inst(fx, "inst_w1").run_count
	_, blocked, berr := lease_block(&fx.svc, inst_auth("inst_w1"), Block_Input{waiting_on_json = `{"kind":"human","reason":"which option?"}`})
	if !testing.expectf(t, blocked, "block: %s", berr.message) do return
	wake_log_reset(log)
	wr_fire(fx, 60)
	_, answered, aerr := task_answer(&fx.svc, get_task(fx, "task_1"), Actor{kind = ACTOR_USER, id = "u1"}, "the first one")
	if !testing.expectf(t, answered, "answer: %s", aerr.message) do return
	wr_expect_active(t, fx, "the answer re-grants the holder")
	testing.expect_value(t, wr_inst(fx, "inst_w1").run_count, generation)
	confirm_holder(fx, "inst_w1")
	// The grace timer fires and finds an active lease: nothing is stopped.
	wr_fire(fx, WAITING_REMOTE_STOP_SECONDS)
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "a holder granted inside the grace keeps its live process")
	wr_expect_active(t, fx, "after the grace")
	inst := wr_inst(fx, "inst_w1")
	testing.expect_value(t, inst.run_count, generation)
	testing.expect_value(t, inst.stop_reason, "")
}

@(test)
test_regrant_while_the_stop_is_in_flight_waits_then_relaunches :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c92_inflight")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := wr_attach(fx, "br_r")
	defer wr_detach(fx, r)
	_ = wr_setup(t, fx, "chain_c92_inflight", "br_r")
	if !wr_submit(t, fx, "v1") do return
	wr_fire(fx, WAITING_REMOTE_STOP_SECONDS + 1)
	testing.expect_value(t, wr_inst(fx, "inst_w1").stop_reason, string(STOP_REASON_WAITING_REMOTE))
	generation := wr_inst(fx, "inst_w1").run_count
	// The stop has not landed (the process is still alive) when rework arrives.
	wake_log_reset(log)
	if !wr_request_changes(t, fx) do return
	task := get_task(fx, "task_1")
	testing.expect_value(t, task.state, domain.Task_State.Ready)
	wr_expect_waiting(t, fx, "rework while the stop is in flight")
	testing.expect(t, !wake_log_has_run(log, "inst_w1"), "the live holder is not nudged under its own stop")
	testing.expect_value(t, task.blocked_on_json, "")
	body := placement_body(fx, "task_1")
	testing.expect(t, !strings.contains(body, "stop confirmation") && !strings.contains(body, "pending runtime action"), body)
	testing.expect(t, rematch_due_within(fx, "task_1", STOP_IN_FLIGHT_REMATCH_MS), "a short rematch is armed")
	// A pass before the stop lands still waits.
	wr_fire(fx, STOP_IN_FLIGHT_REMATCH_MS / 1000 + 1)
	wr_expect_waiting(t, fx, "the rematch before the stop landed")
	testing.expect_value(t, wr_inst(fx, "inst_w1").run_count, generation)
	// The stop lands: the next pass relaunches the holder.
	wake_log_reset(log)
	if !wr_stop_lands(t, fx, "inst_w1") do return
	wr_expect_active(t, fx, "after the stop landed")
	testing.expect(t, wake_log_has_run(log, "inst_w1"), "the holder is relaunched")
	inst := wr_inst(fx, "inst_w1")
	testing.expect_value(t, inst.run_count, generation + 1)
	testing.expect_value(t, inst.stop_reason, "")
	testing.expect_value(t, get_task(fx, "task_1").blocked_on_json, "")
}

@(test)
test_rework_relaunches_a_sleeping_holder_and_clears_sleep :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c92_sleep")
	defer lease_fixture_close(fx, log)
	if !ok do return
	_ = wr_setup(t, fx, "chain_c92_sleep", "br_1")
	if !wr_submit(t, fx, "v1") do return
	// `agent sleep` while waiting for review: the sleep is recorded, then the stop.
	_, set_err := iface.agent_set_sleep(&fx.agents, "inst_w1", WR_WAKE_ON, "")
	testing.expect_value(t, set_err.code, domain.Error_Code.None)
	row, stopped, serr := agent.stop_instance(&log.service, contracts.Auth_Context{kind = .Internal_User, user_id = "u1"}, "inst_w1", {reason = agent.STOP_AGENT_SLEEP, run_fenced = true})
	domain.agent_instance_destroy(&row)
	if !testing.expectf(t, stopped, "sleep stop: %s", serr.message) do return
	generation := wr_inst(fx, "inst_w1").run_count
	// Rework before the sleep stop landed waits for it, without a card.
	wake_log_reset(log)
	if !wr_request_changes(t, fx) do return
	wr_expect_waiting(t, fx, "rework while the sleep stop is in flight")
	testing.expect(t, !wake_log_has_run(log, "inst_w1"), "the going-to-sleep holder is not nudged")
	testing.expect_value(t, get_task(fx, "task_1").blocked_on_json, "")
	testing.expect(t, !strings.contains(placement_body(fx, "task_1"), "stop confirmation"), "no grant refusal is recorded while the sleep stop lands")
	testing.expect(t, rematch_due_within(fx, "task_1", STOP_IN_FLIGHT_REMATCH_MS), "a short rematch is armed")
	// Asleep: the rework relaunches it, clearing the reason and the sleep.
	wake_log_reset(log)
	if !wr_stop_lands(t, fx, "inst_w1") do return
	wr_expect_active(t, fx, "rework of a sleeping holder")
	testing.expect(t, wake_log_has_run(log, "inst_w1"), "the sleeping holder is relaunched")
	inst := wr_inst(fx, "inst_w1")
	testing.expect_value(t, inst.run_count, generation + 1)
	testing.expect_value(t, inst.stop_reason, "")
	sleep, found, gerr := iface.agent_get_sleep(&fx.agents, "inst_w1")
	testing.expect(t, found, gerr.message)
	testing.expect_value(t, sleep.wake_on, "")
	testing.expect_value(t, sleep.until, "")
}

@(test)
test_local_holder_keeps_running_on_submit :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c92_local")
	defer lease_fixture_close(fx, log)
	if !ok do return
	r := wr_attach(fx, "br_cloud") // the owner's cloud bridge is another bridge
	defer wr_detach(fx, r)
	_ = wr_setup(t, fx, "chain_c92_local", "br_1")
	generation := wr_inst(fx, "inst_w1").run_count
	if !wr_submit(t, fx, "v1") do return
	wake_log_reset(log)
	wr_fire(fx, WAITING_REMOTE_STOP_SECONDS + 1)
	wr_fire(fx, WAITING_REMOTE_STOP_SECONDS + 1)
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "a holder on a local bridge keeps its process")
	inst := wr_inst(fx, "inst_w1")
	testing.expect_value(t, inst.stop_reason, "")
	testing.expect_value(t, inst.run_count, generation)
	wr_expect_waiting(t, fx, "local submit")
}

@(test)
test_a_going_to_sleep_instance_is_not_reused_for_new_work :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c92_race")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_c92_race")
	seed_fleet(fx, chain, "agt_w", capacity = 2)
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	// inst_w1 recorded its sleep; its stop has not been recorded yet.
	_, set_err := iface.agent_set_sleep(&fx.agents, "inst_w1", WR_WAKE_ON, "")
	testing.expect_value(t, set_err.code, domain.Error_Code.None)
	wake_log_reset(log)
	_ = publish_task(t, fx, chain, "task_1")
	_, held := lease_of(fx, "inst_w1")
	testing.expect(t, !held, "the going-to-sleep instance gets no new lease")
	testing.expect(t, !wake_log_has_run(log, "inst_w1"), "the going-to-sleep instance is not woken")
	leases, _ := iface.taskchain_list_leases_by_task(&fx.repo, "task_1")
	other := ""
	for l in leases do if l.kind == domain.LEASE_KIND_WORK do other = l.holder_instance_id
	testing.expectf(t, other != "" && other != "inst_w1", "the work goes to another instance (%q)", other)
}
