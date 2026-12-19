package main

// F6 (REQ-HP-8 step 5): a Hub agent start that arrives before the first hosted pass is held and runs
// once the gate opens; it is never refused into a Hub that does not retry it (agent_start_hold.odin).

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import ws "odin_test:lib/ws"

@(private = "file")
Hold_Test :: struct {
	launches: [dynamic]string, // launch frames that reached the launcher
	sent:     [dynamic]string, // frames the handler sent to the Hub
	requeued: [dynamic]string, // command ids the release put back on the dispatcher
	texts:    [dynamic]string, // their frames, as the dispatcher would run them
}

@(private = "file")
hold_test: Hold_Test

@(private = "file")
hold_test_gate :: proc() -> string { return bridge_agent_gate(kick = nil) }

@(private = "file")
hold_test_launch :: proc(command_id, text: string, deadline: i64) -> (bool, string, Bridge_Error) {
	append(&hold_test.launches, strings.clone(text, runtime.default_allocator()))
	return true, "", {}
}

@(private = "file")
hold_test_send :: proc(conn: ^ws.Connection, text: string) -> bool {
	append(&hold_test.sent, strings.clone(text, runtime.default_allocator()))
	return true
}

@(private = "file")
hold_test_requeue :: proc(command_type, command_id, text: string) -> bool {
	append(&hold_test.requeued, strings.clone(command_id, runtime.default_allocator()))
	append(&hold_test.texts, strings.clone(text, runtime.default_allocator()))
	return true
}

@(private = "file")
hold_test_status :: proc(conn: ^ws.Connection, instance_id: string) {}

// The retry's reconcile kick: each call is one pass; the pass numbered hold_test_kick_succeeds_at
// completes (opens the gate), every earlier one fails as an unreachable daemon does.
@(private = "file")
hold_test_kicks: int
@(private = "file")
hold_test_kick_succeeds_at: int

@(private = "file")
hold_test_kick :: proc() {
	n := sync.atomic_add(&hold_test_kicks, 1) + 1
	at := sync.atomic_load(&hold_test_kick_succeeds_at)
	if at > 0 && n >= at {
		hosted_gate_record(true, false)
	} else {
		hosted_gate_record(false, true)
	}
}

// hold_test_setup closes and arms the gate and replaces the launch, send and requeue seams. The
// returned proc restores everything.
@(private = "file")
hold_test_setup :: proc() {
	hosted_gate_reset()
	agent_start_hold_reset()
	bridge_agent_gate_arm()
	hold_test = {}
	sync.atomic_store(&hold_test_kicks, 0)
	sync.atomic_store(&hold_test_kick_succeeds_at, 0)
	agent_start_hold_gate_proc = hold_test_gate
	agent_start_hold_kick_proc = hold_test_kick
	agent_start_hold_retry_autostart = false
	agent_start_hold_requeue_proc = hold_test_requeue
	bridge_start_launch_proc = hold_test_launch
	bridge_start_send_proc = hold_test_send
	bridge_start_status_proc = hold_test_status
}

@(private = "file")
hold_test_teardown :: proc() {
	agent_start_hold_reset()
	bridge_agent_gate_disarm()
	hosted_gate_reset()
	agent_start_hold_gate_proc = proc() -> string { return bridge_agent_gate() }
	agent_start_hold_kick_proc = proc() { _ = bridge_agent_gate() }
	agent_start_hold_retry_autostart = true
	agent_start_hold_requeue_proc = bridge_command_dispatch_requeue
	bridge_start_launch_proc = bridge_start_launch
	bridge_start_send_proc = bridge_hub_send
	bridge_start_status_proc = bridge_wake_report_failed_status
	for lists in ([]^[dynamic]string{&hold_test.launches, &hold_test.sent, &hold_test.requeued, &hold_test.texts}) {
		for s in lists^ do delete(s, runtime.default_allocator())
		delete(lists^)
	}
	hold_test = {}
}

