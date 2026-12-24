package eventinbox

// C9 (plan task_18f434cd09cee201 rev 2, §2 9.1): `ham-ctl agent sleep` — the
// refusals, the recording, and the wake by a listed event type.

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import eventrelay "odin_test:hub/service/eventrelay"
import nats "odin_test:lib/nats"
import natstest "odin_test:lib/natstest"

Sleep_Fixture :: struct {
	t:          ^testing.T,
	server:     natstest.Server,
	conn:       ^nats.Connection,
	db:         sqlite.Conn,
	sub_impl:   sqlite.Event_Subscription_Repo_SQLite,
	out_impl:   sqlite.Event_Outbox_Repo_SQLite,
	agent_impl: sqlite.Agent_Repo_SQLite,
	chain_impl: sqlite.Taskchain_Repo_SQLite,
	repos:      iface.Repositories,
	fi:         sqlite.SQLite_Unit_Of_Work_Factory,
	factory:    iface.Unit_Of_Work_Factory,
	service:    Service,
	runtime:    Runtime,
	stops:      int,
	stop_err:   domain.Domain_Error,
	nudges:     int,
	wakes:      int,
}

@(private = "file")
sleep_test_stop :: proc(ctx: rawptr, owner, instance: string) -> domain.Domain_Error {
	f := (^Sleep_Fixture)(ctx)
	testing.expect_value(f.t, owner, "alice")
	testing.expect_value(f.t, instance, "inst_s")
	f.stops += 1
	return f.stop_err
}

@(private = "file")
sleep_test_notice :: proc(ctx: rawptr, owner, instance: string, target: domain.Event_Notice_Target, count: int, wake: bool) -> Notice_Dispatch {
	f := (^Sleep_Fixture)(ctx)
	if wake {f.wakes += 1} else {f.nudges += 1}
	return .Sent
}

@(private = "file")
sleep_fixture_open :: proc(t: ^testing.T, f: ^Sleep_Fixture, filters_json: string) -> bool {
	f.t = t
	started: bool
	f.server, started = natstest.start()
	if !testing.expect(t, started) do return false
	ne: nats.Error
	f.conn, ne = nats.connect({url = f.server.url, timeout_ms = 1000})
	if !testing.expect_value(t, ne.status, i32(0)) do return false
	_, ne = nats.stream_add(f.conn, eventrelay.stream_config())
	if !testing.expect_value(t, ne.status, i32(0)) do return false
	opened: bool
	f.db, opened, _ = sqlite.open(":memory:")
	if !testing.expect(t, opened) do return false
	migrated, _ := sqlite.run_migrations(&f.db)
	if !testing.expect(t, migrated) do return false
	f.repos = iface.Repositories {
		event_subscriptions = sqlite.new_event_subscription_repository(&f.sub_impl, &f.db),
		event_outbox        = sqlite.new_event_outbox_repository(&f.out_impl, &f.db),
		agents              = sqlite.new_agent_repository(&f.agent_impl, &f.db),
		taskchains          = sqlite.new_taskchain_repository(&f.chain_impl, &f.db),
	}
	f.factory = sqlite.new_unit_of_work_factory(&f.fi, &f.db, &f.repos)
	f.service = Service {
		factory        = &f.factory,
		options        = {url = f.server.url, timeout_ms = 1000},
		notice         = sleep_test_notice,
		notice_process = notice_test_process,
		notice_ctx     = f,
		sleep_stop     = sleep_test_stop,
	}
	f.runtime = Runtime{service = &f.service}
	if !testing.expect(t, sqlite.exec(&f.db, "PRAGMA foreign_keys=OFF; INSERT INTO agent_instances(agent_instance_id,owner_user_id,agent_id,bridge_id,runtime_status,activity_status,created_at,updated_at) VALUES('inst_s','alice','agt_s','bridge','running','busy','now','now');")) do return false
	uow, began, _ := iface.unit_of_work_begin(&f.factory)
	if !testing.expect(t, began) do return false
	put := f.repos.event_subscriptions.put(f.repos.event_subscriptions.ctx, {
		subscription_id = "sub_s", owner_user_id = "alice", subscriber_instance_id = "inst_s", chain_id = "chain_1",
		// explicit: a role resync (a lease write) never retires a fixture row.
		source = "explicit", filter_subjects = filters_json, wake_policy = "catalog", consumer_name = "sub_s", created_at = "now",
	})
	testing.expect_value(t, put.code, domain.Error_Code.None)
	committed, _ := iface.unit_of_work_commit(&uow)
	if !testing.expect(t, committed) do return false
	// Provision the consumer, as the runtime does for every subscription.
	return testing.expect(t, reconcile(&f.runtime))
}

