package remote_bridge

// C3.2: the stored start answer, the shared status reader and the undecryptable-state
// report. Real SQLite; a fake Worker through the C1.2 send seam whose "current start"
// the test moves (a hub start, an enrolment start, a rollout restart).

import "base:runtime"
import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import httpc "odin_test:lib/httpc"

@(private = "file")
Rp_Worker :: struct {
	mu:         sync.Mutex,
	start_id:   string, // the container's current start ('' = stopped)
	boot_token: string, // its boot token (the fake keeps it; the hub never sees it)
	// Every other owner's container (path segment 2 names the owner).
	other_start_id, other_token: string,
	calls:      [Remote_Worker_Op]int,
}

// rp_verifier is the Worker's boot verifier: hex SHA-256 of the token.
rp_verifier :: proc(token: string) -> string {
	d: [sha2.DIGEST_SIZE_256]byte
	c: sha2.Context_256
	sha2.init_256(&c)
	sha2.update(&c, transmute([]byte)token)
	sha2.final(&c, d[:])
	return string(hex.encode(d[:], context.temp_allocator))
}

@(private = "file")
rp_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	w := (^Rp_Worker)(ctx)
	sync.mutex_lock(&w.mu)
	defer sync.mutex_unlock(&w.mu)
	last := req.path[len(req.path) - 1]
	for name, op in WORKER_OP_NAME do if name == last do w.calls[op] += 1
	start_id, token := w.start_id, w.boot_token
	if req.path[2] != string(OWNER) do start_id, token = w.other_start_id, w.other_token
	ver := rp_verifier(token) if start_id != "" else ""
	switch last {
	case "start":
		return 200, strings.concatenate({`{"state":"running","start_id":"`, start_id, `","boot_verifier":"`, ver, `"}`}, context.temp_allocator), true, .None
	case "status":
		return 200, strings.concatenate({`{"state":"running","start_id":"`, start_id, `","boot_verifier":"`, ver, `","enrolled":true,"state_lost":false,"last_restore":"","generation":1}`}, context.temp_allocator), true, .None
	}
	return 200, `{"state":"stopped"}`, true, .None
}

@(private = "file")
rp_no_sleep :: proc(ctx: rawptr, ms: int) {}

@(private = "file")
Rp_Capture :: struct {
	jobs: [dynamic]^Start_Job,
}

@(private = "file")
rp_capture :: proc(ctx: rawptr, job: ^Start_Job) {
	append(&(^Rp_Capture)(ctx).jobs, job)
}

@(private = "file")
Rp_Live :: struct {
	live: bool,
}

@(private = "file")
Rp_Env :: struct {
	f:    ^Fixture,
	fake: Rp_Worker,
	w:    Worker_Client,
	cap:  Rp_Capture,
	live: Rp_Live,
}

// rp_env: an enrolled, sleeping remote bridge brg_r for OWNER; kicks captured.
@(private = "file")
rp_env :: proc(t: ^testing.T) -> ^Rp_Env {
	e := new(Rp_Env)
	e.f = fixture(t)
	q := fmt.tprintf("INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('brg_r', '%s', 'box', 'https://hub', 'offline', 'h', 't', 't');", string(OWNER))
	testing.expect(t, sqlite.exec(&e.f.conn, q), "insert bridge")
	testing.expect_value(t, on_enrolled(&e.f.svc, OWNER, "brg_r").code, domain.Error_Code.None)
	e.w = new_worker_client("https://rb.example.test", "hubkey-0123456789abcdef0123456789abcdef")
	e.w.send, e.w.send_ctx, e.w.sleep = rp_send, &e.fake, rp_no_sleep
	with_live_check(&e.f.svc, proc(ctx: rawptr, bridge_id: string) -> bool {return (^Rp_Live)(ctx).live}, &e.live)
	e.cap.jobs = make([dynamic]^Start_Job, 0, 4, runtime.heap_allocator())
	with_start_spawn(&e.f.svc, rp_capture, &e.cap)
	return e
}

@(private = "file")
rp_env_destroy :: proc(e: ^Rp_Env) {
	for j in e.cap.jobs do run_start_job(j)
	delete(e.cap.jobs)
	start_state_destroy(&e.f.svc)
	status_state_destroy(&e.f.svc)
	worker_client_destroy(&e.w)
	sqlite.close(&e.f.conn)
	free(e)
}