@(private = "file")
hold_test_frame :: proc(command_id, instance_id: string, run_count: int) -> string {
	run := "6" if run_count == 6 else "7"
	return strings.concatenate({
		`{"type":"start_agent","protocol_version":1,"command_id":"`, command_id, `","chain_id":"","agent_instance_id":"`, instance_id,
		`","payload":{"run":[{"deliver":"launch","launch":{"command_id":"`, command_id, `_l","agent_instance_id":"`, instance_id,
		`","run_count":`, run, `}}],"stop":[]}}`,
	}, context.temp_allocator)
}

// The drill's step 5: a user restart lands while the gate is closed. Nothing is launched or refused;
// when the first pass completes the same command goes back to the dispatcher, and run as the dispatcher
// runs it, it launches once and answers succeeded.
@(test)
test_agent_start_held_until_gate_opens_then_launched :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hold_test_setup()
	defer hold_test_teardown()

	frame := hold_test_frame("cmd_launch_1_inst_f6", "inst_f6", 6)
	bridge_hub_handle_start_agent(nil, frame)
	testing.expect_value(t, len(hold_test.launches), 0)
	testing.expect_value(t, len(hold_test.sent), 0) // no bridge_reconciling refusal the Hub would drop
	testing.expect_value(t, agent_start_hold_count(), 1)

	// A Hub retry of the same command while it is held is not held twice.
	bridge_hub_handle_start_agent(nil, frame)
	testing.expect_value(t, agent_start_hold_count(), 1)

	hosted_gate_record(true, false) // the first hosted pass completed
	testing.expect_value(t, agent_start_hold_count(), 0)
	if !testing.expect_value(t, len(hold_test.requeued), 1) do return
	testing.expect_value(t, hold_test.requeued[0], "cmd_launch_1_inst_f6")

	// The dispatcher runs it again: the gate is open now, so it launches.
	bridge_hub_handle_start_agent(nil, hold_test.texts[0])
	testing.expect_value(t, len(hold_test.launches), 1)
	if !testing.expect_value(t, len(hold_test.sent), 1) do return
	testing.expect(t, strings.contains(hold_test.sent[0], `"succeeded"`), hold_test.sent[0])

	// A gate that opened once stays open: a second record releases nothing more.
	hosted_gate_record(true, false)
	testing.expect_value(t, len(hold_test.requeued), 1)
}

// The first pass fails (the daemon is unreachable) and no Hub command follows: the retry asks for
// passes until one completes, then the held start is released and launched once. No failure result
// reaches the Hub on the way (nothing a restart budget or failure attempt could count).
@(test)
test_agent_start_held_across_failed_first_pass :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hold_test_setup()
	defer hold_test_teardown()
	sync.atomic_store(&hold_test_kick_succeeds_at, 3)

	bridge_hub_handle_start_agent(nil, hold_test_frame("cmd_f6_fail", "inst_f6", 6))
	testing.expect_value(t, agent_start_hold_count(), 1)
	hosted_gate_record(false, true) // the first pass: daemon unreachable, gate stays closed
	testing.expect_value(t, agent_start_hold_count(), 1)

	testing.expect(t, agent_start_hold_retry_tick(), "pass 1 fails: still held")
	testing.expect(t, agent_start_hold_retry_tick(), "pass 2 fails: still held")
	testing.expect_value(t, len(hold_test.requeued), 0)
	testing.expect(t, !agent_start_hold_retry_tick(), "pass 3 completes: released")
	testing.expect_value(t, sync.atomic_load(&hold_test_kicks), 3)
	testing.expect_value(t, agent_start_hold_count(), 0)
	if !testing.expect_value(t, len(hold_test.requeued), 1) do return
	testing.expect_value(t, hold_test.requeued[0], "cmd_f6_fail")
	testing.expect_value(t, len(hold_test.sent), 0) // nothing was refused or failed

	bridge_hub_handle_start_agent(nil, hold_test.texts[0]) // the dispatcher runs it
	testing.expect_value(t, len(hold_test.launches), 1)
	if !testing.expect_value(t, len(hold_test.sent), 1) do return
	testing.expect(t, strings.contains(hold_test.sent[0], `"succeeded"`), hold_test.sent[0])
	testing.expect(t, !agent_start_hold_retry_tick(), "nothing held: the retry ends")
}

