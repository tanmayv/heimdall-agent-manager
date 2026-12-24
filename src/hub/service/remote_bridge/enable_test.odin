package remote_bridge

// C6.1: the enrol ticket signer (against the Worker's shared fixture and its rules,
// deploy/cloudflare/src/core/ticket.ts) and Enable's order of checks.

import "core:crypto/ecdsa"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import httpc "odin_test:lib/httpc"

@(private = "file")
TICKET_FIXTURE :: #load("../../../../tests/fixtures/enrol_ticket.json", string)

@(private = "file")
Ticket_Fixture :: struct {
	domain:          string,
	public_key:      string,
	private_key_jwk: struct {d: string},
	now_ms:          i64,
	payload:         struct {aud, owner, bridge_slot, nonce: string, v, exp: i64},
	ticket:          string,
}

@(private = "file")
ticket_fixture :: proc(t: ^testing.T) -> Ticket_Fixture {
	f: Ticket_Fixture
	err := json.unmarshal_string(TICKET_FIXTURE, &f, json.Specification.JSON, context.temp_allocator)
	testing.expect(t, err == nil && f.public_key != "" && f.ticket != "", "the Worker's ticket fixture parses")
	return f
}

@(private = "file")
b64url_decode :: proc(s: string) -> ([]byte, bool) {
	for c in transmute([]u8)s do if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') do return nil, false
	padded := s
	switch len(s) % 4 {
	case 1: return nil, false
	case 2: padded = strings.concatenate({s, "=="}, context.temp_allocator)
	case 3: padded = strings.concatenate({s, "="}, context.temp_allocator)
	}
	out, err := base64.decode(padded, base64.DEC_URL_TABLE, allocator = context.temp_allocator)
	return out, err == nil
}

// ticket_check mirrors the Worker's verifyTicket (deploy/cloudflare/src/core/ticket.ts)
// rule for rule: two parts, a 64-byte raw signature over DOMAIN "." payload_b64 with
// the raw P-256 public key, v = 1, aud equal, owner/bridge_slot/nonce alphabets and
// lengths, and now < exp <= now + 600.
@(private = "file")
ticket_check :: proc(ticket, public_key_b64, aud: string, now_ms: i64) -> (owner, nonce: string, exp: i64, ok: bool) {
	if len(ticket) > 2048 do return
	parts := strings.split(ticket, ".", context.temp_allocator)
	if len(parts) != 2 do return
	sig, sig_ok := b64url_decode(parts[1])
	payload, p_ok := b64url_decode(parts[0])
	raw_pub, pub_ok := b64url_decode(public_key_b64)
	if !sig_ok || len(sig) != 64 || !p_ok || !pub_ok || len(raw_pub) != 65 || raw_pub[0] != 4 do return
	pub: ecdsa.Public_Key
	if !ecdsa.public_key_set_bytes(&pub, .SECP256R1, raw_pub) do return
	msg := strings.concatenate({"heimdall-enrol-ticket-v1.", parts[0]}, context.temp_allocator)
	if !ecdsa.verify_raw(&pub, .SHA256, transmute([]byte)msg, sig) do return
	p: struct {v: json.Value, aud, owner, bridge_slot, nonce: string, exp: json.Value}
	if json.unmarshal(payload, &p, json.Specification.JSON, context.temp_allocator) != nil do return
	v, v_is := p.v.(json.Integer)
	e, e_is := p.exp.(json.Integer)
	if !v_is || v != 1 || p.aud != aud || !e_is do return
	alpha :: proc(s: string, lo, hi: int) -> bool {
		if len(s) < lo || len(s) > hi do return false
		for c in transmute([]u8)s do if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') do return false
		return true
	}
	if !alpha(p.owner, 1, 128) || !alpha(p.bridge_slot, 1, 64) || !alpha(p.nonce, 16, 64) do return
	now := now_ms / 1000
	if i64(e) <= now || i64(e) > now + 600 do return
	return p.owner, p.nonce, i64(e), true
}