@(private = "file")
rp_record :: proc(e: ^Rp_Env) -> domain.Remote_Bridge {
	rec, _, _ := iface.remote_bridge_get(&e.f.repo, OWNER)
	return rec
}

// rp_container sets the fake Worker's current start.
@(private = "file")
rp_container :: proc(e: ^Rp_Env, start_id, token: string) {
	e.fake.start_id, e.fake.boot_token = start_id, token
}

// rp_hub_start runs one hub start (ensure_started + its kick) to completion.
@(private = "file")
rp_hub_start :: proc(t: ^testing.T, e: ^Rp_Env, loc := #caller_location) {
	st, err := ensure_started(&e.f.svc, OWNER, &e.w, .Now)
	testing.expect(t, err.code == .None && st.kind == .Starting, "kicked", loc = loc)
	testing.expect_value(t, len(e.cap.jobs), 1, loc = loc)
	if len(e.cap.jobs) == 0 do return
	job := pop(&e.cap.jobs)
	run_start_job(job)
}

@(private = "file")
rp_report :: proc(e: ^Rp_Env, owner: domain.User_ID, start_id, token: string, reason := REPORT_REASON_STATE_UNDECRYPTABLE) -> bool {
	ok, err := report_undecryptable(&e.f.svc, &e.w, Report{owner = owner, start_id = start_id, boot_token = token, reason = reason})
	return ok && err.code == .None
}

@(test)
test_start_thread_stores_the_start_answer_never_the_token :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := rp_env(t)
	defer rp_env_destroy(e)
	rp_container(e, "s1", "tok-one")
	rp_hub_start(t, e)
	rec := rp_record(e)
	testing.expect_value(t, rec.state, domain.Remote_Bridge_State.Starting)
	testing.expect_value(t, rec.start_id, "s1")
	testing.expect_value(t, rec.boot_verifier, rp_verifier("tok-one"))
	// Storing the answer is not a transition: same version, same updated_at, no audit row.
	a := audit(e.f)
	testing.expect_value(t, a[len(a) - 1].to_state, "starting")
	testing.expect_value(t, a[len(a) - 1].state_version, rec.state_version)
	// The token is nowhere in the table.
	testing.expect(t, !strings.contains(rec.boot_verifier, "tok-one") && !strings.contains(rec.start_id, "tok-one"), "no token")
}

@(test)
test_start_answer_after_the_hello_is_stored :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := rp_env(t)
	defer rp_env_destroy(e)
	rp_container(e, "s1", "tok-one")
	_, _ = ensure_started(&e.f.svc, OWNER, &e.w)
	job := pop(&e.cap.jobs)
	e.live.live = true
	_ = on_hello(&e.f.svc, "brg_r") // starting -> connected before the Worker answered
	run_start_job(job)
	rec := rp_record(e)
	testing.expect(t, rec.state == .Connected && rec.start_id == "s1" && rec.boot_verifier == rp_verifier("tok-one"), "stored on the successor")
}

@(test)
test_stale_kick_does_not_overwrite_a_newer_start :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := rp_env(t)
	defer rp_env_destroy(e)
	svc := &e.f.svc
	_, _ = ensure_started(svc, OWNER, &e.w)
	old_job := pop(&e.cap.jobs)
	old_version := old_job.version
	// A newer start: the record left the kick's version (sleeping, starting again) and
	// that start's answer was stored.
	_, _ = transition(svc, Transition_Request{owner = OWNER, to = .Sleeping, actor_kind = .System, reason = "t"})
	newer, _ := transition(svc, Transition_Request{owner = OWNER, to = .Starting, actor_kind = .System, reason = "t"})
	stored, serr := iface.remote_bridge_set_start(&e.f.repo, domain.Remote_Bridge_Start_Answer{
		owner_user_id = OWNER, start_id = "s2", boot_verifier = rp_verifier("tok-two"), guard = .Kick, version = newer.state_version,
	})
	testing.expect(t, stored && serr.code == .None, "newer answer stored")
	// The stale kick's Worker answer arrives last.
	rp_container(e, "s1", "tok-one")
	run_start_job(old_job)
	rec := rp_record(e)
	testing.expect(t, rec.start_id == "s2" && rec.boot_verifier == rp_verifier("tok-two"), "newer start kept")
	// Also after the newer start connected (version + 1) the old kick's version is not its.
	e.live.live = true
	_ = on_hello(svc, "brg_r")
	stored, _ = iface.remote_bridge_set_start(&e.f.repo, domain.Remote_Bridge_Start_Answer{
		owner_user_id = OWNER, start_id = "s1", boot_verifier = rp_verifier("tok-one"), guard = .Kick, version = old_version,
	})
	testing.expect(t, !stored, "stale guard refused")
	testing.expect_value(t, rp_record(e).start_id, "s2")
}

