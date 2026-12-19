#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import local_socket "odin_test:lib/local_socket"

// M1.9: sandbox_events emission from the channel gate and the box lifecycle,
// with a fake sink (sandbox_event_observer) and a fake runtime (records written
// the way `ham-ctl sandbox launch/reap` writes them).

@(private = "file")
seen: [dynamic]string

@(private = "file")
observe_into_seen :: proc() -> (saved: proc(kind, instance_id, decision, detail: string)) {
	saved = sandbox_event_observer
	seen = make([dynamic]string, context.temp_allocator)
	sandbox_event_observer = proc(kind, instance_id, decision, detail: string) {
		append(&seen, strings.clone(fmt.tprintf("%s|%s|%s|%s", kind, instance_id, decision, detail), context.temp_allocator))
	}
	return
}

@(private = "file")
seen_count :: proc(prefix: string, contains := "") -> int {
	n := 0
	for s in seen do if strings.has_prefix(s, prefix) && strings.contains(s, contains) do n += 1
	return n
}

@(test)
test_sandbox_gate_emits_capability_refused_and_search :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved := observe_into_seen()
	defer sandbox_event_observer = saved
	hash := caller_test_record("inst_sbx_ev", "hlat_sbx_ev")
	defer caller_test_forget("inst_sbx_ev", hash)
	// A real launch's channel always has a boundary (it carries the rate gate).
	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	box, ok := bridge_sandbox_channel_open("inst_sbx_ev", hash, "chain_ev", "proj_ev", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, ok, "open channel") do return
	defer { bridge_sandbox_channel_close("inst_sbx_ev"); local_socket.close(box) }
	conn := Caller_Conn{transport = .Channel, channel_instance = "inst_sbx_ev", channel_token_hash = hash}

	_, r1, _ := bridge_sandbox_channel_admit(&conn, "agent.task_chain.publish", `{}`)
	testing.expect(t, r1, "refused")
	testing.expectf(t, seen_count("capability_refused|inst_sbx_ev|refused|", `"method":"agent.task_chain.publish"`) == 1, "one capability_refused naming the method: %v", seen[:])
	_, r2, _ := bridge_sandbox_channel_admit(&conn, "agent.review.post", `{"task_id":"t","verdict":"approve","on_behalf_of":"user"}`)
	testing.expect(t, r2, "refused")
	testing.expect(t, seen_count("capability_refused|", "on behalf of the user") == 1, "a refused param is audited with its reason")

	_, r3, _ := bridge_sandbox_channel_admit(&conn, "agent.recall", `{"query":"how do we deploy"}`)
	testing.expect(t, !r3, "recall admitted")
	testing.expectf(t, seen_count("search|inst_sbx_ev|ok|", `"query":"how do we deploy"`) == 1, "each recall is a search event with its query: %v", seen[:])
	_, r4, _ := bridge_sandbox_channel_admit(&conn, "agent.chat.read", `{}`)
	testing.expect(t, !r4, "an ordinary admitted verb")
	testing.expect_value(t, len(seen), 3) // no event for ordinary admitted verbs

	// A caller with no live channel (stale key) is refused but has no box to report.
	stale := Caller_Conn{transport = .Channel, channel_instance = "inst_sbx_ev", channel_token_hash = "other"}
	_, _, _ = bridge_sandbox_channel_admit(&stale, "agent.task_chain.publish", `{}`)
	testing.expect_value(t, len(seen), 3)

	// Searches have their own per-box bound (they never use the refusal budget).
	for i in 0..<100 do _, _, _ = bridge_sandbox_channel_admit(&conn, "agent.search", fmt.tprintf(`{{"query":"q%d"}}`, i))
	searches := seen_count("search|inst_sbx_ev|ok|")
	testing.expectf(t, searches > 1 && searches <= SANDBOX_DENY_EVENTS_PER_MIN, "search events capped per minute (%d)", searches)
	// Refusals share the per-box rate gate: a flood is capped, not queued whole.
	for _ in 0..<100 do _, _, _ = bridge_sandbox_channel_admit(&conn, "agent.browser.open", `{}`)
	flood := seen_count("capability_refused|", "agent.browser.open")
	testing.expectf(t, flood > 0 && flood <= SANDBOX_DENY_EVENTS_PER_MIN, "refusal events capped per minute (%d)", flood)
}

@(private = "file")
write_box_record :: proc(dir, instance, log_file: string, exit_code: int, oom, timed_out, stopped: bool, started_ms: i64 = 1) {
	_ = os.make_directory_all(dir)
	path := fmt.tprintf("%s/%s.jsonl", dir, instance)
	prev, _ := os.read_entire_file(path, context.temp_allocator)
	line := fmt.tprintf(`{{"instance":"%s","container":"heimdall-%s","started_ms":%d,"duration_ms":4200,"exit_code":%d,"client_exit_code":%d,"oom_killed":%v,"timed_out":%v,"stopped":%v,"reaped":%v,"log_file":"%s/%s"}}`+"\n",
		instance, instance, started_ms, exit_code, exit_code, oom, timed_out, stopped, stopped, dir, log_file)
	_ = os.write_entire_file(path, strings.concatenate({string(prev), line}, context.temp_allocator))
}