@(private = "file")
sleep_fixture_close :: proc(f: ^Sleep_Fixture) {
	runtime_disconnect(&f.runtime)
	clear_notifications(&f.runtime)
	clear_notice_dirty(&f.service)
	counters_destroy(&f.service)
	provisioned_destroy(&f.service)
	sqlite.close(&f.db)
	nats.destroy(f.conn)
	natstest.destroy(&f.server)
}

@(private = "file")
sleep_test_columns :: proc(f: ^Sleep_Fixture) -> (wake_on, until: string) {
	row, _, _ := iface.agent_get_sleep(&f.repos.agents, "inst_s")
	return row.wake_on, row.until
}

@(private = "file")
sleep_test_code :: proc(err: domain.Domain_Error) -> string {
	details: struct {code: string}
	_ = json.unmarshal_string(err.details_json, &details, allocator = context.temp_allocator)
	return details.code
}

@(private = "file")
sleep_test_subscriptions :: proc(f: ^Sleep_Fixture) -> []domain.Event_Subscription {
	rows, err := subscriptions(&f.service, "alice", "inst_s")
	testing.expect_value(f.t, err.code, domain.Error_Code.None)
	return rows
}

SLEEP_TEST_ALL :: `["ev.alice.chain.chain_1.>"]`

@(test)
test_sleep_wakes_on_a_listed_event_only :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Sleep_Fixture
	defer sleep_fixture_close(&f)
	if !sleep_fixture_open(t, &f, SLEEP_TEST_ALL) do return
	// A stop that fails withdraws the sleep it recorded.
	f.stop_err = domain.domain_error(.Bridge_Offline, "bridge is offline")
	_, err := sleep(&f.service, "alice", "inst_s", {wake_on = {"task.review_verdict"}})
	testing.expect_value(t, err.code, domain.Error_Code.Bridge_Offline)
	wake_on, until := sleep_test_columns(&f)
	testing.expect_value(t, wake_on, "")
	testing.expect_value(t, until, "")
	f.stop_err = {}
	result, ok_err := sleep(&f.service, "alice", "inst_s", {wake_on = {"task.review_verdict", "task.review_verdict"}})
	testing.expect_value(t, ok_err.code, domain.Error_Code.None)
	testing.expect_value(t, len(result.wake_on), 1)
	testing.expect_value(t, f.stops, 2)
	wake_on, _ = sleep_test_columns(&f)
	testing.expect_value(t, wake_on, `["task.review_verdict"]`)
	testing.expect(t, sqlite.exec(&f.db, "UPDATE agent_instances SET runtime_status='stopped' WHERE agent_instance_id='inst_s';"))
	rows := sleep_test_subscriptions(&f)
	defer subscription_rows_destroy(rows)
	now := time.tick_now()
	// Not listed and not wake-worthy by default: it stays pending, the sleeper sleeps.
	inbox_test_publish(t, f.conn, "ev.alice.chain.chain_1.task.task_1.lease_stalled", "stalled_1", "task.lease_stalled", "", 0, "", false)
	testing.expect(t, notify_pending_full(&f.runtime, rows, now))
	testing.expect_value(t, f.wakes, 0)
	testing.expect_value(t, f.nudges, 0)
	// A review verdict (request changes) wakes no one by default; listed, it wakes the sleeper.
	inbox_test_publish(t, f.conn, "ev.alice.chain.chain_1.task.task_1.review_verdict", "verdict_1", "task.review_verdict", "", 0, "", false)
	testing.expect(t, notify_pending_full(&f.runtime, rows, now))
	testing.expect_value(t, f.wakes, 1)
	testing.expect_value(t, f.nudges, 0)
	// The same verdict does not wake an instance that is not asleep.
	target := domain.Event_Notice_Target{instance_id = "inst_s"}
	verdict, _ := json.parse_string(`{"type":"task.review_verdict","data":{"verdict":"request_changes"}}`, allocator = context.temp_allocator)
	testing.expect(t, !notice_wake_decision(rows[0], verdict.(json.Object), target))
	target.sleep_wake_on = `["task.review_verdict"]`
	testing.expect(t, notice_wake_decision(rows[0], verdict.(json.Object), target))
	target.sleep_wake_on = `["task.review_verdict_x"]`
	testing.expect(t, !notice_wake_decision(rows[0], verdict.(json.Object), target), "a listed type matches whole")
}