@(test)
test_report_with_the_right_boot_token_moves_to_needs_reenroll_audited :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := rp_env(t)
	defer rp_env_destroy(e)
	rp_container(e, "s1", "tok-one")
	rp_hub_start(t, e)
	testing.expect(t, rp_report(e, OWNER, "s1", "tok-one"), "accepted")
	rec := rp_record(e)
	testing.expect_value(t, rec.state, domain.Remote_Bridge_State.Needs_Reenroll)
	a := audit(e.f)
	last := a[len(a) - 1]
	testing.expect(t, last.from_state == "starting" && last.to_state == "needs_reenroll" && last.reason == "state_undecryptable" && last.actor_kind == "system" && last.actor_id == "brg_r", last.reason)
	// The stored start went with it; no status read was needed.
	testing.expect(t, rec.start_id == "" && rec.boot_verifier == "", "cleared")
	testing.expect_value(t, e.fake.calls[.Status], 0)
	// A second report (replay) is refused: the record is no longer active.
	testing.expect(t, !rp_report(e, OWNER, "s1", "tok-one"), "replay refused")
}

@(test)
test_report_reasons_are_the_fixed_vocabulary :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for reason in REPORT_REASONS {
		e := rp_env(t)
		rp_container(e, "s1", "tok-one")
		rp_hub_start(t, e)
		testing.expect(t, rp_report(e, OWNER, "s1", "tok-one", reason), reason)
		a := audit(e.f)
		testing.expect_value(t, a[len(a) - 1].reason, reason)
		rp_env_destroy(e)
	}
	e := rp_env(t)
	defer rp_env_destroy(e)
	rp_container(e, "s1", "tok-one")
	rp_hub_start(t, e)
	for bad in ([]string{"", "State_Undecryptable", "state_undecryptable ", "rm -rf", "unlock_failed\n"}) {
		testing.expect(t, !rp_report(e, OWNER, "s1", "tok-one", bad), bad)
	}
	testing.expect_value(t, rp_record(e).state, domain.Remote_Bridge_State.Starting)
}

@(test)
test_report_from_an_enrolment_started_container_is_accepted :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := rp_env(t)
	defer rp_env_destroy(e)
	// The Worker started the container at enrolment: the hub never saw that start.
	rp_container(e, "enr-1", "tok-enrol")
	rec := rp_record(e)
	testing.expect(t, rec.state == .Sleeping && rec.start_id == "", "sleeping, no start known")
	testing.expect(t, rp_report(e, OWNER, "enr-1", "tok-enrol"), "accepted")
	testing.expect_value(t, e.fake.calls[.Status], 1)
	testing.expect_value(t, rp_record(e).state, domain.Remote_Bridge_State.Needs_Reenroll)
}

@(test)
test_report_after_a_rollout_restart_is_accepted :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := rp_env(t)
	defer rp_env_destroy(e)
	rp_container(e, "s1", "tok-one")
	rp_hub_start(t, e)
	e.live.live = true
	_ = on_hello(&e.f.svc, "brg_r")
	// Cloudflare restarted the container in a rollout: a new start the hub did not make.
	rp_container(e, "roll-2", "tok-roll")
	testing.expect_value(t, rp_record(e).start_id, "s1")
	testing.expect(t, rp_report(e, OWNER, "roll-2", "tok-roll"), "accepted")
	testing.expect_value(t, e.fake.calls[.Status], 1)
	testing.expect_value(t, rp_record(e).state, domain.Remote_Bridge_State.Needs_Reenroll)
}

@(test)
test_report_with_a_boot_token_of_an_earlier_start_is_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := rp_env(t)
	defer rp_env_destroy(e)
	rp_container(e, "s1", "tok-one")
	rp_hub_start(t, e)
	// The container restarted (a second hub start): s2 is current.
	_, _ = transition(&e.f.svc, Transition_Request{owner = OWNER, to = .Sleeping, actor_kind = .System, reason = "t"})
	rp_container(e, "s2", "tok-two")
	rp_hub_start(t, e)
	testing.expect_value(t, rp_record(e).start_id, "s2")
	// The earlier start's id and token: the status read says s2, so refused.
	testing.expect(t, !rp_report(e, OWNER, "s1", "tok-one"), "earlier start refused")
	testing.expect_value(t, e.fake.calls[.Status], 1)
	// The earlier token under the current id: the verifier does not match.
	testing.expect(t, !rp_report(e, OWNER, "s2", "tok-one"), "earlier token refused")
	rec := rp_record(e)
	testing.expect(t, rec.state == .Starting && rec.start_id == "s2", "untouched")
}

