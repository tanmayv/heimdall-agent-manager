package main

import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

// P-cloud4 RC1b: a cloud bridge whose first feed fetch fails at boot retries
// every 2 s, so it is ready within 2 s of the hub becoming reachable, well
// inside B (20 s). Local bridges keep the regular wait (cadence or backoff).
@(test)
refresh_delay_retries_fast_only_on_a_remote_bridge_until_ready :: proc(t: ^testing.T) {
	fast := TASK_CHAIN_SEARCH_FIRST_RETRY_SECONDS * time.Second
	for base in ([?]time.Duration{0, TASK_CHAIN_SEARCH_BACKOFF_MIN, TASK_CHAIN_SEARCH_BACKOFF_MAX}) {
		for retries in 0..<40 {
			testing.expect_value(t, bridge_task_chain_search_refresh_delay(base, false, false, retries), base)
			testing.expect_value(t, bridge_task_chain_search_refresh_delay(base, false, true, retries), base)
			testing.expect_value(t, bridge_task_chain_search_refresh_delay(base, true, true, retries), base)
		}
		for retries in 0..<TASK_CHAIN_SEARCH_FIRST_RETRIES {
			testing.expect_value(t, bridge_task_chain_search_refresh_delay(base, true, false, retries), min(base, fast))
		}
		// A hub that stays unreachable falls back to the regular wait.
		testing.expect_value(t, bridge_task_chain_search_refresh_delay(base, true, false, TASK_CHAIN_SEARCH_FIRST_RETRIES), base)
	}
}

// A scripted feed for the worker-step tests: two pages (revision 1 with
// has_more, then revision 2, the last). The hub answers from `reachable_at`;
// before that every fetch fails. `fail_after_first_page` makes the first
// reachable pass fail on its second page, as a hub still flapping at wake would.
@(private = "file")
Scripted_Feed :: struct {
	now, reachable_at: time.Duration,
	fail_after_first_page: bool,
	kr: ^vault.Vault_Keyring,
}
@(private = "file")
scripted_feed: Scripted_Feed

@(private = "file")
scripted_feed_page :: proc(revision: i64, has_more: bool) -> bool {
	doc := contracts.Recall_Feed_Document{revision = revision, operation = "delete", owner_user_id = "test", kind = "memory", id = "mem"}
	return recall_feed_apply_page(&bridge_task_chain_search_state.index, {next_revision = revision, has_more = has_more, documents = []contracts.Recall_Feed_Document{doc}}, "test", scripted_feed.kr)
}

// Mirrors bridge_recall_feed_refresh: pages from the committed revision until
// has_more is false, returning on the first failed fetch.
@(private = "file")
scripted_feed_once :: proc() -> Task_Chain_Search_Refresh_Outcome {
	f := &scripted_feed
	if f.now < f.reachable_at do return .Failed
	if bridge_recall_feed_revision() < 1 {
		if !scripted_feed_page(1, true) do return .Failed
		if f.fail_after_first_page {
			f.fail_after_first_page = false
			return .Failed
		}
	}
	return .Ok if scripted_feed_page(2, false) else .Failed
}

@(private = "file")
scripted_feed_reset :: proc(t: ^testing.T, reachable_at: time.Duration, fail_after_first_page: bool) -> bool {
	task_chain_search_index_close(&bridge_task_chain_search_state.index)
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return false
	bridge_task_chain_search_state.index = index
	scripted_feed.now, scripted_feed.reachable_at, scripted_feed.fail_after_first_page = 0, reachable_at, fail_after_first_page
	return true
}

// Runs worker steps on a simulated clock until the real readiness predicate
// holds; returns when it first held.
@(private = "file")
scripted_feed_ready_at :: proc(remote: bool) -> time.Duration {
	retries, failures := 0, 0
	for scripted_feed.now < 5 * time.Minute {
		delay: time.Duration
		delay, retries = bridge_task_chain_search_refresh_step(retries, &failures, remote, scripted_feed_once, bridge_recall_feed_ready)
		if bridge_recall_feed_ready() do return scripted_feed.now
		scripted_feed.now += delay
	}
	return scripted_feed.now
}

