package main

// C1.3 through the production paths (device grant, enrolment commit, vault-wrap,
// the app's disable, the bridge service's refresh): the remote-bridge record and
// bridges.kind follow enrolment, disable keeps the bridges row and kills the
// credentials, re-enable and re-enrolment are attaches to the same bridge_id, and a
// revoked token family moves the bridge to needs_reenroll.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import app "odin_test:hub/app"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import bridge_service "odin_test:hub/service/bridge"
import mcp "odin_test:hub/service/mcp"
import rb "odin_test:hub/service/remote_bridge"
import api_http "odin_test:hub/transport/http"
import httpc "odin_test:lib/httpc"

@(private = "file")
kind_of :: proc(graph: ^app.App_Graph, bridge_id: string) -> string {
	q := fmt.ctprintf("SELECT kind FROM bridges WHERE bridge_id = '%s';", bridge_id)
	stmt: sqlite.sqlite3_stmt
	if sqlite.sqlite3_prepare_v2(graph.db.db, q, -1, &stmt, nil) != sqlite.SQLITE_OK do return "?"
	defer sqlite.sqlite3_finalize(stmt)
	if sqlite.sqlite3_step(stmt) != sqlite.SQLITE_ROW do return ""
	return strings.clone(sqlite.column_text(stmt, 0), context.temp_allocator)
}

@(private = "file")
record :: proc(graph: ^app.App_Graph, user_id: string) -> domain.Remote_Bridge {
	r, _, _ := iface.remote_bridge_get(&graph.remote_bridge_repo, domain.User_ID(user_id))
	return r
}

@(private = "file")
unlock_status :: proc(graph: ^app.App_Graph, token, id: string) -> int {
	hdr := [?]contracts.HTTP_Header{{name = "Authorization", value = strings.concatenate({"Bearer ", token}, context.temp_allocator)}}
	return api_http.router_dispatch(&graph.router, api_http.Request{method = "GET", path = "/api/v1/bridge/self/vault-wrap", headers = hdr[:], request_id = id, remote_addr = "127.0.0.1"}).status
}

@(private = "file")
Fake_Worker :: struct {
	paths: [dynamic]string,
}

@(private = "file")
fake_worker_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	append(&(^Fake_Worker)(ctx).paths, strings.join(req.path, "/", context.temp_allocator))
	return 200, `{"state":"stopped"}`, true, .None
}

