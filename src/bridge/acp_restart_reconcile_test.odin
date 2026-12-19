#+build !windows
package main

// F2 (iss_18f2559a454a05c3): what the reconnect after a bridge restart does with an ACP agent, driven
// from the Hub's instance list through bridge_agent_reconcile_fetch and
// bridge_agent_reconcile_acp_intents, as bridge_agent_instance_reconcile_now does. A live child of the
// current launch is re-attached (no spawn, no close); one that died while the bridge was away is
// reported exited with the daemon's evidence, never left blocked and never respawned in place.
// Real token store, journal and reconcile; the daemon boundary is T4_Recovery_Fixture's.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import httpc "odin_test:lib/httpc"

F2_PID :: 1_999_999_001 // outside every OS pid range: a recorded identity of it reads as gone

@(private = "file")
f2_hub_page: string

// The Hub's list as GET /api/v1/agent-instances serves it: integers on the wire.
@(private = "file")
f2_hub_fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
	return httpc.Response{status = 200, body = transmute([]byte)strings.clone(f2_hub_page)}, .None
}

@(private = "file")
f2_exits: [dynamic]string

@(private = "file")
f2_observe_exit :: proc(instance: string, run_count: int, lost: bool) {
	append(&f2_exits, fmt.aprintf("%s run=%d lost=%v", instance, run_count, lost, allocator = runtime.heap_allocator()))
}

// A live re-attach restores the journal into the existing child's pipe: no initialize, new or load.
@(private = "file")
f2_live_connect :: proc(r: ^ACP_Runtime, _: string, after_seq: u64, checkpoint: string) -> bool {
	f := t4_recovery_fixture; f.rpc.r = r
	testing.expect(f.t, checkpoint != "" && r.generation == "old-generation", "the live child's own pipe generation is re-attached")
	r.client, _ = acp_rpc_open({data = &f.rpc.f, instance = r.instance, launch_epoch = r.epoch, state_path = r.state_path,
		write = acp_test_write, ack = acp_test_ack, close = acp_test_close},
		{data = &f.rpc, checkpoint = t4_runtime_checkpoint, restore_completion = t4_runtime_restore_completion})
	return acp_rpc_restore(r.client, checkpoint)
}

// The daemon's view of the re-attached child once it was killed: exited 137, its own pid.
@(private = "file")
f2_observe_killed :: proc(id: string) -> Bridge_Instance_Probe_Result {
	return {agent_instance_id = id, state = "exited", pid = F2_PID, exit_code = i32(137), source = "pty_host"}
}

F2_Case :: enum { Live, Live_Then_Killed, Gone_With_Daemon, Tombstone }

@(test)
f2_acp_live_child_is_reattached_after_bridge_restart :: proc(t: ^testing.T) { f2_test_restart(t, .Live) }

// N2 (iss_18f295097ebc0773): the re-attached child's later death reaches the Hub like a fresh child's.
@(test)
f2_acp_reattached_child_exit_is_published :: proc(t: ^testing.T) { f2_test_restart(t, .Live_Then_Killed) }

@(test)
f2_acp_child_gone_with_its_daemon_is_reported_exited :: proc(t: ^testing.T) { f2_test_restart(t, .Gone_With_Daemon) }

@(test)
f2_acp_dead_tombstone_is_reported_exited_with_its_code :: proc(t: ^testing.T) { f2_test_restart(t, .Tombstone) }

// The fetch keeps the Hub's integers: run_count read through the real fetch is the Hub's.
@(test)
f2_reconcile_fetch_keeps_hub_run_count_an_integer :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	f2_hub_page = `{"data":[{"agent_instance_id":"inst_f2_fetch","launch_epoch":"epoch_f2","runtime_transport":"acp","run_count":3,"provider":"claude","provider_profile":"claude","last_applied_seq":1797595717829}],"page":{"has_more":false}}`
	body, complete := bridge_agent_reconcile_fetch(nil, fetch = f2_hub_fetch)
	defer delete(body, runtime.heap_allocator())
	testing.expect(t, complete)
	testing.expectf(t, !strings.contains(body, "3.0000"), "rows round-trip as integers: %s", body)
	intents := bridge_agent_reconcile_acp_intents(body)
	testing.expect_value(t, intents["inst_f2_fetch"].run_count, 3)
	testing.expect_value(t, intents["inst_f2_fetch"].epoch, "epoch_f2")
}