// The worker step, driven through the real readiness predicate: the hub is
// unreachable at boot until `reachable_at`, then each pass succeeds. A cloud
// bridge is ready within 2 s of the hub, inside B (20 s); a local one waits
// the regular backoff after its failed first pass.
@(test)
refresh_step_ready_within_two_seconds_of_the_hub_after_a_failed_boot :: proc(t: ^testing.T) {
	sync.mutex_lock(&task_chain_search_global_test_mutex)
	defer sync.mutex_unlock(&task_chain_search_global_test_mutex)
	state := &bridge_task_chain_search_state
	saved := state.index
	state.index = {}
	defer state.index = saved
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	scripted_feed.kr = &kr
	for reachable in ([?]time.Duration{0, 500 * time.Millisecond, 3 * time.Second, 10 * time.Second, 19 * time.Second}) {
		if !scripted_feed_reset(t, reachable, false) do return
		got := scripted_feed_ready_at(true)
		testing.expectf(t, got >= reachable && got - reachable <= 2 * time.Second, "remote, hub back at %v: ready at %v", reachable, got)
		testing.expectf(t, got <= 21 * time.Second, "remote, hub back at %v: ready at %v exceeds B", reachable, got)
	}
	if !scripted_feed_reset(t, 1 * time.Millisecond, false) do return
	testing.expect_value(t, scripted_feed_ready_at(false), TASK_CHAIN_SEARCH_BACKOFF_MIN)
}

// Review finding (RC1b round 1): page 1 commits with has_more, the next page
// fails. The index has content (recall_ready) but no full pass, so the step
// keeps the 2 s retry (not the 5 s backoff); the next pass completes it and
// the wait goes back to the regular cadence.
@(test)
refresh_step_keeps_retrying_after_a_partial_first_pass :: proc(t: ^testing.T) {
	sync.mutex_lock(&task_chain_search_global_test_mutex)
	defer sync.mutex_unlock(&task_chain_search_global_test_mutex)
	state := &bridge_task_chain_search_state
	saved := state.index
	state.index = {}
	defer state.index = saved
	defer task_chain_search_index_close(&state.index)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	scripted_feed.kr = &kr
	if !scripted_feed_reset(t, 0, true) do return
	failures := 0
	delay, retries := bridge_task_chain_search_refresh_step(0, &failures, true, scripted_feed_once, bridge_recall_feed_ready)
	testing.expect(t, state.index.recall_ready)
	testing.expect(t, !bridge_recall_feed_ready())
	testing.expect_value(t, bridge_recall_feed_revision(), i64(1))
	testing.expect_value(t, delay, TASK_CHAIN_SEARCH_FIRST_RETRY_SECONDS * time.Second)
	testing.expect_value(t, retries, 1)
	delay, retries = bridge_task_chain_search_refresh_step(retries, &failures, true, scripted_feed_once, bridge_recall_feed_ready)
	testing.expect(t, bridge_recall_feed_ready())
	testing.expect_value(t, bridge_recall_feed_revision(), i64(2))
	testing.expect_value(t, delay, TASK_CHAIN_SEARCH_BACKOFF_MAX)
	testing.expect_value(t, retries, 0)
	testing.expect_value(t, failures, 0)
}

// bridge_recall_feed_ready reports a feed pass committed through its last
// page: an empty feed counts, a first page with has_more does not.
@(test)
recall_feed_ready_only_after_a_full_pass :: proc(t: ^testing.T) {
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
	testing.expect(t, bridge_recall_feed_ready()) // empty feed
	state.index.recall_pass_complete = false
	doc := contracts.Recall_Feed_Document{revision = 1, operation = "delete", owner_user_id = "test", kind = "memory", id = "mem"}
	page := contracts.Recall_Feed_Page{next_revision = 1, has_more = true, documents = []contracts.Recall_Feed_Document{doc}}
	if !testing.expect(t, recall_feed_apply_page(&state.index, page, "test", &kr)) do return
	testing.expect(t, !bridge_recall_feed_ready()) // first page of more
	page.has_more = false
	if !testing.expect(t, recall_feed_apply_page(&state.index, page, "test", &kr)) do return
	testing.expect(t, bridge_recall_feed_ready()) // replayed last page completes the pass
}