// pkcs8_pem wraps the fixture's P-256 scalar as a PKCS#8 PEM, optionally with the
// RFC 5915 [1] public key (what `openssl genpkey` writes; long-form DER length).
@(private = "file")
pkcs8_pem :: proc(d: []byte, public_point: []byte = nil) -> string {
	ec := make([dynamic]byte, context.temp_allocator)
	append(&ec, 0x02, 0x01, 0x01, 0x04, 0x20)
	append(&ec, ..d)
	if len(public_point) == 65 {
		append(&ec, 0xa1, 0x44, 0x03, 0x42, 0x00)
		append(&ec, ..public_point)
	}
	body := make([dynamic]byte, context.temp_allocator)
	append(&body, 0x02, 0x01, 0x00, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07)
	append(&body, 0x04, byte(len(ec) + 2), 0x30, byte(len(ec)))
	append(&body, ..ec[:])
	der := make([dynamic]byte, context.temp_allocator)
	if len(body) < 128 {
		append(&der, 0x30, byte(len(body)))
	} else {
		append(&der, 0x30, 0x81, byte(len(body)))
	}
	append(&der, ..body[:])
	b64 := base64.encode(der[:], allocator = context.temp_allocator)
	return strings.concatenate({"-----BEGIN PRIVATE KEY-----\n", b64[:64], "\n", b64[64:], "\n-----END PRIVATE KEY-----\n"}, context.temp_allocator)
}

@(private = "file")
fixture_signer :: proc(t: ^testing.T, tf: Ticket_Fixture, with_public := false) -> Ticket_Signer {
	d, d_ok := b64url_decode(tf.private_key_jwk.d)
	pub, _ := b64url_decode(tf.public_key)
	testing.expect(t, d_ok && len(d) == 32, "fixture scalar")
	s: Ticket_Signer
	ok, msg := ticket_signer_init(&s, pkcs8_pem(d, pub if with_public else nil), strings.concatenate({tf.payload.aud, "/"}, context.temp_allocator))
	testing.expect(t, ok, msg)
	return s
}

@(test)
test_ticket_verifies_against_the_worker_fixture :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	tf := ticket_fixture(t)
	testing.expect_value(t, tf.domain, TICKET_DOMAIN)
	// The rules this test applies accept the Worker's own fixture ticket...
	owner, nonce, exp, ok := ticket_check(tf.ticket, tf.public_key, tf.payload.aud, tf.now_ms)
	testing.expect(t, ok && owner == tf.payload.owner && nonce == tf.payload.nonce && exp == tf.payload.exp, "the fixture ticket verifies")
	for with_public in ([]bool{false, true}) {
		s := fixture_signer(t, tf, with_public)
		defer ticket_signer_destroy(&s)
		// ...the hub's key from the PKCS#8 PEM is the fixture's public key...
		testing.expect(t, s.configured, "configured with a key and a Worker URL")
		testing.expect_value(t, s.public_key, tf.public_key)
		testing.expect_value(t, s.audience, tf.payload.aud)
		// ...and a hub-minted ticket verifies under the same rules.
		tk, minted := mint_ticket(&s, tf.payload.owner, tf.now_ms / 1000)
		testing.expect(t, minted, "minted")
		o, n, e, vok := ticket_check(tk.ticket, tf.public_key, tf.payload.aud, tf.now_ms)
		testing.expect(t, vok, "a hub-minted ticket verifies against the Worker's rules and the fixture key")
		testing.expect(t, o == tf.payload.owner && n == tk.nonce && e == tf.now_ms / 1000 + TICKET_TTL_S, "owner, nonce and exp = now + TICKET_TTL_S (within the Worker's 600 s)")
		testing.expect(t, len(tk.nonce) == 32, "a 32-character nonce")
		payload, _ := b64url_decode(strings.split(tk.ticket, ".", context.temp_allocator)[0])
		testing.expect(t, strings.contains(string(payload), `"bridge_slot":"default"`) && strings.has_prefix(string(payload), `{"v":1,"aud":"`), string(payload))
		// Refused by the Worker's rules: another audience, expired, another key.
		_, _, _, other_aud := ticket_check(tk.ticket, tf.public_key, "https://other.example.workers.dev", tf.now_ms)
		_, _, _, expired := ticket_check(tk.ticket, tf.public_key, tf.payload.aud, tf.now_ms + 601_000)
		testing.expect(t, !other_aud && !expired, "audience and expiry are bound")
		tk2, _ := mint_ticket(&s, tf.payload.owner, tf.now_ms / 1000)
		testing.expect(t, tk2.nonce != tk.nonce, "every ticket has a fresh nonce")
		_, bad_owner := mint_ticket(&s, "usr bad", tf.now_ms / 1000)
		testing.expect(t, !bad_owner, "an owner outside the Worker's alphabet is refused")
	}
}

