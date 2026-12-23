package main

// C6.1 (plan docs/plans/c6-settings-onboarding-increments.md §3.1, §4 row 6.1) through
// the production routes: /api/v1/remote-bridge (status, enable, start, disable,
// provider-credential), the remote approval commit's REQ-CLD-13 and bridge_id binding,
// and Claude-only in the provider-profile relay. A fake Worker through the C1.2 send
// seam; the ticket format itself is tested against the Worker's fixture in
// service/remote_bridge/enable_test.odin.

import "core:crypto/ecdsa"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import app "odin_test:hub/app"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import rb "odin_test:hub/service/remote_bridge"
import billing_service "odin_test:hub/service/billing"
import api_http "odin_test:hub/transport/http"
import httpc "odin_test:lib/httpc"
import natstest "odin_test:lib/natstest"
import vault "odin_test:lib/vault"

@(private = "file")
RBS_FIXTURE :: #load("../../tests/fixtures/provider_credential_envelope.json", string)

@(private = "file")
Rbs_Worker :: struct {
	mu:     sync.Mutex,
	status: int,
	paths:  [dynamic]string,
	kicks:  int,
}

@(private = "file")
rbs_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	w := (^Rbs_Worker)(ctx)
	sync.mutex_lock(&w.mu)
	defer sync.mutex_unlock(&w.mu)
	append(&w.paths, strings.join(req.path, "/", context.temp_allocator))
	return w.status, `{"state":"stopped"}`, true, .None
}

@(private = "file")
rbs_no_sleep :: proc(ctx: rawptr, ms: int) {}

// rbs_configure gives the graph a fake Worker and a ticket signer (a fresh key; the
// signer's format is tested against the Worker's fixture elsewhere), and captures
// start kicks instead of running them.
@(private = "file")
rbs_configure :: proc(graph: ^app.App_Graph, w: ^Rbs_Worker) {
	w.status = 200
	graph.remote_worker = rb.new_worker_client("https://rb.example.test", "hubkey-0123456789abcdef0123456789abcdef")
	graph.remote_worker.send, graph.remote_worker.send_ctx, graph.remote_worker.sleep = rbs_send, w, rbs_no_sleep
	s := &graph.remote_ticket_signer
	_ = ecdsa.private_key_generate(&s.priv, .SECP256R1)
	s.audience = strings.clone("https://rb.example.test")
	s.configured = true
	rb.with_start_spawn(&graph.remote_bridges, proc(ctx: rawptr, job: ^rb.Start_Job) {(^Rbs_Worker)(ctx).kicks += 1}, w)
}

@(private = "file")
rbs_call :: proc(graph: ^app.App_Graph, method, path: string, headers: []contracts.HTTP_Header, id: string, body := "") -> api_http.Response {
	return api_http.router_dispatch(&graph.router, api_http.Request{method = method, path = path, headers = headers, body = body, request_id = id, remote_addr = "127.0.0.1"})
}

@(private = "file")
rbs_record :: proc(graph: ^app.App_Graph, user_id: string) -> domain.Remote_Bridge {
	r, _, _ := iface.remote_bridge_get(&graph.remote_bridge_repo, domain.User_ID(user_id))
	return r
}

@(private = "file")
rbs_age_recovery :: proc(t: ^testing.T, graph: ^app.App_Graph, root_seed: u16, delta: int) {
	rk := vt_recovery_dev(root_seed)
	q := fmt.tprintf("UPDATE vault_wrapped_keyrings SET current_epoch = current_epoch + (%d) WHERE device_id = '%s';", delta, rk.id)
	testing.expect(t, sqlite.exec(&graph.db, q), q)
}

@(private = "file")
rbs_status :: proc(t: ^testing.T, graph: ^app.App_Graph, headers: []contracts.HTTP_Header) -> (out: struct {
		state, bridge_id, failure_kind: string,
		worker_configured, recovery_ok, destroy_pending, plan_allowed: bool,
		credential: Maybe(struct {kind, updated_at: string}),
		enrolment: Maybe(struct {pending: bool, expires_at: string}),
	}) {
	resp := rbs_call(graph, "GET", "/api/v1/remote-bridge", headers, "req_rbs_status")
	testing.expectf(t, resp.status == 200, "status: %d %s", resp.status, resp.body)
	env: struct {data: type_of(out)}
	uerr := json.unmarshal_string(resp.body, &env, allocator = context.temp_allocator)
	testing.expectf(t, uerr == nil, "status decodes: %v", uerr)
	return env.data
}

@(private = "file")
rbs_cause :: proc(resp: api_http.Response) -> string {
	env: struct {error: struct {cause: string}}
	_ = json.unmarshal_string(resp.body, &env, allocator = context.temp_allocator)
	return env.error.cause
}

// ── Sealing with the C3.3 fixture's TEST key (what the browser does) ──────────

@(private = "file")
Rbs_Fixture :: struct {
	vault_id:  string,
	epoch:     u32,
	epoch_key: string,
	cases:     []struct {kind, plaintext, nonce, token: string},
}

@(private = "file")
rbs_seal :: proc(t: ^testing.T, owner: string, case_index := 0) -> (envelope, plaintext, kind: string) {
	f: Rbs_Fixture
	err := json.unmarshal_string(RBS_FIXTURE, &f, json.Specification.JSON, context.temp_allocator)
	testing.expect(t, err == nil && len(f.cases) == 2, "the envelope fixture parses")
	c := f.cases[case_index]
	key: [32]byte
	_ = vault.hex_decode_into(key[:], f.epoch_key)
	nonce: [vault.NONCE_BYTES]byte
	_ = vault.hex_decode_into(nonce[:], c.nonce)
	vid, _ := vault.vault_id_from_hex(f.vault_id)
	tok, _ := vault.provider_credential_seal_with_nonce(transmute([]byte)c.plaintext, key[:], vid, f.epoch, owner, "claude", c.kind, nonce[:], context.temp_allocator)
	return tok, c.plaintext, c.kind
}

