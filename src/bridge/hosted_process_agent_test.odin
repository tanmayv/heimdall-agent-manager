package main

// The agent adapter (hosted_process_agent.odin) on the conformance kit, for both transports, plus
// what agents add: an adopted PTY child's later exit reaches the Hub through ChildExited, and an
// outage death is reported exactly once, generation-bound, across restarts.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
Agent_Conformance :: struct {
	dir:       string,
	fake:      ^Hosted_Fake_Daemon, // nil: a real ham-pty-host
	transport: string, // "pty" | "acp"
	exits:     map[string]int,
	// A real daemon (opt-in live run).
	socket, bin, home: string,
	daemon:            os.Process,
}

// The observer is process-wide; tests that install it hold bridge_test_config_mutex.
@(private = "file")
agent_conformance_current: ^Agent_Conformance

@(private = "file")
agent_conformance_observe :: proc(instance: string, run_count: int, lost: bool) {
	c := agent_conformance_current
	if c == nil do return
	if instance in c.exits {
		c.exits[instance] += 1
	} else {
		c.exits[strings.clone(instance, runtime.heap_allocator())] = 1
	}
}

// The kit's generation 0 is an agent's first run: run_count starts at 1.
@(private = "file")
agent_conformance_run :: proc(generation: int) -> int { return generation + 1 }

// agent_conformance_start drives a launch the way bridge_runtime_launch_agent_pty_host and
// acp_runtime_launch do: the gate, a token for the run, startup armed, the spawn through the core
// (agent_hosted_spawn / acp_hosted_spawn_pipe), the pid bound to the launch. The Hub sending the
// same start again is answered upstream by the launch identity check; here the core's own answer
// for a live run of the same generation stands in for it.
@(private = "file")
agent_conformance_start :: proc(c: ^Agent_Conformance, key: string, generation: int) -> (i32, string) {
	if code := bridge_agent_gate(kick = nil); code != "" do return 0, code
	run := agent_conformance_run(generation)
	launch := Agent_Hosted_Launch{transport = c.transport, provider = "claude", model = "m", launch_epoch = "ep_1", launched_at_unix_ms = bridge_local_now_unix_ms()}
	if bridge_agent_instance_run_count(key) == run {
		if rec, found := bridge_agent_run_record(key, run, context.temp_allocator); found && rec.invalidated_at_unix_ms == 0 {
			req := Pty_Host_Spawn_Request{instance = key, argv = {"sleep", "300"}}
			if c.transport == "acp" do req.mode = .Pipe
			pid, generation, reused, code := agent_hosted_spawn(key, run, &req, launch, replace_live = false)
			delete(generation)
			if code != "" || !reused do return 0, "duplicate start was not answered by the live run"
			return pid, ""
		}
	}
	issue := bridge_agent_token_issue(key, strings.concatenate({"hit_", key, "~ep_1"}, context.temp_allocator), .Agent, run)
	bridge_startup_begin(issue.plaintext_token)
	bridge_startup_arm(key, issue.plaintext_token, bridge_runtime_now_ms())
	pid: i32
	if c.transport == "acp" {
		// An ACP adapter ends when its stdin closes; cat does too (a replaced daemon takes it along).
		req := Pty_Host_Spawn_Request{mode = .Pipe, instance = key, argv = {"cat"}, meta_json = `{"effective_transport":"acp","launch_epoch":"ep_1"}`, has_meta = true}
		reply, spawned := acp_hosted_spawn_pipe("", req)
		defer pty_host_reply_delete(reply)
		if !spawned do return 0, "acp_spawn_failed"
		pid = reply.pid
	} else {
		req := Pty_Host_Spawn_Request{instance = key, argv = {"sleep", "300"}}
		launch.token_hash = bridge_local_hash_token(issue.plaintext_token) // heap, like the registry's
		spawned_pid, generation, _, code := agent_hosted_spawn(key, run, &req, launch, replace_live = true)
		delete(generation)
		if code != "" do return 0, code
		pid = spawned_pid
	}
	sync.mutex_lock(&bridge_runtime_mutex)
	for &inst in bridge_runtime_instances do if inst.agent_instance_id == key do inst.runtime_transport = strings.clone(c.transport, runtime.heap_allocator())
	sync.mutex_unlock(&bridge_runtime_mutex)
	bridge_runtime_set_pty_process_alive(key, true)
	bridge_startup_spawned(key, issue.plaintext_token, pid)
	if c.fake != nil && c.transport == "acp" {
		// A real spawn records the child's OS identity (bridge_agent_remember_process); the fake's
		// pids are outside every OS range, so record one as a spawn would. ACP's own loss check
		// (bridge_agent_roster_loss_confirmed) needs it.
		hash := bridge_local_hash_token(issue.plaintext_token)
		defer delete(hash)
		sync.mutex_lock(&bridge_local_token_mutex)
		for &rec in bridge_local_token_records do if rec.token_hash == hash do rec.process_identity = {pid = pid, start = 1}
		bridge_agent_token_store_save_locked()
		sync.mutex_unlock(&bridge_local_token_mutex)
	}
	return pid, ""
}

