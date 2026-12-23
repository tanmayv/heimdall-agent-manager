package main

// C3.3 (plan docs/plans/c3-remote-bridge-runtime-increments.md §3.5, REQ-CLD-9) through
// the production routes: GET/PUT /api/v1/bridge/self/provider-credential answer only
// the owner's REMOTE bridge that the active record names, write the owner's row only,
// audit every write, and store and return ciphertext only (the shared fixture's test
// key seals the envelopes; the hub never holds it).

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
import api_http "odin_test:hub/transport/http"
import vault "odin_test:lib/vault"

PC_FIXTURE :: #load("../../tests/fixtures/provider_credential_envelope.json", string)
PC_PATH :: "/api/v1/bridge/self/provider-credential"

@(private = "file")
Pc_Case :: struct {
	kind, plaintext, nonce, token: string,
}

@(private = "file")
Pc_Fixture :: struct {
	vault_id:      string,
	epoch:         u32,
	epoch_key:     string,
	owner_user_id: string,
	cases:         []Pc_Case,
}

@(private = "file")
pc_fixture :: proc(t: ^testing.T) -> Pc_Fixture {
	f: Pc_Fixture
	err := json.unmarshal_string(PC_FIXTURE, &f, json.Specification.JSON, context.temp_allocator)
	testing.expect(t, err == nil && len(f.cases) == 2, "the fixture parses")
	return f
}

// pc_seal seals the fixture case's plaintext for owner with the fixture's TEST key and
// nonce (what the bridge or C6's browser does with the real keyring).
@(private = "file")
pc_seal :: proc(f: Pc_Fixture, c: Pc_Case, owner: string) -> string {
	key: [32]byte
	_ = vault.hex_decode_into(key[:], f.epoch_key)
	nonce: [vault.NONCE_BYTES]byte
	_ = vault.hex_decode_into(nonce[:], c.nonce)
	vid, _ := vault.vault_id_from_hex(f.vault_id)
	tok, _ := vault.provider_credential_seal_with_nonce(transmute([]byte)c.plaintext, key[:], vid, f.epoch, owner, "claude", c.kind, nonce[:], context.temp_allocator)
	return tok
}

@(private = "file")
pc_body :: proc(provider, kind, aad, envelope: string) -> string {
	data, _ := json.marshal(struct {provider, kind, aad, envelope: string}{provider, kind, aad, envelope}, allocator = context.temp_allocator)
	return string(data)
}

@(private = "file")
pc_aad :: proc(owner, kind: string, provider := "claude") -> string {
	aad, _ := vault.provider_credential_aad(owner, provider, kind, context.temp_allocator)
	return aad
}

@(private = "file")
pc_send :: proc(graph: ^app.App_Graph, method, token, id: string, body := "", if_none_match := "") -> api_http.Response {
	hdr := make([dynamic]contracts.HTTP_Header, context.temp_allocator)
	append(&hdr, contracts.HTTP_Header{name = "Authorization", value = strings.concatenate({"Bearer ", token}, context.temp_allocator)})
	if if_none_match != "" do append(&hdr, contracts.HTTP_Header{name = "If-None-Match", value = if_none_match})
	return api_http.router_dispatch(&graph.router, api_http.Request{method = method, path = PC_PATH, headers = hdr[:], body = body, request_id = id, remote_addr = "127.0.0.1"})
}

@(private = "file")
pc_header :: proc(resp: api_http.Response, name: string) -> string {
	for h in resp.headers do if strings.equal_fold(h.name, name) do return h.value
	return ""
}

// Counts rows of table whose text columns contain needle (any column, via a LIKE on
// the concatenation of every column the migration defines).
@(private = "file")
pc_rows_containing :: proc(graph: ^app.App_Graph, sql_concat, table, needle: string) -> int {
	q := fmt.ctprintf("SELECT count(*) FROM %s WHERE instr(%s, '%s') > 0;", table, sql_concat, needle)
	stmt: sqlite.sqlite3_stmt
	if sqlite.sqlite3_prepare_v2(graph.db.db, q, -1, &stmt, nil) != sqlite.SQLITE_OK do return -1
	defer sqlite.sqlite3_finalize(stmt)
	if sqlite.sqlite3_step(stmt) != sqlite.SQLITE_ROW do return -1
	return int(sqlite.sqlite3_column_int64(stmt, 0))
}

