package skill

// Skill usage ingest tests (plan §3.3, §5.4, ticket T6) against a migrated
// in-memory database: idempotency, rollup arithmetic, ownership, delivery
// replace and retention prune.

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"

@(private = "file")
Usage_Fixture :: struct {
	db:          sqlite.Conn,
	agents_impl: sqlite.Agent_Repo_SQLite,
	usage_impl:  sqlite.Skill_Usage_Repo_SQLite,
	agents:      iface.Agent_Repository,
	usage_repo:  iface.Skill_Usage_Repository,
	service:     Skill_Usage_Service,
}

@(private = "file")
usage_fixture :: proc(t: ^testing.T, f: ^Usage_Fixture) -> bool {
	opened: bool
	f.db, opened, _ = sqlite.open(":memory:")
	if !testing.expect(t, opened) do return false
	migrated, _ := sqlite.run_migrations(&f.db)
	if !testing.expect(t, migrated) do return false
	f.agents = sqlite.new_agent_repository(&f.agents_impl, &f.db)
	f.usage_repo = sqlite.new_skill_usage_repository(&f.usage_impl, &f.db)
	f.service = new_skill_usage_service(&f.usage_repo, &f.agents)
	save :: proc(t: ^testing.T, f: ^Usage_Fixture, inst: domain.Agent_Instance) {
		_, saved, err := f.agents.save_instance(f.agents.ctx, inst)
		testing.expectf(t, saved && err.code == .None, "save %s: %v", inst.agent_instance_id, err)
	}
	save(t, f, {agent_instance_id = "inst_mine", agent_id = "agt_mine", owner_user_id = "usr_a", bridge_id = "brg_a", provider = "claude",
		chain_id = "chain_1", current_task_id = "task_1", project_id = "proj_1", run_count = 4, runtime_status = "running", runtime_transport = "pty"})
	save(t, f, {agent_instance_id = "inst_other_bridge", agent_id = "agt_x", owner_user_id = "usr_a", bridge_id = "brg_b", provider = "codex", runtime_status = "running", runtime_transport = "pty"})
	save(t, f, {agent_instance_id = "inst_other_owner", agent_id = "agt_y", owner_user_id = "usr_b", bridge_id = "brg_a", provider = "claude", runtime_status = "running", runtime_transport = "pty"})
	save(t, f, {agent_instance_id = "inst_stopped", agent_id = "agt_mine", owner_user_id = "usr_a", bridge_id = "brg_a", provider = "claude", run_count = 2, runtime_status = "stopped", runtime_transport = "pty"})
	testing.expect(t, sqlite.exec(&f.db, `INSERT INTO skills(skill_id,owner_user_id,slug,source,created_at,updated_at) VALUES
		('skl_deploy','usr_a','deploy-notes','user','t','t'), ('skl_theirs','usr_b','their-skill','user','t','t');`))
	testing.expect(t, sqlite.exec(&f.db, `INSERT INTO memories(memory_id,owner_user_id,status,body,created_at,updated_at) VALUES
		('mem_18aa','usr_a','active','b','t','t');`))
	return true
}

