package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import jsonx "../lib/jsonx"

@(private = "file")
Fake_Host :: struct {
	id: string,
	daemon_down, listed, alive, kill_refused, close_fails, sticky, scan_found, scan_fails, reap_fails: bool,
	listed_pid: i32,
	live: [dynamic]Bridge_Agent_Process_Identity, // processes on the host
	closes, kills, reaps, scans: int,
}
@(private = "file")
fake: Fake_Host

@(private = "file")
fake_end :: proc(pid: i32) {
	for i := 0; i < len(fake.live); i += 1 do if fake.live[i].pid == pid { unordered_remove(&fake.live, i); i -= 1 }
}

@(private = "file")
fake_ops :: proc() -> Bridge_Force_Reset_Ops {
	return {
		roster = proc(_: string) -> Pty_Host_Reply {
			if fake.daemon_down do return {}
			reply := Pty_Host_Reply{kind = .Agent_List}
			if fake.listed {
				agents := make([]Pty_Host_Agent_Info, 1)
				agents[0] = {instance_id = strings.clone(fake.id), pid = fake.listed_pid, alive = fake.alive}
				reply.agents = agents
			}
			return reply
		},
		kill = proc(_, _: string) -> bool {
			fake.kills += 1
			if fake.kill_refused do return false
			if !fake.sticky { fake_end(fake.listed_pid); fake.alive = false }
			return true
		},
		close = proc(_, _: string) -> bool {
			fake.closes += 1
			if fake.close_fails do return false
			if !fake.sticky do fake_end(fake.listed_pid)
			fake.listed = false
			return true
		},
		read = proc(pid: i32) -> Bridge_Agent_Process_View {
			for p in fake.live do if p.pid == pid do return {state = .Alive, identity = p, group = pid}
			return {state = .Gone}
		},
		reap = proc(identity: Bridge_Agent_Process_Identity) -> bool {
			fake.reaps += 1
			if fake.reap_fails do return false
			for p in fake.live do if p == identity { fake_end(identity.pid); return true }
			return false
		},
		scan = proc(_: string) -> (bool, Bridge_Agent_Process_View, bool) {
			fake.scans += 1
			if fake.scan_fails do return false, {}, false
			if fake.scan_found do for p in fake.live do if p.pid == 900 do return true, {state = .Alive, identity = p, group = 900}, true
			return false, {}, true
		},
	}
}

// Runs one case: `records` is the local token store, `live` the host's processes.
@(private = "file")
force_reset_case :: proc(t: ^testing.T, host: Fake_Host, records: []Bridge_Local_Agent_Token_Record, live: []Bridge_Agent_Process_Identity) -> (result: Bridge_Force_Reset, valid_tokens: int, status: string, launch_kept: bool) {
	id := "inst_force_reset_case"
	fake = host
	fake.id = id
	fake.live = make([dynamic]Bridge_Agent_Process_Identity)
	for p in live do append(&fake.live, p)
	sync.mutex_lock(&bridge_local_token_mutex)
	saved := bridge_local_token_records
	bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record)
	for rec in records {
		r := rec
		r.agent_instance_id = id
		r.role = .Agent
		append(&bridge_local_token_records, r)
	}
	sync.mutex_unlock(&bridge_local_token_mutex)
	defer {
		sync.mutex_lock(&bridge_local_token_mutex)
		bridge_local_token_records = saved
		sync.mutex_unlock(&bridge_local_token_mutex)
		bridge_runtime_remove_launch(id)
		bridge_runtime_clear_stop_intent(id)
	}
	bridge_runtime_set_status(id, "running", "busy")
	bridge_runtime_record_launch({agent_instance_id = strings.clone(id)})
	result = bridge_agent_force_reset_with(id, 7, fake_ops())
	sync.mutex_lock(&bridge_local_token_mutex)
	for rec in bridge_local_token_records do if rec.invalidated_at_unix_ms == 0 do valid_tokens += 1
	sync.mutex_unlock(&bridge_local_token_mutex)
	status, _, _ = bridge_runtime_status_snapshot(id)
	_, launch_kept = bridge_runtime_get_launch(id)
	sync.mutex_lock(&bridge_runtime_mutex)
	intent := bridge_runtime_stop_intent_active_locked(id, bridge_runtime_now_ms())
	sync.mutex_unlock(&bridge_runtime_mutex)
	testing.expect(t, !intent, "force reset clears the stop intent")
	return
}