@(private = "file")
pc_stored_envelope :: proc(graph: ^app.App_Graph, owner: string) -> string {
	row, found, _ := iface.provider_credential_get(&graph.provider_credential_repo, domain.User_ID(owner), "claude")
	return strings.clone(row.envelope, context.temp_allocator) if found else ""
}

@(test)
test_provider_credential_upload_from_local_bridge_or_another_owner_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "pc-refused")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	f := pc_fixture(t)
	alice := hub_test_user_headers(&graph, "alice")
	alice_id := vt_user_id(&graph, alice[:])
	local, local_ok := attach_enroll(&graph, alice[:], "alice-laptop")
	testing.expect(t, local_ok && attach_commit(&graph, local.bridge_id), "local enrolment commits")
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits")
	bob := hub_test_user_headers(&graph, "bob")
	bob_id := vt_user_id(&graph, bob[:])
	bob_box, bob_ok := attach_enroll(&graph, bob[:], "bob-cloud", root_seed = 2, remote = true)
	testing.expect(t, bob_ok && attach_commit(&graph, bob_box.bridge_id), "bob's remote enrolment commits")
	if !local_ok || !box_ok || !bob_ok do return

	oauth := f.cases[0]
	good := pc_body("claude", oauth.kind, pc_aad(alice_id, oauth.kind), pc_seal(f, oauth, alice_id))

	// Alice's LOCAL bridge: refused, for writes and reads alike.
	testing.expect_value(t, pc_send(&graph, "PUT", local.access_token, "req_pc_local_put", good).status, 403)
	testing.expect_value(t, pc_send(&graph, "GET", local.access_token, "req_pc_local_get").status, 403)
	testing.expect_value(t, pc_stored_envelope(&graph, alice_id), "")

	// Bob's remote bridge cannot write Alice's row: the owner is its own (bob), so
	// an envelope declared for Alice fails the AAD check; nothing is stored anywhere.
	testing.expect_value(t, pc_send(&graph, "PUT", bob_box.access_token, "req_pc_bob_put", good).status, 403)
	testing.expect_value(t, pc_stored_envelope(&graph, alice_id), "")
	testing.expect_value(t, pc_stored_envelope(&graph, bob_id), "")

	// Alice's remote bridge: wrong AAD (another owner, another kind) and a provider
	// other than claude are refused.
	testing.expect_value(t, pc_send(&graph, "PUT", box.access_token, "req_pc_aad_owner",
		pc_body("claude", oauth.kind, pc_aad(bob_id, oauth.kind), pc_seal(f, oauth, bob_id))).status, 403)
	testing.expect_value(t, pc_send(&graph, "PUT", box.access_token, "req_pc_aad_kind",
		pc_body("claude", "oauth_token", pc_aad(alice_id, "api_key"), pc_seal(f, oauth, alice_id))).status, 403)
	testing.expect(t, pc_send(&graph, "PUT", box.access_token, "req_pc_codex",
		pc_body("codex", oauth.kind, pc_aad(alice_id, oauth.kind, "codex"), pc_seal(f, oauth, alice_id))).status != 200, "non-claude refused")
	testing.expect_value(t, pc_stored_envelope(&graph, alice_id), "")

	// The remote bridge the active record names: stored, owner-bound and audited.
	resp := pc_send(&graph, "PUT", box.access_token, "req_pc_ok", good)
	testing.expectf(t, resp.status == 200, "the owner's remote bridge stores: %d %s", resp.status, resp.body)
	testing.expect_value(t, pc_header(resp, "ETag"), `"1"`)
	writes, _ := iface.provider_credential_list_writes(&graph.provider_credential_repo, domain.User_ID(alice_id), 10)
	testing.expect_value(t, len(writes), 1)
	if len(writes) == 1 {
		testing.expect_value(t, writes[0].action, "stored")
		testing.expect_value(t, writes[0].actor, strings.concatenate({"bridge:", box.bridge_id}))
		testing.expect_value(t, writes[0].version, i64(1))
	}
	bob_writes, _ := iface.provider_credential_list_writes(&graph.provider_credential_repo, domain.User_ID(bob_id), 10)
	testing.expect_value(t, len(bob_writes), 0)
	// Bob's bridge reads nothing of Alice's.
	testing.expect_value(t, pc_send(&graph, "GET", bob_box.access_token, "req_pc_bob_get").status, 404)

	// Once the record no longer names it in an active state, the remote bridge is refused too.
	_, terr := rb_force_disabled(&graph, alice_id)
	testing.expect_value(t, terr.code, domain.Error_Code.None)
	testing.expect(t, pc_send(&graph, "PUT", box.access_token, "req_pc_disabled", good).status != 200, "refused once disabled")
}