// agent_conformance_acp_reconcile is what bridge_agent_instance_reconcile_now does for ACP after a
// complete Hub list: acp_runtime_reconcile over the daemon's pipe list. The Hub's intents are this
// bridge's current runs (none was stopped by a user in the kit).
@(private = "file")
agent_conformance_acp_reconcile :: proc(c: ^Agent_Conformance) -> bool {
	pipes := make([dynamic]Pty_Host_Pipe_Info, context.temp_allocator)
	if c.fake != nil {
		sync.mutex_lock(&c.fake.mu)
		for e in c.fake.entries {
			append(&pipes, Pty_Host_Pipe_Info {
				instance = strings.clone(e.key, context.temp_allocator), generation = fmt.tprintf("pg_%d", e.pid), pid = e.pid,
				alive = e.alive, has_exit_code = !e.alive, exit_code = e.code,
				meta_json = strings.clone(e.meta, context.temp_allocator), has_meta = e.meta != "",
			})
		}
		sync.mutex_unlock(&c.fake.mu)
	} else {
		frame := pty_host_encode_pipe_request({kind = .List})
		defer delete(frame)
		reply, listed := pty_host_request_deadline(c.socket, frame, 2000)
		defer pty_host_reply_delete(reply)
		if !listed || reply.kind != .Pipe_List do return false
		for p in reply.pipes {
			row := p
			row.instance, row.generation, row.meta_json = strings.clone(p.instance, context.temp_allocator), strings.clone(p.generation, context.temp_allocator), strings.clone(p.meta_json, context.temp_allocator)
			append(&pipes, row)
		}
	}
	intents := make(map[string]ACP_Hub_Intent, allocator = context.temp_allocator)
	sync.mutex_lock(&bridge_local_token_mutex)
	ids := make([dynamic]string, context.temp_allocator)
	for rec in bridge_local_token_records do append(&ids, strings.clone(rec.agent_instance_id, context.temp_allocator))
	sync.mutex_unlock(&bridge_local_token_mutex)
	for id in ids {
		run := bridge_agent_instance_run_count(id)
		intents[id] = {epoch = "ep_1", transport = "acp", run_count = run, provider = "claude", profile = profile_effective_id("claude", "")}
	}
	_ = acp_runtime_reconcile(c.socket, pipes[:], intents)
	return true
}

// A bridge restart: memory gone, the token store re-read from disk, the gate closed.
@(private = "file")
agent_conformance_restart :: proc() {
	bridge_runtime_test_reset()
	hosted_gate_reset()
	sync.mutex_lock(&bridge_local_token_mutex)
	clear(&bridge_local_token_records)
	sync.mutex_unlock(&bridge_local_token_mutex)
	bridge_agent_token_store_load()
}

@(private = "file")
agent_conformance_live_pid :: proc(key: string) -> (i32, bool) {
	snap, known := bridge_runtime_instance_snapshot(key)
	if !known || !snap.pty_process_alive || snap.process_exit.pid > 0 || snap.startup.pty_pid <= 0 do return 0, false
	return snap.startup.pty_pid, true
}

