package main

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
_always_busy :: proc() -> int { return 1 }

@(private = "file")
_idle :: proc() -> int { return 0 }

@(test)
bridge_update_forced_request_ends_running_drain :: proc(t: ^testing.T) {
	testing.expect(t, !bridge_update_force_running_drain(), "no update is draining: a forced update runs as its own command")

	started := time.now()
	worker := thread.create_and_start_with_poly_data(30, proc(timeout: int) {
		bridge_update_wait_for_agents(timeout, _always_busy, 10 * time.Millisecond)
	})
	for !sync.atomic_load(&bridge_update_draining) && time.since(started) < 5 * time.Second do time.sleep(5 * time.Millisecond)
	testing.expect(t, sync.atomic_load(&bridge_update_draining), "the update waits for its busy agent")
	testing.expect(t, bridge_update_force_running_drain(), "a forced update during the drain is taken by it")
	thread.join(worker)
	thread.destroy(worker)
	testing.expect(t, time.since(started) < 5 * time.Second, "the forced request ends the 30 s drain early")
	testing.expect(t, !sync.atomic_load(&bridge_update_draining), "the drain is over")
	testing.expect(t, !bridge_update_force_running_drain(), "a later forced update is not swallowed by a finished drain")

	// A stale force flag never shortens the next update's wait.
	idle_started := time.now()
	bridge_update_wait_for_agents(30, _idle, 10 * time.Millisecond)
	testing.expect(t, time.since(idle_started) < time.Second, "no busy agents: no wait")
	testing.expect(t, !sync.atomic_load(&bridge_update_force_requested), "each drain starts without a stale force")
}
