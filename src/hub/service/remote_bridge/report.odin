// Undecryptable-state report (C3.2, plan docs/plans/c3-remote-bridge-runtime-increments.md
// §3.4). POST /api/v1/remote-bridge/report is unauthenticated by design: a container
// whose state does not decrypt has no credential left. What authenticates it is the
// boot token the Worker handed that start: the record stores the start id and the hex
// SHA-256 of its token (start.odin stores the hub's own starts; a status read supplies
// starts the hub did not make, i.e. enrolment and rollout restarts).
//
// Accepted only when ALL hold, else refused with one common answer:
//   reason is one of REPORT_REASONS; owner, start_id and boot_token are present and
//   bounded; the owner's record exists, names a bridge and is active; the report's
//   start_id is the stored one (or, when it is not, ONE rate-limited Worker status
//   read returns it, and its answer is stored first); SHA-256(boot_token) equals the
//   stored verifier, compared in constant time.
// On acceptance the record moves to needs_reenroll (audited with the reason), which
// clears the stored start (migration 397).
package remote_bridge

import "core:crypto"
import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

REPORT_REASON_STATE_UNDECRYPTABLE :: "state_undecryptable"
REPORT_REASON_UNLOCK_FAILED :: "unlock_failed"
REPORT_REASON_STATE_LOST :: "state_lost"     // the state store answered 410
REPORT_REASON_STATE_MISSING :: "state_missing" // 404 with no PAIR_* values

// The only reasons a report may carry; they are the audited reasons as-is.
REPORT_REASONS := [?]string{REPORT_REASON_STATE_UNDECRYPTABLE, REPORT_REASON_UNLOCK_FAILED, REPORT_REASON_STATE_LOST, REPORT_REASON_STATE_MISSING}

REPORT_MAX_OWNER :: 128
REPORT_MAX_START_ID :: 256
REPORT_MAX_BOOT_TOKEN :: 512

Report :: struct {
	owner:      domain.User_ID,
	start_id:   string,
	boot_token: string, // secret: never logged, stored or returned
	reason:     string,
}

// report_reason returns the fixed constant for reason (never the caller's string).
report_reason :: proc(reason: string) -> (string, bool) {
	for r in REPORT_REASONS do if r == reason do return r, true
	return "", false
}

// boot_verifier_matches compares SHA-256(boot_token) with a hex verifier in constant
// time (over the 32 digest bytes). A verifier that is not 64 hex digits never matches.
boot_verifier_matches :: proc(boot_token, verifier: string) -> bool {
	want: [sha2.DIGEST_SIZE_256]byte
	if len(verifier) != 2 * len(want) do return false
	if _, ok := hex.decode_into_buffer(transmute([]byte)verifier, want[:]); !ok do return false
	got: [sha2.DIGEST_SIZE_256]byte
	c: sha2.Context_256
	sha2.init_256(&c)
	sha2.update(&c, transmute([]byte)boot_token)
	sha2.final(&c, got[:])
	return crypto.compare_constant_time(got[:], want[:]) == 1
}

// report_undecryptable authenticates and applies one report. accepted=false is the
// common refusal (the caller must not tell refusals apart); err is only an internal
// failure while applying an accepted report.
report_undecryptable :: proc(svc: ^Service, worker: ^Worker_Client, r: Report) -> (accepted: bool, err: domain.Domain_Error) {
	reason, reason_ok := report_reason(r.reason)
	if !reason_ok do return false, {}
	if r.owner == "" || len(r.owner) > REPORT_MAX_OWNER do return false, {}
	if r.start_id == "" || len(r.start_id) > REPORT_MAX_START_ID do return false, {}
	if r.boot_token == "" || len(r.boot_token) > REPORT_MAX_BOOT_TOKEN do return false, {}
	// Never create a record for an unauthenticated caller: read, do not ensure.
	rec, found, gerr := iface.remote_bridge_get(svc.repo, r.owner)
	if gerr.code != .None || !found || !is_active(rec.state) || rec.bridge_id == "" do return false, {}
	start_id, verifier := rec.start_id, rec.boot_verifier
	if start_id != r.start_id {
		// A start the record does not hold (enrolment, rollout restart, or a stale
		// token): ask the Worker once, within the owner's shared limit.
		st, ok, limited := read_status(svc, r.owner, worker, .Report)
		if limited || !ok || st.start_id == "" do return false, {}
		stored, serr := iface.remote_bridge_set_start(svc.repo, domain.Remote_Bridge_Start_Answer{
			owner_user_id = r.owner, start_id = st.start_id, boot_verifier = st.boot_verifier,
			guard = .Status_Read, version = rec.state_version,
		})
		// The record moved since it was read: decide nothing on an old view.
		if serr.code != .None || !stored do return false, {}
		start_id, verifier = st.start_id, st.boot_verifier
		if start_id != r.start_id do return false, {}
	}
	if !boot_verifier_matches(r.boot_token, verifier) do return false, {}
	if terr := on_state_undecryptable(svc, rec.bridge_id, reason); terr.code != .None do return true, terr
	fmt.eprintfln("hub: remote bridge %s reported %s: needs_reenroll", rec.bridge_id, reason)
	return true, {}
}