@(private = "file")
agent_conformance_harness :: proc(c: ^Agent_Conformance, prefix: string) -> Hosted_Conformance {
	h := Hosted_Conformance {
		data = c,
		start = proc(h: ^Hosted_Conformance, key: string, generation: int) -> (i32, string) {
			return agent_conformance_start((^Agent_Conformance)(h.data), key, generation)
		},
		restart_bridge = proc(h: ^Hosted_Conformance) { agent_conformance_restart() },
		reconcile = proc(h: ^Hosted_Conformance) -> bool {
			c := (^Agent_Conformance)(h.data)
			ok := bridge_hosted_reconcile_agents(c.dir)
			hosted_gate_record(ok, !ok)
			// On a reconnect the ACP reconcile runs too; the pass leaves ACP exits to it.
			if ok && c.transport == "acp" do ok = agent_conformance_acp_reconcile(c)
			return ok
		},
		kill = proc(h: ^Hosted_Conformance, key: string) {
			c := (^Agent_Conformance)(h.data)
			if c.fake != nil {
				_ = hosted_fake_daemon_kill(c.fake, key)
				return
			}
			for _ in 0 ..< 500 { // SIGKILL, then wait until the daemon reaped it
				reply, ok := bridge_pty_host_list(c.socket)
				if !ok do return
				alive := false
				for a in reply.agents {
					if a.instance_id != key || !a.alive do continue
					alive = true
					_ = bridge_os_kill(int(a.pid))
				}
				pty_host_reply_delete(reply)
				if !alive do return
				time.sleep(10 * time.Millisecond)
			}
		},
		restart_daemon = proc(h: ^Hosted_Conformance) {
			c := (^Agent_Conformance)(h.data)
			if c.fake != nil {
				hosted_fake_daemon_replace(c.fake)
				return
			}
			_ = os.process_kill(c.daemon)
			_, _ = os.process_wait(c.daemon)
			agent_conformance_daemon_start(c)
		},
		live_pid = proc(h: ^Hosted_Conformance, key: string) -> (i32, bool) { return agent_conformance_live_pid(key) },
		exits = proc(h: ^Hosted_Conformance, key: string) -> int { return (^Agent_Conformance)(h.data).exits[key] },
	}
	for i in 0 ..< len(h.keys) do h.keys[i] = fmt.tprintf("inst_%s_%d", prefix, i)
	return h
}

@(private = "file")
agent_conformance_daemon_start :: proc(c: ^Agent_Conformance) {
	started, err := os.process_start({command = {c.bin, "daemon", "--socket", c.socket}, env = {fmt.tprintf("HOME=%s", c.home), "PATH=/usr/bin:/bin"}})
	if err != nil do return
	c.daemon = started
	for _ in 0 ..< 500 {
		if bridge_pty_host_ping(c.socket) do return
		time.sleep(10 * time.Millisecond)
	}
}

// agent_conformance_setup gives the test its own data dir, token store, runtime registry and an
// in-memory daemon (fake = nil: the caller runs a real one). The caller holds bridge_test_config_mutex.
@(private = "file")
agent_conformance_setup :: proc(c: ^Agent_Conformance, fake: ^Hosted_Fake_Daemon, name, transport: string) -> (saved: Bridge_Config, previous_daemon: proc() -> Hosted_Daemon, previous_records: [dynamic]Bridge_Local_Agent_Token_Record) {
	c.dir = fmt.aprintf("%s/.cache/heimdall-tests/hosted-agent-%s-%d", os.get_env("HOME", context.temp_allocator), name, os.get_pid(), allocator = runtime.heap_allocator())
	vcs_test_rm(c.dir)
	c.fake, c.transport = fake, transport
	c.exits = make(map[string]int, allocator = runtime.heap_allocator())
	saved = bridge_config
	bridge_config.data_dir = c.dir
	bridge_config.local_endpoint_run_dir = fmt.tprintf("%s/run", c.dir)
	bridge_config.daemon_id = "brg_agent_test"
	previous_records = bridge_local_token_records
	bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
	bridge_runtime_test_reset()
	hosted_gate_reset()
	bridge_agent_gate_arm()
	if fake != nil {
		hosted_fake_daemon_init(fake)
		previous_daemon = hosted_fake_install(fake)
	} else {
		previous_daemon = hosted_daemon_provider
	}
	agent_conformance_current = c
	bridge_agent_exit_observer = agent_conformance_observe
	return
}