@(private = "file")
rbs_credential_body :: proc(provider, kind, aad_owner, envelope: string, aad_provider := "claude") -> string {
	aad, _ := vault.provider_credential_aad(aad_owner, aad_provider, kind, context.temp_allocator)
	data, _ := json.marshal(struct {provider, kind, aad, envelope: string}{provider, kind, aad, envelope}, allocator = context.temp_allocator)
	return string(data)
}

@(private = "file")
rbs_stored :: proc(graph: ^app.App_Graph, owner: string) -> string {
	row, found, _ := iface.provider_credential_get(&graph.provider_credential_repo, domain.User_ID(owner), "claude")
	return strings.clone(row.envelope, context.temp_allocator) if found else ""
}

// ── Tests ─────────────────────────────────────────────────────────────────────

// enable refused without an approved recovery device at the current epoch; a recovery
// device wrapped at an older epoch does not count; refusals destroy nothing; the first
// enable for an owner with no record creates it, destroys first and mints.
@(test)
test_remote_bridge_enable_needs_a_current_recovery_device_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rbs-recovery")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	w: Rbs_Worker
	rbs_configure(&graph, &w)
	alice := hub_test_user_headers(&graph, "alice")
	user_id, _, vault_ok := vt_ensure_vault(&graph, alice[:])
	if !testing.expect(t, vault_ok, "vault") do return

	_, found, _ := iface.remote_bridge_get(&graph.remote_bridge_repo, domain.User_ID(user_id))
	testing.expect(t, !found, "no record before the first call")
	st := rbs_status(t, &graph, alice[:])
	testing.expect(t, st.state == "disabled" && !st.recovery_ok && st.worker_configured && st.credential == nil && st.enrolment == nil, "disabled, no recovery key, configured")

	refused := rbs_call(&graph, "POST", "/api/v1/remote-bridge/enable", alice[:], "req_rbs_en1")
	testing.expect_value(t, refused.status, 409)
	testing.expect_value(t, rbs_cause(refused), "recovery_required")
	testing.expect_value(t, len(w.paths), 0)

	_, rec_ok := vt_ensure_recovery(&graph, user_id)
	testing.expect(t, rec_ok, "recovery key added")
	testing.expect(t, rbs_status(t, &graph, alice[:]).recovery_ok, "recovery_ok once a current recovery key exists")
	// a recovery device wrapped at an older epoch does not count
	rbs_age_recovery(t, &graph, VT_ROOT_SEED, -1)
	stale := rbs_call(&graph, "POST", "/api/v1/remote-bridge/enable", alice[:], "req_rbs_en2")
	testing.expect_value(t, rbs_cause(stale), "recovery_required")
	testing.expect(t, !rbs_status(t, &graph, alice[:]).recovery_ok, "a stale recovery wrap is not recovery_ok")
	testing.expect_value(t, len(w.paths), 0)
	rbs_age_recovery(t, &graph, VT_ROOT_SEED, 1)

	ok := rbs_call(&graph, "POST", "/api/v1/remote-bridge/enable", alice[:], "req_rbs_en3")
	testing.expectf(t, ok.status == 200, "enable: %d %s", ok.status, ok.body)
	testing.expect(t, len(w.paths) == 1 && w.paths[0] == fmt.tprintf("v1/u/%s/destroy", user_id), "the Worker destroy ran first")
	ticket := device_test_json_string(ok.body, "ticket")
	nonce := device_test_json_string(ok.body, "nonce")
	testing.expect(t, strings.count(ticket, ".") == 1 && len(nonce) == 32, "a ticket and its nonce")
	testing.expect(t, strings.contains(ok.body, `"bridge_slot":"default"`) && strings.contains(ok.body, `"attach_bridge_id":""`), ok.body)
	r := rbs_record(&graph, user_id)
	testing.expect(t, r.state == .Disabled && r.enrol_nonce == nonce && r.enrol_expires_at != "", "the record was created and holds the marker")
	st = rbs_status(t, &graph, alice[:])
	en, has_en := st.enrolment.?
	testing.expect(t, has_en && en.pending && en.expires_at == r.enrol_expires_at, "GET shows the pending enrolment")
	testing.expect(t, !strings.contains(rbs_call(&graph, "GET", "/api/v1/remote-bridge", alice[:], "req_rbs_st").body, ticket), "GET never shows the ticket")
}