// Force always recovers: it kills what it can find and then, whatever it could
// verify, clears every record and ends stopped. The outcome says what was proven.
@(test)
test_force_reset_kills_what_it_finds_and_always_clears_every_record :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	saved_config := bridge_config
	defer bridge_config = saved_config
	bridge_config.data_dir = "/tmp/ham-force-reset-test"
	bridge_config.local_endpoint_run_dir = "/tmp/ham-force-reset-test"

	run7 := Bridge_Agent_Process_Identity{101, 10, 1}
	run5 := Bridge_Agent_Process_Identity{55, 5, 1}
	recorded := Bridge_Local_Agent_Token_Record{token_hash = "k7", run_count = 7, process_identity = run7}
	unrecorded := Bridge_Local_Agent_Token_Record{token_hash = "k7", run_count = 7}
	old := Bridge_Local_Agent_Token_Record{token_hash = "k5", run_count = 5, process_identity = run5}
	reused := Bridge_Agent_Process_Identity{101, 99, 1} // same pid, another process
	stray := Bridge_Agent_Process_Identity{900, 9, 1}  // carries the instance id, never recorded
	KILLED :: contracts.FORCE_RESET_KILLED
	ABSENT :: contracts.FORCE_RESET_ALREADY_ABSENT
	UNVERIFIED :: contracts.FORCE_RESET_CLEARED_UNVERIFIED
	Case :: struct {
		name: string,
		host: Fake_Host,
		records: []Bridge_Local_Agent_Token_Record,
		live: []Bridge_Agent_Process_Identity,
		outcome: string,
		survivors: int,
	}
	cases := []Case{
		// The Hub's and the Bridge's runs disagree: the child is still the instance's.
		{"listed, unknown generation", {listed = true, alive = true, listed_pid = 777}, {unrecorded}, {{777, 7, 1}}, KILLED, 0},
		{"listed, no local record", {listed = true, alive = true, listed_pid = 777}, {}, {{777, 7, 1}}, KILLED, 0},
		{"listed, already exited", {listed = true, listed_pid = 101}, {recorded}, {}, ABSENT, 0},
		{"listed, older run also alive", {listed = true, alive = true, listed_pid = 101}, {old, recorded}, {run5, run7}, KILLED, 0},
		{"kill refused, close still ends it", {listed = true, alive = true, listed_pid = 101, kill_refused = true}, {recorded}, {run7}, KILLED, 0},
		{"close acknowledged but process survives, reaped", {listed = true, alive = true, listed_pid = 101, sticky = true}, {recorded}, {run7}, KILLED, 0},
		{"process cannot be killed: cleared anyway", {listed = true, alive = true, listed_pid = 101, sticky = true, reap_fails = true}, {recorded}, {run7}, UNVERIFIED, 1},
		{"daemon keeps the entry: cleared anyway", {listed = true, alive = true, listed_pid = 101, close_fails = true}, {recorded}, {run7}, UNVERIFIED, 0},
		{"unlisted orphan of the recorded run", {}, {recorded}, {run7}, KILLED, 0},
		{"unlisted, recorded process gone", {}, {recorded}, {}, ABSENT, 0},
		{"unlisted, recorded pid reused by another process", {}, {recorded}, {reused}, ABSENT, 1},
		{"unlisted, reap fails: cleared anyway", {reap_fails = true}, {recorded}, {run7}, UNVERIFIED, 1},
		{"unlisted, nothing recorded, host clean", {}, {unrecorded}, {}, ABSENT, 0},
		{"unlisted, only an older run recorded, host clean", {}, {old, unrecorded}, {}, ABSENT, 0},
		{"unlisted, process carrying the id is killed", {scan_found = true}, {unrecorded}, {stray}, KILLED, 0},
		{"unlisted, host cannot be scanned: cleared anyway", {scan_fails = true}, {unrecorded}, {}, UNVERIFIED, 0},
		{"daemon down, recorded process reaped", {daemon_down = true}, {recorded}, {run7}, KILLED, 0},
		{"daemon down, another child carries the id and is killed", {daemon_down = true, scan_found = true}, {recorded}, {stray}, KILLED, 0},
		{"daemon down, host cannot be scanned: cleared anyway", {daemon_down = true, scan_fails = true}, {recorded}, {}, UNVERIFIED, 0},
		{"daemon down, nothing to verify with: cleared anyway", {daemon_down = true, scan_fails = true}, {unrecorded}, {}, UNVERIFIED, 0},
	}
	for c in cases {
		result, valid, status, launch_kept := force_reset_case(t, c.host, c.records, c.live)
		testing.expectf(t, result.ok, "%s: ok=%v cause=%s %s", c.name, result.ok, result.cause, result.message)
		testing.expectf(t, result.outcome == c.outcome, "%s: outcome=%q warning=%q", c.name, result.outcome, result.warning)
		testing.expectf(t, (result.warning != "") == (c.outcome == UNVERIFIED), "%s: warning=%q", c.name, result.warning)
		testing.expectf(t, len(fake.live) == c.survivors, "%s: %d processes left", c.name, len(fake.live))
		testing.expectf(t, valid == 0 && !launch_kept && status == "stopped", "%s: every record is cleared: tokens=%d launch=%v status=%s", c.name, valid, launch_kept, status)
		newest := 7 // the Hub's run 7 is revoked too
		for rec in c.records do newest = max(newest, rec.run_count)
		testing.expectf(t, result.local_run_count == newest, "%s: the run fence stays (%d)", c.name, result.local_run_count)
		delete(status)
		delete(fake.live)
	}
	// Repeating a successful reset is a no-op success.
	result, _, status, _ := force_reset_case(t, {}, {recorded}, {})
	testing.expect(t, result.ok && result.outcome == contracts.FORCE_RESET_ALREADY_ABSENT)
	delete(status); delete(fake.live)
	testing.expect(t, !bridge_agent_force_reset_with("", 7, fake_ops()).ok, "an empty id is refused")
}