@(private = "file")
rb_force_disabled :: proc(graph: ^app.App_Graph, owner: string) -> (domain.Remote_Bridge, domain.Domain_Error) {
	cur, _, _ := iface.remote_bridge_get(&graph.remote_bridge_repo, domain.User_ID(owner))
	row, _, err := iface.remote_bridge_transition(&graph.remote_bridge_repo, domain.Remote_Bridge_Change{
		owner_user_id = domain.User_ID(owner), expected_state = cur.state, expected_version = cur.state_version,
		to_state = .Disabled, reason = "test", actor_kind = .User, actor_id = owner, now = "2026-12-22T00:00:00Z",
	})
	return row, err
}

@(test)
test_provider_credential_hub_stores_and_returns_ciphertext_only :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "pc-ciphertext")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	f := pc_fixture(t)
	alice := hub_test_user_headers(&graph, "alice")
	alice_id := vt_user_id(&graph, alice[:])
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits")
	if !box_ok do return

	testing.expect_value(t, pc_send(&graph, "GET", box.access_token, "req_pc_none").status, 404)
	// A plaintext "envelope" with the right AAD is refused: ciphertext only.
	oauth, api := f.cases[0], f.cases[1]
	testing.expect(t, pc_send(&graph, "PUT", box.access_token, "req_pc_plain",
		pc_body("claude", oauth.kind, pc_aad(alice_id, oauth.kind), oauth.plaintext)).status != 200, "plaintext refused")
	testing.expect_value(t, pc_stored_envelope(&graph, alice_id), "")

	sealed := pc_seal(f, oauth, alice_id)
	put := pc_send(&graph, "PUT", box.access_token, "req_pc_put1", pc_body("claude", oauth.kind, pc_aad(alice_id, oauth.kind), sealed))
	testing.expectf(t, put.status == 200, "stored: %d %s", put.status, put.body)
	testing.expect(t, !strings.contains(put.body, sealed), "the write answer does not echo the envelope")
	// The row holds the sealed token, and no table holds the plaintext.
	testing.expect_value(t, pc_stored_envelope(&graph, alice_id), sealed)
	testing.expect_value(t, pc_rows_containing(&graph, "owner_user_id || provider || kind || envelope || updated_at || updated_by", "provider_credentials", "TEST-ONLY"), 0)
	testing.expect_value(t, pc_rows_containing(&graph, "owner_user_id || provider || action || kind || actor || at", "provider_credential_writes", "TEST-ONLY"), 0)
	testing.expect_value(t, pc_rows_containing(&graph, "owner_user_id || provider || action || kind || actor || at", "provider_credential_writes", "vault:v2:"), 0)

	// GET returns the same ciphertext with its version as the ETag; a matching
	// If-None-Match is a 304 with no body.
	got := pc_send(&graph, "GET", box.access_token, "req_pc_get1")
	testing.expect_value(t, got.status, 200)
	testing.expect_value(t, pc_header(got, "ETag"), `"1"`)
	testing.expect(t, strings.contains(got.body, sealed) && !strings.contains(got.body, oauth.plaintext), "GET returns the ciphertext only")
	testing.expect(t, strings.contains(got.body, `"kind":"oauth_token"`) && strings.contains(got.body, `"version":1`), got.body)
	nm := pc_send(&graph, "GET", box.access_token, "req_pc_get304", if_none_match = `"1"`)
	testing.expect_value(t, nm.status, 304)
	testing.expect_value(t, nm.body, "")

	// A replacement (the API key variant) bumps the version; the old ETag gets the new one.
	sealed_api := pc_seal(f, api, alice_id)
	put2 := pc_send(&graph, "PUT", box.access_token, "req_pc_put2", pc_body("claude", api.kind, pc_aad(alice_id, api.kind), sealed_api))
	testing.expect_value(t, put2.status, 200)
	got2 := pc_send(&graph, "GET", box.access_token, "req_pc_get2", if_none_match = `"1"`)
	testing.expect_value(t, got2.status, 200)
	testing.expect_value(t, pc_header(got2, "ETag"), `"2"`)
	testing.expect(t, strings.contains(got2.body, sealed_api) && strings.contains(got2.body, `"kind":"api_key"`), got2.body)
	writes, _ := iface.provider_credential_list_writes(&graph.provider_credential_repo, domain.User_ID(alice_id), 10)
	testing.expect_value(t, len(writes), 2)
	if len(writes) == 2 do testing.expect(t, writes[1].action == "replaced" && writes[1].kind == "api_key" && writes[1].version == 2, "the replacement is audited")
	// The migration itself refuses plaintext even past the service.
	_, raw_err := iface.provider_credential_put(&graph.provider_credential_repo, domain.Provider_Credential{
		owner_user_id = domain.User_ID(alice_id), provider = "claude", kind = "api_key", envelope = api.plaintext,
		updated_at = "2026-12-22T00:00:00Z", updated_by = "test",
	})
	testing.expect(t, raw_err.code != .None, "the table's CHECK refuses a non-envelope")
	testing.expect_value(t, pc_stored_envelope(&graph, alice_id), sealed_api)
}

