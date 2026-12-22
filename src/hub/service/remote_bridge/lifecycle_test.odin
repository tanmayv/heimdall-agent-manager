package remote_bridge

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import httpc "odin_test:lib/httpc"

@(private = "file")
add_bridge :: proc(t: ^testing.T, f: ^Fixture, bridge_id: string, owner := OWNER) {
	q := fmt.tprintf("INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('%s', '%s', 'box', 'https://hub', 'offline', 'h', 't', 't');", bridge_id, string(owner))
	testing.expect(t, sqlite.exec(&f.conn, q), "insert bridge")
}

@(private = "file")
add_token :: proc(t: ^testing.T, f: ^Fixture, bridge_id, family_id, token_id: string, revoked := false) {
	q := fmt.tprintf("INSERT INTO bridge_tokens (token_id, bridge_id, kind, token_hash, family_id, issued_at, expires_at, revoked_at) VALUES ('%s', '%s', 'refresh', 'h', '%s', 't', '2099-01-01T00:00:00Z', '%s');", token_id, bridge_id, family_id, "t" if revoked else "")
	testing.expect(t, sqlite.exec(&f.conn, q), "insert token")
}

@(private = "file")
bridge_kind :: proc(f: ^Fixture, bridge_id: string) -> string {
	q := fmt.ctprintf("SELECT kind FROM bridges WHERE bridge_id = '%s';", bridge_id)
	stmt: sqlite.sqlite3_stmt
	if sqlite.sqlite3_prepare_v2(f.conn.db, q, -1, &stmt, nil) != sqlite.SQLITE_OK do return "?"
	defer sqlite.sqlite3_finalize(stmt)
	if sqlite.sqlite3_step(stmt) != sqlite.SQLITE_ROW do return ""
	return sqlite.column_text(stmt, 0)
}

@(private = "file")
state_of :: proc(f: ^Fixture, owner := OWNER) -> domain.Remote_Bridge {
	rb, _, _ := iface.remote_bridge_get(&f.repo, owner)
	return rb
}

@(private = "file")
last_audit :: proc(f: ^Fixture) -> domain.Remote_Bridge_Transition {
	a := audit(f)
	return a[len(a) - 1]
}

@(test)
test_lifecycle_enrolment_sets_kind_remote_and_sleeping :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	add_bridge(t, f, "brg_r")
	add_bridge(t, f, "brg_local")
	testing.expect_value(t, bridge_kind(f, "brg_r"), "local")
	err := on_enrolled(&f.svc, OWNER, "brg_r")
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, bridge_kind(f, "brg_r"), "remote")
	testing.expect_value(t, bridge_kind(f, "brg_local"), "local")
	rb := state_of(f)
	testing.expect(t, rb.state == .Sleeping && rb.bridge_id == "brg_r", "sleeping naming the bridge")
	testing.expect(t, last_audit(f).reason == "enrolled" && last_audit(f).actor_kind == "system")
	// A retried commit is a no-op; another bridge while active is refused.
	n := len(audit(f))
	testing.expect_value(t, on_enrolled(&f.svc, OWNER, "brg_r").code, domain.Error_Code.None)
	testing.expect_value(t, len(audit(f)), n)
	add_bridge(t, f, "brg_other")
	testing.expect_value(t, on_enrolled(&f.svc, OWNER, "brg_other").code, domain.Error_Code.Conflict)
	testing.expect_value(t, bridge_kind(f, "brg_other"), "local") // the kind is set only after the conflict check
	r, _ := is_remote_bridge(&f.svc, "brg_other", "")
	testing.expect(t, !r, "not remote by kind")
	r, _ = is_remote_bridge(&f.svc, "brg_other", "remote_bridge")
	testing.expect(t, r, "remote by its vault identity")
	r, _ = is_remote_bridge(&f.svc, "brg_r", "")
	testing.expect(t, r, "remote by kind")
	// Unknown bridge (or another owner's): refused, nothing written.
	testing.expect_value(t, on_enrolled(&f.svc, "usr_other", "brg_missing").code, domain.Error_Code.Not_Found)
}