@(test)
test_remote_bridge_lifecycle_enrol_disable_reenable_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rb-lifecycle")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	alice := hub_test_user_headers(&graph, "alice")
	user_id := vt_user_id(&graph, alice[:])

	// A local bridge: kind local, no record change.
	local, local_ok := attach_enroll(&graph, alice[:], "alice-laptop")
	testing.expect(t, local_ok && attach_commit(&graph, local.bridge_id), "local enrolment commits")
	testing.expect_value(t, kind_of(&graph, local.bridge_id), "local")
	testing.expect(t, record(&graph, user_id).bridge_id == "", "a local enrolment leaves the record alone")

	// HTTP enrolment of a remote bridge: kind remote, record sleeping naming it.
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	testing.expect(t, box_ok && box.approve_status == 200, box.approve_body)
	if !box_ok do return
	testing.expect(t, attach_commit(&graph, box.bridge_id), "remote enrolment commits")
	testing.expect_value(t, kind_of(&graph, box.bridge_id), "remote")
	r := record(&graph, user_id)
	testing.expect(t, r.state == .Sleeping && r.bridge_id == box.bridge_id, "sleeping naming the bridge")
	testing.expectf(t, unlock_status(&graph, box.access_token, "req_rb_unlock_1") == 200, "vault-wrap while sleeping")

	// Disable with a fake Worker.
	fw: Fake_Worker
	graph.remote_worker = rb.new_worker_client("https://rb.example.test", "hubkey-0123456789abcdef0123456789abcdef")
	graph.remote_worker.send, graph.remote_worker.send_ctx = fake_worker_send, &fw
	testing.expect_value(t, app.remote_bridge_disable(&graph, domain.User_ID(user_id), user_id).code, domain.Error_Code.None)
	testing.expect(t, len(fw.paths) == 1 && fw.paths[0] == fmt.tprintf("v1/u/%s/destroy", user_id), "the Worker destroy was called")
	r = record(&graph, user_id)
	testing.expect(t, r.state == .Disabled && r.bridge_id == box.bridge_id, "disabled, bridge id kept")
	testing.expect(t, !attach_token_works(&graph, box.access_token), "the token is dead")
	_, half_found, _ := iface.vault_get_remote_half(&graph.vault_directory_repo, user_id, box.identity_id)
	testing.expect(t, !half_found, "the hub half is deleted")
	testing.expect(t, unlock_status(&graph, box.access_token, "req_rb_unlock_2") != 200, "vault-wrap refused")
	row, row_found, _ := iface.bridge_get_bridge(graph.bridges.repo, box.bridge_id)
	testing.expect(t, row_found && row.revoked_at == "", "the bridges row is kept and not revoked")
	if row_found do domain.bridge_destroy(&row)
	testing.expect_value(t, kind_of(&graph, local.bridge_id), "local")
	testing.expect(t, attach_token_works(&graph, local.access_token), "the local bridge is untouched")

	// Re-enable: an attach to the same bridge id -> sleeping; the new token unlocks.
	again, again_ok := attach_enroll(&graph, alice[:], "cloud-box", target_bridge_id = box.bridge_id, previous_bridge_id = box.bridge_id, remote = true)
	testing.expect(t, again_ok && again.approve_status == 200, again.approve_body)
	if !again_ok do return
	testing.expect_value(t, again.bridge_id, box.bridge_id)
	testing.expect(t, attach_commit(&graph, again.bridge_id), "the re-enable attach commits")
	r = record(&graph, user_id)
	testing.expect(t, r.state == .Sleeping && r.bridge_id == box.bridge_id, "sleeping again, same bridge id")
	testing.expectf(t, unlock_status(&graph, again.access_token, "req_rb_unlock_3") == 200, "vault-wrap after re-enable")
}

@(test)
test_remote_bridge_lifecycle_needs_reenroll_and_revoked_family_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rb-reenroll")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	alice := hub_test_user_headers(&graph, "alice")
	user_id := vt_user_id(&graph, alice[:])
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits")
	if !box_ok do return

	// A refresh presenting a token of a revoked family -> needs_reenroll.
	testing.expect(t, box.refresh_token != "", "a refresh token was issued")
	live, _ := iface.bridge_list_live_tokens_by_scope(graph.bridges.repo, bridge_service.BRIDGE_TOKEN_SCOPE)
	family := ""
	for tok in live do if tok.bridge_id == box.bridge_id do family = strings.clone(tok.family_id, context.temp_allocator)
	testing.expect(t, family != "", "the bridge has a live family")
	_, _, _ = bridge_service.revoke_token_family(&graph.bridges, family, "")
	_, refreshed, _ := bridge_service.refresh_bridge_token(&graph.bridges, box.refresh_token)
	testing.expect(t, !refreshed, "the revoked family does not refresh")
	r := record(&graph, user_id)
	testing.expect_value(t, r.state, domain.Remote_Bridge_State.Needs_Reenroll)
	testing.expect(t, unlock_status(&graph, box.access_token, "req_rb_reenroll_1") != 200, "no vault-wrap in needs_reenroll")

	// Re-enrolment: an attach to the same bridge id -> sleeping, the old token dead,
	// and a late refresh from the old container does not undo it.
	again, again_ok := attach_enroll(&graph, alice[:], "cloud-box", target_bridge_id = box.bridge_id, previous_bridge_id = box.bridge_id, remote = true)
	testing.expect(t, again_ok && again.approve_status == 200, again.approve_body)
	if !again_ok do return
	testing.expect(t, attach_commit(&graph, again.bridge_id), "the re-enrolment attach commits")
	r = record(&graph, user_id)
	testing.expect(t, r.state == .Sleeping && r.bridge_id == box.bridge_id, "sleeping, same bridge id")
	testing.expect(t, !attach_token_works(&graph, box.access_token), "the old token is dead")
	_, _, _ = bridge_service.refresh_bridge_token(&graph.bridges, box.refresh_token)
	testing.expect_value(t, record(&graph, user_id).state, domain.Remote_Bridge_State.Sleeping)
	testing.expectf(t, unlock_status(&graph, again.access_token, "req_rb_reenroll_2") == 200, "vault-wrap after re-enrolment")
	// The undecryptable-state service transition (its endpoint is C3).
	testing.expect_value(t, rb.on_state_undecryptable(&graph.remote_bridges, box.bridge_id).code, domain.Error_Code.None)
	testing.expect_value(t, record(&graph, user_id).state, domain.Remote_Bridge_State.Needs_Reenroll)
}