@(test)
test_ticket_signer_config :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	tf := ticket_fixture(t)
	d, _ := b64url_decode(tf.private_key_jwk.d)
	s: Ticket_Signer
	ok, _ := ticket_signer_init(&s, "", "https://rb.example.workers.dev")
	testing.expect(t, ok && !s.configured, "no key: unconfigured, the hub starts")
	ok, _ = ticket_signer_init(&s, pkcs8_pem(d), "")
	testing.expect(t, ok && !s.configured, "no Worker URL: no audience, unconfigured")
	ticket_signer_destroy(&s)
	ok, _ = ticket_signer_init(&s, pkcs8_pem(d), "http://rb.example.workers.dev")
	testing.expect(t, ok && !s.configured, "plain http to a non-loopback Worker: unconfigured")
	ticket_signer_destroy(&s)
	ok, _ = ticket_signer_init(&s, pkcs8_pem(d), "http://127.0.0.1:8787/x")
	testing.expect(t, ok && s.configured && s.audience == "http://127.0.0.1:8787", s.audience)
	ticket_signer_destroy(&s)
	// Malformed keys refuse the start; the message never carries key material.
	ed25519 := "-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VwBCIEIK4Oiu1heDT5BRGxNS7oET13cKlrevdBGCdkirs+TQak\n-----END PRIVATE KEY-----"
	sec1 := strings.concatenate({"-----BEGIN EC PRIVATE KEY-----\nAAAA\n-----END EC PRIVATE KEY-----"}, context.temp_allocator)
	for bad in ([]string{"not a pem", ed25519, sec1, "-----BEGIN PRIVATE KEY-----\n!!!!\n-----END PRIVATE KEY-----"}) {
		bok, bmsg := ticket_signer_init(&s, bad, "https://rb.example.workers.dev")
		testing.expect(t, !bok && !s.configured && strings.contains(bmsg, "HEIMDALL_REMOTE_TICKET_KEY_FILE"), bmsg)
		testing.expect(t, !strings.contains(bmsg, "MC4CAQ"), "no key material in the message")
	}
}

// ── Enable ──────────────────────────────────────────────────────────────────

@(private = "file")
En_Worker :: struct {
	status: int,
	paths:  [dynamic]string,
}

@(private = "file")
en_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	w := (^En_Worker)(ctx)
	append(&w.paths, strings.join(req.path, "/", context.temp_allocator))
	return w.status, `{"state":"stopped"}`, true, .None
}

@(private = "file")
en_no_sleep :: proc(ctx: rawptr, ms: int) {}

@(private = "file")
En_Env :: struct {
	f:        ^Fixture,
	tf:       Ticket_Fixture,
	signer:   Ticket_Signer,
	fake:     En_Worker,
	w:        Worker_Client,
	recovery: bool,
	refusal:  string, // admission reason; "" admits
}

@(private = "file")
en_recovery :: proc(ctx: rawptr, owner: domain.User_ID) -> (bool, domain.Domain_Error) {
	return (^En_Env)(ctx).recovery, {}
}

@(private = "file")
en_admission :: proc(ctx: rawptr, owner: domain.User_ID) -> Admission {
	e := (^En_Env)(ctx)
	return {ok = e.refusal == "", reason = e.refusal}
}

@(private = "file")
en_env :: proc(t: ^testing.T) -> ^En_Env {
	e := new(En_Env, context.temp_allocator)
	e.f = fixture(t)
	e.f.now = "2026-12-22T08:00:00Z"
	e.tf = ticket_fixture(t)
	e.signer = fixture_signer(t, e.tf)
	e.fake.status = 200
	e.w = new_worker_client(e.tf.payload.aud, "hubkey-0123456789abcdef0123456789abcdef")
	e.w.send, e.w.send_ctx, e.w.sleep = en_send, &e.fake, en_no_sleep
	e.recovery = true
	with_admission_check(&e.f.svc, en_admission, e)
	return e
}

@(private = "file")
en_env_destroy :: proc(e: ^En_Env) {
	enable_state_destroy(&e.f.svc)
	ticket_signer_destroy(&e.signer)
	worker_client_destroy(&e.w)
	sqlite.close(&e.f.conn)
}

@(private = "file")
en_enable :: proc(e: ^En_Env) -> (Enable_Result, domain.Domain_Error) {
	return enable(&e.f.svc, OWNER, &e.w, &e.signer, Enable_Deps{ctx = e, recovery_ok = en_recovery})
}

@(private = "file")
en_reason :: proc(err: domain.Domain_Error) -> string {
	return err.cause
}

@(private = "file")
en_add_bridge :: proc(t: ^testing.T, e: ^En_Env, bridge_id: string) {
	q := fmt.tprintf("INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('%s', '%s', 'box', 'https://hub', 'offline', 'h', 't', 't');", bridge_id, string(OWNER))
	testing.expect(t, sqlite.exec(&e.f.conn, q), "insert bridge")
}