@(private = "file")
usage_count :: proc(db: ^sqlite.Conn, query: string) -> i64 {
	stmt: sqlite.sqlite3_stmt
	if sqlite.sqlite3_prepare_v2(db.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != sqlite.SQLITE_OK do return -1
	defer sqlite.sqlite3_finalize(stmt)
	if sqlite.sqlite3_step(stmt) != sqlite.SQLITE_ROW do return -1
	return i64(sqlite.sqlite3_column_int64(stmt, 0))
}

@(private = "file")
usage_text :: proc(db: ^sqlite.Conn, query: string) -> string {
	stmt: sqlite.sqlite3_stmt
	if sqlite.sqlite3_prepare_v2(db.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != sqlite.SQLITE_OK do return "<prepare>"
	defer sqlite.sqlite3_finalize(stmt)
	if sqlite.sqlite3_step(stmt) != sqlite.SQLITE_ROW do return "<none>"
	return sqlite.column_text(stmt, 0)
}

@(private = "file")
usage_event :: proc(id, instance, kind, ref: string, at: string, revision: i64 = 0, signal := "skill_tool") -> contracts.Skill_Usage_Event {
	return {event_id = id, instance_id = instance, skill_kind = kind, skill_ref = ref, skill_revision = revision, provider = "claude", signal = signal, occurred_at = at}
}

USAGE_NOW :: "2026-12-21T12:00:00Z"

@(private = "file")
usage_now :: proc() -> time.Time {
	now, _ := platform.parse_rfc3339_utc(USAGE_NOW)
	return now
}

@(test)
test_skill_usage_ingest_idempotent_rollup_and_fill :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Usage_Fixture
	if !usage_fixture(t, &f) do return
	defer sqlite.close(&f.db)
	events := []contracts.Skill_Usage_Event{
		usage_event("sku_1", "inst_mine", "catalog", "skl_deploy", "2026-12-21T10:00:00Z", 3),
		usage_event("sku_2", "inst_mine", "catalog", "skl_deploy", "2026-12-21T10:05:00Z", 3, "file_read"),
		usage_event("sku_3", "inst_mine", "builtin", "ham-ctl-reference", "2026-12-20T23:59:59Z", 7),
		usage_event("sku_4", "inst_mine", "memory", "mem_18aa", "2026-12-21T11:00:00Z", 0, "command_read"),
	}
	res, err := ingest_usage(&f.service, "usr_a", "brg_a", {events = events}, usage_now())
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, res.accepted, 4)
	testing.expect_value(t, res.duplicates, 0)
	testing.expect_value(t, res.rejected, 0)
	testing.expect_value(t, usage_count(&f.db, "SELECT loads FROM skill_usage_daily WHERE owner_user_id='usr_a' AND day='2026-12-21' AND skill_kind='catalog' AND skill_ref='skl_deploy' AND agent_id='agt_mine' AND provider='claude'"), 2)
	testing.expect_value(t, usage_count(&f.db, "SELECT loads FROM skill_usage_daily WHERE day='2026-12-20' AND skill_ref='ham-ctl-reference'"), 1)
	// The Hub fills agent, chain, task, project, bridge and owner itself.
	// Events are stored under a key scoped to owner and bridge.
	id1 := skill_usage_stored_event_id("usr_a", "brg_a", "sku_1")
	id3 := skill_usage_stored_event_id("usr_a", "brg_a", "sku_3")
	testing.expect(t, id1 != "sku_1" && strings.has_prefix(id1, "sku_") && len(id1) == 68)
	testing.expect_value(t, usage_text(&f.db, fmt.tprintf("SELECT agent_id||'/'||chain_id||'/'||task_id||'/'||project_id||'/'||bridge_id||'/'||owner_user_id FROM skill_usage_events WHERE event_id='%s'", id1)), "agt_mine/chain_1/task_1/proj_1/brg_a/usr_a")
	testing.expect_value(t, usage_count(&f.db, fmt.tprintf("SELECT skill_revision FROM skill_usage_events WHERE event_id='%s'", id1)), 3)
	// Built-in and memory loads carry revision 0 whatever the bridge sent.
	testing.expect_value(t, usage_count(&f.db, fmt.tprintf("SELECT skill_revision FROM skill_usage_events WHERE event_id='%s'", id3)), 0)

	// A resent batch (bridge retry) creates no rows and does not double the rollup.
	res, err = ingest_usage(&f.service, "usr_a", "brg_a", {events = events}, usage_now())
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, res.accepted, 0)
	testing.expect_value(t, res.duplicates, 4)
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_usage_events"), 4)
	testing.expect_value(t, usage_count(&f.db, "SELECT SUM(loads) FROM skill_usage_daily"), 4)
	// A batch with one new id among old ones adds exactly one load.
	mixed := []contracts.Skill_Usage_Event{events[0], usage_event("sku_5", "inst_mine", "catalog", "skl_deploy", "2026-12-21T11:30:00Z", 3)}
	res, _ = ingest_usage(&f.service, "usr_a", "brg_a", {events = mixed}, usage_now())
	testing.expect(t, res.accepted == 1 && res.duplicates == 1)
	testing.expect_value(t, usage_count(&f.db, "SELECT loads FROM skill_usage_daily WHERE day='2026-12-21' AND skill_ref='skl_deploy'"), 3)

	// Another owner's bridge sending the same (predictable) event id is a
	// separate event: an id cannot be squatted across owners.
	theirs := []contracts.Skill_Usage_Event{usage_event("sku_1", "inst_other_owner", "builtin", "ham-ctl-reference", "2026-12-21T10:00:00Z")}
	res, err = ingest_usage(&f.service, "usr_b", "brg_a", {events = theirs}, usage_now())
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect(t, res.accepted == 1 && res.duplicates == 0)
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_usage_events WHERE owner_user_id='usr_b'"), 1)
}