@(private = "file")
agent_conformance_teardown :: proc(c: ^Agent_Conformance, saved: Bridge_Config, previous_daemon: proc() -> Hosted_Daemon, previous_records: [dynamic]Bridge_Local_Agent_Token_Record) {
	bridge_agent_exit_observer = nil
	agent_conformance_current = nil
	bridge_agent_roster_loss_reset() // lost runs hint the Hub (process-wide pending map)
	if c.fake != nil {
		hosted_fake_restore(previous_daemon)
		hosted_fake_daemon_destroy(c.fake)
	}
	bridge_agent_gate_disarm()
	hosted_gate_reset()
	bridge_runtime_test_reset()
	delete(bridge_local_token_records)
	bridge_local_token_records = previous_records
	bridge_config = saved
	for k in c.exits do delete(k, runtime.heap_allocator())
	delete(c.exits)
	vcs_test_rm(c.dir)
	delete(c.dir, runtime.heap_allocator())
}

@(private = "file")
agent_conformance_kit :: proc(t: ^testing.T, name, transport: string, live_bin := "") {
	// Launch state outlives the test's tracking allocator by design (registry, token store).
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	c: Agent_Conformance
	fake: Hosted_Fake_Daemon
	saved, previous_daemon, previous_records := agent_conformance_setup(&c, &fake if live_bin == "" else nil, name, transport)
	defer agent_conformance_teardown(&c, saved, previous_daemon, previous_records)
	h := agent_conformance_harness(&c, name)
	live := live_bin != ""
	swap: type_of(pty_host_test_install_socket(""))
	if live {
		// A socket path must stay short: the daemon runs from its own dir under /tmp.
		c.home = fmt.tprintf("/tmp/ham-hosted-agent-%s-%d", name, os.get_pid())
		_ = os.make_directory(c.home, {.Read_User, .Write_User, .Execute_User})
		bridge_config.local_endpoint_run_dir = c.home
		c.bin = live_bin
		c.socket = pty_host_socket_path()
		swap = pty_host_test_install_socket(c.socket)
		agent_conformance_daemon_start(&c)
		identity, known := pty_host_query_identity(c.socket)
		testing.expect(t, known && identity.daemon_id != "", "the daemon must report its identity (REQ-HP-6)")
		pty_host_identity_delete(identity)
	}
	// At the end of the kit, not of the block above.
	defer if live {
		for key in h.keys do _ = bridge_pty_host_close(c.socket, key)
		_ = os.process_kill(c.daemon)
		_, _ = os.process_wait(c.daemon)
		pty_host_test_restore_socket(swap)
		delete(c.socket)
		_ = os.remove_all(c.home)
	}
	hosted_conformance_run(t, &h)

	// What agents add to the kit: the ledger follows the children, with each run's launch record.
	records := hosted_ledger_load(c.dir, AGENT_HOSTED_KIND)
	testing.expectf(t, len(records) == 1 && records[0].key == h.keys[4], "only the live run has a record: %v", records)
	if len(records) == 1 {
		launch, parsed := agent_hosted_launch_parse(records[0].launch)
		testing.expectf(t, parsed && launch.transport == transport && launch.launch_epoch == "ep_1" && launch.launched_at_unix_ms > 0, "launch record: %v", records[0].launch)
	}
}

@(test)
test_agent_hosted_conformance_pty :: proc(t: ^testing.T) {
	agent_conformance_kit(t, "pty", "pty")
}

@(test)
test_agent_hosted_conformance_acp :: proc(t: ^testing.T) {
	agent_conformance_kit(t, "acp", "acp")
}

// A real ham-pty-host. Opt in with -define and a daemon binary in HEIMDALL_HAM_PTY_HOST_BIN.
when #config(HEIMDALL_PTY_LIVENESS_LIVE_TEST, false) {
	@(test)
	test_agent_hosted_conformance_live :: proc(t: ^testing.T) {
		bin := os.get_env("HEIMDALL_HAM_PTY_HOST_BIN", context.temp_allocator)
		if !testing.expect(t, os.exists(bin), "set HEIMDALL_HAM_PTY_HOST_BIN") do return
		agent_conformance_kit(t, "lpty", "pty", bin)
		agent_conformance_kit(t, "lacp", "acp", bin)
	}
}

