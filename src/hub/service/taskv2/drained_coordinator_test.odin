package taskv2

// C9 9.4: an idle coordinator on a cloud bridge sleeps with the bridge drain. A
// live coordinator with no lease does not keep the bridge busy; once the bridge is
// sleeping with no open run (its container read stopped) the coordinator is Exited
// (container_stopped) on the real liveness path; and its idle timers do nothing,
// and never retry, while the cloud bridge is away (draining with the run still
// open, or sleeping).

import "core:fmt"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import project "odin_test:hub/service/project"
import agent "odin_test:hub/service/agent"
import rb "odin_test:hub/service/remote_bridge"

@(private = "file")
Dc_Remote :: struct {
	impl: sqlite.Remote_Bridge_Repo_SQLite,
	repo: iface.Remote_Bridge_Repository,
	svc:  rb.Service,
}

@(private = "file")
dc_state :: proc(fx: ^Fixture, state: string) {
	_ = sqlite.exec(&fx.conn, fmt.tprintf("UPDATE remote_bridges SET state = '%s' WHERE owner_user_id = 'u1';", state))
}

@(private = "file")
dc_idle_timers :: proc(svc: ^Service, id: string) -> int {
	n := 0
	for timer in svc.timers.heap {
		if timer.key == id && (timer.kind == .Coordinator_Idle || timer.kind == .Coordinator_Idle_Completed) do n += 1
	}
	return n
}

@(private = "file")
dc_now_unix :: proc(fx: ^Fixture) -> (string, i64) {
	now := platform.clock_now(&fx.clock)
	ms, _ := platform.rfc3339_to_unix_ms(now)
	return now, ms / 1000
}

@(test)
test_drained_cloud_coordinator_is_exited_and_idle_timers_stop :: proc(t: ^testing.T) {
	ifx, ok := idle_fixture(t, "c94_drained")
	defer idle_fixture_close(ifx)
	if !ok do return
	fx := ifx.fx
	r := new(Dc_Remote)
	defer free(r)
	r.repo = sqlite.new_remote_bridge_repository(&r.impl, &fx.conn)
	r.svc = rb.new_service(&r.repo, &fx.clock)
	fx.svc.remote_bridges = &r.repo
	ifx.wake.service.remote_bridges = &r.svc
	defer {
		fx.svc.remote_bridges = nil
		ifx.wake.service.remote_bridges = nil
	}
	// Tests set states directly; the guard trigger is covered by the remote_bridge suite.
	_ = sqlite.exec(&fx.conn, "DROP TRIGGER IF EXISTS remote_bridges_transition_guard;")
	// The real liveness answers, not the seed-row translation.
	ifx.wake.service.fixture_start_fact = nil
	fx.svc.fixture_process_fact = nil

	// The coordinator ran (run 1) on the owner's cloud bridge br_r, now connected.
	seed_bridge(fx, "br_r")
	_ = sqlite.exec(&fx.conn, "INSERT INTO remote_bridges (owner_user_id, bridge_id, state, last_reason, created_at, updated_at) VALUES ('u1', 'br_r', 'connected', 't', 't', 't');")
	_ = sqlite.exec(&fx.conn, "UPDATE bridges SET kind = 'remote' WHERE bridge_id = 'br_r';")
	testing.expect(t, exec_ok(t, fx, "UPDATE agent_instances SET bridge_id = 'br_r', run_count = 1, launch_epoch = 'e1' WHERE agent_instance_id = 'inst_coord';"), "coordinator on br_r")
	now, unix := dc_now_unix(fx)
	opened, oerr := iface.remote_bridge_run_open(&r.repo, "u1", now, unix, .Starting)
	testing.expectf(t, opened && oerr.code == .None, "the container's run is open: %s", oerr.message)

	// Sleep is the bridge drain: a live coordinator with no lease is not busy.
	{
		context.allocator = context.temp_allocator
		rec, named, _ := iface.remote_bridge_find_by_bridge(&r.repo, "br_r")
		testing.expect(t, named, "br_r is a cloud bridge")
		testing.expect(t, !rb.busy_now(&r.svc, rec), "an idle live coordinator does not hold the bridge busy")
	}

	// The bridge drains: disconnected, the run still open (the container may run).
	dc_state(fx, "draining")
	set_bridge_status(fx, "br_r", false)
	project.bridge_runtime_registry_mark_offline(ifx.wake.service.bridge_runtime_registry, "br_r", 0)
	update_coord(ifx, runtime_status = "unreachable")
	inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_coord")
	fact := agent.agent_liveness(&ifx.wake.service, inst, cache_only = true)
	domain.agent_instance_destroy(&inst)
	testing.expectf(t, fact.state != .Exited, "a draining bridge with an open run proves nothing: %v", fact)
	// The idle timers do nothing and do not retry while the cloud bridge is away.
	note_user_activity(&fx.svc, "inst_coord")
	testing.expect_value(t, dc_idle_timers(&fx.svc, "inst_coord"), 2)
	idle_tick(ifx, IDLE_Y + 1)
	testing.expect_value(t, len(ifx.stops.ids), 0)
	testing.expect_value(t, dc_idle_timers(&fx.svc, "inst_coord"), 0)
	// A stop that was decided while connected and failed once the bridge left is not retried.
	ifx.stops.refuse = true
	stop := Coordinator_Idle_Stop{owner = "u1", instance_id = "inst_coord", reason = COORDINATOR_IDLE_REASON, kind = .Coordinator_Idle, armed = idle_stamp(ifx)}
	coordinator_idle_stop_after_commit(&fx.svc, stop, idle_now(ifx))
	testing.expect_value(t, len(ifx.stops.ids), 1)
	testing.expect_value(t, dc_idle_timers(&fx.svc, "inst_coord"), 0)
	ifx.stops.refuse = false

	// The monitor read the container stopped: the run closes and the record sleeps.
	dc_state(fx, "sleeping")
	now, unix = dc_now_unix(fx)
	closed, cerr := iface.remote_bridge_run_close(&r.repo, "u1", now, unix, .Stopped)
	testing.expectf(t, closed && cerr.code == .None, "run closed: %s", cerr.message)
	inst, _, _ = iface.agent_get_instance(&fx.agents, "inst_coord")
	for mode in 0 ..< 3 {
		got := agent.agent_liveness(&ifx.wake.service, inst, cache_only = mode == 0, for_launch = mode == 1)
		testing.expectf(t, got.state == .Exited && got.reason == .container_stopped, "mode %d: drained coordinator is exited (container_stopped), got %v", mode, got)
	}
	testing.expect(t, match_process_fact(&fx.svc, nil, inst, ifx.chain.chain_id).state == .Exited, "the scheduler sees it exited")
	domain.agent_instance_destroy(&inst)
	// Disabled with no open run is the same evidence.
	dc_state(fx, "disabled")
	inst, _, _ = iface.agent_get_instance(&fx.agents, "inst_coord")
	testing.expect_value(t, agent.agent_liveness(&ifx.wake.service, inst, cache_only = true).reason, agent.Agent_Liveness_Reason.container_stopped)
	domain.agent_instance_destroy(&inst)
	dc_state(fx, "sleeping")
	note_user_activity(&fx.svc, "inst_coord")
	idle_tick(ifx, IDLE_Y + 1)
	testing.expect_value(t, len(ifx.stops.ids), 1) // nothing new was stopped
	testing.expect_value(t, dc_idle_timers(&fx.svc, "inst_coord"), 0)
}
