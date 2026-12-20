// REQ-SR-4 / REQ-SR-6 (Hub): the search health members of bridge_heartbeat
// (contracts/bridge.odin BRIDGE_HEARTBEAT_*) are stored on the live connection and
// served on the bridge row (write_bridge_json, used by GET /bridges and
// GET /bridges/{id}). recall_ready is served only when the Bridge reported it, so the
// UI can tell an older Bridge apart and apply the connected + unlocked fallback.
package http

import "core:strings"
import "core:testing"
import agent_service "odin_test:hub/service/agent"
import bridge_service "odin_test:hub/service/bridge"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import project_service "odin_test:hub/service/project"
import sqlite "odin_test:hub/repository/sqlite"

@(private = "file")
Search_Fixture :: struct {
	conn:           sqlite.Conn,
	br_repo_sqlite: sqlite.Bridge_Repo_SQLite,
	ag_repo_sqlite: sqlite.Agent_Repo_SQLite,
	br_repo:        iface.Bridge_Repository,
	ag_repo:        iface.Agent_Repository,
	clock:          platform.Clock,
	ids:            platform.ID_Generator,
	br_svc:         bridge_service.Bridge_Service,
	ag_svc:         agent_service.Agent_Service,
	registry:       project_service.Bridge_Runtime_Registry,
	bridge_id:      string,
	bridge_token:   string,
}

@(private = "file")
SEARCH_OWNER :: "usr_search_owner"

// A current Bridge: chain index not ready (the incident), recall ready, one skipped
// document and a decrypt failure.
@(private = "file")
SEARCH_BEAT_NEW :: `{"type":"bridge_heartbeat","protocol_version":1,"vault_status":"unlocked","task_chain_search_ready":false,"task_chain_search_stale":false,"task_chain_search_revision":0,"recall_ready":true,"task_chain_search_skipped":1,"task_chain_search_last_error":"decrypt","active_instance_ids":[],"instances":[]}`
// An older Bridge: none of the REQ-SR-2 members.
@(private = "file")
SEARCH_BEAT_OLD :: `{"type":"bridge_heartbeat","protocol_version":1,"vault_status":"unlocked","task_chain_search_ready":true,"task_chain_search_stale":true,"task_chain_search_revision":412,"active_instance_ids":[],"instances":[]}`

@(private = "file")
search_fixture_open :: proc(t: ^testing.T) -> ^Search_Fixture {
	f := new(Search_Fixture)
	conn, open_ok, _ := sqlite.open(":memory:")
	testing.expect(t, open_ok, "sqlite open ok")
	f.conn = conn
	mig_ok, _ := sqlite.run_migrations(&f.conn)
	testing.expect(t, mig_ok, "migrations ok")
	f.br_repo = sqlite.new_bridge_repository(&f.br_repo_sqlite, &f.conn)
	f.ag_repo = sqlite.new_agent_repository(&f.ag_repo_sqlite, &f.conn)
	f.clock = platform.real_clock()
	f.ids = http_test_id_generator()
	f.br_svc = bridge_service.new_bridge_service(&f.br_repo, &f.clock, &f.ids)
	f.ag_svc = agent_service.new_agent_service(&f.ag_repo, &f.br_repo, &f.clock, &f.ids)
	f.ag_svc.bridge_runtime_registry = &f.registry
	owned := context.allocator
	{
		context.allocator = context.temp_allocator // the enroll request's arena
		enrolled, e_ok, _ := bridge_service.enroll_bridge_from_device_grant(&f.br_svc, bridge_service.Device_Enroll_Input{
			owner_user_id = SEARCH_OWNER,
			bridge_public_key = "04search",
			bridge_key_fingerprint = "aaaa bbbb cccc dddd",
			machine_hostname = "search-box",
			os_user = "tanmay",
		})
		testing.expect(t, e_ok, "bridge enrolled")
		f.bridge_id = strings.clone(enrolled.bridge.bridge_id, owned)
		f.bridge_token = strings.clone(enrolled.bridge_token, owned)
	}
	return f
}

@(private = "file")
search_fixture_close :: proc(f: ^Search_Fixture) {
	project_service.bridge_runtime_registry_destroy(&f.registry)
	delete(f.bridge_id)
	delete(f.bridge_token)
	sqlite.close(&f.conn)
	free(f)
}

@(private = "file")
search_connect :: proc(t: ^testing.T, f: ^Search_Fixture) -> int {
	_, gen, ok := project_service.bridge_runtime_registry_accept_live(&f.registry, f.bridge_id, false, "", SEARCH_OWNER)
	testing.expect(t, ok, "generation admitted")
	return gen
}

// search_beat applies a heartbeat's search members exactly as the bridge_heartbeat
// case of the reader does.
@(private = "file")
search_beat :: proc(f: ^Search_Fixture, gen: int, beat: string) {
	status := bridge_heartbeat_search_status(beat, context.temp_allocator)
	project_service.bridge_runtime_registry_set_task_chain_search_status(&f.registry, f.bridge_id, gen, status)
}

// The bridge row JSON served by GET /bridges and GET /bridges/{id}.
@(private = "file")
search_row_json :: proc(t: ^testing.T, f: ^Search_Fixture) -> string {
	context.allocator = context.temp_allocator // a request arena in production
	row, ok, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
	testing.expect(t, ok, "bridge row readable")
	defer domain.bridge_destroy(&row)
	b := strings.builder_make(context.temp_allocator)
	write_bridge_json(&b, row, &f.ag_svc)
	return strings.to_string(b)
}

