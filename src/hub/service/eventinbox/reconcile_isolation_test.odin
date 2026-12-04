package eventinbox

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import eventrelay "odin_test:hub/service/eventrelay"
import metrics "odin_test:lib/metrics"
import nats "odin_test:lib/nats"
import natstest "odin_test:lib/natstest"

// EV2 fix: since 2026-11-26 every reconcile pass failed at stage=Consumer
// before notify_pending, so no [events] nudge went out. Durables created before
// e1ede0eb stored a .0NN ms start as .NN0; re-adding them with the corrected
// start is refused (JetStream 10012), and one such row aborted the whole pass.

Reconcile_Fixture :: struct {
	server:   natstest.Server,
	conn:     ^nats.Connection,
	db:       sqlite.Conn,
	sub_impl: sqlite.Event_Subscription_Repo_SQLite,
	out_impl: sqlite.Event_Outbox_Repo_SQLite,
	repos:    iface.Repositories,
	fi:       sqlite.SQLite_Unit_Of_Work_Factory,
	factory:  iface.Unit_Of_Work_Factory,
	service:  Service,
	runtime:  Runtime,
	recorder: Isolation_Recorder,
	// One minute ago, whole seconds, so every published event is after it.
	base_ns:  i64,
}

reconcile_fixture_open :: proc(t: ^testing.T, f: ^Reconcile_Fixture) -> bool {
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
	}
	f.factory = sqlite.new_unit_of_work_factory(&f.fi, &f.db, &f.repos)
	f.recorder = Isolation_Recorder{t = t}
	f.service = Service {
		factory        = &f.factory,
		options        = {url = f.server.url, timeout_ms = 1000},
		notice         = isolation_record,
		notice_process = notice_test_process,
		notice_ctx     = &f.recorder,
	}
	f.runtime = Runtime{service = &f.service}
	f.base_ns = (time.to_unix_nanoseconds(time.now()) / 1_000_000_000 - 60) * 1_000_000_000
	return true
}

reconcile_fixture_close :: proc(f: ^Reconcile_Fixture) {
	runtime_disconnect(&f.runtime)
	clear_notifications(&f.runtime)
	clear_notice_dirty(&f.service)
	counters_destroy(&f.service)
	provisioned_destroy(&f.service)
	delete(f.recorder.notices)
	sqlite.close(&f.db)
	nats.destroy(f.conn)
	natstest.destroy(&f.server)
}

// An idle running instance with one subscription on its own chain, created
// at base + created_ms.
reconcile_fixture_row :: proc(t: ^testing.T, f: ^Reconcile_Fixture, name: string, created_ms: i64) -> domain.Event_Subscription {
	testing.expect(t, sqlite.exec(&f.db, fmt.tprintf(
		"INSERT INTO agent_instances(agent_instance_id,owner_user_id,agent_id,bridge_id,runtime_status,activity_status,created_at,updated_at) VALUES('inst_%s','alice','agt','bridge','running','idle','now','now');", name)))
	row := domain.Event_Subscription {
		subscription_id        = name,
		owner_user_id          = "alice",
		subscriber_instance_id = fmt.tprintf("inst_%s", name),
		chain_id               = name,
		source                 = "explicit",
		filter_subjects        = fmt.tprintf(`["ev.alice.chain.%s.>"]`, name),
		wake_policy            = "catalog",
		consumer_name          = name,
		created_at             = subscription_created_at(time.from_nanoseconds(f.base_ns + created_ms * 1_000_000)),
	}
	uow, began, _ := iface.unit_of_work_begin(&f.factory)
	if !testing.expect(t, began) do return row
	testing.expect_value(t, f.repos.event_subscriptions.put(f.repos.event_subscriptions.ctx, row).code, domain.Error_Code.None)
	committed, _ := iface.unit_of_work_commit(&uow)
	testing.expect(t, committed)
	return row
}

// The durable as an older Hub left it: same filters, ack wait and max deliver
// as ensure_consumer (service defaults), but the given deliver start.
reconcile_fixture_durable :: proc(t: ^testing.T, f: ^Reconcile_Fixture, name: string, filters: []string, start_ns: i64) {
	err := nats.consumer_add(f.conn, {
		stream = "HEIM_EVENTS", durable = name, filter_subjects = filters,
		ack_wait_ns = i64(5 * time.Minute), max_deliver = 10, start_time_ns = start_ns,
	})
	testing.expect_value(t, err.status, i32(0))
}