// enable on an active bridge is refused and destroys nothing; enable is refused while
// admission says paused or limit_reached (fake hook) and destroys nothing.
@(test)
test_remote_bridge_enable_refused_when_active_or_not_admitted_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rbs-refusals")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	w: Rbs_Worker
	rbs_configure(&graph, &w)
	alice := hub_test_user_headers(&graph, "alice")
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	if !testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits") do return
	active := rbs_call(&graph, "POST", "/api/v1/remote-bridge/enable", alice[:], "req_rbs_active")
	testing.expect_value(t, rbs_cause(active), "already_enabled")

	bob := hub_test_user_headers(&graph, "bob")
	bob_id, _, _ := vt_ensure_vault(&graph, bob[:], 2)
	_, _ = vt_ensure_recovery(&graph, bob_id, 2)
	reason := ""
	rb.with_admission_check(&graph.remote_bridges, proc(ctx: rawptr, owner: domain.User_ID) -> rb.Admission {
		r := (^string)(ctx)^
		return {ok = r == "", reason = r}
	}, &reason)
	for r in ([]string{"paused", "limit_reached"}) {
		reason = r
		resp := rbs_call(&graph, "POST", "/api/v1/remote-bridge/enable", bob[:], "req_rbs_adm")
		testing.expect_value(t, resp.status, 409)
		testing.expect_value(t, rbs_cause(resp), r)
	}
	testing.expect_value(t, len(w.paths), 0)
	reason = ""
	testing.expect_value(t, rbs_call(&graph, "POST", "/api/v1/remote-bridge/enable", bob[:], "req_rbs_adm_ok").status, 200)
	testing.expect_value(t, len(w.paths), 1)
	rb.with_admission_check(&graph.remote_bridges, nil, nil)
}

// A remote approval for a bridge other than the record's is refused (the record names
// one); an attach to the record's bridge commits; the approval is refused when the
// recovery device stopped being current after the ticket was minted.
@(test)
test_remote_bridge_remote_approval_bound_to_the_record_and_recovery_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rbs-binding")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	w: Rbs_Worker
	rbs_configure(&graph, &w)
	alice := hub_test_user_headers(&graph, "alice")
	user_id := vt_user_id(&graph, alice[:])

	// No recovery key: the remote approval does not commit (a local one still does).
	none, none_ok := attach_enroll(&graph, alice[:], "cloud-norec", remote = true, recovery = false)
	testing.expect(t, none_ok && none.approve_status == 200, none.approve_body)
	testing.expect(t, !attach_commit(&graph, none.bridge_id), "a remote approval without a current recovery key is refused")
	testing.expect_value(t, rbs_record(&graph, user_id).bridge_id, "")
	local, local_ok := attach_enroll(&graph, alice[:], "alice-laptop")
	testing.expect(t, local_ok && attach_commit(&graph, local.bridge_id), "a local enrolment is unchanged")

	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	if !testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits") do return
	testing.expect_value(t, rbs_call(&graph, "POST", "/api/v1/remote-bridge/disable", alice[:], "req_rbs_dis").status, 200)
	testing.expect(t, rbs_record(&graph, user_id).state == .Disabled, "disabled")

	// A new remote bridge (not an attach to the record's): refused at the commit.
	other, other_ok := attach_enroll(&graph, alice[:], "cloud-other", remote = true)
	testing.expect(t, other_ok && other.approve_status == 200, other.approve_body)
	testing.expect(t, other.bridge_id != box.bridge_id && !attach_commit(&graph, other.bridge_id), "a remote approval for a bridge other than the record's is refused")
	r := rbs_record(&graph, user_id)
	testing.expect(t, r.state == .Disabled && r.bridge_id == box.bridge_id, "the record still names its bridge, disabled")
	testing.expect_value(t, kind_of_bridge(&graph, other.bridge_id), "local")

	// Re-enable: the attach to the record's bridge, minted while the recovery key was
	// current; the key stops being current before the approval commits: refused.
	again, again_ok := attach_enroll(&graph, alice[:], "cloud-box", target_bridge_id = box.bridge_id, previous_bridge_id = box.bridge_id, remote = true)
	testing.expect(t, again_ok && again.approve_status == 200, again.approve_body)
	rbs_age_recovery(t, &graph, VT_ROOT_SEED, -1)
	testing.expect(t, !attach_commit(&graph, again.bridge_id), "remote approval refused when the recovery device stopped being current after the ticket was minted")
	testing.expect_value(t, rbs_record(&graph, user_id).state, domain.Remote_Bridge_State.Disabled)
	rbs_age_recovery(t, &graph, VT_ROOT_SEED, 1)
	testing.expect(t, attach_commit(&graph, again.bridge_id), "the attach to the record's bridge commits")
	r = rbs_record(&graph, user_id)
	testing.expect(t, r.state == .Sleeping && r.bridge_id == box.bridge_id, "sleeping, same bridge id")
}

@(private = "file")
kind_of_bridge :: proc(graph: ^app.App_Graph, bridge_id: string) -> string {
	k, _, _ := iface.remote_bridge_bridge_kind(&graph.remote_bridge_repo, bridge_id)
	return k
}