// stop / limit_hit from the wrapper's record, reported once per box whichever
// path (agent stop, PTY exit) sees it first; every lifecycle event also lands
// in the bridge-local JSONL, boundary events do not.
@(test)
test_sandbox_box_end_events_and_local_log :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := observe_into_seen()
	defer sandbox_event_observer = saved
	root := fmt.tprintf("/tmp/sbx-life-%d", os.get_pid())
	_ = os.remove_all(root)
	defer os.remove_all(root)
	logs := fmt.tprintf("%s/sandbox-logs", root)
	saved_dir := sandbox_event_local_dir_override
	defer sandbox_event_local_dir_override = saved_dir
	sandbox_event_local_dir_override = logs

	testing.expect(t, !bridge_sandbox_report_box_end("inst_life", "c", "p", logs), "no record: nothing to report")
	write_box_record(logs, "inst_life", "inst_life-1.log", 0, false, false, true)
	testing.expect(t, bridge_sandbox_report_box_end("inst_life", "c", "p", logs), "first report")
	testing.expect(t, !bridge_sandbox_report_box_end("inst_life", "c", "p", logs), "the same box is reported once")
	testing.expectf(t, seen_count("stop|inst_life|ok|", `"stopped":true`) == 1 && seen_count("limit_hit|") == 0, "a bridge stop: %v", seen[:])

	write_box_record(logs, "inst_life", "inst_life-2.log", 137, true, false, false)
	_ = bridge_sandbox_report_box_end("inst_life", "c", "p", logs)
	testing.expect(t, seen_count("stop|inst_life|killed|", `"oom_killed":true`) == 1, "an OOM kill")
	testing.expect(t, seen_count("limit_hit|inst_life|killed|", `"limit":"memory"`) == 1, "memory limit_hit")
	write_box_record(logs, "inst_life", "inst_life-3.log", 143, false, true, false)
	_ = bridge_sandbox_report_box_end("inst_life", "c", "p", logs)
	testing.expect(t, seen_count("stop|inst_life|timeout|") == 1 && seen_count("limit_hit|inst_life|timeout|", `"limit":"wall_clock"`) == 1, "wall clock")
	write_box_record(logs, "inst_life", "inst_life-4.log", 2, false, false, false)
	_ = bridge_sandbox_report_box_end("inst_life", "c", "p", logs)
	testing.expect(t, seen_count("stop|inst_life|failed|", `"exit_code":2`) == 1, "a CLI failure")

	bridge_sandbox_event_emit("egress_deny", "inst_life", "c", "p", "deny", "evil.example")
	bridge_sandbox_event_emit("launch_failed", "inst_life", "c", "p", "refused", "no model credential")
	local, rerr := os.read_entire_file(sandbox_event_local_file(logs, time.now()), context.temp_allocator)
	testing.expect(t, rerr == nil, "local log written")
	text := string(local)
	testing.expect_value(t, strings.count(text, "\n"), 7) // 4 stop + 2 limit_hit + 1 launch_failed
	testing.expect(t, strings.contains(text, `"kind":"stop"`) && strings.contains(text, `"detail":"no model credential"`), "plaintext lifecycle detail kept locally")
	testing.expect(t, !strings.contains(text, "evil.example"), "boundary events are not copied locally")
	info, _ := os.stat(sandbox_event_local_file(logs, time.now()), context.temp_allocator)
	testing.expect(t, info.mode & {.Read_Group, .Write_Group, .Read_Other, .Write_Other} == {}, "local log is 0600")
	// Retention: the daily files are pruned with the other sandbox logs.
	old := fmt.tprintf("%s/events-2000-01-01.jsonl", logs)
	_ = os.write_entire_file(old, "{}\n")
	_ = os.chtimes(old, time.unix(946_684_800, 0), time.unix(946_684_800, 0))
	bridge_sandbox_prune_logs(logs, time.now())
	testing.expect(t, !os.exists(old), "a 14-day-old event log is pruned")
	testing.expect(t, os.exists(sandbox_event_local_file(logs, time.now())), "today's log is kept")
}