reconcile_fixture_publish :: proc(t: ^testing.T, f: ^Reconcile_Fixture, chain, id: string) {
	data, err := json.marshal(inbox_v2(id, "task.review_verdict", "alice", chain, "task_1"))
	if !testing.expect(t, err == nil) do return
	defer delete(data)
	_, nerr := nats.publish(f.conn, fmt.tprintf("ev.alice.chain.%s.task.task_1.review_verdict", chain), data, id, nil)
	testing.expect_value(t, nerr.status, i32(0))
}

reconcile_notified :: proc(f: ^Reconcile_Fixture, instance: string) -> bool {
	for notice in f.recorder.notices do if notice.instance == instance do return true
	return false
}

@(test)
test_reconcile_accepts_drifted_durable_and_updates_in_place :: proc(t: ^testing.T) {
	reconcile_drift_scenario(t)
	testing.expect_value(t, nats.shutdown(5000).status, i32(0))
}
reconcile_drift_scenario :: proc(t: ^testing.T) {
	f: Reconcile_Fixture
	defer reconcile_fixture_close(&f)
	if !reconcile_fixture_open(t, &f) do return
	// drifted: the row says .062, the durable stores .620 (pre-patch encoding).
	drifted := reconcile_fixture_row(t, &f, "drifted", 62)
	testing.expect(t, strings.has_suffix(drifted.created_at, ".062Z"), drifted.created_at)
	reconcile_fixture_durable(t, &f, "drifted", []string{"ev.alice.chain.drifted.>"}, f.base_ns + 620 * 1_000_000)
	// moved: an older filter set and the same drift; updated in place.
	_ = reconcile_fixture_row(t, &f, "moved", 81)
	reconcile_fixture_durable(t, &f, "moved", []string{"ev.alice.chain.moved.task.>"}, f.base_ns + 810 * 1_000_000)
	// healthy: created by this pass.
	_ = reconcile_fixture_row(t, &f, "healthy", 283)
	// One consumed and acknowledged event fixes the drifted durable's ack floor.
	reconcile_fixture_publish(t, &f, "drifted", "drifted_seen")
	pull, bind_err := nats.pull_bind(f.conn, "HEIM_EVENTS", "drifted")
	if !testing.expect_value(t, bind_err.status, i32(0)) do return
	batch, fetch_err := nats.fetch(pull, 1, 2000)
	if testing.expect_value(t, fetch_err.status, i32(0)) && testing.expect_value(t, nats.batch_count(batch), 1) {
		testing.expect_value(t, nats.ack(nats.batch_message(batch, 0)).status, i32(0))
	}
	nats.batch_destroy(batch)
	nats.pull_destroy(pull)
	before, _ := nats.consumer_state(f.conn, "HEIM_EVENTS", "drifted")
	for chain in ([]string{"drifted", "moved", "healthy"}) do reconcile_fixture_publish(t, &f, chain, fmt.tprintf("%s_new", chain))

	testing.expect(t, reconcile(&f.runtime), "a drifted durable no longer fails the pass")
	testing.expect_value(t, f.runtime.diagnostics.stages[.Consumer].failures, u64(0))
	testing.expect(t, !f.runtime.pass_failed)
	for name in ([]string{"drifted", "moved", "healthy"}) {
		_, cached := f.runtime.provisioned[name]
		testing.expect(t, cached, name)
		testing.expect(t, reconcile_notified(&f, fmt.tprintf("inst_%s", name)), name)
	}
	// Accepted as is: the server's start and ack floor are kept.
	info, info_err := nats.consumer_info(f.conn, "HEIM_EVENTS", "drifted")
	defer nats.consumer_info_destroy(&info)
	testing.expect_value(t, info_err.status, i32(0))
	testing.expect_value(t, info.start_time_ns, f.base_ns + 620 * 1_000_000)
	after, _ := nats.consumer_state(f.conn, "HEIM_EVENTS", "drifted")
	testing.expect_value(t, after.delivered, before.delivered)
	testing.expect_value(t, after.ack_pending, u64(0))
	testing.expect_value(t, after.pending, u64(1))
	// Updated in place: the row's filters with the server's start time.
	moved, moved_err := nats.consumer_info(f.conn, "HEIM_EVENTS", "moved")
	defer nats.consumer_info_destroy(&moved)
	testing.expect_value(t, moved_err.status, i32(0))
	testing.expect_value(t, moved.start_time_ns, f.base_ns + 810 * 1_000_000)
	testing.expect(t, len(moved.filter_subjects) == 1 && moved.filter_subjects[0] == "ev.alice.chain.moved.>", "filters updated")
	// HTTP pulls share the idempotent path: a cold cache reprovisions cleanly.
	provisioned_destroy(&f.service)
	live, err, failure := provision_consumer(&f.service, f.conn, drifted)
	testing.expect(t, live && err.code == .None && failure.step == .None)
}