@(test)
test_lifecycle_hello_disconnect_audited_and_local_untouched :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	add_bridge(t, f, "brg_r")
	_ = on_enrolled(&f.svc, OWNER, "brg_r")
	live := Live_Set{live = []string{"brg_r"}}
	with_live_check(&f.svc, live_check, &live)
	testing.expect_value(t, on_hello(&f.svc, "brg_r").code, domain.Error_Code.None)
	testing.expect_value(t, state_of(f).state, domain.Remote_Bridge_State.Connected)
	a := last_audit(f)
	testing.expect(t, a.from_state == "sleeping" && a.to_state == "connected" && a.reason == "hello" && a.actor_kind == "bridge" && a.actor_id == "brg_r")
	live.live = nil
	testing.expect_value(t, on_disconnect(&f.svc, "brg_r").code, domain.Error_Code.None)
	a = last_audit(f)
	testing.expect(t, a.from_state == "connected" && a.to_state == "sleeping" && a.reason == "disconnect")
	// A disconnect while sleeping writes nothing.
	n := len(audit(f))
	_ = on_disconnect(&f.svc, "brg_r")
	testing.expect_value(t, len(audit(f)), n)
	// A local bridge (no record names it): no record is created or changed.
	_ = on_hello(&f.svc, "brg_local")
	_ = on_disconnect(&f.svc, "brg_local")
	testing.expect_value(t, len(audit(f)), n)
	// starting connects on hello; draining stays draining while live (C5 owns it).
	_, terr := transition(&f.svc, Transition_Request{owner = OWNER, to = .Starting, reason = "t", actor_kind = .Hub})
	testing.expect_value(t, terr.code, domain.Error_Code.None)
	live.live = []string{"brg_r"}
	_ = on_hello(&f.svc, "brg_r")
	testing.expect_value(t, state_of(f).state, domain.Remote_Bridge_State.Connected)
	_, _ = transition(&f.svc, Transition_Request{owner = OWNER, to = .Draining, reason = "t", actor_kind = .Hub})
	_ = on_hello(&f.svc, "brg_r")
	testing.expect_value(t, state_of(f).state, domain.Remote_Bridge_State.Draining)
}

// Interleaved connections: the hooks of a dropped connection A and its replacement B
// run after their commits in either order; the record converges on current liveness.
@(test)
test_lifecycle_hooks_converge_whatever_their_order :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	add_bridge(t, f, "brg_r")
	_ = on_enrolled(&f.svc, OWNER, "brg_r")
	live := Live_Set{live = []string{"brg_r"}}
	with_live_check(&f.svc, live_check, &live)
	_ = on_hello(&f.svc, "brg_r") // A connected
	// (a) A's disconnect committed, then B's hello committed (live again); the hooks
	// run B-hello first, then A-disconnect: still connected.
	_ = on_hello(&f.svc, "brg_r")
	_ = on_disconnect(&f.svc, "brg_r")
	testing.expect_value(t, state_of(f).state, domain.Remote_Bridge_State.Connected)
	// (b) B's hello committed, then B dropped (not live); the hooks run B-disconnect
	// first, then B's delayed hello: sleeping, not connected-without-a-connection.
	live.live = nil
	_ = on_disconnect(&f.svc, "brg_r")
	_ = on_hello(&f.svc, "brg_r")
	testing.expect_value(t, state_of(f).state, domain.Remote_Bridge_State.Sleeping)
}

@(private = "file")
Live_Set :: struct {
	live: []string,
}

@(private = "file")
live_check :: proc(ctx: rawptr, bridge_id: string) -> bool {
	for id in (^Live_Set)(ctx).live do if id == bridge_id do return true
	return false
}