// disable destroys, revokes, retires and deletes the credential; a failed destroy shows
// destroy_pending.
@(test)
test_remote_bridge_disable_route_deletes_the_credential_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rbs-disable")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	w: Rbs_Worker
	rbs_configure(&graph, &w)
	alice := hub_test_user_headers(&graph, "alice")
	user_id := vt_user_id(&graph, alice[:])
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	if !testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits") do return
	env, _, kind := rbs_seal(t, user_id)
	put := rbs_call(&graph, "PUT", "/api/v1/remote-bridge/provider-credential", alice[:], "req_rbs_put", rbs_credential_body("claude", kind, user_id, env))
	testing.expectf(t, put.status == 200, "credential stored: %d %s", put.status, put.body)
	st := rbs_status(t, &graph, alice[:])
	cr, has_cr := st.credential.?
	testing.expect(t, st.state == "sleeping" && st.bridge_id == box.bridge_id && has_cr && cr.kind == kind && cr.updated_at != "", "status shows the bridge and the credential kind")

	dis := rbs_call(&graph, "POST", "/api/v1/remote-bridge/disable", alice[:], "req_rbs_disable")
	testing.expectf(t, dis.status == 200, "disable: %d %s", dis.status, dis.body)
	testing.expect(t, len(w.paths) == 1 && w.paths[0] == fmt.tprintf("v1/u/%s/destroy", user_id), "destroyed")
	r := rbs_record(&graph, user_id)
	testing.expect(t, r.state == .Disabled && r.bridge_id == box.bridge_id, "disabled, bridge id kept")
	testing.expect(t, !attach_token_works(&graph, box.access_token), "tokens revoked")
	_, half, _ := iface.vault_get_remote_half(&graph.vault_directory_repo, user_id, box.identity_id)
	testing.expect(t, !half, "identity retired: the hub half is deleted")
	testing.expect_value(t, rbs_stored(&graph, user_id), "")
	writes, _ := iface.provider_credential_list_writes(&graph.provider_credential_repo, domain.User_ID(user_id), 10)
	testing.expect(t, len(writes) == 2 && writes[1].action == "deleted" && writes[1].actor == strings.concatenate({"user:", user_id}), "the delete is audited with the owner")
	testing.expect(t, strings.contains(dis.body, `"state":"disabled"`) && strings.contains(dis.body, `"credential":null`) && strings.contains(dis.body, `"destroy_pending":false`), dis.body)

	// A failed destroy shows destroy_pending.
	bob := hub_test_user_headers(&graph, "bob")
	bob_id := vt_user_id(&graph, bob[:])
	bob_box, bob_ok := attach_enroll(&graph, bob[:], "bob-cloud", root_seed = 2, remote = true)
	if !testing.expect(t, bob_ok && attach_commit(&graph, bob_box.bridge_id), "bob's remote enrolment commits") do return
	w.status = 503
	failed := rbs_call(&graph, "POST", "/api/v1/remote-bridge/disable", bob[:], "req_rbs_disable_503")
	testing.expect_value(t, failed.status, 200)
	testing.expect_value(t, rbs_record(&graph, bob_id).state, domain.Remote_Bridge_State.Disabled)
	testing.expect(t, rbs_status(t, &graph, bob[:]).destroy_pending, "a failed destroy shows destroy_pending")
	testing.expect(t, !rbs_status(t, &graph, alice[:]).destroy_pending, "alice's destroy succeeded")
}

// start runs ensure_started(.Now): it kicks even within a failed start's backoff, and an
// admission refusal is passed through.
@(test)
test_remote_bridge_start_runs_ensure_started_now_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rbs-start")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	w: Rbs_Worker
	rbs_configure(&graph, &w)
	defer rb.start_state_destroy(&graph.remote_bridges)
	alice := hub_test_user_headers(&graph, "alice")
	user_id := vt_user_id(&graph, alice[:])
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	if !testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits") do return
	// A start failed just now: the default retry would wait out the backoff.
	q := fmt.tprintf("UPDATE remote_bridges SET last_error = 'unavailable', updated_at = strftime('%%Y-%%m-%%dT%%H:%%M:%%SZ', 'now') WHERE owner_user_id = '%s';", user_id)
	testing.expect(t, sqlite.exec(&graph.db, q), q)
	preview, _ := rb.start_preview(&graph.remote_bridges, domain.User_ID(user_id), &graph.remote_worker)
	testing.expect_value(t, preview.kind, rb.Start_Status_Kind.Start_Failed)
	testing.expect_value(t, rbs_status(t, &graph, alice[:]).failure_kind, "unavailable")

	reason := "paused"
	rb.with_admission_check(&graph.remote_bridges, proc(ctx: rawptr, owner: domain.User_ID) -> rb.Admission {
		r := (^string)(ctx)^
		return {ok = r == "", reason = r}
	}, &reason)
	refused := rbs_call(&graph, "POST", "/api/v1/remote-bridge/start", alice[:], "req_rbs_start_paused")
	testing.expect_value(t, refused.status, 409)
	testing.expect_value(t, rbs_cause(refused), "paused")
	testing.expect_value(t, w.kicks, 0)
	reason = ""

	started := rbs_call(&graph, "POST", "/api/v1/remote-bridge/start", alice[:], "req_rbs_start")
	testing.expectf(t, started.status == 200 && strings.contains(started.body, `"status":"starting"`), "start: %d %s", started.status, started.body)
	testing.expect_value(t, rbs_record(&graph, user_id).state, domain.Remote_Bridge_State.Starting)
	testing.expect_value(t, w.kicks, 1)
	rb.with_admission_check(&graph.remote_bridges, nil, nil)

	bob := hub_test_user_headers(&graph, "bob")
	off := rbs_call(&graph, "POST", "/api/v1/remote-bridge/start", bob[:], "req_rbs_start_bob")
	testing.expect(t, off.status == 200 && strings.contains(off.body, `"status":"off"`), off.body)
	testing.expect_value(t, w.kicks, 1)
}