@(test)
test_sleep_refused_while_holding_an_active_lease :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Sleep_Fixture
	defer sleep_fixture_close(&f)
	if !sleep_fixture_open(t, &f, `["ev.alice.chain.chain_1.state"]`) do return
	_, saved, save_err := iface.taskchain_save_lease(&f.repos.taskchains, {
		lease_id = "lease_s", task_id = "task_1", chain_id = "chain_1", owner_user_id = "alice", attempt_no = 1,
		holder_instance_id = "inst_s", kind = "review", phase = domain.LEASE_PHASE_ACTIVE, granted_at = "2026-12-24T00:00:00Z",
	})
	if !testing.expect(t, saved, save_err.message) do return
	// The lease refusal comes first, even when a listed type is not subscribed.
	_, err := sleep(&f.service, "alice", "inst_s", {wake_on = {"chain.knowledge_check"}})
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	testing.expect_value(t, sleep_test_code(err), "holds_active_lease")
	testing.expect_value(t, f.stops, 0)
	wake_on, _ := sleep_test_columns(&f)
	testing.expect_value(t, wake_on, "")
	// A waiting claim is not an active lease.
	testing.expect(t, sqlite.exec(&f.db, "UPDATE task_leases SET phase='waiting' WHERE lease_id='lease_s';"))
	_, err = sleep(&f.service, "alice", "inst_s", {wake_on = {"chain.knowledge_check"}})
	testing.expect_value(t, sleep_test_code(err), "wake_on_not_subscribed")
	_, err = sleep(&f.service, "alice", "inst_s", {wake_on = {"chain.state"}})
	testing.expectf(t, err.code == .None, "sleep: %v %s %s", err.code, err.message, err.details_json)
	testing.expect_value(t, f.stops, 1)
}

@(test)
test_sleep_refused_when_a_wake_type_is_not_subscribed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	subjects, _ := filters("alice", "chain_1", "", "coordinator")
	encoded, _ := json.marshal(subjects, allocator = context.temp_allocator)
	f: Sleep_Fixture
	defer sleep_fixture_close(&f)
	if !sleep_fixture_open(t, &f, string(encoded)) do return
	before := sleep_test_subscriptions(&f)
	defer subscription_rows_destroy(before)
	_, err := sleep(&f.service, "alice", "inst_s", {wake_on = {"task.merge_conflict", "task.requirements_changed", "chain.knowledge_check"}})
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	testing.expect_value(t, sleep_test_code(err), "wake_on_not_subscribed")
	testing.expect(t, strings.contains(err.message, "task.requirements_changed, chain.knowledge_check"), err.message)
	testing.expect(t, !strings.contains(err.message, "task.merge_conflict"), err.message)
	testing.expect(t, strings.contains(err.message, "ham-ctl events watch --chain"), err.message)
	after := sleep_test_subscriptions(&f)
	defer subscription_rows_destroy(after)
	testing.expect_value(t, len(after), len(before))
	testing.expect_value(t, f.stops, 0)
	// Unknown types are refused before anything is read.
	_, err = sleep(&f.service, "alice", "inst_s", {wake_on = {"task.nope"}})
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	_, err = sleep(&f.service, "alice", "inst_s", {wake_on = {"task.merge_conflict"}})
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, f.stops, 1)
	// Coverage follows the subject grammar: a task-scoped worker filter and a
	// chain-wide wildcard both deliver their types; a chain filter is not a task one.
	testing.expect(t, subscription_covers_type(`["ev.alice.chain.chain_1.task.task_1.requirements_changed"]`, "task.requirements_changed"))
	testing.expect(t, subscription_covers_type(`["ev.alice.chain.chain_1.>"]`, "chain.knowledge_check"))
	testing.expect(t, subscription_covers_type(`["ev.alice.chain.*.task.*.lease_stalled"]`, "task.lease_stalled"))
	testing.expect(t, !subscription_covers_type(`["ev.alice.chain.chain_1.state"]`, "task.state"))
	testing.expect(t, !subscription_covers_type(`["ev.alice.chain.chain_1.task.task_1.requirements_changed"]`, "task.merge_conflict"))
}