// The first Enable for an owner with no record creates it and mints; the ticket
// verifies against the Worker's rules; the marker is recorded; the container is
// destroyed first.
@(test)
test_enable_first_enable_creates_the_record_destroys_first_and_mints :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := en_env(t)
	defer en_env_destroy(e)
	_, found, _ := remote_bridge_get_for_test(e)
	testing.expect(t, !found, "no record yet")
	res, err := en_enable(e)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect(t, len(e.fake.paths) == 1 && e.fake.paths[0] == "v1/u/usr_remote/destroy", "the Worker destroy ran first")
	now_ms, _ := platform.rfc3339_to_unix_ms(e.f.now)
	owner, nonce, exp, ok := ticket_check(res.ticket, e.tf.public_key, e.tf.payload.aud, now_ms)
	testing.expect(t, ok && owner == string(OWNER) && nonce == res.nonce && exp == now_ms / 1000 + TICKET_TTL_S, "the ticket verifies against the Worker's rules")
	testing.expect(t, res.bridge_slot == "default" && res.attach_bridge_id == "" && res.expires_at == "2026-12-22T08:09:00Z", res.expires_at)
	rec, found2, _ := remote_bridge_get_for_test(e)
	testing.expect(t, found2 && rec.state == .Disabled, "the record was created disabled")
	testing.expect(t, rec.enrol_nonce == res.nonce && rec.enrol_expires_at == res.expires_at, "the enrolment marker is recorded")
	// A re-enable names the record's bridge and replaces the marker; an enrolment
	// (any transition) clears it.
	en_add_bridge(t, e, "brg_r")
	testing.expect_value(t, on_enrolled(&e.f.svc, OWNER, "brg_r").code, domain.Error_Code.None)
	rec, _, _ = remote_bridge_get_for_test(e)
	testing.expect(t, rec.enrol_nonce == "" && rec.enrol_expires_at == "", "the enrolment cleared the marker")
}

@(private = "file")
remote_bridge_get_for_test :: proc(e: ^En_Env) -> (domain.Remote_Bridge, bool, domain.Domain_Error) {
	return iface.remote_bridge_get(&e.f.repo, OWNER)
}

// Every refusal is decided before anything is destroyed (plan rev 4 §3.1 "(0)").
@(test)
test_enable_refusals_destroy_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := en_env(t)
	defer en_env_destroy(e)
	// enable refused without an approved recovery device at the current epoch
	e.recovery = false
	_, err := en_enable(e)
	testing.expect_value(t, en_reason(err), ENABLE_RECOVERY_REQUIRED)
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	e.recovery = true
	// enable is refused while admission says paused or limit_reached (fake hook)
	for reason in ([]string{ADMISSION_PAUSED, ADMISSION_LIMIT_REACHED}) {
		e.refusal = reason
		_, aerr := en_enable(e)
		testing.expect_value(t, en_reason(aerr), reason)
	}
	// user_stop is not an Enable refusal (the owner is acting; Enable starts nothing).
	e.refusal = ADMISSION_USER_STOP
	_, uerr := en_enable(e)
	testing.expect_value(t, uerr.code, domain.Error_Code.None)
	e.refusal = ""
	testing.expect_value(t, len(e.fake.paths), 1) // only the admitted call destroyed
	clear(&e.fake.paths)
	// enable on an active bridge is refused and destroys nothing
	en_add_bridge(t, e, "brg_r")
	testing.expect_value(t, on_enrolled(&e.f.svc, OWNER, "brg_r").code, domain.Error_Code.None)
	_, active := en_enable(e)
	testing.expect_value(t, en_reason(active), ENABLE_ALREADY_ENABLED)
	// not configured: no signer key, or no Worker
	ticket_signer_destroy(&e.signer)
	_, nc := enable(&e.f.svc, "usr_other", &e.w, &e.signer, Enable_Deps{ctx = e, recovery_ok = en_recovery})
	testing.expect_value(t, en_reason(nc), ENABLE_NOT_CONFIGURED)
	testing.expect_value(t, len(e.fake.paths), 0)
}