@(test)
test_skill_usage_ingest_ownership_and_validation :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Usage_Fixture
	if !usage_fixture(t, &f) do return
	defer sqlite.close(&f.db)
	at := "2026-12-21T10:00:00Z"
	events := []contracts.Skill_Usage_Event{
		usage_event("sku_ok", "inst_mine", "catalog", "skl_deploy", at, 1),
		usage_event("sku_bridge", "inst_other_bridge", "catalog", "skl_deploy", at, 1),   // another bridge's instance
		usage_event("sku_owner", "inst_other_owner", "catalog", "skl_deploy", at, 1),     // another owner's instance
		usage_event("sku_missing", "inst_gone", "catalog", "skl_deploy", at, 1),          // unknown instance
		usage_event("sku_theirs", "inst_mine", "catalog", "skl_theirs", at, 1),           // another owner's skill
		usage_event("sku_nobuiltin", "inst_mine", "builtin", "not-a-builtin", at),        // no such built-in
		usage_event("sku_nomem", "inst_mine", "memory", "mem_missing", at),               // no such memory
		usage_event("sku_old", "inst_mine", "catalog", "skl_deploy", "2026-09-01T00:00:00Z", 1), // past retention
		usage_event("sku_future", "inst_mine", "catalog", "skl_deploy", "2026-12-22T12:00:00Z", 1),
	}
	res, err := ingest_usage(&f.service, "usr_a", "brg_a", {events = events}, usage_now())
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, res.accepted, 1)
	testing.expect_value(t, res.rejected, len(events) - 1)
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_usage_events"), 1)
	testing.expect_value(t, usage_count(&f.db, "SELECT SUM(loads) FROM skill_usage_daily"), 1)

	// A report for an instance the calling bridge does not own is rejected.
	report := contracts.Skill_Delivery_Report{instance_id = "inst_other_bridge", run_count = 1, items = []contracts.Skill_Delivery_Item{{skill_kind = "builtin", skill_ref = "ham-ctl-reference", status = "delivered"}}}
	res, err = ingest_usage(&f.service, "usr_a", "brg_a", {deliveries = []contracts.Skill_Delivery_Report{report}}, usage_now())
	testing.expect(t, err.code == .None && res.deliveries_rejected == 1 && res.deliveries_applied == 0)
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_deliveries"), 0)

	// Malformed wire values refuse the whole batch.
	bad := [?]contracts.Skill_Usage_Event{
		usage_event("sku_k", "inst_mine", "plugin", "skl_deploy", at),
		usage_event("sku_s", "inst_mine", "catalog", "skl_deploy", at, 1, "self_report"),
		usage_event("sku_t", "inst_mine", "catalog", "skl_deploy", "yesterday", 1),
		usage_event("bad id with spaces", "inst_mine", "catalog", "skl_deploy", at, 1),
		usage_event("sku_r", "inst_mine", "catalog", "../../etc", at, 1),
	}
	for b in bad {
		_, err = ingest_usage(&f.service, "usr_a", "brg_a", {events = []contracts.Skill_Usage_Event{b, events[0]}}, usage_now())
		testing.expectf(t, err.code == .Validation_Failed, "%s: %v", b.event_id, err.code)
	}
	too_many := make([]contracts.Skill_Usage_Event, contracts.SKILL_USAGE_BATCH_MAX + 1)
	for &e, i in too_many do e = usage_event(fmt.tprintf("sku_m%d", i), "inst_mine", "catalog", "skl_deploy", at, 1)
	_, err = ingest_usage(&f.service, "usr_a", "brg_a", {events = too_many}, usage_now())
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	bad_item := contracts.Skill_Delivery_Report{instance_id = "inst_mine", run_count = 4, items = []contracts.Skill_Delivery_Item{{skill_kind = "catalog", skill_ref = "skl_deploy", status = "delivered", reason = "limit"}}}
	_, err = ingest_usage(&f.service, "usr_a", "brg_a", {deliveries = []contracts.Skill_Delivery_Report{bad_item}}, usage_now())
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	// Nothing from a refused batch was written.
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_usage_events"), 1)
}