@(test)
test_report_another_bridge_local_bridge_no_token_wrong_start_refused_alike :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := rp_env(t)
	defer rp_env_destroy(e)
	rp_container(e, "s1", "tok-one")
	rp_hub_start(t, e)
	// Another owner's remote bridge, with its own start.
	OTHER :: domain.User_ID("usr_other")
	q := fmt.tprintf("INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('brg_o', '%s', 'box', 'https://hub', 'offline', 'h', 't', 't');", string(OTHER))
	testing.expect(t, sqlite.exec(&e.f.conn, q), "insert other bridge")
	testing.expect_value(t, on_enrolled(&e.f.svc, OTHER, "brg_o").code, domain.Error_Code.None)
	e.fake.other_start_id, e.fake.other_token = "o1", "tok-other"
	other, _, _ := iface.remote_bridge_get(&e.f.repo, OTHER)
	_, _ = iface.remote_bridge_set_start(&e.f.repo, domain.Remote_Bridge_Start_Answer{owner_user_id = OTHER, start_id = "o1", boot_verifier = rp_verifier("tok-other"), guard = .Status_Read, version = other.state_version})
	cases := []struct {owner: domain.User_ID, start_id, token: string}{
		{OTHER, "s1", "tok-one"},       // our token against another bridge
		{OTHER, "o1", "tok-one"},       // another bridge's start, our token
		{OWNER, "o1", "tok-other"},     // another bridge's start and token against ours
		{"usr_local", "s1", "tok-one"}, // an owner with only a local bridge (no record)
		{OWNER, "s1", ""},              // no token
		{OWNER, "", "tok-one"},         // no start id
		{OWNER, "s9", "tok-one"},       // wrong start id
		{OWNER, "s1", "tok-one-x"},     // wrong token
		{"", "s1", "tok-one"},          // no owner
	}
	for c in cases {
		testing.expectf(t, !rp_report(e, c.owner, c.start_id, c.token), "refused: %s %s", c.owner, c.start_id)
	}
	testing.expect_value(t, rp_record(e).state, domain.Remote_Bridge_State.Starting)
	o, _, _ := iface.remote_bridge_get(&e.f.repo, OTHER)
	testing.expect_value(t, o.state, domain.Remote_Bridge_State.Sleeping)
	_, local_found, _ := iface.remote_bridge_get(&e.f.repo, "usr_local")
	testing.expect(t, !local_found, "no record created for an unauthenticated caller")
	// A disabled record (a bridge switched off) is refused even with the right token.
	_, _ = transition(&e.f.svc, Transition_Request{owner = OWNER, to = .Disabled, actor_kind = .User, reason = "off"})
	testing.expect(t, !rp_report(e, OWNER, "s1", "tok-one"), "disabled refused")
}

@(test)
test_report_unknown_start_id_status_reads_at_most_1_per_10s_and_6_per_minute :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := rp_env(t)
	defer rp_env_destroy(e)
	rp_container(e, "s1", "tok-one")
	rp_hub_start(t, e)
	at :: proc(e: ^Rp_Env, sec: int) {e.f.now = fmt.tprintf("2026-12-22T08:%02d:%02dZ", sec / 60, sec % 60)}
	reads :: proc(e: ^Rp_Env) -> int {return e.fake.calls[.Status]}
	// Each report names an unknown start: one read, then none for 10 s.
	at(e, 0)
	testing.expect(t, !rp_report(e, OWNER, "x0", "tok"), "refused")
	testing.expect_value(t, reads(e), 1)
	at(e, 5)
	for _ in 0 ..< 20 do _ = rp_report(e, OWNER, "x1", "tok")
	testing.expect_value(t, reads(e), 1)
	at(e, 9)
	_ = rp_report(e, OWNER, "x1", "tok")
	testing.expect_value(t, reads(e), 1)
	// Every 10 s one more, up to 6 in the minute.
	for sec in ([]int{10, 20, 30, 40, 50}) {
		at(e, sec)
		_ = rp_report(e, OWNER, "x2", "tok")
		_ = rp_report(e, OWNER, "x3", "tok")
	}
	testing.expect_value(t, reads(e), 6)
	// Six reads in the minute: nothing more before the oldest leaves the window.
	at(e, 59)
	_ = rp_report(e, OWNER, "x4", "tok")
	testing.expect_value(t, reads(e), 6)
	// The shared reader: another purpose is limited by the same budget.
	_, ok, limited := read_status(&e.f.svc, OWNER, &e.w, .Monitor)
	testing.expect(t, !ok && limited, "monitor shares the limit")
	testing.expect_value(t, reads(e), 6)
	// A minute after the first read the window has room again.
	at(e, 60)
	_ = rp_report(e, OWNER, "x5", "tok")
	testing.expect_value(t, reads(e), 7)
	// A right report over the limit is refused (the common answer), and then accepted
	// once a read is allowed again.
	rp_container(e, "roll-3", "tok-roll")
	at(e, 65)
	testing.expect(t, !rp_report(e, OWNER, "roll-3", "tok-roll"), "over the limit: refused")
	testing.expect_value(t, reads(e), 7)
	at(e, 70)
	testing.expect(t, rp_report(e, OWNER, "roll-3", "tok-roll"), "accepted when a read is allowed")
	testing.expect_value(t, reads(e), 8)
}