// Review round 1: a version (the ETag) is never reused after a delete, so a bridge that
// cached version 1 of the old credential gets the new one (200), not a 304; and the
// delete is audited with the actor who deleted, not the last writer.
@(test)
test_provider_credential_version_is_never_reused_after_a_delete_and_delete_names_its_actor :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "pc-version")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	f := pc_fixture(t)
	alice := hub_test_user_headers(&graph, "alice")
	alice_id := vt_user_id(&graph, alice[:])
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits")
	if !box_ok do return
	oauth, api := f.cases[0], f.cases[1]

	// Store A (version 1); the bridge caches ETag "1".
	first := pc_send(&graph, "PUT", box.access_token, "req_pcv_a", pc_body("claude", oauth.kind, pc_aad(alice_id, oauth.kind), pc_seal(f, oauth, alice_id)))
	testing.expect_value(t, first.status, 200)
	testing.expect_value(t, pc_header(first, "ETag"), `"1"`)

	// The owner signs out (C6's DELETE route uses this repository call).
	removed, derr := iface.provider_credential_delete(&graph.provider_credential_repo, domain.User_ID(alice_id), "claude", strings.concatenate({"user:", alice_id}), "2026-12-22T01:00:00Z")
	testing.expect(t, removed && derr.code == .None, "deleted")
	testing.expect_value(t, pc_send(&graph, "GET", box.access_token, "req_pcv_gone", if_none_match = `"1"`).status, 404)

	// Signs in again with B, no launch in between: the bridge's cached "1" must not match.
	sealed_b := pc_seal(f, api, alice_id)
	second := pc_send(&graph, "PUT", box.access_token, "req_pcv_b", pc_body("claude", api.kind, pc_aad(alice_id, api.kind), sealed_b))
	testing.expect_value(t, second.status, 200)
	testing.expect(t, pc_header(second, "ETag") != `"1"`, "a new row never reuses a version")
	got := pc_send(&graph, "GET", box.access_token, "req_pcv_get", if_none_match = `"1"`)
	testing.expect_value(t, got.status, 200)
	testing.expect(t, strings.contains(got.body, sealed_b), "the old ETag gets the new envelope")

	// Audit: stored (bridge), deleted (the user who deleted), stored again (bridge).
	writes, _ := iface.provider_credential_list_writes(&graph.provider_credential_repo, domain.User_ID(alice_id), 10)
	if testing.expect_value(t, len(writes), 3) {
		testing.expect_value(t, writes[1].action, "deleted")
		testing.expect_value(t, writes[1].actor, strings.concatenate({"user:", alice_id}))
		testing.expect_value(t, writes[1].at, "2026-12-22T01:00:00Z")
		testing.expect_value(t, writes[1].version, i64(1))
		testing.expect_value(t, writes[2].action, "stored")
		testing.expect(t, writes[2].version > writes[1].version, "the new row's version is past every audited one")
	}
	// A delete with no actor is refused and changes nothing.
	_, no_actor := iface.provider_credential_delete(&graph.provider_credential_repo, domain.User_ID(alice_id), "claude", "", "2026-12-22T02:00:00Z")
	testing.expect(t, no_actor.code != .None, "a delete names its actor")
	testing.expect_value(t, pc_stored_envelope(&graph, alice_id), sealed_b)
}