// A stop of an instance the daemon does not list, whose launch never recorded
// a process (it failed before spawn), is confirmed: no stop_unconfirmed_restore.
// A force stop through stop_agent ends stopped even with the daemon down.
@(test)
test_stop_of_processless_instance_is_confirmed_and_force_always_clears :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	saved_config := bridge_config
	defer bridge_config = saved_config
	bridge_config.data_dir = "/tmp/ham-force-reset-test"
	bridge_config.local_endpoint_run_dir = "/tmp/ham-force-reset-test"

	Case :: struct { name: string, force: bool, host: Fake_Host }
	cases := []Case{
		{"normal stop, not on the daemon, no recorded process", false, {}},
		{"force stop, daemon down, host cannot be scanned", true, {daemon_down = true, scan_fails = true}},
	}
	for c in cases {
		id := "inst_stop_processless_case"
		fake = c.host
		fake.id = id
		fake.live = make([dynamic]Bridge_Agent_Process_Identity)
		sync.mutex_lock(&bridge_local_token_mutex)
		saved := bridge_local_token_records
		bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record)
		// run 3 was opened but its launch failed before a process existed.
		append(&bridge_local_token_records, Bridge_Local_Agent_Token_Record{agent_instance_id = id, role = .Agent, token_hash = "k3", run_count = 3})
		sync.mutex_unlock(&bridge_local_token_mutex)
		bridge_runtime_set_status(id, "failed", "idle")
		bridge_runtime_record_launch({agent_instance_id = strings.clone(id)})

		ok, restored := bridge_runtime_stop_or_restore(id, c.force, proc(id: string, force: bool) -> bool {
			return bridge_runtime_stop_agent_process_with(id, force, false, Bridge_Stop_Ops{roster = fake_ops().roster, close = proc(_, _: string) -> bool { return false }, force = fake_ops()})
		})
		testing.expectf(t, ok && restored == "", "%s: ok=%v restored=%q", c.name, ok, restored)
		status, _, _ := bridge_runtime_status_snapshot(id)
		testing.expectf(t, status == "stopped", "%s: status=%s", c.name, status)
		_, launch_kept := bridge_runtime_get_launch(id)
		testing.expectf(t, !launch_kept, "%s: launch record cleared", c.name)
		valid := 0
		sync.mutex_lock(&bridge_local_token_mutex)
		for rec in bridge_local_token_records do if rec.invalidated_at_unix_ms == 0 do valid += 1
		bridge_local_token_records = saved
		sync.mutex_unlock(&bridge_local_token_mutex)
		testing.expectf(t, valid == 0, "%s: tokens invalidated (%d left)", c.name, valid)
		delete(status)
		delete(fake.live)
		bridge_runtime_remove_launch(id)
		bridge_runtime_clear_stop_intent(id)
	}
}