// A second remote bridge while one is active: the lifecycle refuses to name it, so it
// must get no wrap (the gate decides "remote" from the bridge, not the record).
@(test)
test_remote_bridge_unnamed_remote_bridge_gets_no_wrap_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rb-unnamed")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	alice := hub_test_user_headers(&graph, "alice")
	user_id := vt_user_id(&graph, alice[:])
	first, first_ok := attach_enroll(&graph, alice[:], "cloud-one", remote = true)
	testing.expect(t, first_ok && attach_commit(&graph, first.bridge_id), "first remote enrolment commits")
	second, second_ok := attach_enroll(&graph, alice[:], "cloud-two", remote = true)
	testing.expect(t, second_ok && second.approve_status == 200, second.approve_body)
	if !first_ok || !second_ok do return
	// C6.1: a remote approval for a bridge other than the record's is refused at the
	// commit (before C6.1 it committed and only the lifecycle update failed after it).
	testing.expect(t, !attach_commit(&graph, second.bridge_id), "the second enrolment's commit is refused")
	r := record(&graph, user_id)
	testing.expect(t, r.bridge_id == first.bridge_id, "the record still names the first bridge")
	testing.expect_value(t, kind_of(&graph, second.bridge_id), "local") // kind not set for the refused one
	testing.expectf(t, unlock_status(&graph, second.access_token, "req_rb_unnamed") != 200, "an unnamed (uncommitted) remote bridge gets no wrap")
	testing.expectf(t, unlock_status(&graph, first.access_token, "req_rb_named") == 200, "the named one still does")
}

// The reaper pass converges a record with liveness (at startup and on every sweep).
@(test)
test_remote_bridge_reaper_reconcile_moves_connected_without_connection :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rb-reaper")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	alice := hub_test_user_headers(&graph, "alice")
	user_id := vt_user_id(&graph, alice[:])
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits")
	if !box_ok do return
	// Force 'connected' with no live connection (as a crash between commit and hook would leave it).
	cur := record(&graph, user_id)
	_, terr := rb.transition(&graph.remote_bridges, rb.Transition_Request{owner = domain.User_ID(user_id), to = .Connected, reason = "test", actor_kind = .System, expected_version = cur.state_version})
	testing.expect_value(t, terr.code, domain.Error_Code.None)
	app.reaper_reconcile_remote_bridges(&graph)
	testing.expect_value(t, record(&graph, user_id).state, domain.Remote_Bridge_State.Sleeping)
}