// After a bridge restart an adopted PTY child has its pid, run, launch record and transport back,
// so its later exit (the daemon's ChildExited) reaches the Hub, once; the ledger forgets it.
@(test)
test_agent_hosted_adopted_exit_reaches_the_hub :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	c: Agent_Conformance
	fake: Hosted_Fake_Daemon
	saved, previous_daemon, previous_records := agent_conformance_setup(&c, &fake, "adopt", "pty")
	defer agent_conformance_teardown(&c, saved, previous_daemon, previous_records)
	key := "inst_adopt_1"
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	hosted_gate_record(true, false)
	pid, code := agent_conformance_start(&c, key, 2) // run 3
	testing.expect(t, code == "" && pid > 0, code)

	agent_conformance_restart()
	before, _ := bridge_runtime_instance_snapshot(key)
	testing.expect_value(t, before.startup.pty_pid, i32(0)) // the gap this task closes
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	snap, known := bridge_runtime_instance_snapshot(key)
	testing.expect(t, known && snap.startup.pty_pid == pid && snap.startup.rec.run_count == 3 && snap.runtime_transport == "pty" && snap.pty_process_alive, fmt.tprint(snap.startup.pty_pid, snap.startup.rec.run_count, snap.runtime_transport))
	launch, recorded := bridge_runtime_get_launch(key)
	testing.expect(t, recorded && launch.launch_epoch == "ep_1" && launch.pane_id != "", "the launch record is restored")

	// The daemon reports the exit: the ChildExited path publishes it bound to pid and run.
	_ = hosted_fake_daemon_kill(&fake, key, 9)
	observe := proc(id: string) -> Bridge_Instance_Probe_Result {
		pid, _ := hosted_fake_daemon_pid(agent_conformance_current.fake, id)
		return {agent_instance_id = id, state = "exited", pid = pid, exit_code = i32(9)}
	}
	bridge_pty_host_publish_agent_exit(key, 9, observe)
	status := bridge_instance_status_json(key)
	defer delete(status)
	testing.expectf(t, strings.contains(status, `"runtime_status":"failed"`) && strings.contains(status, fmt.tprintf(`"pid":%d,"exit_code":9,"run_count":3`, pid)), "%s", status)
	testing.expect_value(t, c.exits[key], 1)
	_, has_record := hosted_ledger_get(c.dir, AGENT_HOSTED_KIND, key)
	testing.expect(t, !has_record, "the reported run's record is dropped")
	// A late duplicate event and the next pass (which still sees the tombstone) report nothing more.
	bridge_pty_host_publish_agent_exit(key, 9, observe)
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	testing.expect_value(t, c.exits[key], 1)
}

// A death during the outage is reported exactly once: not again by a second pass, nor after another
// restart that finds the tombstone still there (the fence is on disk).
@(test)
test_agent_hosted_outage_death_reported_once :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	c: Agent_Conformance
	fake: Hosted_Fake_Daemon
	saved, previous_daemon, previous_records := agent_conformance_setup(&c, &fake, "once", "pty")
	defer agent_conformance_teardown(&c, saved, previous_daemon, previous_records)
	key := "inst_once_1"
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	hosted_gate_record(true, false)
	pid, code := agent_conformance_start(&c, key, 0)
	testing.expect(t, code == "" && pid > 0, code)
	meta := hosted_meta_json(AGENT_HOSTED_KIND, 1, "pty", context.temp_allocator)

	agent_conformance_restart()
	_ = hosted_fake_daemon_kill(&fake, key, 1)
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	testing.expect_value(t, c.exits[key], 1)
	// Generation-bound: the frame carries the pid, the daemon's code and the run the Hub requires.
	status := bridge_instance_status_json(key)
	defer delete(status)
	testing.expectf(t, strings.contains(status, `"runtime_status":"failed"`) && strings.contains(status, fmt.tprintf(`"pid":%d,"exit_code":1,"run_count":1`, pid)) && strings.contains(status, `"runtime_reason":"pty_child_exited"`), "%s", status)
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	testing.expect_value(t, c.exits[key], 1)

	// Another restart, and the daemon still holds the exited child (its close was lost).
	agent_conformance_restart()
	hosted_fake_daemon_hold(&fake, key, pid, false, meta, 1)
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	testing.expect_value(t, c.exits[key], 1)
	_, still := hosted_fake_daemon_pid(&fake, key)
	testing.expect(t, !still, "the unowned tombstone is closed")
}

