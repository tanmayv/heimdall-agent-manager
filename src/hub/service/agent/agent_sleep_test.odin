package agent

// C9 (plan task_18f434cd09cee201 rev 2, §2 9.1): the sleep_until wake (reaper
// sweep with backoff) and the stickiness of a user stop over a sleep.

import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

SLEEP_TEST_WAKE_ON :: `["task.review_verdict"]`
SLEEP_TEST_UNTIL :: "2026-11-22T11:59:00Z" // a minute before START_TEST_NOW

@(private = "file")
sleep_test_columns :: proc(t: ^testing.T, h: ^Start_Test) -> (wake_on, until: string) {
	row, found, err := iface.agent_get_sleep(&h.ar, "inst")
	testing.expect(t, found, err.message)
	return row.wake_on, row.until
}

@(private = "file")
sleep_until_retry_scenario :: proc(t: ^testing.T, h: ^Start_Test) {
	defer sleep_wake_retries_destroy(&h.service)
	now, _ := platform.rfc3339_to_unix_ms(START_TEST_NOW)
	until, _ := platform.rfc3339_to_unix_ms(SLEEP_TEST_UNTIL)
	// Asleep: stopped by its own sleep (not a user stop), and the bridge is offline.
	start_test_sql(t, h, "UPDATE agent_instances SET runtime_status='stopped',stop_reason='agent_sleep'; UPDATE bridges SET status='offline';")
	_, set_err := iface.agent_set_sleep(&h.ar, "inst", SLEEP_TEST_WAKE_ON, SLEEP_TEST_UNTIL)
	testing.expect_value(t, set_err.code, domain.Error_Code.None)
	// Not due yet: nothing is tried.
	testing.expect_value(t, sweep_sleep_wakes(&h.service, until - 1000), 0)
	testing.expect_value(t, sleep_wake_retry_state(&h.service, "inst").attempts, 0)
	// Due, but the bridge is offline: the start fails and backs off a minute.
	testing.expect_value(t, sweep_sleep_wakes(&h.service, now), 0)
	state := sleep_wake_retry_state(&h.service, "inst")
	testing.expect_value(t, state.attempts, 1)
	testing.expect_value(t, state.next_ms, now + 60_000)
	testing.expect_value(t, sweep_sleep_wakes(&h.service, now + 30_000), 0)
	testing.expect_value(t, sleep_wake_retry_state(&h.service, "inst").attempts, 1)
	testing.expect_value(t, sweep_sleep_wakes(&h.service, now + 60_000), 0)
	state = sleep_wake_retry_state(&h.service, "inst")
	testing.expect_value(t, state.attempts, 2)
	testing.expect_value(t, state.next_ms, now + 60_000 + 120_000)
	testing.expect_value(t, len(h.commands), 0)
	wake_on, kept := sleep_test_columns(t, h)
	testing.expect_value(t, wake_on, SLEEP_TEST_WAKE_ON)
	testing.expect_value(t, kept, SLEEP_TEST_UNTIL)
	// The bridge is back: the next due attempt launches, and the launch clears the sleep.
	start_test_sql(t, h, "UPDATE bridges SET status='online';")
	testing.expect_value(t, sweep_sleep_wakes(&h.service, now + 179_000), 0)
	testing.expect_value(t, len(h.commands), 0)
	testing.expect_value(t, sweep_sleep_wakes(&h.service, now + 180_000), 1)
	testing.expect_value(t, len(h.commands), 1)
	row := start_test_row(t, h)
	testing.expect_value(t, row.run_count, 4)
	testing.expect_value(t, row.runtime_status, "launching")
	testing.expect_value(t, row.stop_reason, "")
	wake_on, kept = sleep_test_columns(t, h)
	testing.expect_value(t, wake_on, "")
	testing.expect_value(t, kept, "")
	testing.expect_value(t, sleep_wake_retry_state(&h.service, "inst").attempts, 0)
	// Nothing is due any more.
	testing.expect_value(t, sweep_sleep_wakes(&h.service, now + 3_600_000), 0)
	testing.expect_value(t, len(h.commands), 1)
	// The backoff: 1, 2, 4, 8 minutes, then every 15.
	for want, i in ([]i64{60_000, 120_000, 240_000, 480_000, 900_000, 900_000, 900_000}) {
		testing.expect_value(t, sleep_wake_retry_delay_ms(i + 1), want)
	}
}