// wake (P-cloud4 RC3) runs ensure_started(.After_Backoff): it does NOT kick inside a
// failed start's backoff, a hold (admission refusal) is a 409 with its cause and is not
// cleared, and a sleeping record with no recent failure is started once.
@(test)
test_remote_bridge_wake_uses_after_backoff_and_never_clears_a_hold_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rbs-wake")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	w: Rbs_Worker
	rbs_configure(&graph, &w)
	defer rb.start_state_destroy(&graph.remote_bridges)
	alice := hub_test_user_headers(&graph, "alice")
	user_id := vt_user_id(&graph, alice[:])
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	if !testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits") do return
	// A start failed just now: wake waits out the backoff (start would not).
	q := fmt.tprintf("UPDATE remote_bridges SET last_error = 'unavailable', updated_at = strftime('%%Y-%%m-%%dT%%H:%%M:%%SZ', 'now') WHERE owner_user_id = '%s';", user_id)
	testing.expect(t, sqlite.exec(&graph.db, q), q)
	backoff := rbs_call(&graph, "POST", "/api/v1/remote-bridge/wake", alice[:], "req_rbs_wake_backoff")
	testing.expectf(t, backoff.status == 200 && strings.contains(backoff.body, `"status":"start_failed"`), "backoff: %d %s", backoff.status, backoff.body)
	testing.expect_value(t, w.kicks, 0)
	clear_q := fmt.tprintf("UPDATE remote_bridges SET last_error = '' WHERE owner_user_id = '%s';", user_id)
	testing.expect(t, sqlite.exec(&graph.db, clear_q), clear_q)

	// A user_stop hold: 409 with the cause, nothing started, the record untouched.
	reason := "user_stop"
	rb.with_admission_check(&graph.remote_bridges, proc(ctx: rawptr, owner: domain.User_ID) -> rb.Admission {
		r := (^string)(ctx)^
		return {ok = r == "", reason = r}
	}, &reason)
	held := rbs_call(&graph, "POST", "/api/v1/remote-bridge/wake", alice[:], "req_rbs_wake_held")
	testing.expect_value(t, held.status, 409)
	testing.expect_value(t, rbs_cause(held), "user_stop")
	testing.expect_value(t, w.kicks, 0)
	testing.expect_value(t, rbs_record(&graph, user_id).state, domain.Remote_Bridge_State.Sleeping)
	reason = ""
	rb.with_admission_check(&graph.remote_bridges, nil, nil)

	woken := rbs_call(&graph, "POST", "/api/v1/remote-bridge/wake", alice[:], "req_rbs_wake")
	testing.expectf(t, woken.status == 200 && strings.contains(woken.body, `"status":"starting"`), "wake: %d %s", woken.status, woken.body)
	testing.expect_value(t, w.kicks, 1)
	// Type-ahead asking again while it starts: no second kick.
	again := rbs_call(&graph, "POST", "/api/v1/remote-bridge/wake", alice[:], "req_rbs_wake_again")
	testing.expect(t, again.status == 200 && strings.contains(again.body, `"status":"starting"`), again.body)
	testing.expect_value(t, w.kicks, 1)

	// A bridge token is refused.
	bearer := [?]contracts.HTTP_Header{{name = "Authorization", value = strings.concatenate({"Bearer ", box.access_token}, context.temp_allocator)}}
	tok := rbs_call(&graph, "POST", "/api/v1/remote-bridge/wake", bearer[:], "req_rbs_wake_bearer")
	testing.expectf(t, tok.status == 401 || tok.status == 403, "bridge token: %d", tok.status)
}

// credential PUT stores ciphertext only; wrong AAD or non-claude refused; DELETE removes
// it (audited). All routes refuse another owner, and a non-user credential.
@(test)
test_remote_bridge_credential_and_owner_binding_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rbs-owner")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	w: Rbs_Worker
	rbs_configure(&graph, &w)
	alice := hub_test_user_headers(&graph, "alice")
	alice_id := vt_user_id(&graph, alice[:])
	bob := hub_test_user_headers(&graph, "bob")
	bob_id := vt_user_id(&graph, bob[:])
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	if !testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits") do return
	CRED :: "/api/v1/remote-bridge/provider-credential"

	env, plaintext, kind := rbs_seal(t, alice_id)
	// Plaintext, another owner's AAD, another kind's AAD, a non-claude provider: refused.
	testing.expect(t, rbs_call(&graph, "PUT", CRED, alice[:], "req_c1", rbs_credential_body("claude", kind, alice_id, plaintext)).status != 200, "plaintext refused")
	testing.expect_value(t, rbs_call(&graph, "PUT", CRED, alice[:], "req_c2", rbs_credential_body("claude", kind, bob_id, env)).status, 403)
	other_kind := "api_key" if kind == "oauth_token" else "oauth_token"
	aad_kind, _ := vault.provider_credential_aad(alice_id, "claude", other_kind, context.temp_allocator)
	wrong_kind, _ := json.marshal(struct {provider, kind, aad, envelope: string}{"claude", kind, aad_kind, env}, allocator = context.temp_allocator)
	testing.expect_value(t, rbs_call(&graph, "PUT", CRED, alice[:], "req_c3", string(wrong_kind)).status, 403)
	testing.expect(t, rbs_call(&graph, "PUT", CRED, alice[:], "req_c4", rbs_credential_body("codex", kind, alice_id, env, "codex")).status != 200, "non-claude refused")
	// Bob cannot write Alice's row: his owner is his own, so Alice's AAD fails.
	testing.expect_value(t, rbs_call(&graph, "PUT", CRED, bob[:], "req_c5", rbs_credential_body("claude", kind, alice_id, env)).status, 403)
	testing.expect_value(t, rbs_stored(&graph, alice_id), "")
	testing.expect_value(t, rbs_stored(&graph, bob_id), "")

	put := rbs_call(&graph, "PUT", CRED, alice[:], "req_c6", rbs_credential_body("claude", kind, alice_id, env))
	testing.expectf(t, put.status == 200, "stored: %d %s", put.status, put.body)
	testing.expect(t, !strings.contains(put.body, env), "the answer does not echo the envelope")
	testing.expect_value(t, rbs_stored(&graph, alice_id), env)
	status_body := rbs_call(&graph, "GET", "/api/v1/remote-bridge", alice[:], "req_c_st").body
	testing.expect(t, !strings.contains(status_body, env) && !strings.contains(status_body, plaintext), "status shows kind and time only")

	// Bob: his own record and nothing of Alice's, whatever route he calls.
	bst := rbs_status(t, &graph, bob[:])
	testing.expect(t, bst.state == "disabled" && bst.bridge_id == "" && bst.credential == nil, "bob sees his own record")
	del_bob := rbs_call(&graph, "DELETE", CRED, bob[:], "req_c7")
	testing.expect(t, del_bob.status == 200 && strings.contains(del_bob.body, `"deleted":false`), del_bob.body)
	testing.expect_value(t, rbs_stored(&graph, alice_id), env)
	testing.expect_value(t, rbs_call(&graph, "POST", "/api/v1/remote-bridge/disable", bob[:], "req_c8").status, 200)
	testing.expect_value(t, rbs_call(&graph, "POST", "/api/v1/remote-bridge/start", bob[:], "req_c9").status, 200)
	testing.expect_value(t, rbs_record(&graph, alice_id).state, domain.Remote_Bridge_State.Sleeping)
	testing.expect_value(t, rbs_stored(&graph, alice_id), env)
	testing.expect(t, attach_token_works(&graph, box.access_token), "alice's bridge is untouched")
	for p in w.paths do testing.expect(t, !strings.contains(p, alice_id), p)

	// A bridge token (not a user session) is refused on every route.
	bearer := [?]contracts.HTTP_Header{{name = "Authorization", value = strings.concatenate({"Bearer ", box.access_token}, context.temp_allocator)}}
	for route in ([][2]string{{"GET", "/api/v1/remote-bridge"}, {"POST", "/api/v1/remote-bridge/enable"}, {"POST", "/api/v1/remote-bridge/start"}, {"POST", "/api/v1/remote-bridge/disable"}, {"PUT", CRED}, {"DELETE", CRED}}) {
		resp := rbs_call(&graph, route[0], route[1], bearer[:], "req_c_bearer", rbs_credential_body("claude", kind, alice_id, env))
		testing.expectf(t, resp.status == 401 || resp.status == 403, "%s %s with a bridge token: %d", route[0], route[1], resp.status)
	}
	testing.expect_value(t, rbs_record(&graph, alice_id).state, domain.Remote_Bridge_State.Sleeping)

	del := rbs_call(&graph, "DELETE", CRED, alice[:], "req_c10")
	testing.expect(t, del.status == 200 && strings.contains(del.body, `"deleted":true`), del.body)
	testing.expect_value(t, rbs_stored(&graph, alice_id), "")
	writes, _ := iface.provider_credential_list_writes(&graph.provider_credential_repo, domain.User_ID(alice_id), 10)
	testing.expect(t, len(writes) == 2 && writes[0].actor == strings.concatenate({"user:", alice_id}) && writes[1].action == "deleted", "stored and deleted, audited with the owner")
}