// An ACP child that died with a tombstone while the bridge was away is acp_runtime_reconcile's:
// the pass publishes nothing, leaves the daemon entry for ACP's own check and recovery, and keeps
// the record; ACP's terminal path hands it on once and the next pass closes the entry quietly.
// A launch from before the ledger is recognised by its ACP journal.
@(test)
test_agent_hosted_acp_exit_left_to_acp_reconcile :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	c: Agent_Conformance
	fake: Hosted_Fake_Daemon
	saved, previous_daemon, previous_records := agent_conformance_setup(&c, &fake, "acpdefer", "acp")
	defer agent_conformance_teardown(&c, saved, previous_daemon, previous_records)
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	hosted_gate_record(true, false)
	key := "inst_acpdefer_1"
	pid, code := agent_conformance_start(&c, key, 0)
	testing.expect(t, code == "" && pid > 0, code)

	agent_conformance_restart()
	_ = hosted_fake_daemon_kill(&fake, key, 1)
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	testing.expect_value(t, c.exits[key], 0)
	_, entry_alive := hosted_fake_daemon_pid(&fake, key)
	held := false
	sync.mutex_lock(&fake.mu)
	for e in fake.entries do if e.key == key do held = true
	sync.mutex_unlock(&fake.mu)
	testing.expect(t, held && !entry_alive, "the tombstone stays for ACP's check")
	_, recorded := hosted_ledger_get(c.dir, AGENT_HOSTED_KIND, key)
	testing.expect(t, recorded, "the record stays until ACP hands the exit on")
	snap, _ := bridge_runtime_instance_snapshot(key)
	testing.expect(t, snap.process_exit.pid == 0 && snap.runtime_status != "failed", "no terminal status from the pass")

	// ACP decides (here: lost, its journal is gone): one exit, record dropped, entry closed next pass.
	testing.expect(t, agent_conformance_acp_reconcile(&c))
	testing.expect_value(t, c.exits[key], 1)
	_, recorded = hosted_ledger_get(c.dir, AGENT_HOSTED_KIND, key)
	testing.expect(t, !recorded)
	testing.expect(t, agent_conformance_acp_reconcile(&c))
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	testing.expect_value(t, c.exits[key], 1)
	_, still := hosted_fake_daemon_pid(&fake, key)
	testing.expect(t, !still)

	// Before the ledger: no record, but an ACP journal for the launch epoch -> still deferred.
	legacy := "inst_acpdefer_2"
	_ = bridge_agent_token_issue(legacy, fmt.tprintf("hit_%s~ep_1", legacy), .Agent, 1)
	path, path_ok := acp_state_path(c.dir, legacy, "ep_1")
	defer delete(path)
	testing.expect(t, path_ok)
	slash := strings.last_index_byte(path, '/')
	_ = bridge_make_directory_all(path[:slash])
	testing.expect(t, bridge_retry_atomic_write(path, transmute([]byte)string("{}")))
	hosted_fake_daemon_hold(&fake, legacy, 4_399_000, false, "", 1)
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	testing.expect_value(t, c.exits[legacy], 0)
	_, legacy_pid_alive := hosted_fake_daemon_pid(&fake, legacy)
	held = false
	sync.mutex_lock(&fake.mu)
	for e in fake.entries do if e.key == legacy do held = true
	sync.mutex_unlock(&fake.mu)
	testing.expect(t, held && !legacy_pid_alive, "a legacy ACP tombstone is ACP's too")
}