@(test)
test_reconcile_failing_row_advisory_and_deletion_are_degraded :: proc(t: ^testing.T) {
	reconcile_degraded_scenario(t)
	testing.expect_value(t, nats.shutdown(5000).status, i32(0))
}
reconcile_degraded_scenario :: proc(t: ^testing.T) {
	f: Reconcile_Fixture
	defer reconcile_fixture_close(&f)
	if !reconcile_fixture_open(t, &f) do return
	reg: metrics.Registry
	metrics.registry_init(&reg, context.allocator)
	defer metrics.registry_destroy(&reg)
	m: Reconcile_Metrics
	reconcile_metrics_register(&reg, &m)
	f.runtime.metrics = &m
	// conflict: a durable with another deliver policy cannot be reused.
	conflict := reconcile_fixture_row(t, &f, "conflict", 500)
	reconcile_fixture_durable(t, &f, "conflict", []string{"ev.alice.chain.conflict.>"}, 0)
	_ = reconcile_fixture_row(t, &f, "healthy", 283)
	// The advisory durable exists with another deliver policy (not updatable).
	testing.expect_value(t, prepare_advisories(f.conn).status, i32(0))
	testing.expect_value(t, nats.consumer_add(f.conn, {stream = ADVISORY_STREAM, durable = ADVISORY_CONSUMER, ack_wait_ns = i64(time.Second), max_deliver = 0x7fffffffffffffff, deliver_new = true}).status, i32(0))
	// A queued deletion the client refuses (a space is not a valid subject token).
	uow, began, _ := iface.unit_of_work_begin(&f.factory)
	if !testing.expect(t, began) do return
	testing.expect_value(t, f.repos.event_subscriptions.queue_delete(f.repos.event_subscriptions.ctx, "bad name").code, domain.Error_Code.None)
	committed, _ := iface.unit_of_work_commit(&uow)
	testing.expect(t, committed)
	reconcile_fixture_publish(t, &f, "healthy", "healthy_new")
	reconcile_fixture_publish(t, &f, "conflict", "conflict_new")

	testing.expect(t, reconcile(&f.runtime), "degraded failures do not end the pass")
	testing.expect(t, reconcile_notified(&f, "inst_healthy"), "notify_pending ran for the healthy row")
	testing.expect_value(t, f.runtime.diagnostics.stages[.Consumer].failures, u64(1))
	testing.expect_value(t, f.runtime.diagnostics.stages[.Advisory_Consumer].failures, u64(1))
	testing.expect_value(t, f.runtime.diagnostics.stages[.Delete].failures, u64(1))
	testing.expect(t, f.runtime.connection != nil, "still connected")
	testing.expect(t, f.runtime.advisory == nil)
	_, conflict_cached := f.runtime.provisioned["conflict"]
	testing.expect(t, !conflict_cached, "a failed row is not cached")
	_, healthy_cached := f.runtime.provisioned["healthy"]
	testing.expect(t, healthy_cached)
	// The deletion stays queued for the next pass.
	check, check_began, _ := iface.unit_of_work_begin(&f.factory)
	if testing.expect(t, check_began) {
		queued, qerr := f.repos.event_subscriptions.deletions(f.repos.event_subscriptions.ctx)
		testing.expect_value(t, qerr.code, domain.Error_Code.None)
		testing.expect(t, len(queued) == 1 && queued[0] == "bad name")
		for name in queued do delete(name)
		delete(queued)
		iface.unit_of_work_rollback(&check)
	}
	// Metrics by stage; a degraded pass is not a success.
	testing.expect_value(t, metrics.counter_value(metrics.with(m.failures, "consumer")), u64(1))
	testing.expect_value(t, metrics.counter_value(metrics.with(m.failures, "advisory_consumer")), u64(1))
	testing.expect_value(t, metrics.counter_value(metrics.with(m.failures, "delete")), u64(1))
	testing.expect_value(t, metrics.counter_value(metrics.with(m.failures, "connect")), u64(0))
	testing.expect_value(t, metrics.gauge_value(m.last_success), i64(0))
	// The failure carries the JetStream code and server text, plus names.
	_, perr, failure := provision_consumer(&f.service, f.conn, conflict)
	testing.expect(t, perr.code != .None)
	testing.expect_value(t, failure.step, Provision_Step.Ensure)
	testing.expect(t, failure.err.status != 0 && failure.err.jetstream != 0, "JetStream code kept")
	detail := provision_detail(conflict, failure)
	testing.expect(t, strings.contains(detail, "stream=HEIM_EVENTS consumer=conflict subscription=conflict"), detail)
	testing.expect(t, strings.contains(detail, "can not be updated"), detail)

	// Once the conflicts are gone, the next pass is clean and recorded.
	testing.expect_value(t, nats.consumer_delete(f.conn, ADVISORY_STREAM, ADVISORY_CONSUMER).status, i32(0))
	testing.expect_value(t, nats.consumer_delete(f.conn, "HEIM_EVENTS", "conflict").status, i32(0))
	testing.expect(t, sqlite.exec(&f.db, "DELETE FROM event_consumer_deletions;"))
	f.runtime.subscriptions_ready = false // force the full reconcile
	// The broken advisory bind is not retried before its interval, and such a
	// pass is still not a success.
	testing.expect(t, reconcile(&f.runtime))
	testing.expect(t, f.runtime.advisory == nil && f.runtime.pass_failed, "advisory bind waits for its retry time")
	testing.expect_value(t, f.runtime.diagnostics.stages[.Advisory_Consumer].failures, u64(1))
	f.runtime.advisory_retry = {}
	testing.expect(t, reconcile(&f.runtime))
	testing.expect(t, f.runtime.advisory != nil, "advisory consumer retried and bound")
	_, conflict_cached = f.runtime.provisioned["conflict"]
	testing.expect(t, conflict_cached, "the failed row is retried")
	testing.expect(t, metrics.gauge_value(m.last_success) > 0, "a clean pass records success")
}