// The real call sites: attach emits ready; agent stop reports the reaped box
// (fake runtime: the reaper writes the record); a PTY exit after that does not
// report the same box again, and a host instance's exit reports nothing.
@(test)
test_sandbox_lifecycle_call_sites :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved := observe_into_seen()
	defer sandbox_event_observer = saved
	root := fmt.tprintf("/tmp/sbx-life-cs-%d", os.get_pid())
	_ = os.remove_all(root)
	defer os.remove_all(root)
	saved_root := bridge_config.local_endpoint_run_dir
	defer bridge_config.local_endpoint_run_dir = saved_root
	bridge_config.local_endpoint_run_dir = root
	saved_reaper := sandbox_container_reaper
	defer sandbox_container_reaper = saved_reaper
	sandbox_container_reaper = proc(id: string) {
		write_box_record(bridge_sandbox_state_dir("sandbox-logs"), id, fmt.tprintf("%s-9.log", id), 0, false, false, true, bridge_sandbox_now_ms())
	}

	bridge_sandbox_register_launch({instance_id = "inst_cs", chain_id = "chain_cs", project_id = "proj_cs", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	a, b, paired := local_socket.pair()
	if !testing.expect(t, paired, "socketpair") do return
	defer local_socket.close(b)
	testing.expect(t, bridge_sandbox_attach(a, Bridge_Local_Agent_Token_Record{agent_instance_id = "inst_cs", token_hash = "k"}), "attached")
	testing.expectf(t, seen_count("ready|inst_cs|ok|", `"image":"`) == 1, "ready on attach: %v", seen[:])

	bridge_sandbox_on_stop("inst_cs")
	testing.expectf(t, seen_count("stop|inst_cs|ok|") == 1, "agent stop reports the reaped box: %v", seen[:])
	bridge_sandbox_on_box_exit("inst_cs") // the PTY close that follows
	testing.expect_value(t, seen_count("stop|inst_cs|"), 1)
	bridge_sandbox_on_box_exit("inst_host_only")
	testing.expect_value(t, seen_count("stop|inst_host_only|"), 0)
	local, _ := os.read_entire_file(sandbox_event_local_file(bridge_sandbox_state_dir("sandbox-logs"), time.now()), context.temp_allocator)
	testing.expect(t, strings.contains(string(local), `"kind":"ready"`) && strings.contains(string(local), `"kind":"stop"`), "both in the bridge-local log")
}


// Review finding: the case the brief is about. The box dies on its own (OOM)
// while its launch is still registered: the PTY exit reports stop(killed) and
// limit_hit once, and the later agent stop does not report it again. A record
// left by an EARLIER launch is never reported as this launch's.
@(test)
test_sandbox_lifecycle_box_dies_on_its_own :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved := observe_into_seen()
	defer sandbox_event_observer = saved
	root := fmt.tprintf("/tmp/sbx-life-own-%d", os.get_pid())
	_ = os.remove_all(root)
	defer os.remove_all(root)
	saved_root := bridge_config.local_endpoint_run_dir
	defer bridge_config.local_endpoint_run_dir = saved_root
	bridge_config.local_endpoint_run_dir = root
	saved_reaper := sandbox_container_reaper
	defer sandbox_container_reaper = saved_reaper
	sandbox_container_reaper = proc(id: string) {} // the box is already gone
	logs := bridge_sandbox_state_dir("sandbox-logs")

	// A previous launch's record is on disk; this launch's wrapper dies before
	// podman ever ran (no new record): nothing is reported.
	write_box_record(logs, "inst_own", "inst_own-old.log", 1, false, false, false, bridge_sandbox_now_ms() - 60_000)
	bridge_sandbox_register_launch({instance_id = "inst_own", chain_id = "chain_o", project_id = "proj_o", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	bridge_sandbox_on_box_exit("inst_own")
	testing.expectf(t, seen_count("stop|inst_own|") == 0, "an earlier launch's record is not this launch's: %v", seen[:])

	// This launch's box is OOM-killed.
	write_box_record(logs, "inst_own", "inst_own-new.log", 137, true, false, false, bridge_sandbox_now_ms() + 1)
	bridge_sandbox_on_box_exit("inst_own")
	testing.expectf(t, seen_count("stop|inst_own|killed|") == 1 && seen_count("limit_hit|inst_own|killed|", `"limit":"memory"`) == 1, "PTY exit reports the OOM: %v", seen[:])
	bridge_sandbox_on_stop("inst_own")
	testing.expect_value(t, seen_count("stop|inst_own|"), 1)
	testing.expect_value(t, seen_count("limit_hit|inst_own|"), 1)

	// Bridge restart: the registry is empty; the orphan reap reports the box
	// its record names, bound to the launch marker's time.
	_ = os.make_directory_all(fmt.tprintf("%s/sandbox-launches", root))
	_ = os.write_entire_file(fmt.tprintf("%s/sandbox-launches/inst_orphan", root), "")
	sandbox_container_reaper = proc(id: string) {
		write_box_record(bridge_sandbox_state_dir("sandbox-logs"), id, fmt.tprintf("%s-r.log", id), 143, false, false, true, bridge_sandbox_now_ms() + 1)
	}
	saved_lister := sandbox_orphan_lister
	defer sandbox_orphan_lister = saved_lister
	sandbox_orphan_lister = proc(bridge_id: string) -> ([]string, bool) {
		out := make([]string, 1, context.temp_allocator)
		out[0] = "inst_orphan"
		return out, true
	}
	bridge_sandbox_reap_orphans("brg_test")
	testing.expectf(t, seen_count("stop|inst_orphan|ok|", `"reaped":true`) == 1, "an orphan reaped at bridge start is reported: %v", seen[:])
}