@(test)
test_lifecycle_startup_reconcile_moves_records_without_connection :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	all := Live_Set{live = []string{"brg_0", "brg_1", "brg_2", "brg_3"}}
	with_live_check(&f.svc, live_check, &all)
	owners := []domain.User_ID{"usr_a", "usr_b", "usr_c", "usr_d"}
	states := []domain.Remote_Bridge_State{.Connected, .Draining, .Connected, .Needs_Reenroll}
	for o, i in owners {
		bid := fmt.tprintf("brg_%d", i)
		add_bridge(t, f, bid, o)
		testing.expect_value(t, on_enrolled(&f.svc, o, bid).code, domain.Error_Code.None)
		_ = on_hello(&f.svc, bid)
		if states[i] == .Draining do _, _ = transition(&f.svc, Transition_Request{owner = o, to = .Draining, reason = "t", actor_kind = .Hub})
		if states[i] == .Needs_Reenroll do _ = mark_needs_reenroll(&f.svc, bid, "t")
	}
	live := Live_Set{live = []string{"brg_2"}} // usr_c is really connected
	with_live_check(&f.svc, live_check, &live)
	moved, err := reconcile_all(&f.svc)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, moved, 2)
	testing.expect_value(t, state_of(f, "usr_a").state, domain.Remote_Bridge_State.Sleeping)
	testing.expect_value(t, state_of(f, "usr_b").state, domain.Remote_Bridge_State.Sleeping)
	testing.expect_value(t, state_of(f, "usr_c").state, domain.Remote_Bridge_State.Connected)
	testing.expect_value(t, state_of(f, "usr_d").state, domain.Remote_Bridge_State.Needs_Reenroll)
	rows, _ := iface.remote_bridge_list_transitions(&f.repo, "usr_a", 0)
	r := rows[len(rows) - 1]
	testing.expect(t, r.reason == "reconcile" && r.actor_kind == "system")
	// The other direction: a sleeping record whose bridge is live -> connected.
	live.live = []string{"brg_0", "brg_2"}
	moved, err = reconcile_all(&f.svc)
	testing.expect_value(t, moved, 1)
	testing.expect_value(t, state_of(f, "usr_a").state, domain.Remote_Bridge_State.Connected)
}

@(test)
test_lifecycle_revoked_family_needs_reenroll_unless_superseded :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	add_bridge(t, f, "brg_r")
	_ = on_enrolled(&f.svc, OWNER, "brg_r")
	// A re-enrolment attach left a new live family: the old one's refresh is ignored.
	add_token(t, f, "brg_r", "fam_old", "tok_old", revoked = true)
	add_token(t, f, "brg_r", "fam_new", "tok_new")
	testing.expect_value(t, on_family_revoked(&f.svc, "brg_r", "fam_old").code, domain.Error_Code.None)
	testing.expect_value(t, state_of(f).state, domain.Remote_Bridge_State.Sleeping)
	// The current family revoked (theft, or every family dead): needs_reenroll.
	testing.expect(t, sqlite.exec(&f.conn, "UPDATE bridge_tokens SET revoked_at = 't' WHERE family_id = 'fam_new';"))
	testing.expect_value(t, on_family_revoked(&f.svc, "brg_r", "fam_new").code, domain.Error_Code.None)
	rb := state_of(f)
	testing.expect_value(t, rb.state, domain.Remote_Bridge_State.Needs_Reenroll)
	testing.expect_value(t, last_audit(f).reason, "token_family_revoked")
	// A local bridge's revoked family changes nothing.
	add_bridge(t, f, "brg_local")
	n := len(audit(f))
	_ = on_family_revoked(&f.svc, "brg_local", "fam_x")
	testing.expect_value(t, len(audit(f)), n)
	// An attach while needs_reenroll -> sleeping with the same bridge id.
	testing.expect_value(t, on_enrolled(&f.svc, OWNER, "brg_r").code, domain.Error_Code.None)
	rb = state_of(f)
	testing.expect(t, rb.state == .Sleeping && rb.bridge_id == "brg_r")
	// Undecryptable state (service transition; its endpoint is C3).
	testing.expect_value(t, on_state_undecryptable(&f.svc, "brg_r").code, domain.Error_Code.None)
	testing.expect_value(t, last_audit(f).reason, "state_undecryptable")
}