@(test)
test_skill_usage_delivery_report_replaces_rows :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Usage_Fixture
	if !usage_fixture(t, &f) do return
	defer sqlite.close(&f.db)
	first := contracts.Skill_Delivery_Report{instance_id = "inst_mine", run_count = 4, items = []contracts.Skill_Delivery_Item{
		{skill_kind = "builtin", skill_ref = "ham-ctl-reference", revision = 0, status = "delivered"},
		{skill_kind = "catalog", skill_ref = "skl_deploy", revision = 1, status = "delivered"},
		{skill_kind = "memory", skill_ref = "mem_18aa", revision = 0, status = "skipped", reason = "vault_locked"},
		{skill_kind = "catalog", skill_ref = "", revision = 2, status = "skipped", reason = "not_sealed"},   // no identity: left out
		{skill_kind = "catalog", skill_ref = "skl_deploy", revision = 1, status = "delivered"},             // repeated: left out
	}}
	res, err := ingest_usage(&f.service, "usr_a", "brg_a", {deliveries = []contracts.Skill_Delivery_Report{first}}, usage_now())
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, res.deliveries_applied, 1)
	testing.expect_value(t, res.delivered_counted, 2)
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_deliveries WHERE instance_id='inst_mine'"), 3)
	testing.expect_value(t, usage_text(&f.db, "SELECT status||':'||reason FROM skill_deliveries WHERE skill_ref='mem_18aa'"), "skipped:vault_locked")
	testing.expect_value(t, usage_text(&f.db, "SELECT agent_id||'/'||bridge_id||'/'||owner_user_id||'/'||run_count||'/'||reported_at FROM skill_deliveries WHERE skill_ref='skl_deploy'"), "agt_mine/brg_a/usr_a/4/2026-12-21T12:00:00Z")
	testing.expect_value(t, usage_count(&f.db, "SELECT delivered FROM skill_usage_daily WHERE day='2026-12-21' AND skill_ref='skl_deploy' AND agent_id='agt_mine' AND provider='claude'"), 1)

	// A sync: new revision of skl_deploy, memory now delivered, built-in gone.
	second := contracts.Skill_Delivery_Report{instance_id = "inst_mine", run_count = 4, items = []contracts.Skill_Delivery_Item{
		{skill_kind = "catalog", skill_ref = "skl_deploy", revision = 2, status = "delivered"},
		{skill_kind = "memory", skill_ref = "mem_18aa", revision = 0, status = "delivered"},
	}}
	res, err = ingest_usage(&f.service, "usr_a", "brg_a", {deliveries = []contracts.Skill_Delivery_Report{second}}, usage_now())
	testing.expect(t, err.code == .None && res.delivered_counted == 2)
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_deliveries WHERE instance_id='inst_mine'"), 2)
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_deliveries WHERE skill_ref='ham-ctl-reference'"), 0)
	testing.expect_value(t, usage_count(&f.db, "SELECT delivered FROM skill_usage_daily WHERE day='2026-12-21' AND skill_ref='skl_deploy'"), 2)
	// The same table again adds nothing to the rollup.
	res, _ = ingest_usage(&f.service, "usr_a", "brg_a", {deliveries = []contracts.Skill_Delivery_Report{second}}, usage_now())
	testing.expect_value(t, res.delivered_counted, 0)
	testing.expect_value(t, usage_count(&f.db, "SELECT SUM(delivered) FROM skill_usage_daily"), 4)
	// A report from an older run is stale.
	stale := second
	stale.run_count = 3
	res, _ = ingest_usage(&f.service, "usr_a", "brg_a", {deliveries = []contracts.Skill_Delivery_Report{stale}}, usage_now())
	testing.expect(t, res.deliveries_rejected == 1 && res.deliveries_applied == 0)
	// An empty table clears the instance.
	empty := contracts.Skill_Delivery_Report{instance_id = "inst_mine", run_count = 5}
	res, _ = ingest_usage(&f.service, "usr_a", "brg_a", {deliveries = []contracts.Skill_Delivery_Report{empty}}, usage_now())
	testing.expect_value(t, res.deliveries_applied, 1)
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_deliveries WHERE instance_id='inst_mine'"), 0)
}