// The same, driven by the retry thread a hold starts, with no other trigger at all.
@(test)
test_agent_start_hold_retry_thread_releases :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hold_test_setup()
	defer hold_test_teardown()
	sync.atomic_store(&hold_test_kick_succeeds_at, 2)
	agent_start_hold_retry_autostart = true

	bridge_hub_handle_start_agent(nil, hold_test_frame("cmd_f6_thread", "inst_f6", 6))
	hosted_gate_record(false, true)
	testing.expect(t, agent_start_hold_retry_active())
	deadline := time.tick_now()
	for agent_start_hold_retry_active() && time.tick_since(deadline) < 4 * AGENT_START_HOLD_RETRY_INTERVAL do time.sleep(20 * time.Millisecond)
	testing.expect(t, !agent_start_hold_retry_active(), "the retry thread ends once released")
	testing.expect_value(t, agent_start_hold_count(), 0)
	testing.expect_value(t, sync.atomic_load(&hold_test_kicks), 2)
	if testing.expect_value(t, len(hold_test.requeued), 1) do testing.expect_value(t, hold_test.requeued[0], "cmd_f6_thread")
}

// Two restarts in the window launch only the newer run once the gate opens (no two launches back to
// back); a stop that follows a held start drops it, so the gate opening does not undo the stop.
@(test)
test_agent_start_hold_replaces_and_drops :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hold_test_setup()
	defer hold_test_teardown()

	bridge_hub_handle_start_agent(nil, hold_test_frame("cmd_a", "inst_f6", 6))
	bridge_hub_handle_start_agent(nil, hold_test_frame("cmd_b", "inst_f6", 7))
	bridge_hub_handle_start_agent(nil, hold_test_frame("cmd_c", "inst_other", 6))
	testing.expect_value(t, agent_start_hold_count(), 2)

	agent_start_hold_drop("inst_other")
	testing.expect_value(t, agent_start_hold_count(), 1)

	hosted_gate_record(true, false)
	if !testing.expect_value(t, len(hold_test.requeued), 1) do return
	testing.expect_value(t, hold_test.requeued[0], "cmd_b")
	testing.expect(t, strings.contains(hold_test.texts[0], `"run_count":7`), hold_test.texts[0])
	testing.expect_value(t, len(hold_test.launches), 0)
}

// A connection that never armed the gate (and an open gate) runs starts at once, as before.
@(test)
test_agent_start_not_held_when_gate_open :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hold_test_setup()
	defer hold_test_teardown()

	bridge_agent_gate_disarm()
	bridge_hub_handle_start_agent(nil, hold_test_frame("cmd_1", "inst_f6", 6))
	testing.expect_value(t, agent_start_hold_count(), 0)
	testing.expect_value(t, len(hold_test.launches), 1)

	bridge_agent_gate_arm()
	hosted_gate_record(true, false)
	bridge_hub_handle_start_agent(nil, hold_test_frame("cmd_2", "inst_f6", 7))
	testing.expect_value(t, agent_start_hold_count(), 0)
	testing.expect_value(t, len(hold_test.launches), 2)
	testing.expect_value(t, len(hold_test.requeued), 0)
}