@(test)
test_status_reads_limit_is_per_owner :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := rp_env(t)
	defer rp_env_destroy(e)
	_, ok, limited := read_status(&e.f.svc, OWNER, &e.w, .Monitor)
	testing.expect(t, ok && !limited, "first read")
	_, _, limited = read_status(&e.f.svc, OWNER, &e.w, .Report)
	testing.expect(t, limited, "same owner limited")
	_, ok, limited = read_status(&e.f.svc, "usr_other", &e.w, .Report)
	testing.expect(t, ok && !limited, "another owner has its own budget")
}

@(test)
test_verifier_cleared_on_disabled_and_needs_reenroll :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := rp_env(t)
	defer rp_env_destroy(e)
	svc := &e.f.svc
	rp_container(e, "s1", "tok-one")
	rp_hub_start(t, e)
	// Kept through sleeping (a crash-looping container reports before its hello).
	_, _ = transition(svc, Transition_Request{owner = OWNER, to = .Sleeping, actor_kind = .System, reason = "t"})
	rec := rp_record(e)
	testing.expect(t, rec.state == .Sleeping && rec.start_id == "s1" && rec.boot_verifier != "", "kept through sleeping")
	// needs_reenroll clears.
	_ = mark_needs_reenroll(svc, "brg_r", "token_family_revoked")
	rec = rp_record(e)
	testing.expect(t, rec.state == .Needs_Reenroll && rec.start_id == "" && rec.boot_verifier == "", "cleared on needs_reenroll")
	// A status read cannot store onto an inactive record.
	stored, _ := iface.remote_bridge_set_start(&e.f.repo, domain.Remote_Bridge_Start_Answer{owner_user_id = OWNER, start_id = "s1", boot_verifier = "v", guard = .Status_Read, version = rec.state_version})
	testing.expect(t, !stored, "not stored on needs_reenroll")
	// Re-enrolled, a new start; disabled clears.
	testing.expect_value(t, on_enrolled(svc, OWNER, "brg_r").code, domain.Error_Code.None)
	rp_container(e, "s2", "tok-two")
	rp_hub_start(t, e)
	testing.expect_value(t, rp_record(e).start_id, "s2")
	testing.expect_value(t, disable(svc, OWNER, &e.w, Disable_Deps{}, "usr_remote").code, domain.Error_Code.None)
	rec = rp_record(e)
	testing.expect(t, rec.state == .Disabled && rec.start_id == "" && rec.boot_verifier == "", "cleared on disabled")
}

@(test)
test_boot_verifier_compare :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	v := rp_verifier("tok")
	testing.expect(t, boot_verifier_matches("tok", v), "match")
	testing.expect(t, boot_verifier_matches("tok", strings.to_upper(v, context.temp_allocator)), "hex case does not matter")
	testing.expect(t, !boot_verifier_matches("tok2", v), "other token")
	testing.expect(t, !boot_verifier_matches("tok", ""), "empty verifier")
	testing.expect(t, !boot_verifier_matches("tok", v[:62]), "short verifier")
	testing.expect(t, !boot_verifier_matches("tok", strings.concatenate({v[:62], "zz"}, context.temp_allocator)), "not hex")
}