// non-claude refused on a remote bridge in the profile relay; claude allowed; local
// bridges unchanged. (Launch: service/placement test_launchable_remote_claude_only.)
@(test)
test_remote_bridge_profile_relay_claude_only_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rbs-profiles")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	alice := hub_test_user_headers(&graph, "alice")
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	local, local_ok := attach_enroll(&graph, alice[:], "alice-laptop")
	if !testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id) && local_ok && attach_commit(&graph, local.bridge_id), "both enrolments commit") do return
	body := `{"sealed":"vault:v2:opaque"}`
	put :: proc(graph: ^app.App_Graph, headers: []contracts.HTTP_Header, bridge_id, profile, body: string) -> api_http.Response {
		return rbs_call(graph, "PUT", strings.concatenate({"/api/v1/bridges/", bridge_id, "/provider-profiles/", profile}, context.temp_allocator), headers, "req_rbs_profile", body)
	}
	codex := put(&graph, alice[:], box.bridge_id, "codex", body)
	testing.expect_value(t, codex.status, 422)
	testing.expect_value(t, rbs_cause(codex), "remote_claude_only")
	// claude passes the check (and then needs a connected bridge, as before).
	claude := put(&graph, alice[:], box.bridge_id, "claude", body)
	testing.expectf(t, claude.status != 422 && rbs_cause(claude) != "remote_claude_only", "claude allowed: %d %s", claude.status, claude.body)
	local_codex := put(&graph, alice[:], local.bridge_id, "codex", body)
	testing.expectf(t, local_codex.status == claude.status && rbs_cause(local_codex) != "remote_claude_only", "a local bridge is unchanged: %d %s", local_codex.status, local_codex.body)
	// A non-Claude provider test is refused on a remote bridge (review round 1: the
	// provider-test start validates with the bridge repository); not on a local one.
	ptest := rbs_call(&graph, "POST", strings.concatenate({"/api/v1/bridges/", box.bridge_id, "/provider-tests"}, context.temp_allocator), alice[:], "req_rbs_ptest", `{"provider":"codex","model":"gpt-5"}`)
	testing.expect_value(t, ptest.status, 422)
	testing.expectf(t, rbs_cause(ptest) == "remote_claude_only" && strings.contains(ptest.body, `"details":{"code":"remote_claude_only"}`), "provider test on a remote bridge: %d %s", ptest.status, ptest.body)
	ltest := rbs_call(&graph, "POST", strings.concatenate({"/api/v1/bridges/", local.bridge_id, "/provider-tests"}, context.temp_allocator), alice[:], "req_rbs_ltest", `{"provider":"codex","model":"gpt-5"}`)
	testing.expectf(t, rbs_cause(ltest) != "remote_claude_only", "a local bridge's provider test is unchanged: %d %s", ltest.status, ltest.body)
}