// A full table falls back to the launch path's own refusal, which still names the retriable gate code.
@(test)
test_agent_start_hold_bounded :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hold_test_setup()
	defer hold_test_teardown()

	for i in 0..<AGENT_START_HOLD_LIMIT {
		id := strings.concatenate({"inst_", strings.repeat("x", i + 1, context.temp_allocator)}, context.temp_allocator)
		testing.expect(t, agent_start_hold("start_agent", strings.concatenate({"cmd_", id}, context.temp_allocator), hold_test_frame("c", id, 6)))
	}
	testing.expect_value(t, agent_start_hold_count(), AGENT_START_HOLD_LIMIT)
	testing.expect(t, !agent_start_hold("start_agent", "cmd_over", hold_test_frame("cmd_over", "inst_over", 6)))
	testing.expect_value(t, agent_start_hold_count(), AGENT_START_HOLD_LIMIT)
}

// The release goes through the production dispatcher: the job is queued on the current connection's
// generation under the agent's ordering key, with a fresh budget, and its claim is queued again so a
// Hub retry of the id is answered "accepted" until it ran.
@(test)
test_agent_start_requeue_into_dispatcher :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.default_allocator()
	// No handler threads: mark the dispatcher started around saved, empty queues (as
	// hub_dispatch_wait_test does) and restore every process global.
	if !testing.expect(t, !bridge_dispatch_initialized) do return
	queues := []^[dynamic]Bridge_Dispatch_Job{&bridge_dispatch_lifecycle, &bridge_dispatch_interactive, &bridge_dispatch_background, &bridge_dispatch_exclusive, &bridge_dispatch_general_io, &bridge_dispatch_shell, &bridge_dispatch_model_discovery}
	saved: [7][dynamic]Bridge_Dispatch_Job
	for q, i in queues { saved[i] = q^; q^ = nil }
	metrics, keys, claims, generation := bridge_dispatch_metrics, bridge_dispatch_active_keys, bridge_dispatch_claims, bridge_dispatch_generation
	owned, cost := bridge_dispatch_owned_bytes, bridge_dispatch_queued_cost
	bridge_dispatch_metrics, bridge_dispatch_active_keys, bridge_dispatch_claims, bridge_dispatch_generation = {}, nil, nil, 42
	bridge_dispatch_owned_bytes, bridge_dispatch_queued_cost = 0, 0
	bridge_dispatch_initialized = true
	defer {
		for q, i in queues { delete(q^); q^ = saved[i] }
		for c in bridge_dispatch_claims { delete(c.command_id); delete(c.result_json) }
		delete(bridge_dispatch_claims)
		delete(bridge_dispatch_active_keys)
		bridge_dispatch_metrics, bridge_dispatch_active_keys, bridge_dispatch_claims, bridge_dispatch_generation = metrics, keys, claims, generation
		bridge_dispatch_owned_bytes, bridge_dispatch_queued_cost = owned, cost
		bridge_dispatch_initialized = false
	}
	// The held run left a completed claim with no result behind.
	append(&bridge_dispatch_claims, Bridge_Dispatch_Claim{command_id = strings.clone("cmd_f6"), state = .Completed})

	testing.expect(t, !bridge_command_dispatch_requeue("start_agent", "", "{}"))
	testing.expect(t, !bridge_command_dispatch_requeue("bridge_heartbeat_ack", "cmd_x", "{}"))
	frame := strings.concatenate({`{"type":"start_agent","command_id":"cmd_f6","agent_instance_id":"inst_f6","payload":{"run":[],"stop":[]}}`})
	defer delete(frame)
	testing.expect(t, bridge_command_dispatch_requeue("start_agent", "cmd_f6", frame))
	testing.expect_value(t, bridge_dispatch_claims[0].state, Bridge_Dispatch_Claim_State.Queued)

	job, ok := bridge_command_dispatch_take(.Lifecycle)
	if !testing.expect(t, ok) do return
	testing.expect_value(t, job.generation, i64(42))
	testing.expect_value(t, job.ordering_key, "agent:inst_f6")
	testing.expect_value(t, job.command_id, "cmd_f6")
	testing.expect(t, job.deadline_ns > job.enqueued_ns)
	worker: Bridge_Dispatch_Worker
	bridge_command_dispatch_finish(&worker, &job)
	testing.expect_value(t, bridge_dispatch_queued_cost, 0)
}