@(test)
test_sleep_until_wakes_and_retries_while_the_bridge_is_offline :: proc(t: ^testing.T) {start_test_run(t, sleep_until_retry_scenario)}

@(private = "file")
sleep_user_stop_scenario :: proc(t: ^testing.T, h: ^Start_Test) {
	defer sleep_wake_retries_destroy(&h.service)
	now, _ := platform.rfc3339_to_unix_ms(START_TEST_NOW)
	start_test_sql(t, h, "UPDATE agent_instances SET runtime_status='running';")
	_, set_err := iface.agent_set_sleep(&h.ar, "inst", SLEEP_TEST_WAKE_ON, SLEEP_TEST_UNTIL)
	testing.expect_value(t, set_err.code, domain.Error_Code.None)
	// The sleep's own stop is not a user stop: the wake stays armed.
	_, stopped, err := stop_instance(&h.service, contracts.Auth_Context{kind = .Internal_User, user_id = "owner"}, "inst", {reason = STOP_AGENT_SLEEP, run_fenced = true})
	if !testing.expect(t, stopped, err.message) do return
	testing.expect(t, !stop_reason_is_user(STOP_AGENT_SLEEP))
	row := start_test_row(t, h)
	testing.expect_value(t, row.stopped_by, "")
	testing.expect_value(t, row.stop_reason, "agent_sleep")
	wake_on, until := sleep_test_columns(t, h)
	testing.expect_value(t, wake_on, SLEEP_TEST_WAKE_ON)
	testing.expect_value(t, until, SLEEP_TEST_UNTIL)
	start_test_sql(t, h, "UPDATE agent_instances SET runtime_status='stopped' WHERE agent_instance_id='inst';")
	// The owner stops it: sticky, and the wake is gone.
	_, stopped, err = stop_instance(&h.service, start_test_auth(), "inst", {reason = STOP_USER_REQUESTED})
	if !testing.expect(t, stopped, err.message) do return
	row = start_test_row(t, h)
	testing.expect_value(t, row.stopped_by, STOPPED_BY_USER)
	wake_on, until = sleep_test_columns(t, h)
	testing.expect_value(t, wake_on, "")
	testing.expect_value(t, until, "")
	sent := len(h.commands)
	testing.expect_value(t, sweep_sleep_wakes(&h.service, now), 0)
	testing.expect_value(t, len(h.commands), sent)
	// Even a wake recorded again behind the user stop never starts it: the guard
	// refuses a user-stopped instance under the lifecycle lock.
	start_test_sql(t, h, "UPDATE agent_instances SET sleep_wake_on='[\"task.review_verdict\"]',sleep_until='2026-11-22T11:59:00Z' WHERE agent_instance_id='inst';")
	testing.expect_value(t, sweep_sleep_wakes(&h.service, now), 0)
	testing.expect_value(t, len(h.commands), sent)
	row = start_test_row(t, h)
	testing.expect_value(t, row.stopped_by, STOPPED_BY_USER)
	testing.expect_value(t, row.run_count, 3)
	wake_on, until = sleep_test_columns(t, h)
	testing.expect_value(t, wake_on, "")
	testing.expect_value(t, until, "")
	testing.expect_value(t, sleep_wake_retry_state(&h.service, "inst").attempts, 0)
}

@(test)
test_a_user_stop_after_sleep_stays_sticky_and_clears_the_wake :: proc(t: ^testing.T) {start_test_run(t, sleep_user_stop_scenario)}
