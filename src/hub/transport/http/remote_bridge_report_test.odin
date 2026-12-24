package http

// C3.2: POST /api/v1/remote-bridge/report. Every refusal, whichever check failed, is
// the same status and the same bytes; the right boot token moves the record to
// needs_reenroll.

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import rb "odin_test:hub/service/remote_bridge"
import httpc "odin_test:lib/httpc"

@(private = "file")
REPORT_OWNER :: "usr_rep"

@(private = "file")
report_test_verifier :: proc(token: string) -> string {
	d: [sha2.DIGEST_SIZE_256]byte
	c: sha2.Context_256
	sha2.init_256(&c)
	sha2.update(&c, transmute([]byte)token)
	sha2.final(&c, d[:])
	return string(hex.encode(d[:], context.temp_allocator))
}

// The fake Worker: REPORT_OWNER's container runs start s1 (token tok-one); every
// other owner's is stopped.
@(private = "file")
report_test_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	(^int)(ctx)^ += 1
	if req.path[2] != REPORT_OWNER do return 200, `{"state":"stopped","start_id":"","boot_verifier":"","enrolled":true,"state_lost":false,"last_restore":"","generation":1}`, true, .None
	return 200, strings.concatenate({`{"state":"running","start_id":"s1","boot_verifier":"`, report_test_verifier("tok-one"), `","enrolled":true,"state_lost":false,"last_restore":"","generation":1}`}, context.temp_allocator), true, .None
}

@(private = "file")
report_test_now :: proc(ctx: rawptr) -> string {return (^string)(ctx)^}

@(test)
test_remote_bridge_report_refusals_are_identical_and_the_right_token_is_accepted :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, ok, _ := sqlite.open(":memory:")
	testing.expect(t, ok)
	defer sqlite.close(&conn)
	mig_ok, _ := sqlite.run_migrations(&conn)
	testing.expect(t, mig_ok)
	impl: sqlite.Remote_Bridge_Repo_SQLite
	repo := sqlite.new_remote_bridge_repository(&impl, &conn)
	now := "2026-12-22T08:00:00Z"
	clock := platform.Clock{ctx = rawptr(&now), now = report_test_now}
	svc := rb.new_service(&repo, &clock)
	defer rb.status_state_destroy(&svc)
	status_calls := 0
	w := rb.new_worker_client("https://rb.example.test", "hubkey-0123456789abcdef0123456789abcdef")
	defer rb.worker_client_destroy(&w)
	w.send, w.send_ctx = report_test_send, &status_calls
	w.sleep = proc(ctx: rawptr, ms: int) {}
	// REPORT_OWNER's remote bridge, a second owner's remote bridge, a local-only owner.
	for row in ([][2]string{{"brg_rep", REPORT_OWNER}, {"brg_two", "usr_two"}, {"brg_loc", "usr_loc"}}) {
		q := fmt.tprintf("INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('%s', '%s', 'box', 'https://hub', 'offline', 'h', 't', 't');", row[0], row[1])
		testing.expect(t, sqlite.exec(&conn, q), "insert bridge")
	}
	testing.expect_value(t, rb.on_enrolled(&svc, REPORT_OWNER, "brg_rep").code, domain.Error_Code.None)
	testing.expect_value(t, rb.on_enrolled(&svc, "usr_two", "brg_two").code, domain.Error_Code.None)
	h := Remote_Bridge_Report_Handlers{remote_bridges = &svc, worker = &w}

	post :: proc(h: ^Remote_Bridge_Report_Handlers, body, request_id: string) -> Response {
		return remote_bridge_report_handler(rawptr(h), Request{method = "POST", path = "/api/v1/remote-bridge/report", body = body, request_id = request_id})
	}
	refusals := []string{
		`{"owner":"usr_two","start_id":"s1","boot_token":"tok-one","reason":"state_undecryptable"}`,     // another bridge
		`{"owner":"usr_loc","start_id":"s1","boot_token":"tok-one","reason":"state_undecryptable"}`,     // a local bridge
		`{"owner":"usr_rep","start_id":"s1","reason":"state_undecryptable"}`,                            // no token
		`{"owner":"usr_rep","start_id":"s1","boot_token":"","reason":"state_undecryptable"}`,            // empty token
		`{"owner":"usr_rep","start_id":"s0","boot_token":"tok-one","reason":"state_undecryptable"}`,     // wrong start_id
		`{"owner":"usr_rep","start_id":"s1","boot_token":"tok-two","reason":"state_undecryptable"}`,     // wrong token
		`{"owner":"usr_rep","start_id":"s1","boot_token":"tok-one","reason":"<script>"}`,                // unknown reason
		`{"owner":"usr_rep","start_id":"s1","boot_token":"tok-one"}`,                                   // no reason
		`not json`,
		``,
		strings.repeat("x", REMOTE_BRIDGE_REPORT_MAX_BODY + 1, context.temp_allocator),
	}
	first := post(&h, refusals[0], "req_a")
	testing.expect_value(t, first.status, 403)
	testing.expect(t, !strings.contains(first.body, "tok-one") && !strings.contains(first.body, "usr_two") && !strings.contains(first.body, "req_a"), first.body)
	for body, i in refusals {
		// Advance past the status-read gap so the wrong-start refusal does read status.
		now = fmt.tprintf("2026-12-22T08:%02d:00Z", i + 1)
		resp := post(&h, body, fmt.tprintf("req_%d", i))
		testing.expectf(t, resp.status == first.status && resp.body == first.body && len(resp.headers) == 0, "refusal %d differs: %d %s", i, resp.status, resp.body)
	}
	cur, _, _ := iface.remote_bridge_get(&repo, REPORT_OWNER)
	testing.expect_value(t, cur.state, domain.Remote_Bridge_State.Sleeping)
	// The right token (its start learned from one status read): accepted.
	now = "2026-12-22T08:30:00Z"
	ok_resp := post(&h, `{"owner":"usr_rep","start_id":"s1","boot_token":"tok-one","reason":"unlock_failed"}`, "req_ok")
	testing.expect_value(t, ok_resp.status, 200)
	cur, _, _ = iface.remote_bridge_get(&repo, REPORT_OWNER)
	testing.expect(t, cur.state == .Needs_Reenroll && cur.start_id == "" && cur.boot_verifier == "", "needs_reenroll, start cleared")
	audit, _ := iface.remote_bridge_list_transitions(&repo, REPORT_OWNER, 0)
	testing.expect_value(t, audit[len(audit) - 1].reason, "unlock_failed")
	// The same report again: refused like any other.
	again := post(&h, `{"owner":"usr_rep","start_id":"s1","boot_token":"tok-one","reason":"unlock_failed"}`, "req_again")
	testing.expect(t, again.status == first.status && again.body == first.body, "replay refused alike")
}
