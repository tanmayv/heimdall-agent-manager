#+feature dynamic-literals
package actions

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"

aggregate_body :: proc(t: ^testing.T, f: ^Action_Test, run_id: string) -> string {
	run, _, _ := f.repos.actions.run_get(f.repos.actions.ctx, run_id)
	msg, found, _ := iface.content_get_message(&f.repos.content, run.message_id)
	testing.expect(t, found, "routed run has a prompt")
	return msg.body
}

// REQ-TOPQ-6: three events inside a 1 h aggregate window give one prompt that
// lists all three; a fourth after the window opens a new run instead of
// joining the one being delivered.
@(test)
test_aggregate_window_collects_events_into_one_prompt :: proc(t: ^testing.T) { action_test_case(t, aggregate_window_scenario) }
aggregate_window_scenario :: proc(t: ^testing.T, f: ^Action_Test) {
	settle_test_setup(t, f, 3600)
	{
		defer rule_index_clear(&f.runtime.rule_index)
		trigger, _, _ := f.repos.actions.trigger_get(f.repos.actions.ctx, "trigger")
		trigger.aggregate = true
		testing.expect_value(t, f.repos.actions.trigger_save(f.repos.actions.ctx, trigger).code, domain.Error_Code.None)
		action, _, _ := f.repos.actions.get(f.repos.actions.ctx, "action")
		action.prompt_text = "Digest ({{run.joined_count}} joined):\n{{run.events}}"
		testing.expect_value(t, f.repos.actions.save(f.repos.actions.ctx, action).code, domain.Error_Code.None)
	}
	settle_test_event(t, f, "chain1", "e1", 1)
	first, found, _ := f.repos.actions.run_settle_pending(f.repos.actions.ctx, "trigger", AGGREGATE_SETTLE_KEY)
	if !testing.expect(t, found, "first match opens the window") do return
	f.now_ms += 10 * 60 * 1000
	settle_test_event(t, f, "chain2", "e2", 2)
	f.now_ms += 10 * 60 * 1000
	settle_test_event(t, f, "chain1", "e3", 3)
	pending, _, _ := f.repos.actions.run_settle_pending(f.repos.actions.ctx, "trigger", AGGREGATE_SETTLE_KEY)
	testing.expect_value(t, pending.run_id, first.run_id)
	testing.expect_value(t, pending.not_before, first.not_before) // fixed window
	testing.expect_value(t, pending.event_id, "e1")              // first snapshot kept
	action_test_expect(t, f, domain.ACTION_RUN_JOINED, 2)

	drain_run(&f.runtime.router, first.run_id, true)
	testing.expect_value(t, f.routes, 0)
	f.now_ms += 41 * 60 * 1000
	drain_run(&f.runtime.router, first.run_id, true)
	if !testing.expect_value(t, f.routes, 1) do return
	body := aggregate_body(t, f, first.run_id)
	testing.expect(t, strings.contains(body, "Digest (2 joined):"), body)
	testing.expect_value(t, strings.count(body, "- chain.state chain:"), 3)
	testing.expect(t, strings.contains(body, "\n- chain.state chain:chain2 completed_at=2026-11-23T00:00:00Z state=completed\n"), body)
	testing.expect(t, strings.has_prefix(body, "Digest (2 joined):\n- chain.state chain:chain1 "), body)
	testing.expect(t, strings.contains(body, "- chain.state chain:chain2"), body)
	testing.expect(t, !strings.contains(body, "more"), body)

	// After the window: a new run, not a join into the one being delivered.
	f.now_ms += 60 * 1000
	settle_test_event(t, f, "chain3", "e4", 4)
	second, again, _ := f.repos.actions.run_settle_pending(f.repos.actions.ctx, "trigger", AGGREGATE_SETTLE_KEY)
	if !testing.expect(t, again && second.run_id != first.run_id, "new window") do return
	action_test_expect(t, f, domain.ACTION_RUN_JOINED, 2) // nothing joined the routed run
	action_test_done(t, f)
	f.now_ms += 61 * 60 * 1000
	drain_due(&f.runtime.router)
	if !testing.expect_value(t, f.routes, 2) do return
	body = aggregate_body(t, f, second.run_id)
	testing.expect(t, strings.contains(body, "Digest (0 joined):\n- chain.state chain:chain3"), body)
	testing.expect_value(t, strings.count(body, "- chain.state chain:"), 1)
}

