package http

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import events "odin_test:hub/service/events"

// REQ-TTU-2: bridge_apply_token_usage_members attributes a status frame's
// usage to the claim the instance holds (task_leases by holder), never to
// agent_instances.current_task_id, and keeps the tail after the claim ends.

@(private = "file")
attr_frame :: proc(instance_id: string, total: i64, activity: string) -> string {
	usage := fmt.tprintf(`{{"tool_calls":1,"est_tokens_total":0,"run_count":1,"consumption":{{"input":%d,"cache_read":0,"cache_write":0,"output":0,"reasoning":0,"requests":1,"cost_usd_micros":0,"epoch":"ep1"}}}}`, total)
	return strings.concatenate({`{"type":"agent_instance_status","agent_instance_id":"`, instance_id, `","state_seq":1,"runtime_status":"running","activity_status":"`, activity, `","token_usage":`, usage, `}`}, context.temp_allocator)
}

@(private = "file")
attr_bucket :: proc(t: ^testing.T, f: ^wire_fixture, task: string) -> i64 {
	stmt: sqlite.sqlite3_stmt
	query := strings.clone_to_cstring(fmt.tprintf("SELECT COALESCE(SUM(input_uncached), 0) FROM task_token_usage WHERE task_id = '%s';", task), context.temp_allocator)
	if !testing.expect_value(t, sqlite.sqlite3_prepare_v2(f.conn.db, query, -1, &stmt, nil), sqlite.SQLITE_OK) do return -1
	defer sqlite.sqlite3_finalize(stmt)
	if !testing.expect_value(t, sqlite.sqlite3_step(stmt), sqlite.SQLITE_ROW) do return -1
	return sqlite.sqlite3_column_int64(stmt, 0)
}

@(test)
test_token_usage_attribution_reads_claim_by_holder_and_keeps_tail :: proc(t: ^testing.T) {
	f := wire_setup(t, "token_attribution")
	defer wire_teardown(f)
	bus: events.User_Event_Bus
	h := Bridge_Handlers{agents = &f.ag_svc, taskchains = &f.tc_svc, event_bus = &bus}
	// The UI pointer names another task: it must not be used.
	testing.expect(t, sqlite.exec(&f.conn, fmt.tprintf("UPDATE agent_instances SET current_task_id = 'task_pointer' WHERE agent_instance_id = '%s';", f.instance_id)))
	lease := domain.Task_Lease{lease_id = "lease_attr", phase = domain.LEASE_PHASE_WAITING, task_id = "task_held", chain_id = f.chain_id, owner_user_id = f.owner,
		attempt_no = 2, holder_instance_id = f.instance_id, kind = "review", bridge_id = f.bridge_pin, granted_at = "2026-12-23T10:00:00Z", delivery = "wake"}
	_, saved, serr := iface.taskchain_save_lease(&f.tc_repo, lease)
	if !testing.expect(t, saved, serr.message) do return

	a := bridge_token_usage_attribution(&h, f.instance_id, "busy")
	claim, held := a.claim.?
	testing.expect(t, held && claim.task_id == "task_held" && claim.attempt_no == 2 && claim.kind == "review")

	testing.expect(t, bridge_apply_token_usage_members(&h, f.bridge_pin, f.instance_id, attr_frame(f.instance_id, 100, "busy")))
	testing.expect_value(t, attr_bucket(t, f, "task_held"), 100)
	testing.expect_value(t, attr_bucket(t, f, "task_pointer"), 0)

	// review post deletes the claim: the rest of the turn stays on the task.
	_, _ = iface.taskchain_delete_lease(&f.tc_repo, "lease_attr")
	a = bridge_token_usage_attribution(&h, f.instance_id, "busy")
	_, held = a.claim.?
	testing.expect(t, !held && !a.coordinator, "the coordinator flag is only read for an idle frame without a claim")
	testing.expect(t, bridge_apply_token_usage_members(&h, f.bridge_pin, f.instance_id, attr_frame(f.instance_id, 140, "busy")))
	testing.expect_value(t, attr_bucket(t, f, "task_held"), 140)

	// The fixture instance is the chain's coordinator (member role): an idle
	// frame ends its turn and cuts the tail.
	a = bridge_token_usage_attribution(&h, f.instance_id, "idle")
	testing.expect(t, a.coordinator, "a coordinator member is recognised")
	testing.expect(t, bridge_apply_token_usage_members(&h, f.bridge_pin, f.instance_id, attr_frame(f.instance_id, 160, "idle")))
	testing.expect_value(t, attr_bucket(t, f, "task_held"), 160)
	testing.expect(t, bridge_apply_token_usage_members(&h, f.bridge_pin, f.instance_id, attr_frame(f.instance_id, 200, "busy")))
	testing.expect_value(t, attr_bucket(t, f, "task_held"), 160)
	testing.expect_value(t, attr_bucket(t, f, "task_pointer"), 0)
}

// REQ-TTU-8: the bridge flushes a snapshot (and waits for its ack) before it
// relays a claim-changing verb, so the hub applies the usage spent under the
// old claim before the grant; it lands on the previous bucket, and only the
// usage after the grant goes to the new task.
@(test)
test_token_usage_flushed_before_grant_lands_on_previous_bucket :: proc(t: ^testing.T) {
	f := wire_setup(t, "token_flush_grant")
	defer wire_teardown(f)
	bus: events.User_Event_Bus
	h := Bridge_Handlers{agents = &f.ag_svc, taskchains = &f.tc_svc, event_bus = &bus}
	old := domain.Task_Lease{lease_id = "lease_old", phase = domain.LEASE_PHASE_ACTIVE, task_id = "task_old", chain_id = f.chain_id, owner_user_id = f.owner,
		attempt_no = 1, holder_instance_id = f.instance_id, kind = "work", bridge_id = f.bridge_pin, granted_at = "2026-12-23T10:00:00Z", delivery = "wake"}
	_, saved, serr := iface.taskchain_save_lease(&f.tc_repo, old)
	if !testing.expect(t, saved, serr.message) do return
	testing.expect(t, bridge_apply_token_usage_members(&h, f.bridge_pin, f.instance_id, attr_frame(f.instance_id, 100, "busy")))

	// The flush frame: usage up to the verb, applied while the old claim holds.
	testing.expect(t, bridge_apply_token_usage_members(&h, f.bridge_pin, f.instance_id, attr_frame(f.instance_id, 150, "busy")))

	// The verb (lease next) ends the old claim and grants the next task to the
	// same live instance in the same run.
	_, _ = iface.taskchain_delete_lease(&f.tc_repo, "lease_old")
	next := old
	next.lease_id, next.task_id, next.granted_at = "lease_new", "task_new", "2026-12-23T10:05:00Z"
	_, saved, serr = iface.taskchain_save_lease(&f.tc_repo, next)
	if !testing.expect(t, saved, serr.message) do return
	testing.expect(t, bridge_apply_token_usage_members(&h, f.bridge_pin, f.instance_id, attr_frame(f.instance_id, 190, "busy")))

	testing.expect_value(t, attr_bucket(t, f, "task_old"), 150)
	testing.expect_value(t, attr_bucket(t, f, "task_new"), 40)
}