// Review round 1: Disable ends a first-enrolment ceremony (record disabled, no bridge,
// marker set): one more Worker destroy, the marker cleared, enrolment null in GET, and
// the approval commit afterwards does not enrol. A new Enable lets the same approval
// commit (it was the marker that refused it).
@(test)
test_remote_bridge_disable_ends_a_first_enrolment_ceremony_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rbs-disable-ceremony")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	w: Rbs_Worker
	rbs_configure(&graph, &w)
	alice := hub_test_user_headers(&graph, "alice")
	user_id, _, vault_ok := vt_ensure_vault(&graph, alice[:])
	_, rec_ok := vt_ensure_recovery(&graph, user_id)
	if !testing.expect(t, vault_ok && rec_ok, "vault and recovery key") do return
	en := rbs_call(&graph, "POST", "/api/v1/remote-bridge/enable", alice[:], "req_rbs_c_en")
	testing.expectf(t, en.status == 200, "enable: %d %s", en.status, en.body)
	testing.expect_value(t, len(w.paths), 1)
	// The browser's device approval (the marker is the one Enable recorded).
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true, marker = false)
	if !testing.expect(t, box_ok && box.approve_status == 200, box.approve_body) do return
	testing.expect(t, rbs_record(&graph, user_id).enrol_nonce != "", "the ceremony is in progress")

	dis := rbs_call(&graph, "POST", "/api/v1/remote-bridge/disable", alice[:], "req_rbs_c_dis")
	testing.expectf(t, dis.status == 200, "disable: %d %s", dis.status, dis.body)
	testing.expect(t, len(w.paths) == 2 && w.paths[1] == fmt.tprintf("v1/u/%s/destroy", user_id), "one more Worker destroy")
	r := rbs_record(&graph, user_id)
	testing.expect(t, r.state == .Disabled && r.bridge_id == "" && r.enrol_nonce == "" && r.enrol_expires_at == "", "disabled, no bridge, marker cleared")
	st := rbs_status(t, &graph, alice[:])
	testing.expect(t, st.enrolment == nil, "GET shows no enrolment")
	testing.expect(t, !attach_commit(&graph, box.bridge_id), "the approval commit after Disable does not enrol")
	r = rbs_record(&graph, user_id)
	testing.expect(t, r.state == .Disabled && r.bridge_id == "", "the record did not move to sleeping")
	testing.expect_value(t, kind_of_bridge(&graph, box.bridge_id), "local")

	// A new Enable: the same approval now commits.
	again := rbs_call(&graph, "POST", "/api/v1/remote-bridge/enable", alice[:], "req_rbs_c_en2")
	testing.expect_value(t, again.status, 200)
	testing.expect(t, attach_commit(&graph, box.bridge_id), "inside a ceremony the approval commits")
	r = rbs_record(&graph, user_id)
	testing.expect(t, r.state == .Sleeping && r.bridge_id == box.bridge_id && r.enrol_nonce == "", "sleeping naming the bridge; the enrolment cleared the marker")
}

// The hub refuses to start with a malformed ticket key; never echoing it.
@(test)
test_remote_bridge_malformed_ticket_key_refuses_the_start :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path := fmt.tprintf("/tmp/heimdall-hub-test-rbs-key-%d.db", os.get_pid())
	defer _ = os.remove(db_path)
	_ = os.remove(db_path)
	built, msg := app.build_graph(&graph, app.Hub_Config{
		nats_url = natstest.testing_url(t), database_path = db_path, migrations_dir = "src/hub/repository/sqlite/migrations",
		auto_provision_users = true, paddle_environment = "sandbox",
		remote_worker_url = "https://rb.example.test", remote_ticket_key = "-----BEGIN PRIVATE KEY-----\nc2VjcmV0LW1hdGVyaWFs\n-----END PRIVATE KEY-----",
	})
	if built do app.shutdown_graph(&graph)
	testing.expect(t, !built, "a malformed ticket key refuses the start")
	testing.expect(t, strings.contains(msg, "HEIMDALL_REMOTE_TICKET_KEY_FILE") && !strings.contains(msg, "c2VjcmV0"), msg)
}