f2_test_restart :: proc(t: ^testing.T, c: F2_Case) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&g_profile_test_mu); defer sync.mutex_unlock(&g_profile_test_mu)
	context.allocator = runtime.heap_allocator()
	root := fmt.tprintf("%s/.cache/heimdall-tests/f2-restart-%d", os.get_env("HOME", context.temp_allocator), time.tick_now()._nsec)
	bridge_make_directory_all(root); defer os.remove_all(root)
	previous_config := bridge_config; previous_profile_path := g_profile_test_store_path
	previous_io := acp_runtime_io; previous_events := acp_runtime_events; previous_fixture := t4_recovery_fixture
	previous_records := bridge_local_token_records; previous_runtimes := acp_runtimes
	previous_observer := bridge_agent_exit_observer
	bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record)
	acp_runtimes = make(map[string]^ACP_Runtime)
	f2_exits = make([dynamic]string)
	defer {
		for _, r in acp_runtimes do acp_runtime_destroy(r)
		delete(acp_runtimes); acp_runtimes = previous_runtimes
		for rec in bridge_local_token_records { delete(rec.token_hash); delete(rec.agent_instance_id); delete(rec.instance_token) }
		delete(bridge_local_token_records); bridge_local_token_records = previous_records
		for e in f2_exits do delete(e)
		delete(f2_exits)
		bridge_config = previous_config; g_profile_test_store_path = previous_profile_path
		acp_runtime_io = previous_io; acp_runtime_events = previous_events; t4_recovery_fixture = previous_fixture
		bridge_agent_exit_observer = previous_observer
	}
	bridge_config.data_dir = root; bridge_config.local_endpoint_run_dir = strings.concatenate({root, "/run"}, context.temp_allocator)
	bridge_config.daemon_id = "brg_test_f2_restart"
	g_profile_test_store_path = strings.concatenate({root, "/profiles.json"}, context.temp_allocator)
	binary := strings.concatenate({root, "/claude"}, context.temp_allocator)
	_ = os.write_entire_file(binary, "#!/bin/sh\nprintf '2.1.70 (Claude Code)\\n'\n")
	bridge_os_make_owner_executable(binary)
	profile_raw, _ := json.marshal(Provider_Profile_Store_Wire{version = PROFILE_STORE_VERSION,
		profiles = {{profile_id = "claude", provider = "claude", enabled = true, config = {binary_path = binary}}}}, allocator = context.temp_allocator)
	_ = os.write_entire_file(g_profile_test_store_path, profile_raw)
	acp_runtime_io = {t4_recovery_ensure, t4_recovery_list, t4_recovery_close, t4_recovery_spawn, t4_recovery_endpoint,
		f2_live_connect if c == .Live || c == .Live_Then_Killed else t4_recovery_connect}
	acp_runtime_events.prompt_finished = t4_recovery_finished
	bridge_agent_exit_observer = f2_observe_exit
	f := T4_Recovery_Fixture{t = t, instance = fmt.tprintf("inst_f2_restart_%v", c), provider = "claude"}; t4_recovery_fixture = &f
	if c == .Gone_With_Daemon do f.old_closed = true // the replacement daemon lists no pipe for it
	_ = t4_recovery_write_state(t, &f)
	defer {
		if f.rpc.r != nil { f.rpc.r.d.stopped = true; acp_runtime_detach(f.instance) }
		bridge_runtime_set_status(f.instance, "stopped", "idle")
		bridge_runtime_set_pty_process_alive(f.instance, false)
		if launch, exists := bridge_runtime_get_launch(f.instance); exists {
			bridge_runtime_remove_launch(f.instance)
			delete(launch.agent_instance_id); delete(launch.run_dir); delete(launch.launch_epoch)
			delete(launch.acp_session_id); delete(launch.pipe_generation)
		}
		acp_test_delete(&f.rpc.f)
	}
	// The spawn recorded the child's OS identity (bridge_agent_remember_process); a bridge restart
	// keeps it in the token store.
	sync.mutex_lock(&bridge_local_token_mutex)
	launch_key := ""
	for &rec in bridge_local_token_records do if rec.agent_instance_id == f.instance {
		rec.process_identity = {pid = F2_PID, start = 1}
		launch_key = strings.clone(rec.token_hash, context.temp_allocator)
	}
	sync.mutex_unlock(&bridge_local_token_mutex)
	// A bridge restart: no runtime state in memory (the token store and journal are on disk).
	bridge_runtime_test_reset()

	f2_hub_page = fmt.tprintf(`{{"data":[{{"agent_instance_id":"%s","launch_epoch":"recovery_epoch","runtime_transport":"acp","run_count":9,"provider":"claude","provider_profile":"claude"}}],"page":{{"has_more":false}}}}`, f.instance)
	body, complete := bridge_agent_reconcile_fetch(nil, fetch = f2_hub_fetch)
	defer delete(body, runtime.heap_allocator())
	testing.expect(t, complete)
	intents := bridge_agent_reconcile_acp_intents(body)
	testing.expect_value(t, intents[f.instance].run_count, 9)

	pipes: []Pty_Host_Pipe_Info
	meta := `{"effective_transport":"acp","launch_epoch":"recovery_epoch"}`
	switch c {
	case .Live, .Live_Then_Killed:
		pipes = make([]Pty_Host_Pipe_Info, 1, context.temp_allocator)
		pipes[0] = {instance = f.instance, generation = "old-generation", pid = F2_PID, alive = true, meta_json = meta, has_meta = true}
	case .Tombstone:
		pipes = make([]Pty_Host_Pipe_Info, 1, context.temp_allocator)
		pipes[0] = {instance = f.instance, generation = "old-generation", pid = F2_PID, alive = false, has_exit_code = true, exit_code = 137, meta_json = meta, has_meta = true}
	case .Gone_With_Daemon:
	}
	handled := acp_runtime_reconcile("fixture-daemon", pipes, intents)
	testing.expect(t, handled[f.instance])
	testing.expect_value(t, f.spawns, 0) // never relaunched in place
	snap, known := bridge_runtime_instance_snapshot(f.instance)
	// Gone with its daemon, the bridge may hold no runtime entry at all: the Hub's probe decides.
	testing.expect(t, known || c == .Gone_With_Daemon)
	testing.expect(t, snap.runtime_status != "blocked", "never blocked after a bridge restart")
	testing.expect(t, snap.runtime_reason != .acp_recovery_close_unconfirmed)
	switch c {
	case .Live, .Live_Then_Killed:
		testing.expect_value(t, f.closes, 0)
		testing.expect(t, acp_runtime_owned(f.instance), "the live child is re-attached")
		testing.expect(t, snap.pty_process_alive)
		testing.expect(t, snap.runtime_status == "starting" || snap.runtime_status == "running", snap.runtime_status)
		testing.expect_value(t, len(f2_exits), 0)
		if f.rpc.r != nil do testing.expect_value(t, f.rpc.r.generation, "old-generation")
		// The re-attach binds the child's pid and run itself: the hosted pass, which binds an adopted
		// child, skips one whose lifecycle lock the re-attach holds (N2).
		testing.expect_value(t, snap.startup.pty_pid, F2_PID)
		testing.expect_value(t, snap.startup.rec.run_count, 9)
		if c == .Live do break
		// The child is killed. The daemon's ChildExited is published bound to the child's pid and run,
		// the evidence the Hub requires, and the ACP runtime is told (its exit command lists pipes; the
		// daemon has moved on to a newer generation, so nothing more is read from the old pipe).
		f.daemon_generation = "newer-generation"
		lists_before := f.lists
		bridge_pty_host_apply_child_exited(f.instance, 137, f2_observe_killed)
		exited, _ := bridge_runtime_instance_snapshot(f.instance)
		testing.expectf(t, exited.process_exit.pid == F2_PID && exited.process_exit.code == 137 && exited.process_exit.run_count == 9,
			"exit bound to the re-attached child: %v", exited.process_exit)
		testing.expect_value(t, exited.runtime_status, "failed")
		testing.expect_value(t, exited.runtime_reason, Bridge_Runtime_Reason.pty_child_exited)
		testing.expect(t, !exited.pty_process_alive)
		testing.expect_value(t, f.lists, lists_before + 1)
		testing.expect_value(t, len(f2_exits), 1)
		if len(f2_exits) == 1 do testing.expect_value(t, f2_exits[0], fmt.tprintf("%s run=9 lost=false", f.instance))
		testing.expect(t, bridge_agent_launch_exit_reported(f.instance, launch_key))
		testing.expect_value(t, f.spawns, 0) // no relaunch
		// A duplicate ChildExited for the same run is not a second exit.
		bridge_pty_host_apply_child_exited(f.instance, 137, f2_observe_killed)
		testing.expect_value(t, len(f2_exits), 1)
	case .Gone_With_Daemon:
		// No tombstone, no exit code: the Hub resolves it with its own generation-bound probe.
		testing.expect_value(t, f.closes, 0)
		testing.expect(t, !acp_runtime_owned(f.instance))
		testing.expect(t, !snap.pty_process_alive)
		testing.expect_value(t, len(f2_exits), 1)
		if len(f2_exits) == 1 do testing.expect_value(t, f2_exits[0], fmt.tprintf("%s run=9 lost=true", f.instance))
		testing.expect(t, bridge_agent_launch_exit_reported(f.instance, launch_key))
	case .Tombstone:
		// The daemon kept the exit: reported with its code, bound to the run, and the entry closed.
		testing.expect_value(t, f.closes, 1)
		testing.expect(t, !acp_runtime_owned(f.instance))
		testing.expect_value(t, snap.runtime_status, "failed")
		testing.expect_value(t, snap.runtime_reason, Bridge_Runtime_Reason.pty_child_exited)
		testing.expect(t, snap.process_exit.pid == F2_PID && snap.process_exit.code == 137 && snap.process_exit.run_count == 9)
		testing.expect_value(t, len(f2_exits), 1)
		if len(f2_exits) == 1 do testing.expect_value(t, f2_exits[0], fmt.tprintf("%s run=9 lost=false", f.instance))
		testing.expect(t, bridge_agent_launch_exit_reported(f.instance, launch_key))
	}
	if c != .Live {
		_, launch_left := bridge_runtime_get_launch(f.instance)
		testing.expect(t, !launch_left, "no launch record outlives the run")
		hosted_record, record_left := hosted_ledger_get(root, AGENT_HOSTED_KIND, f.instance)
		testing.expectf(t, !record_left || hosted_record.generation != 9, "the run's hosted record is dropped")
	}
}