// The list stops at RUN_EVENTS_MAX_BYTES and says how many were left out.
@(test)
test_run_events_text_caps_with_more_line :: proc(t: ^testing.T) { action_test_case(t, run_events_cap_scenario) }
run_events_cap_scenario :: proc(t: ^testing.T, f: ^Action_Test) {
	repo := &f.repos.actions
	action := domain.Action{prompt_text = "{{run.events}}"}
	long := strings.repeat("x", 6000, context.temp_allocator)
	params := strings.concatenate({`{"entity":{"kind":"chain","id":"c"},"data":{"note":"`, long, `"}}`}, context.temp_allocator)
	parent := domain.Action_Run{run_id = "arun_parent", action_id = "action", trigger_id = "trigger", owner_user_id = "owner", occurrence_key = "p", event_type = "chain.state", event_params_json = params, state = domain.ACTION_RUN_ROUTED, created_at = "2026-11-23T00:00:00Z"}
	ok, insert_err := repo.run_insert(repo.ctx, parent)
	testing.expect(t, ok && insert_err.code == .None)
	for i in 0 ..< 4 {
		joined := parent
		joined.run_id = strings.concatenate({"arun_j", string([]u8{u8('0' + i)})}, context.temp_allocator)
		joined.occurrence_key = joined.run_id
		joined.state = domain.ACTION_RUN_JOINED
		joined.joined_run_id = parent.run_id
		joined.stream_sequence = i64(i + 1)
		ok, insert_err = repo.run_insert(repo.ctx, joined)
		testing.expect(t, ok && insert_err.code == .None)
	}
	text, err := run_events_text(repo, action, parent, 4)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect(t, len(text) <= RUN_EVENTS_MAX_BYTES + 32, "capped")
	testing.expect_value(t, strings.count(text, "- chain.state chain:c"), 2)
	testing.expect(t, strings.has_suffix(text, "+3 more"), text[max(0, len(text) - 40):])
	none, _ := run_events_text(repo, {prompt_text = "no list"}, parent, 4)
	testing.expect_value(t, none, "")
}

// aggregate needs an event trigger with a window (delay_s); it round-trips.
@(test)
test_aggregate_trigger_validation :: proc(t: ^testing.T) { actions_track(t, aggregate_validation_tracked) }
aggregate_validation_tracked :: proc(t: ^testing.T) { service_case(t, aggregate_validation_scenario) }
aggregate_validation_scenario :: proc(t: ^testing.T, s: ^Service, db: ^sqlite.Conn) {
	config := test_config(`{"event_type":"chain.state"}`)
	for bad in ([]Trigger_Input{{kind = "event", config = config, aggregate = true}, {kind = "event", config = config, delay_s = 0, aggregate = true}}) {
		input := test_input()
		input.triggers = []Trigger_Input{bad}
		view, e := create(s, "owner", input)
		defer action_view_destroy(&view)
		testing.expect(t, strings.contains(e.details_json, "aggregate_needs_delay"), e.details_json)
	}
	input := test_input()
	input.triggers = []Trigger_Input{{kind = "event", config = config, delay_s = 3600, aggregate = true}}
	view, e := create(s, "owner", input)
	defer action_view_destroy(&view)
	if !testing.expect_value(t, e.code, domain.Error_Code.None) do return
	testing.expect(t, len(view.triggers) == 1 && view.triggers[0].aggregate && view.triggers[0].delay_s == 3600)
}
