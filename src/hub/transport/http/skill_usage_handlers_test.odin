package http

// POST /api/v1/bridge/skill-usage (plan §3.3, ticket T6): bridge bearer only,
// per-row rejection of instances the calling bridge does not own.

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import "core:time"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import bridge_service "odin_test:hub/service/bridge"
import skill_service "odin_test:hub/service/skill"

@(test)
test_skill_usage_route_bridge_auth_and_ownership :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return
	defer sqlite.close(&conn)
	migrated, _ := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated) do return
	br_impl: sqlite.Bridge_Repo_SQLite
	ag_impl: sqlite.Agent_Repo_SQLite
	su_impl: sqlite.Skill_Usage_Repo_SQLite
	br_repo := sqlite.new_bridge_repository(&br_impl, &conn)
	ag_repo := sqlite.new_agent_repository(&ag_impl, &conn)
	su_repo := sqlite.new_skill_usage_repository(&su_impl, &conn)
	clock := platform.real_clock()
	ids := http_test_id_generator()
	bs := bridge_service.new_bridge_service(&br_repo, &clock, &ids)
	mine, ok, err := bridge_service.enroll_bridge_from_device_grant(&bs, {owner_user_id = "usr_su", bridge_public_key = "su_key_a", bridge_key_fingerprint = "su_fp_a", machine_hostname = "su-a"})
	if !testing.expect(t, ok, err.message) do return
	other, other_ok, other_err := bridge_service.enroll_bridge_from_device_grant(&bs, {owner_user_id = "usr_su", bridge_public_key = "su_key_b", bridge_key_fingerprint = "su_fp_b", machine_hostname = "su-b"})
	if !testing.expect(t, other_ok, other_err.message) do return
	_, saved, save_err := ag_repo.save_instance(ag_repo.ctx, domain.Agent_Instance{agent_instance_id = "inst_su_http", agent_id = "agt_su", owner_user_id = "usr_su",
		bridge_id = mine.bridge.bridge_id, provider = "claude", run_count = 1, runtime_status = "running", runtime_transport = "pty"})
	testing.expect(t, saved && save_err.code == .None)
	usage := skill_service.new_skill_usage_service(&su_repo, &ag_repo)
	bh := Bridge_Handlers{bridges = &bs}
	h := Skill_Usage_Handlers{bridge = &bh, usage = &usage}

	at := platform.format_rfc3339_utc(time.now())
	body := fmt.tprintf(`{{"events":[{{"event_id":"sku_http_1","instance_id":"inst_su_http","skill_kind":"builtin","skill_ref":"ham-ctl-reference","skill_revision":0,"provider":"claude","signal":"skill_tool","occurred_at":"%s"}}],"deliveries":null}}`, at)
	req := Request{method = "POST", path = contracts.SKILL_USAGE_PATH, body = body}
	testing.expect_value(t, skill_usage_ingest_handler(&h, req).status, 401)
	req.headers = {{name = "Authorization", value = fmt.tprintf("Bearer %s", mine.bridge_token)}}
	req.query = "token=not_allowed"
	testing.expect(t, skill_usage_ingest_handler(&h, req).status != 200)
	req.query = ""
	malformed := req
	malformed.body = `{"events":[{"event_id":"x","instance_id":"inst_su_http","skill_kind":"nope"}]}`
	testing.expect_value(t, skill_usage_ingest_handler(&h, malformed).status, 400)
	malformed.body = `not json`
	testing.expect_value(t, skill_usage_ingest_handler(&h, malformed).status, 400)

	resp := skill_usage_ingest_handler(&h, req)
	testing.expectf(t, resp.status == 200, "%d %s", resp.status, resp.body)
	testing.expect(t, strings.contains(resp.body, `"accepted":1`))
	// The same batch from another bridge of the same owner: its instance is
	// not that bridge's, so every row is rejected and nothing is written.
	req.headers = {{name = "Authorization", value = fmt.tprintf("Bearer %s", other.bridge_token)}}
	resp = skill_usage_ingest_handler(&h, req)
	testing.expectf(t, resp.status == 200, "%d %s", resp.status, resp.body)
	testing.expect(t, strings.contains(resp.body, `"accepted":0`) && strings.contains(resp.body, `"rejected":1`))
	stmt: sqlite.sqlite3_stmt
	testing.expect(t, sqlite.sqlite3_prepare_v2(conn.db, "SELECT COUNT(*) FROM skill_usage_events", -1, &stmt, nil) == sqlite.SQLITE_OK)
	defer sqlite.sqlite3_finalize(stmt)
	testing.expect(t, sqlite.sqlite3_step(stmt) == sqlite.SQLITE_ROW && sqlite.sqlite3_column_int64(stmt, 0) == 1)
}