// C1.4: a remote enrolment seeds the image-pinned catalogue (Claude present) so the
// sleeping bridge is placeable before its first discovery; a local one gets nothing.
@(test)
test_remote_bridge_enrolment_seeds_image_catalogue_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rb-seed")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	alice := hub_test_user_headers(&graph, "alice")
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits")
	local, local_ok := attach_enroll(&graph, alice[:], "alice-laptop")
	testing.expect(t, local_ok && attach_commit(&graph, local.bridge_id), "local enrolment commits")
	if !box_ok || !local_ok do return
	statuses, err := iface.bridge_provider_status_list(&graph.provider_repo, box.bridge_id)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect(t, len(statuses) == 1 && statuses[0].provider == "claude" && statuses[0].state == "present", "claude seeded as present")
	none, _ := iface.bridge_provider_status_list(&graph.provider_repo, local.bridge_id)
	testing.expect_value(t, len(none), 0)
	// The app wires lifecycle transitions to re-run placement (C1.4).
	testing.expect(t, graph.remote_bridges.on_changed != nil && graph.remote_bridges.on_changed_ctx == rawptr(&graph), "on_changed wired")
	testing.expect(t, graph.task_engine.remote_bridges == &graph.remote_bridge_repo, "placement reads the lifecycle records")
}

// C3.2 (plan row 3.2, review round 1): after the remote bridge's enrolment commit and
// its hello, the hub lists it as MCP-eligible (catalog bridges.list); still pending,
// it is not. Production paths: device grant, enrolment commit, admitted hello.
@(private = "file")
catalog_bridge_eligible_of :: proc(t: ^testing.T, graph: ^app.App_Graph, user_id, bridge_id: string) -> (eligible, listed: bool) {
	control := mcp.Control_Service{agents = &graph.agents, bridges = &graph.repos.bridges}
	data, code := mcp.control_read_catalog(&control, user_id, "bridges.list", {})
	if !testing.expectf(t, code == "", "bridges.list: %s", code) do return
	for row in data.records {
		id, _ := row["bridge_id"].(json.String)
		if string(id) != bridge_id do continue
		e, _ := row["eligible"].(json.Boolean)
		return bool(e), true
	}
	return false, false
}

@(test)
test_remote_bridge_after_enrolment_commit_and_hello_is_mcp_eligible_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rb-mcp-eligible")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	alice := hub_test_user_headers(&graph, "alice")
	user_id := vt_user_id(&graph, alice[:])
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	testing.expect(t, box_ok && box.approve_status == 200, box.approve_body)
	if !box_ok do return

	// Approved but still pending (no commit yet): not eligible (the catalogue may not
	// list it at all).
	eligible, listed := catalog_bridge_eligible_of(t, &graph, user_id, box.bridge_id)
	testing.expect(t, !(listed && eligible), "a pending enrolment is not MCP-eligible")

	// The enrolment commit (the unseal relay's ok:true) and the bridge's admitted hello.
	if !testing.expect(t, attach_commit(&graph, box.bridge_id), "remote enrolment commits") do return
	testing.expect_value(t, kind_of(&graph, box.bridge_id), "remote")
	eligible, _ = catalog_bridge_eligible_of(t, &graph, user_id, box.bridge_id)
	testing.expect(t, !eligible, "committed but never connected: not eligible yet")
	row, found, _ := iface.bridge_get_bridge(graph.bridges.repo, box.bridge_id)
	if !testing.expect(t, found, "bridge row") do return
	defer domain.bridge_destroy(&row)
	_, _, admitted, herr := api_http.bridge_admit_hello(&graph.bridge_handlers, row, box.access_token, "cloud-box", "linux", "amd64", `{"protocol_version":2,"capabilities":[]}`, "", "", "", "")
	if !testing.expectf(t, admitted, "the hello is admitted: %s", herr.message) do return
	testing.expect_value(t, record(&graph, user_id).state, domain.Remote_Bridge_State.Connected)
	eligible, listed = catalog_bridge_eligible_of(t, &graph, user_id, box.bridge_id)
	testing.expect(t, listed && eligible, "after the commit and the hello the remote bridge is MCP-eligible")
}
