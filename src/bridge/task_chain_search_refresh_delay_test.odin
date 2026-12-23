package main

import "core:sync"
import "core:testing"
import "core:time"
import vault "odin_test:lib/vault"

// P-cloud4 RC1b: a cloud bridge whose first feed fetch fails at boot retries
// every 2 s, so it is ready within 2 s of the hub becoming reachable, well
// inside B (20 s). Local bridges keep the 30 s period.
@(test)
refresh_delay_retries_fast_only_on_a_remote_bridge_until_ready :: proc(t: ^testing.T) {
	regular := TASK_CHAIN_SEARCH_REFRESH_SECONDS * time.Second
	fast := TASK_CHAIN_SEARCH_FIRST_RETRY_SECONDS * time.Second
	for retries in 0..<40 {
		testing.expect_value(t, bridge_task_chain_search_refresh_delay(false, false, retries), regular)
		testing.expect_value(t, bridge_task_chain_search_refresh_delay(false, true, retries), regular)
		testing.expect_value(t, bridge_task_chain_search_refresh_delay(true, true, retries), regular)
	}
	for retries in 0..<TASK_CHAIN_SEARCH_FIRST_RETRIES {
		testing.expect_value(t, bridge_task_chain_search_refresh_delay(true, false, retries), fast)
	}
	// A hub that stays unreachable falls back to the regular period.
	testing.expect_value(t, bridge_task_chain_search_refresh_delay(true, false, TASK_CHAIN_SEARCH_FIRST_RETRIES), regular)
}

// The worker's schedule, replayed: the first pass runs at boot, the hub is
// unreachable until `reachable_at`, and each pass after that succeeds.
@(test)
refresh_delay_ready_within_two_seconds_of_the_hub_after_a_failed_boot :: proc(t: ^testing.T) {
	ready_at :: proc(remote: bool, reachable_at: time.Duration) -> time.Duration {
		now: time.Duration
		retries := 0
		for now < 5 * time.Minute {
			ready := now >= reachable_at
			if ready do return now
			now += bridge_task_chain_search_refresh_delay(remote, ready, retries)
			retries += 1
		}
		return now
	}
	for reachable in ([?]time.Duration{1 * time.Millisecond, 500 * time.Millisecond, 3 * time.Second, 10 * time.Second, 19 * time.Second}) {
		got := ready_at(true, reachable)
		testing.expectf(t, got >= reachable && got - reachable <= 2 * time.Second, "remote, hub back at %v: ready at %v", reachable, got)
		testing.expectf(t, got <= 21 * time.Second, "remote, hub back at %v: ready at %v exceeds B", reachable, got)
	}
	// The local cadence is unchanged: a failed first pass waits the full period.
	testing.expect_value(t, ready_at(false, 1 * time.Millisecond), TASK_CHAIN_SEARCH_REFRESH_SECONDS * time.Second)
}

// bridge_recall_feed_ready reports a committed feed pass, including an empty one.
@(test)
recall_feed_ready_after_the_first_committed_page :: proc(t: ^testing.T) {
	sync.mutex_lock(&task_chain_search_global_test_mutex)
	defer sync.mutex_unlock(&task_chain_search_global_test_mutex)
	state := &bridge_task_chain_search_state
	saved := state.index
	defer state.index = saved
	state.index = {}
	testing.expect(t, !bridge_recall_feed_ready()) // no index
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	state.index = index
	defer task_chain_search_index_close(&state.index)
	testing.expect(t, !bridge_recall_feed_ready()) // open, nothing committed
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	if !testing.expect(t, recall_feed_apply_page(&state.index, {next_revision = 0}, "test", &kr)) do return
	testing.expect(t, bridge_recall_feed_ready())
}