// A launch of run N+1 landing between a pass and its publishing keeps its own state: the dead run's
// exit is dropped, and the new run's later exit still publishes.
@(test)
test_agent_hosted_stale_exit_does_not_clobber_a_newer_launch :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	c: Agent_Conformance
	fake: Hosted_Fake_Daemon
	saved, previous_daemon, previous_records := agent_conformance_setup(&c, &fake, "stale", "pty")
	defer agent_conformance_teardown(&c, saved, previous_daemon, previous_records)
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	hosted_gate_record(true, false)
	key := "inst_stale_1"
	old_pid, code := agent_conformance_start(&c, key, 0) // run 1
	testing.expect(t, code == "" && old_pid > 0, code)

	agent_conformance_restart()
	hosted_gate_record(true, false)
	_ = hosted_fake_daemon_kill(&fake, key, 1)
	@(static) new_pid: i32
	agent_hosted_before_publish = proc() {
		pid, code := agent_conformance_start(agent_conformance_current, "inst_stale_1", 1) // run 2
		if code == "" do new_pid = pid
	}
	defer agent_hosted_before_publish = nil
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	agent_hosted_before_publish = nil
	testing.expect(t, new_pid > 0 && new_pid != old_pid)
	testing.expect_value(t, c.exits[key], 0)
	snap, _ := bridge_runtime_instance_snapshot(key)
	testing.expect(t, snap.startup.pty_pid == new_pid && snap.startup.rec.run_count == 2 && snap.process_exit.pid == 0, fmt.tprint(snap.startup.pty_pid, snap.startup.rec.run_count))

	// The new run's own exit is still published, bound to it.
	_ = hosted_fake_daemon_kill(&fake, key, 3)
	observe := proc(id: string) -> Bridge_Instance_Probe_Result {
		pid, _ := hosted_fake_daemon_pid(agent_conformance_current.fake, id)
		return {agent_instance_id = id, state = "exited", pid = pid, exit_code = i32(3)}
	}
	bridge_pty_host_publish_agent_exit(key, 3, observe)
	testing.expect_value(t, c.exits[key], 1)
	status := bridge_instance_status_json(key)
	defer delete(status)
	testing.expectf(t, strings.contains(status, fmt.tprintf(`"pid":%d,"exit_code":3,"run_count":2`, new_pid)), "%s", status)
}

// A launch, wake or input before the first pass is refused with the retriable gate code, and only
// once the Hub connection armed the gate.
@(test)
test_agent_hosted_gate :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hosted_gate_reset()
	defer hosted_gate_reset()
	bridge_agent_gate_disarm()
	testing.expect_value(t, bridge_agent_gate(kick = nil), "") // never connected: not gated
	bridge_agent_gate_arm()
	defer bridge_agent_gate_disarm()
	testing.expect_value(t, bridge_agent_gate(kick = nil), "bridge_reconciling")
	detail, err := bridge_agent_gate_error("bridge_reconciling")
	testing.expect(t, detail == "bridge_reconciling" && err.code == .bridge_reconciling && err.class == .retriable, fmt.tprint(err))
	detail, err = bridge_agent_gate_error("pty_host_unreachable")
	testing.expect(t, detail == "pty_host_unreachable" && err.code == .pty_host_unreachable && err.class == .retriable, fmt.tprint(err))
	hosted_gate_record(true, false)
	testing.expect_value(t, bridge_agent_gate(kick = nil), "")
}

// The core keeps a kind's own meta beside its fields: an ACP child's launch_epoch survives.
@(test)
test_hosted_meta_merge :: proc(t: ^testing.T) {
	merged := hosted_meta_merge("agent", 4, "acp", `{"effective_transport":"acp","launch_epoch":"ep_9"}`, context.temp_allocator)
	testing.expect(t, extract_json_string(merged, "launch_epoch", "", context.temp_allocator) == "ep_9", merged)
	rows := hosted_roster_from_agents({{instance_id = "inst_x", pid = 1, alive = true, meta_json = merged, has_meta = true}})
	testing.expect(t, rows[0].has_meta && rows[0].kind == "agent" && rows[0].generation == 4, merged)
	testing.expect_value(t, hosted_meta_merge("agent", 1, "d", "", context.temp_allocator), hosted_meta_json("agent", 1, "d", context.temp_allocator))
	testing.expect_value(t, hosted_meta_merge("agent", 1, "d", "{}", context.temp_allocator), hosted_meta_json("agent", 1, "d", context.temp_allocator))
	testing.expect_value(t, hosted_meta_merge("agent", 1, "d", "not json", context.temp_allocator), hosted_meta_json("agent", 1, "d", context.temp_allocator))
}