// needs_reenroll (Set up again) and disabled-with-a-bridge (re-enable) answer the
// record's bridge_id to attach to; the rate limit holds after 5 in an hour; a Worker
// outage on the destroy refuses without a ticket or marker.
@(test)
test_enable_attach_rate_limit_and_worker_outage :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := en_env(t)
	defer en_env_destroy(e)
	en_add_bridge(t, e, "brg_r")
	testing.expect_value(t, on_enrolled(&e.f.svc, OWNER, "brg_r").code, domain.Error_Code.None)
	testing.expect_value(t, mark_needs_reenroll(&e.f.svc, "brg_r", "test").code, domain.Error_Code.None)
	res, err := en_enable(e)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, res.attach_bridge_id, "brg_r")
	e.fake.status = 503
	_, outage := en_enable(e)
	testing.expect_value(t, en_reason(outage), ENABLE_WORKER_UNAVAILABLE)
	rec, _, _ := remote_bridge_get_for_test(e)
	testing.expect_value(t, rec.enrol_nonce, res.nonce) // the earlier marker is untouched
	e.fake.status = 200
	for _ in 0 ..< 3 {
		_, ok := en_enable(e)
		testing.expect_value(t, ok.code, domain.Error_Code.None)
	}
	clear(&e.fake.paths)
	_, limited := en_enable(e)
	testing.expect_value(t, en_reason(limited), ENABLE_RATE_LIMITED)
	testing.expect_value(t, len(e.fake.paths), 0)
	e.f.now = "2026-12-22T09:00:01Z" // an hour later
	_, later := en_enable(e)
	testing.expect_value(t, later.code, domain.Error_Code.None)
}

// Hobbyist gate: a free account's Enable is refused with the plan cause before the
// recovery check, destroys nothing and mints nothing; a Hobbyist account is unchanged.
@(test)
test_enable_plan_gate_free_refused_hobbyist_unchanged :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := en_env(t)
	defer en_env_destroy(e)
	plan := Plan_Fake{label = "Free"}
	with_plan_fake(&e.f.svc, &plan)
	e.recovery = false // the plan is decided first
	_, err := en_enable(e)
	testing.expect_value(t, err.code, domain.Error_Code.Plan_Limit_Reached)
	testing.expect_value(t, en_reason(err), ADMISSION_PLAN_REQUIRED)
	testing.expect_value(t, len(e.fake.paths), 0)
	rec, found, _ := iface.remote_bridge_get(&e.f.repo, OWNER)
	testing.expect(t, !found || rec.enrol_nonce == "", "no enrolment marker")
	plan.cloud_bridge = true
	e.recovery = true
	res, ok := en_enable(e)
	testing.expect_value(t, ok.code, domain.Error_Code.None)
	testing.expect(t, res.ticket != "", "a Hobbyist account gets its ticket")
	testing.expect_value(t, len(e.fake.paths), 1)
}

// C5.4: Enable is refused while the hub's kill switch is on (the real switch row, not
// the admission fake), and destroys nothing; resumed, it proceeds.
@(test)
test_enable_is_refused_while_paused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := en_env(t)
	defer en_env_destroy(e)
	testing.expect_value(t, set_hub_paused(&e.f.svc, true, "operator").code, domain.Error_Code.None)
	_, err := en_enable(e)
	testing.expect_value(t, en_reason(err), ADMISSION_PAUSED)
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	testing.expect_value(t, len(e.fake.paths), 0)
	testing.expect_value(t, set_hub_paused(&e.f.svc, false, "operator").code, domain.Error_Code.None)
	_, ok := en_enable(e)
	testing.expect_value(t, ok.code, domain.Error_Code.None)
}

// C5.4 review: the per-account pause refuses Enable too, for a disabled record, a
// needs_reenroll record and an account with no record yet.
@(test)
test_enable_is_refused_while_the_account_is_paused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := en_env(t)
	defer en_env_destroy(e)
	// No record yet: paused ahead of the first Enable.
	_, perr := pause_owner(&e.f.svc, OWNER, &e.w, "operator")
	testing.expect_value(t, perr.code, domain.Error_Code.None)
	_, err := en_enable(e)
	testing.expect_value(t, en_reason(err), ADMISSION_PAUSED)
	testing.expect_value(t, len(e.fake.paths), 0)
	// needs_reenroll (Set up again) and disabled with a bridge (re-enable).
	en_add_bridge(t, e, "brg_p")
	testing.expect_value(t, on_enrolled(&e.f.svc, OWNER, "brg_p").code, domain.Error_Code.None)
	for to in ([]domain.Remote_Bridge_State{.Needs_Reenroll, .Disabled}) { // sleeping -> needs_reenroll -> disabled
		_, terr := transition(&e.f.svc, {owner = OWNER, to = to, reason = "test", actor_kind = .System})
		testing.expect_value(t, terr.code, domain.Error_Code.None)
		_, eerr := en_enable(e)
		testing.expectf(t, en_reason(eerr) == ADMISSION_PAUSED, "%v: refused (%s)", to, en_reason(eerr))
	}
	testing.expect_value(t, len(e.fake.paths), 0)
	cleared, _ := resume_owner(&e.f.svc, OWNER, "operator")
	testing.expect(t, cleared, "resumed")
	_, ok := en_enable(e)
	testing.expect_value(t, ok.code, domain.Error_Code.None)
}