@(test)
test_reconcile_logs_notify_and_advisory_signal_failures :: proc(t: ^testing.T) {
	reconcile_logged_failures_scenario(t)
	testing.expect_value(t, nats.shutdown(5000).status, i32(0))
}
reconcile_logged_failures_scenario :: proc(t: ^testing.T) {
	f: Reconcile_Fixture
	defer reconcile_fixture_close(&f)
	if !reconcile_fixture_open(t, &f) do return
	_ = reconcile_fixture_row(t, &f, "busy", 283)
	testing.expect(t, sqlite.exec(&f.db, "UPDATE agent_instances SET activity_status='busy' WHERE agent_instance_id='inst_busy';"))
	testing.expect(t, reconcile(&f.runtime))
	testing.expect(t, !f.runtime.pass_failed)
	// A failed advisory signal worker is logged and counted, with its status.
	sync.atomic_store(&f.runtime.advisory_failed, NATS_TIMEOUT)
	testing.expect(t, !runtime_connect(&f.runtime))
	testing.expect_value(t, f.runtime.diagnostics.stages[.Bind].failures, u64(1))
	sync.atomic_store(&f.runtime.advisory_failed, 0)
	// A notify_pending NATS failure is counted once at its own site, with the
	// consumer named in its detail.
	detail := notify_detail({status = NATS_TIMEOUT}, "consumer state", "busy")
	testing.expect(t, strings.contains(detail, "notify consumer state stream=HEIM_EVENTS consumer=busy error=\"Timeout"), detail)
	natstest.stop(&f.server)
	published(&f.service, "ev.alice.chain.busy.task.task_1.review_verdict")
	testing.expect(t, !reconcile(&f.runtime), "a transport failure in notify_pending ends the pass")
	testing.expect_value(t, f.runtime.diagnostics.stages[.Reconcile].failures, u64(1))
}