@(test)
test_force_reset_receipt_is_typed :: proc(t: ^testing.T) {
	ok := bridge_force_reset_json("cmd_fr", "inst_a", {ok = true, outcome = contracts.FORCE_RESET_KILLED, pid = 42, local_run_count = 9})
	defer delete(ok)
	result, found := jsonx.extract_raw_object(ok, "result", false, context.temp_allocator)
	testing.expect(t, found && jsonx.extract_bool(ok, "ok", false, true))
	testing.expect_value(t, jsonx.extract_string(ok, "command_id", "", true, context.temp_allocator), "cmd_fr")
	testing.expect_value(t, jsonx.extract_string(result, "agent_instance_id", "", true, context.temp_allocator), "inst_a")
	testing.expect_value(t, jsonx.extract_string(result, "outcome", "", true, context.temp_allocator), "killed")
	testing.expect_value(t, jsonx.extract_int(result, "local_run_count", 0, true), 9)
	testing.expect_value(t, jsonx.extract_int(result, "process_pid", 0, true), 42)
	failed := bridge_force_reset_json("cmd_fr", "inst_a", {cause = "force_stop_unverified", message = "m"})
	defer delete(failed)
	testing.expect(t, !jsonx.extract_bool(failed, "ok", true, true))
	testing.expect_value(t, jsonx.extract_string(failed, "cause", "", false, context.temp_allocator), "force_stop_unverified")
}

// The reset may overtake a launch of the Hub's current run that is still queued.
// That launch must not start: the Hub has already recorded the run stopped.
@(test)
test_force_reset_revokes_queued_launches_of_known_runs :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	saved_config := bridge_config
	defer bridge_config = saved_config
	bridge_config.data_dir = "/tmp/ham-force-reset-floor-test"
	bridge_config.local_endpoint_run_dir = bridge_config.data_dir
	sync.mutex_lock(&bridge_local_token_mutex)
	saved := bridge_local_token_records
	bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record)
	append(&bridge_local_token_records, Bridge_Local_Agent_Token_Record{token_hash = "k7", agent_instance_id = "inst_floor", role = .Agent, run_count = 7})
	sync.mutex_unlock(&bridge_local_token_mutex)
	defer {
		sync.mutex_lock(&bridge_local_token_mutex)
		bridge_local_token_records = saved
		sync.mutex_unlock(&bridge_local_token_mutex)
	}
	for id in ([]string{"inst_floor", "inst_floor_unknown"}) {
		fake = {id = id}
		fake.live = make([dynamic]Bridge_Agent_Process_Identity)
		result := bridge_agent_force_reset_with(id, 8, fake_ops())
		testing.expectf(t, result.ok && result.local_run_count == 8, "%s: ok=%v run=%d", id, result.ok, result.local_run_count)
		for epoch in ([]string{"", "launch_queued"}) {
			for run in ([]int{7, 8}) {
				body := fmt.aprintf(`{{"agent_instance_id":"%s","run_count":%d,"launch_epoch":"%s","instance_token":"hit_%s","effective_transport":"pty","provider":"future","model":"model"}}`, id, run, epoch, id)
				ok, detail, _ := bridge_runtime_launch_agent("queued", body)
				testing.expectf(t, !ok && strings.contains(detail, "force stopped"), "%s run %d epoch %q: %s", id, run, epoch, detail)
				delete(body)
			}
		}
		testing.expect_value(t, bridge_agent_revoked_through(id), 8)
		bridge_agent_revoke_runs(id, 5)
		testing.expect_value(t, bridge_agent_revoked_through(id), 8)
		// A Hub whose run fell behind (restored) learns the floor, not run 3.
		behind := bridge_agent_force_reset_with(id, 3, fake_ops())
		testing.expectf(t, behind.ok && behind.local_run_count == 8, "%s: a Hub behind the floor got %d", id, behind.local_run_count)
		bridge_runtime_clear_stop_intent(id)
		delete(fake.live)
	}
	// The floor survives a Bridge restart and never matches a token.
	sync.mutex_lock(&bridge_local_token_mutex)
	bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record)
	path := bridge_agent_token_store_path()
	bridge_agent_token_store_load_file(path)
	sync.mutex_unlock(&bridge_local_token_mutex)
	delete(path)
	for id in ([]string{"inst_floor", "inst_floor_unknown"}) do testing.expectf(t, bridge_agent_revoked_through(id) == 8, "%s: floor lost on reload", id)
	_, valid := bridge_agent_token_verify("revoked:inst_floor_unknown")
	testing.expect(t, !valid)
}

@(test)
test_force_reset_relay_outlasts_the_hub_wait :: proc(t: ^testing.T) {
	for method in ([]string{"agent.agents.instance_force_stop", "agent.agents.instance_force_restart"}) do testing.expect(t, bridge_agent_relay_stall_ms(method) > 35_000)
}