// Hobbyist gate through the production routes, with plan limits on: a free account's
// status says plan_allowed=false; Enable answers 402 with the plan-limit details, start
// and wake 409 with the plan cause, and nothing starts. Its record is kept. Upgrading
// admits the same record at once; downgrading again refuses again.
@(test)
test_remote_bridge_plan_gate_free_refused_hobbyist_admitted_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rbs-plan")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	w: Rbs_Worker
	rbs_configure(&graph, &w)
	defer rb.start_state_destroy(&graph.remote_bridges)
	alice := hub_test_user_headers(&graph, "alice")
	user_id := vt_user_id(&graph, alice[:])
	box, box_ok := attach_enroll(&graph, alice[:], "cloud-box", remote = true)
	if !testing.expect(t, box_ok && attach_commit(&graph, box.bridge_id), "remote enrolment commits") do return
	before := rbs_record(&graph, user_id)
	testing.expect(t, rbs_status(t, &graph, alice[:]).plan_allowed, "no plan limits: allowed")

	graph.billing.config.enforce_plan_limits = true
	billing_service.invalidate_entitlements(&graph.billing)
	testing.expect(t, !rbs_status(t, &graph, alice[:]).plan_allowed, "free: not allowed")
	plan_refused :: proc(t: ^testing.T, resp: api_http.Response, what: string) {
		env: struct {error: struct {code, cause: string, details: struct {limit, reason, upgrade_path: string}}}
		_ = json.unmarshal_string(resp.body, &env, allocator = context.temp_allocator)
		testing.expectf(t, resp.status == 402, "%s: %d %s", what, resp.status, resp.body)
		testing.expectf(t, env.error.cause == "plan_required" && env.error.details.reason == "plan_required", "%s: %s", what, resp.body)
		testing.expectf(t, env.error.details.limit == "cloud_bridge_enabled" && env.error.details.upgrade_path != "", "%s: %s", what, resp.body)
	}
	// Start and wake (automatic paths too) answer 409 with the plan cause, like a hold.
	for path in ([]string{"/api/v1/remote-bridge/start", "/api/v1/remote-bridge/wake"}) {
		resp := rbs_call(&graph, "POST", path, alice[:], "req_rbs_plan_start")
		testing.expectf(t, resp.status == 409 && rbs_cause(resp) == "plan_required", "%s: %d %s", path, resp.status, resp.body)
	}
	bob := hub_test_user_headers(&graph, "bob")
	plan_refused(t, rbs_call(&graph, "POST", "/api/v1/remote-bridge/enable", bob[:], "req_rbs_plan_enable"), "enable")
	st, _ := rb.ensure_started(&graph.remote_bridges, domain.User_ID(user_id), &graph.remote_worker)
	testing.expect(t, st.kind == .Refused && st.failure == rb.ADMISSION_PLAN_REQUIRED, st.failure)
	testing.expect_value(t, w.kicks, 0)
	kept := rbs_record(&graph, user_id)
	testing.expect_value(t, kept.state, before.state)
	testing.expect_value(t, kept.state_version, before.state_version)
	testing.expect_value(t, kept.bridge_id, before.bridge_id)

	// Upgrade: the same record starts, with nothing to clear.
	q := fmt.tprintf("UPDATE account_billing SET plan_id = 'hobbyist', status = 'active', subscription_id = 'sub_alice' WHERE user_id = '%s';", user_id)
	testing.expect(t, sqlite.exec(&graph.db, q), q)
	billing_service.invalidate_entitlements(&graph.billing, user_id)
	testing.expect(t, rbs_status(t, &graph, alice[:]).plan_allowed, "hobbyist: allowed")
	woken := rbs_call(&graph, "POST", "/api/v1/remote-bridge/wake", alice[:], "req_rbs_plan_wake_ok")
	testing.expectf(t, woken.status == 200 && strings.contains(woken.body, `"status":"starting"`), "wake: %d %s", woken.status, woken.body)
	testing.expect_value(t, w.kicks, 1)

	// Downgrade again (the subscription lapses): refused again, nothing more started.
	q = fmt.tprintf("UPDATE account_billing SET status = 'canceled' WHERE user_id = '%s';", user_id)
	testing.expect(t, sqlite.exec(&graph.db, q), q)
	billing_service.invalidate_entitlements(&graph.billing, user_id)
	testing.expect(t, !rbs_status(t, &graph, alice[:]).plan_allowed, "lapsed: not allowed")
	pv, _ := rb.start_preview(&graph.remote_bridges, domain.User_ID(user_id), &graph.remote_worker)
	testing.expect(t, pv.kind == .Refused && pv.failure == rb.ADMISSION_PLAN_REQUIRED, pv.failure)
	testing.expect_value(t, w.kicks, 1)
}

// Off by default (merge to main): a hub with no Worker configured (no
// remote_worker_url / key, no ticket signer) offers no cloud bridge. Status says
// so, Enable is refused, Start and Wake answer off, and nothing is started.
@(test)
test_remote_bridge_off_by_default_without_a_worker_http :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	graph: app.App_Graph
	db_path, built := attach_test_graph(t, &graph, "rbs-off-by-default")
	defer _ = os.remove(db_path)
	if !built do return
	defer app.shutdown_graph(&graph)
	testing.expect(t, !graph.remote_worker.enabled, "no Worker client without configuration")
	testing.expect(t, !graph.remote_ticket_signer.configured, "no ticket signer without configuration")
	alice := hub_test_user_headers(&graph, "alice")
	user_id, _, vault_ok := vt_ensure_vault(&graph, alice[:])
	if !testing.expect(t, vault_ok, "vault") do return

	st := rbs_status(t, &graph, alice[:])
	testing.expect(t, !st.worker_configured, "status: not configured")
	testing.expect_value(t, st.state, "disabled")
	enable := rbs_call(&graph, "POST", "/api/v1/remote-bridge/enable", alice[:], "req_off_en")
	testing.expectf(t, enable.status >= 400, "Enable refused without a Worker: %d %s", enable.status, enable.body)
	// Start and Wake have nothing to start: they answer off and call no Worker.
	for call in ([]struct {path, id: string}{{"/api/v1/remote-bridge/start", "req_off_st"}, {"/api/v1/remote-bridge/wake", "req_off_wk"}}) {
		resp := rbs_call(&graph, "POST", call.path, alice[:], call.id)
		testing.expectf(t, resp.status == 200 && strings.contains(resp.body, `"status":"off"`), "%s: %d %s", call.path, resp.status, resp.body)
	}
	// At most a disabled record: no bridge, no start, no enrolment.
	r, found, _ := iface.remote_bridge_get(&graph.remote_bridge_repo, domain.User_ID(user_id))
	if found do testing.expectf(t, r.state == .Disabled && r.bridge_id == "" && r.start_id == "" && r.enrol_nonce == "", "record stays disabled: %v", r)
	testing.expect(t, !rbs_status(t, &graph, alice[:]).worker_configured)
}