@(test)
test_skill_usage_prune_keeps_rollups :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Usage_Fixture
	if !usage_fixture(t, &f) do return
	defer sqlite.close(&f.db)
	recent := []contracts.Skill_Usage_Event{usage_event("sku_recent", "inst_mine", "catalog", "skl_deploy", "2026-12-20T10:00:00Z", 1)}
	_, err := ingest_usage(&f.service, "usr_a", "brg_a", {events = recent}, usage_now())
	testing.expect_value(t, err.code, domain.Error_Code.None)
	// Rows older than retention, written directly (ingest refuses them).
	testing.expect(t, sqlite.exec(&f.db, `INSERT INTO skill_usage_events(event_id,owner_user_id,skill_kind,skill_ref,instance_id,bridge_id,provider,signal,occurred_at)
		VALUES ('sku_old','usr_a','catalog','skl_deploy','inst_mine','brg_a','claude','skill_tool','2026-09-01T10:00:00Z');`))
	testing.expect(t, sqlite.exec(&f.db, `INSERT INTO skill_usage_daily(owner_user_id,day,skill_kind,skill_ref,agent_id,provider,loads) VALUES ('usr_a','2026-09-01','catalog','skl_deploy','agt_mine','claude',1);`))
	testing.expect(t, sqlite.exec(&f.db, `INSERT INTO skill_deliveries(instance_id,skill_kind,skill_ref,owner_user_id,bridge_id,status,reported_at) VALUES
		('inst_mine','builtin','ham-ctl-reference','usr_a','brg_a','delivered','2026-09-01T00:00:00Z'),
		('inst_stopped','builtin','ham-ctl-reference','usr_a','brg_a','delivered','2026-09-01T00:00:00Z'),
		('inst_stopped','catalog','skl_deploy','usr_a','brg_a','delivered','2026-12-20T00:00:00Z'),
		('inst_deleted','builtin','ham-ctl-reference','usr_a','brg_a','delivered','2026-12-20T00:00:00Z');`))
	events, deliveries, perr := prune_usage(&f.service, usage_now())
	testing.expect_value(t, perr.code, domain.Error_Code.None)
	testing.expect_value(t, events, 1)
	// Old and not running, plus the deleted instance's row.
	testing.expect_value(t, deliveries, 2)
	testing.expect_value(t, usage_text(&f.db, "SELECT group_concat(event_id) FROM skill_usage_events"), skill_usage_stored_event_id("usr_a", "brg_a", "sku_recent"))
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_usage_daily WHERE day='2026-09-01'"), 1)
	// A running instance keeps its rows however old; a recent report of a stopped one stays.
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_deliveries WHERE instance_id='inst_mine'"), 1)
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_deliveries WHERE instance_id='inst_stopped'"), 1)
	testing.expect_value(t, usage_count(&f.db, "SELECT COUNT(*) FROM skill_deliveries WHERE instance_id='inst_deleted'"), 0)
}