@(test)
test_lifecycle_unlock_allowed_only_in_active_states :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	add_bridge(t, f, "brg_r")
	_ = on_enrolled(&f.svc, OWNER, "brg_r")
	for s in domain.Remote_Bridge_State {
		// Write directly (bypassing the guard is fine here: only the read is tested).
		_ = sqlite.exec(&f.conn, "DROP TRIGGER IF EXISTS remote_bridges_transition_guard;")
		testing.expect(t, sqlite.exec(&f.conn, fmt.tprintf("UPDATE remote_bridges SET state = '%s';", domain.remote_bridge_state_string(s))))
		ok, _ := unlock_allowed(&f.svc, OWNER, "brg_r")
		want := s == .Sleeping || s == .Starting || s == .Connected || s == .Draining
		testing.expectf(t, ok == want, "%v: %v", s, ok)
		other, _ := unlock_allowed(&f.svc, OWNER, "brg_other")
		testing.expect(t, !other, "only the bridge the record names")
	}
}

@(private = "file")
Disable_Log :: struct {
	calls: [dynamic]string,
	fail:  bool,
}

@(private = "file")
log_revoke :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> domain.Domain_Error {
	append(&(^Disable_Log)(ctx).calls, fmt.tprintf("revoke %s %s", owner, bridge_id))
	return {}
}

@(private = "file")
log_retire :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> domain.Domain_Error {
	append(&(^Disable_Log)(ctx).calls, fmt.tprintf("retire %s %s", owner, bridge_id))
	return {}
}

@(private = "file")
Worker_Fake :: struct {
	status: int,
	paths:  [dynamic]string,
}

@(private = "file")
worker_fake_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	w := (^Worker_Fake)(ctx)
	append(&w.paths, strings.join(req.path, "/", context.temp_allocator))
	return w.status, `{"state":"stopped"}`, true, .None
}

@(private = "file")
no_sleep :: proc(ctx: rawptr, ms: int) {}

@(test)
test_lifecycle_disable_destroys_revokes_retires_and_keeps_the_row :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for status in ([]int{200, 503}) {
		f := fixture(t)
		add_bridge(t, f, "brg_r")
		_ = on_enrolled(&f.svc, OWNER, "brg_r")
		live := Live_Set{live = []string{"brg_r"}}
		with_live_check(&f.svc, live_check, &live)
		_ = on_hello(&f.svc, "brg_r")
		wf := Worker_Fake{status = status}
		w := new_worker_client("https://rb.example.test", "hubkey-0123456789abcdef0123456789abcdef")
		w.send, w.send_ctx, w.sleep = worker_fake_send, &wf, no_sleep
		log: Disable_Log
		deps := Disable_Deps{ctx = &log, revoke_tokens = log_revoke, retire_identity = log_retire}
		err := disable(&f.svc, OWNER, &w, deps, "usr_remote")
		testing.expect_value(t, err.code, domain.Error_Code.None)
		testing.expect(t, len(wf.paths) >= 1 && wf.paths[0] == "v1/u/usr_remote/destroy", "the Worker destroy was called")
		rb := state_of(f)
		testing.expect(t, rb.state == .Disabled && rb.bridge_id == "brg_r", "disabled, bridge id kept")
		a := last_audit(f)
		testing.expect(t, a.to_state == "disabled" && a.actor_kind == "user")
		if status == 200 {
			testing.expect_value(t, a.reason, "disabled; worker_destroy=ok")
		} else {
			testing.expect_value(t, a.reason, "disabled; worker_destroy=failed:Unavailable")
			testing.expect(t, strings.contains(rb.last_error, "destroy") && !strings.contains(rb.last_error, "hubkey"), rb.last_error)
		}
		testing.expect_value(t, len(log.calls), 2)
		testing.expect_value(t, log.calls[0], "revoke usr_remote brg_r")
		testing.expect_value(t, log.calls[1], "retire usr_remote brg_r")
		testing.expect_value(t, bridge_kind(f, "brg_r"), "remote") // the bridges row is kept
		ok, _ := unlock_allowed(&f.svc, OWNER, "brg_r")
		testing.expect(t, !ok, "unlock refused after disable")
		// Re-enable: an attach to the same bridge id -> sleeping.
		testing.expect_value(t, on_enrolled(&f.svc, OWNER, "brg_r").code, domain.Error_Code.None)
		rb = state_of(f)
		testing.expect(t, rb.state == .Sleeping && rb.bridge_id == "brg_r")
		worker_client_destroy(&w)
		sqlite.close(&f.conn)
	}
}