// strict_exit: a record on a replaced daemon whose process is alive, or whose identity cannot be
// read, is never reported; only proof (Gone) reports.
@(test)
test_hosted_decide_strict :: proc(t: ^testing.T) {
	r := Hosted_Record{kind = "agent", key = "inst_s", generation = 2, identity = {pid = 50}, daemon_id = "phd_old", state = .Running}
	alive := proc(_: Bridge_Agent_Process_Identity) -> Bridge_Agent_Process_State { return .Alive }
	unknown := proc(_: Bridge_Agent_Process_Identity) -> Bridge_Agent_Process_State { return .Unknown }
	gone := proc(_: Bridge_Agent_Process_Identity) -> Bridge_Agent_Process_State { return .Gone }
	testing.expect_value(t, hosted_decide("agent", "phd_new", nil, {r}, nil, alive, strict = true)[0].action, Hosted_Action.Orphan)
	testing.expect_value(t, hosted_decide("agent", "phd_new", nil, {r}, nil, unknown, strict = true)[0].action, Hosted_Action.Keep)
	testing.expect_value(t, hosted_decide("agent", "phd_new", nil, {r}, nil, gone, strict = true)[0].action, Hosted_Action.Report_Exited)
	// Not strict (apps): the replaced daemon alone reports it.
	testing.expect_value(t, hosted_decide("agent", "phd_new", nil, {r}, nil, alive)[0].action, Hosted_Action.Report_Exited)
	// An intent's full identity is what gets probed.
	seen: Bridge_Agent_Process_Identity
	capture := proc(id: Bridge_Agent_Process_Identity) -> Bridge_Agent_Process_State {
		(^Bridge_Agent_Process_Identity)(context.user_ptr)^ = id
		return .Unknown
	}
	context.user_ptr = &seen
	_ = hosted_decide("agent", "", nil, nil, {{key = "inst_i", generation = 1, pid = 7, identity = {pid = 7, start = 99, boot = 3}}}, capture, strict = true)
	testing.expect_value(t, seen, Bridge_Agent_Process_Identity{7, 99, 3})
}

// A run lost without a tombstone (its daemon replaced while the bridge was away) hints the Hub to
// probe it, once: not while it is live, not on an unreadable roster, not again on the next pass or
// after another restart (the exit_reported fence is on disk). The hint carries the lost run.
@(test)
test_agent_hosted_lost_run_hints_the_hub_once :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	c: Agent_Conformance
	fake: Hosted_Fake_Daemon
	saved, previous_daemon, previous_records := agent_conformance_setup(&c, &fake, "lost", "pty")
	defer agent_conformance_teardown(&c, saved, previous_daemon, previous_records)
	bridge_agent_roster_loss_reset()
	defer bridge_agent_roster_loss_reset()
	key := "inst_lost_1"
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	hosted_gate_record(true, false)
	pid, code := agent_conformance_start(&c, key, 1) // run 2
	testing.expect(t, code == "" && pid > 0, code)
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	testing.expect_value(t, len(bridge_agent_roster_loss_take()), 0) // live: nothing to hint

	// The bridge and its daemon go away together; the child leaves no tombstone.
	agent_conformance_restart()
	hosted_fake_daemon_replace(&fake)
	fake.reachable = false
	testing.expect(t, !bridge_hosted_reconcile_agents(c.dir))
	testing.expect_value(t, len(bridge_agent_roster_loss_take()), 0) // no complete roster: no hint
	fake.reachable = true
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	testing.expect_value(t, c.exits[key], 1)
	hints := bridge_agent_roster_loss_take()
	if testing.expect_value(t, len(hints), 1) {
		testing.expect_value(t, hints[0].agent_instance_id, key)
		testing.expect_value(t, hints[0].run_count, 2)
	}
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	testing.expect_value(t, len(bridge_agent_roster_loss_take()), 0)
	agent_conformance_restart()
	testing.expect(t, bridge_hosted_reconcile_agents(c.dir))
	testing.expect_value(t, len(bridge_agent_roster_loss_take()), 0)
	testing.expect_value(t, c.exits[key], 1)
}