// The incident: chain search not ready, recall ready. Both are stored and served
// independently, with the degradation members.
@(test)
test_bridge_row_serves_recall_ready_apart_from_chain_search :: proc(t: ^testing.T) {
	f := search_fixture_open(t)
	defer search_fixture_close(f)
	gen := search_connect(t, f)
	search_beat(f, gen, SEARCH_BEAT_NEW)

	status, found := project_service.bridge_runtime_registry_task_chain_search_status(&f.registry, f.bridge_id, context.temp_allocator)
	testing.expect(t, found, "live connection found")
	testing.expect(t, !status.ready, "chain search not ready")
	testing.expect(t, status.recall_ready_known && status.recall_ready, "recall_ready stored")
	testing.expect_value(t, status.skipped, i64(1))
	testing.expect_value(t, status.last_error, contracts.BRIDGE_SEARCH_ERROR_DECRYPT)

	body := search_row_json(t, f)
	testing.expectf(t, strings.contains(body, `"task_chain_search_ready":false`), "row: %s", body)
	testing.expectf(t, strings.contains(body, `"recall_ready":true`), "row: %s", body)
	testing.expectf(t, strings.contains(body, `"task_chain_search_skipped":1`), "row: %s", body)
	testing.expectf(t, strings.contains(body, `"task_chain_search_last_error":"decrypt"`), "row: %s", body)
	testing.expectf(t, strings.contains(body, `"public_key":"`), "the row continues after the search members: %s", body)
}

// An older Bridge sends no recall_ready: the row omits it (fallback signal), and
// skipped/last_error read as healthy. Each beat replaces the whole health, so a beat
// without the members clears what an earlier one set.
@(test)
test_bridge_row_omits_recall_ready_for_older_bridge :: proc(t: ^testing.T) {
	f := search_fixture_open(t)
	defer search_fixture_close(f)
	gen := search_connect(t, f)
	search_beat(f, gen, SEARCH_BEAT_NEW)
	search_beat(f, gen, SEARCH_BEAT_OLD)

	body := search_row_json(t, f)
	testing.expectf(t, !strings.contains(body, `"recall_ready"`), "older bridge: no recall_ready member: %s", body)
	testing.expectf(t, strings.contains(body, `"task_chain_search_ready":true,"task_chain_search_stale":true,"task_chain_search_revision":412`), "legacy tuple unchanged: %s", body)
	testing.expectf(t, strings.contains(body, `"task_chain_search_skipped":0`), "row: %s", body)
	testing.expectf(t, strings.contains(body, `"task_chain_search_last_error":""`), "row: %s", body)
}

// Without a live connection nothing is known: no recall_ready, chain search not ready.
@(test)
test_bridge_row_without_connection_has_no_search_health :: proc(t: ^testing.T) {
	f := search_fixture_open(t)
	defer search_fixture_close(f)
	body := search_row_json(t, f)
	testing.expectf(t, !strings.contains(body, `"recall_ready"`), "row: %s", body)
	testing.expectf(t, strings.contains(body, `"task_chain_search_ready":false`), "row: %s", body)
}

// A replaced generation's late beat must not overwrite the live connection's health.
@(test)
test_replaced_generation_cannot_write_search_health :: proc(t: ^testing.T) {
	f := search_fixture_open(t)
	defer search_fixture_close(f)
	old_gen := search_connect(t, f)
	new_gen := search_connect(t, f)
	testing.expect(t, new_gen != old_gen, "a new generation")
	search_beat(f, new_gen, SEARCH_BEAT_NEW)
	search_beat(f, old_gen, SEARCH_BEAT_OLD)
	status, _ := project_service.bridge_runtime_registry_task_chain_search_status(&f.registry, f.bridge_id, context.temp_allocator)
	testing.expect(t, status.recall_ready_known && status.recall_ready, "live generation's recall_ready kept")
	testing.expect_value(t, status.last_error, "decrypt")
}

// recall_ready must be a JSON boolean to count; last_error is a contract token or
// "unknown", never free text, and skipped never goes negative.
@(test)
test_heartbeat_search_members_are_validated :: proc(t: ^testing.T) {
	s := bridge_heartbeat_search_status(`{"type":"bridge_heartbeat","recall_ready":"yes","task_chain_search_skipped":-4,"task_chain_search_last_error":"fetch_status_503"}`, context.temp_allocator)
	testing.expect(t, !s.recall_ready_known, "a non-boolean recall_ready is not known")
	testing.expect_value(t, s.skipped, i64(0))
	testing.expect_value(t, project_service.bridge_search_last_error_token(s.last_error), "fetch_status_503")

	s = bridge_heartbeat_search_status(`{"type":"bridge_heartbeat","recall_ready":false}`, context.temp_allocator)
	testing.expect(t, s.recall_ready_known && !s.recall_ready, "recall_ready false is known")

	testing.expect_value(t, project_service.bridge_search_last_error_token(""), "")
	testing.expect_value(t, project_service.bridge_search_last_error_token("Decrypt failed: <script>"), project_service.BRIDGE_SEARCH_LAST_ERROR_UNKNOWN)
	testing.expect_value(t, project_service.bridge_search_last_error_token(strings.repeat("a", project_service.BRIDGE_SEARCH_LAST_ERROR_MAX + 1, context.temp_allocator)), project_service.BRIDGE_SEARCH_LAST_ERROR_UNKNOWN)
	for value in ([]string{
		contracts.BRIDGE_SEARCH_ERROR_FETCH_TRANSPORT, contracts.BRIDGE_SEARCH_ERROR_FETCH_CONFIG,
		contracts.BRIDGE_SEARCH_ERROR_PARSE, contracts.BRIDGE_SEARCH_ERROR_DECRYPT,
		contracts.BRIDGE_SEARCH_ERROR_APPLY, contracts.BRIDGE_SEARCH_ERROR_GENERATION,
	}) {
		testing.expect_value(t, project_service.bridge_search_last_error_token(value), value)
	}
}
