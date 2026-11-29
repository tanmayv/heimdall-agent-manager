#+build linux
package main

import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"

// Regression: a cleanly stopped instance has no recorded process identity.
// With no process carrying its id, roster loss is confirmed so it can start.
@(test)
test_roster_loss_confirmed_for_stopped_instance_without_identity :: proc(t: ^testing.T) {
	id := "inst_hotfix_never_ran_0000000000"
	found, _, scanned := bridge_agent_process_find_by_instance(id)
	testing.expect(t, scanned, "proc scan works")
	testing.expect(t, !found, "no process carries the id")
	testing.expect(t, bridge_agent_launch_absent_confirmed(id, 3), "stopped instance is startable")
	testing.expect(t, bridge_agent_launch_absent_confirmed(id, 3, reap = true), "manual start too")
	testing.expect(t, !bridge_agent_roster_loss_confirmed(id, 3), "reconcile stays strict")
}

@(test)
test_agent_environ_has_matches_exact_entries :: proc(t: ^testing.T) {
	env := "A=1\x00HEIMDALL_AGENT_INSTANCE_ID=inst_x\x00B=2\x00"
	testing.expect(t, bridge_agent_environ_has(env, "HEIMDALL_AGENT_INSTANCE_ID=inst_x"), "exact entry")
	testing.expect(t, !bridge_agent_environ_has(env, "HEIMDALL_AGENT_INSTANCE_ID=inst"), "no prefix match")
	testing.expect(t, !bridge_agent_environ_has("HEIMDALL_AGENT_INSTANCE_ID=inst_xy\x00", "HEIMDALL_AGENT_INSTANCE_ID=inst_x"), "no longer-id match")
	testing.expect(t, bridge_agent_environ_has("HEIMDALL_AGENT_INSTANCE_ID=inst_x", "HEIMDALL_AGENT_INSTANCE_ID=inst_x"), "unterminated last entry")
}

// Regression: a process exiting while /proc was listed failed the whole scan, so
// a stopped instance could randomly not be started or force stopped.
@(test)
test_process_scan_survives_processes_exiting_meanwhile :: proc(t: ^testing.T) {
	done: bool
	churn := proc(raw: rawptr) {
		done := (^bool)(raw)
		for !sync.atomic_load(done) {
			p, err := os.process_start({command = {"/bin/sh", "-c", "exit 0"}})
			if err == nil do _, _ = os.process_wait(p)
		}
	}
	workers: [4]^thread.Thread
	for &w in workers do w = thread.create_and_start_with_data(&done, churn)
	defer { sync.atomic_store(&done, true); for w in workers { thread.join(w); thread.destroy(w) } }
	for _ in 0 ..< 60 {
		found, _, scanned := bridge_agent_process_find_by_instance("inst_scan_churn_0000000000")
		if !testing.expect(t, scanned && !found, "the scan completes while processes exit") do return
		free_all(context.temp_allocator)
	}
	pids, ok := bridge_agent_process_list()
	defer delete(pids)
	self := false
	for pid in pids do if pid == i32(os.get_pid()) do self = true
	testing.expect(t, ok && self, "the listing includes live processes")
}