@(test)
test_sleep_refused_when_a_listed_event_is_pending :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Sleep_Fixture
	defer sleep_fixture_close(&f)
	if !sleep_fixture_open(t, &f, SLEEP_TEST_ALL) do return
	inbox_test_publish(t, f.conn, "ev.alice.chain.chain_1.task.task_1.review_verdict", "verdict_p", "task.review_verdict", "", 0, "", false)
	// Pending, not yet fetched.
	_, err := sleep(&f.service, "alice", "inst_s", {wake_on = {"task.merge_conflict", "task.review_verdict"}})
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	testing.expect_value(t, sleep_test_code(err), "wake_pending")
	testing.expect(t, strings.contains(err.message, "task.review_verdict"), err.message)
	testing.expect(t, !strings.contains(err.message, "task.merge_conflict"), err.message)
	// Fetched but not acknowledged: still waiting for the agent.
	events, next_err := next(&f.service, "alice", "inst_s", 0, 10)
	testing.expect_value(t, next_err.code, domain.Error_Code.None)
	testing.expect_value(t, len(events), 1)
	values_destroy(events)
	_, err = sleep(&f.service, "alice", "inst_s", {wake_on = {"task.review_verdict"}})
	testing.expect_value(t, sleep_test_code(err), "wake_pending")
	testing.expect_value(t, f.stops, 0)
	wake_on, _ := sleep_test_columns(&f)
	testing.expect_value(t, wake_on, "")
	// A pending event of an unlisted type does not refuse.
	_, err = sleep(&f.service, "alice", "inst_s", {wake_on = {"task.merge_conflict"}})
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect(t, sqlite.exec(&f.db, "UPDATE agent_instances SET sleep_wake_on='',sleep_until='' WHERE agent_instance_id='inst_s';"))
	// Acknowledged: handled, so the agent may sleep on that type.
	testing.expect_value(t, acknowledge(&f.service, "alice", "inst_s", []string{"verdict_p"}).code, domain.Error_Code.None)
	_, err = sleep(&f.service, "alice", "inst_s", {wake_on = {"task.review_verdict"}, until = "2099-01-01T00:00:00Z"})
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed) // until is at most 7 days ahead
	until := time.time_add(time.now(), time.Hour)
	result, ok_err := sleep(&f.service, "alice", "inst_s", {wake_on = {"task.review_verdict"}, until = platform.format_rfc3339_utc(until)})
	testing.expect_value(t, ok_err.code, domain.Error_Code.None)
	_, stored := sleep_test_columns(&f)
	testing.expect_value(t, stored, result.until)
	testing.expect_value(t, f.stops, 2)
}

@(test)
test_event_between_sleep_and_exit_wakes_after_exit :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Sleep_Fixture
	defer sleep_fixture_close(&f)
	if !sleep_fixture_open(t, &f, SLEEP_TEST_ALL) do return
	_, err := sleep(&f.service, "alice", "inst_s", {wake_on = {"task.review_verdict"}})
	if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
	rows := sleep_test_subscriptions(&f)
	defer subscription_rows_destroy(rows)
	now := time.tick_now()
	// The stop is on its way; the process still runs when the event arrives.
	inbox_test_publish(t, f.conn, "ev.alice.chain.chain_1.task.task_1.review_verdict", "verdict_b", "task.review_verdict", "", 0, "", false)
	testing.expect(t, notify_pending_full(&f.runtime, rows, now))
	testing.expect_value(t, f.nudges, 0)
	testing.expect_value(t, f.wakes, 0)
	state, state_err := nats.consumer_state(f.conn, "HEIM_EVENTS", "sub_s")
	testing.expect_value(t, state_err.status, i32(0))
	testing.expect_value(t, state.pending, u64(1))
	testing.expect_value(t, state.delivered, u64(0))
	// Once the process has exited, the pending event wakes it.
	testing.expect(t, sqlite.exec(&f.db, "UPDATE agent_instances SET runtime_status='stopped' WHERE agent_instance_id='inst_s';"))
	testing.expect(t, notify_pending_full(&f.runtime, rows, now))
	testing.expect_value(t, f.wakes, 1)
	testing.expect_value(t, f.nudges, 0)
}
