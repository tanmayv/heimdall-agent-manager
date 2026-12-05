package eventinbox

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"
import nats "odin_test:lib/nats"

Approval_Notice_Log :: struct {
	identity: string,
	sent, cooldown, no_wake_candidate: int,
}
approval_notice_log :: proc(ctx: rawptr, level: log.Level, text: string, _: log.Options, _ := #caller_location) {
	capture := (^Approval_Notice_Log)(ctx)
	if level != .Debug || !strings.contains(text, capture.identity) do return
	if strings.contains(text, "outcome=sent") do capture.sent += 1
	if strings.contains(text, "outcome=cooldown") do capture.cooldown += 1
	if strings.contains(text, `outcome=not_eligible reason="no_wake_candidate"`) do capture.no_wake_candidate += 1
}

approval_notice_publish :: proc(t: ^testing.T, conn: ^nats.Connection, id, verdict, actor: string) {
	kind := "review_verdict" if verdict != "" else "state"
	task := fmt.tprintf("task_%s", id)
	envelope := inbox_v2(id, fmt.tprintf("task.%s", kind), "alice", "approval", task)
	envelope.actor = actor
	envelope.data.verdict = verdict
	if verdict == "" do envelope.data.state = "done"
	bytes, err := json.marshal(envelope)
	if !testing.expect(t, err == nil) do return
	defer delete(bytes)
	_, pub_err := nats.publish(conn, fmt.tprintf("ev.alice.chain.approval.task.%s.%s", task, kind), bytes, id)
	testing.expect_value(t, pub_err.status, i32(0))
}

@(test)
test_stopped_coordinator_wakes_once_for_live_approvals_without_consuming_verdicts :: proc(t: ^testing.T) {
	f: Reconcile_Fixture
	defer testing.expect_value(t, nats.shutdown(5000).status, i32(0))
	defer reconcile_fixture_close(&f)
	if !reconcile_fixture_open(t, &f) do return
	recorder := Notice_Recorder{t = t, service = &f.service, accept = true}
	f.service.notice_ctx = &recorder
	f.service.notice = notification_record_dispatch
	// The real coordinator membership trigger installs the chain-wide role
	// subscription. No chain.work_finished or other wake-worthy input exists.
	testing.expect(t, sqlite.exec(&f.db, `INSERT INTO agent_instances
		(agent_instance_id,owner_user_id,agent_id,bridge_id,runtime_status,activity_status,created_at,updated_at)
		VALUES('inst_coord','alice','agt_coord','bridge','stopped','idle','now','now');`))
	testing.expect(t, sqlite.exec(&f.db, `INSERT INTO task_chain_members
		(chain_id,agent_instance_id,agent_id,owner_user_id,role,created_at)
		VALUES('approval','inst_coord','agt_coord','alice','coordinator','now');`))
	if !testing.expect(t, reconcile(&f.runtime)) do return

	rows, err := subscriptions(&f.service, "alice", "inst_coord")
	defer subscription_rows_destroy(rows)
	if !testing.expect(t, err.code == .None && len(rows) == 1) do return
	capture := Approval_Notice_Log{
		identity = fmt.tprintf("instance=%q subscription=%q", "inst_coord", rows[0].subscription_id),
	}
	outer := context.logger
	context.logger = {procedure = approval_notice_log, data = &capture, lowest_level = .Debug}
	defer context.logger = outer

	now := time.tick_now()
	approval_notice_publish(t, f.conn, "done_only", "", "hub")
	testing.expect(t, notify_pending_full(&f.runtime, rows, now))
	testing.expect_value(t, recorder.attempts, 0)
	approval_notice_publish(t, f.conn, "changes", "request_changes", "agt_reviewer")
	testing.expect(t, notify_pending_full(&f.runtime, rows, now))
	testing.expect_value(t, recorder.attempts, 0)
	testing.expect_value(t, capture.no_wake_candidate, 1)

	approval_notice_publish(t, f.conn, "human_approval", "approve", "user")
	approval_notice_publish(t, f.conn, "agent_approval", "approve", "agt_reviewer")
	testing.expect(t, notify_pending_full(&f.runtime, rows, now))
	approval_notice_publish(t, f.conn, "second_approval", "approve", "agt_reviewer")
	now._nsec += i64(time.Second)
	testing.expect(t, notify_pending_full(&f.runtime, rows, now))
	testing.expect_value(t, recorder.attempts, 1)
	testing.expect_value(t, recorder.wakes, 1)
	testing.expect_value(t, recorder.count, 3)
	testing.expect_value(t, capture.sent, 1)
	testing.expect_value(t, capture.cooldown, 1)

	events, pull_err := next(&f.service, "alice", "inst_coord", 0, 20)
	defer values_destroy(events)
	testing.expect_value(t, pull_err.code, domain.Error_Code.None)
	testing.expect_value(t, len(events), 5)
	expected := make(map[string]string)
	defer delete(expected)
	expected["done_only"] = ""
	expected["changes"] = "request_changes"
	for id in ([]string{"human_approval", "agent_approval", "second_approval"}) do expected[id] = "approve"
	for event in events {
		obj, _ := event.(json.Object)
		data, _ := obj["data"].(json.Object)
		id := notice_string(obj, "event_id")
		verdict, known := expected[id]
		testing.expect(t, known, id)
		testing.expect_value(t, notice_string(data, "verdict"), verdict)
		delete_key(&expected, id)
	}
	testing.expect_value(t, len(expected), 0)

	// An explicit user stop removes the default subscription and also fences
	// a scan that already captured its old rows.
	approval_notice_publish(t, f.conn, "approval_before_user_stop", "approve", "user")
	testing.expect(t, sqlite.exec(&f.db, "UPDATE agent_instances SET stopped_by='user' WHERE agent_instance_id='inst_coord';"))
	now._nsec += i64(31 * time.Second)
	testing.expect(t, notify_pending_full(&f.runtime, rows, now))
	testing.expect_value(t, recorder.attempts, 1)
}
