// Enable (C6.1; plan docs/plans/c6-settings-onboarding-increments.md §3.1-§3.2): the
// hub half of the browser-drawn pairing that turns the owner's cloud bridge on (first
// enable, re-enable after a disable, or Set up again from needs_reenroll).
//
// Order (plan rev 4 §3.1 "(0)"): EVERY refusal is decided before anything is
// destroyed, so a refused call has no side effect:
//   not_configured   the Worker client or the ticket signer is not configured
//   already_enabled  the record is sleeping, starting, connected or draining
//   plan_required    the owner's plan lacks the cloud bridge (Hobbyist; 402 with the
//                    plan-limit details, admission.odin plan_refusal)
//   recovery_required REQ-CLD-13: no approved recovery device wrapped at the current
//                    epoch (vault_directory.has_current_recovery_wrap, via deps)
//   paused, limit_reached  admission (C4.1's hook; user_stop is ignored here: the owner
//                    is acting, and Enable starts nothing)
//   rate_limited     more than ENABLE_RATE_LIMIT calls in the last hour
// then (1) worker_destroy for the owner (idempotent: clears a container from an
// earlier or cancelled attempt, or a needs_reenroll one); (2) mint a one-time enrol
// ticket; (3) record the enrolment marker (migration 402) under the version read at
// the start. The first Enable for an owner with no record creates it (get).
//
// Milestone 2 (not built here): the expiry pass, takeover/cancel (enrolment_in_progress),
// the destroy_pending retry, revoke_pending detection and the last-recovery revoke
// guard. Until then a new Enable simply replaces the marker.
package remote_bridge

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

// Refusal reasons (details.reason and cause of the error; the panel maps them).
ENABLE_NOT_CONFIGURED :: "not_configured"
ENABLE_ALREADY_ENABLED :: "already_enabled"
ENABLE_RECOVERY_REQUIRED :: "recovery_required"
ENABLE_RATE_LIMITED :: "rate_limited"
ENABLE_WORKER_UNAVAILABLE :: "worker_unavailable"

ENABLE_RATE_LIMIT :: 5
ENABLE_RATE_WINDOW_MS :: 3_600_000

// Enable_Deps are the checks Enable needs from services this package must not import.
Enable_Deps :: struct {
	ctx:         rawptr,
	// REQ-CLD-13: an approved recovery device with a wrap at the current epoch. nil
	// refuses (fail closed).
	recovery_ok: proc(ctx: rawptr, owner: domain.User_ID) -> (bool, domain.Domain_Error),
}

Enable_Result :: struct {
	ticket:           string, // a bearer credential for one enrolment: never logged
	nonce:            string,
	bridge_slot:      string,
	attach_bridge_id: string, // the record's bridge_id ('' for a first enrolment)
	expires_at:       string, // RFC 3339
}

// enable_refusal is an Enable refusal: the reason is both details.reason and cause.
enable_refusal :: proc(code: domain.Error_Code, reason, message: string) -> domain.Domain_Error {
	e := domain.vault_reason_error(code, reason, message)
	e.cause = reason
	return e
}

enable :: proc(svc: ^Service, owner: domain.User_ID, worker: ^Worker_Client, signer: ^Ticket_Signer, deps: Enable_Deps) -> (Enable_Result, domain.Domain_Error) {
	if owner == "" do return {}, domain.domain_error(.Unauthenticated, "no owner")
	if worker == nil || !worker.enabled || signer == nil || !signer.configured {
		return {}, enable_refusal(.Conflict, ENABLE_NOT_CONFIGURED, "cloud bridges are not configured on this hub")
	}
	cur, err := get(svc, owner)
	if err.code != .None do return {}, err
	if is_active(cur.state) do return {}, enable_refusal(.Conflict, ENABLE_ALREADY_ENABLED, "the cloud bridge is already on")
	// The plan first: a free account is told to upgrade, not to add a recovery key.
	allowed, perr := plan_allows(svc, owner)
	if perr.code != .None do return {}, perr
	if !allowed do return {}, plan_refusal(svc, owner)
	recovery := false
	if deps.recovery_ok != nil {
		ok, rerr := deps.recovery_ok(deps.ctx, owner)
		if rerr.code != .None do return {}, rerr
		recovery = ok
	}
	if !recovery do return {}, enable_refusal(.Conflict, ENABLE_RECOVERY_REQUIRED, "add a recovery key before turning on a cloud bridge")
	adm, aerr := admission(svc, owner)
	if aerr.code != .None do return {}, aerr
	if !adm.ok && adm.reason != ADMISSION_USER_STOP {
		return {}, enable_refusal(.Conflict, adm.reason, "cloud bridges cannot be turned on right now")
	}
	if !enable_rate_take(svc, owner) {
		return {}, enable_refusal(.Rate_Limited, ENABLE_RATE_LIMITED, "too many attempts to turn on the cloud bridge; try again later")
	}

	// (1) Clear any container left from an earlier attempt or a needs_reenroll bridge.
	if _, wres := worker_destroy(worker, string(owner)); wres.err != .None {
		return {}, enable_refusal(.Provider_Unavailable, ENABLE_WORKER_UNAVAILABLE, "the cloud bridge service could not be reached; try again")
	}
	// (2) The ticket.
	now_ms, now_ok := platform.rfc3339_to_unix_ms(platform.clock_now(svc.clock))
	if !now_ok do return {}, domain.domain_error(.Internal_Error, "the hub clock could not be read")
	tk, minted := mint_ticket(signer, string(owner), now_ms / 1000)
	if !minted do return {}, domain.domain_error(.Internal_Error, "the enrol ticket could not be signed")
	expires_at := platform.format_rfc3339_utc(time.unix(tk.exp, 0))
	// (3) The marker, under the version this call decided on.
	set, merr := iface.remote_bridge_set_enrol_marker(svc.repo, owner, tk.nonce, expires_at, cur.state_version)
	if merr.code != .None do return {}, merr
	if !set do return {}, domain.domain_error(.Conflict, "the cloud bridge changed; reload and retry")
	return Enable_Result{
		ticket = tk.ticket, nonce = tk.nonce, bridge_slot = TICKET_BRIDGE_SLOT,
		attach_bridge_id = cur.bridge_id, expires_at = expires_at,
	}, {}
}

// enable_rate_take records one Enable for owner unless ENABLE_RATE_LIMIT were made in
// the last hour (then false, nothing recorded). Heap-owned map, guarded by enable_mu.
@(private = "file")
enable_rate_take :: proc(svc: ^Service, owner: domain.User_ID) -> bool {
	now_ms, ok := platform.rfc3339_to_unix_ms(platform.clock_now(svc.clock))
	if !ok do return false
	sync.mutex_lock(&svc.enable_mu)
	defer sync.mutex_unlock(&svc.enable_mu)
	heap := runtime.heap_allocator()
	if svc.enable_calls == nil do svc.enable_calls = make(map[string][dynamic]i64, heap)
	calls, found := &svc.enable_calls[string(owner)]
	if !found {
		key := strings.clone(string(owner), heap)
		svc.enable_calls[key] = make([dynamic]i64, heap)
		calls = &svc.enable_calls[key]
	}
	kept := 0
	for at in calls^ do if now_ms - at < ENABLE_RATE_WINDOW_MS {calls[kept] = at; kept += 1}
	resize(calls, kept)
	if kept >= ENABLE_RATE_LIMIT do return false
	append(calls, now_ms)
	return true
}

// enable_state_destroy frees the rate-limit state (tests; production keeps it for life).
enable_state_destroy :: proc(svc: ^Service) {
	sync.mutex_lock(&svc.enable_mu)
	defer sync.mutex_unlock(&svc.enable_mu)
	heap := runtime.heap_allocator()
	for k, v in svc.enable_calls {
		delete(v)
		delete(k, heap)
	}
	delete(svc.enable_calls)
	svc.enable_calls = nil
}

// ── Status read helpers (GET /api/v1/remote-bridge) ─────────────────────────

// record_failure_kind: the fixed kind of a failed start the record carries (sleeping
// or starting with last_error), '' otherwise. Never Worker text.
record_failure_kind :: proc(rec: domain.Remote_Bridge) -> string {
	#partial switch rec.state {
	case .Sleeping, .Starting:
		if rec.last_error != "" do return start_failure_of(rec.last_error)
	}
	return ""
}

// record_destroy_pending: disabled with a destroy last_error (disable keeps the Worker's
// failure there). The retry is milestone 2 (the expiry pass); the panel shows it.
record_destroy_pending :: proc(rec: domain.Remote_Bridge) -> bool {
	return rec.state == .Disabled && rec.last_error != ""
}

// start_status_name is the wire name of a Start_Status kind.
start_status_name :: proc(k: Start_Status_Kind) -> string {
	switch k {
	case .Off:            return "off"
	case .Reenroll:       return "reenroll"
	case .Not_Configured: return "not_configured"
	case .Draining:       return "draining"
	case .Ready:          return "ready"
	case .Starting:       return "starting"
	case .Start_Failed:   return "start_failed"
	case .Refused:        return "refused"
	}
	return ""
}

// enrol_marker_live: the record holds an Enable marker that has not expired. The
// remote approval commit of a record that is not active requires one (C6.1), so an
// approval after Disable (which clears it) or after it expired is refused.
enrol_marker_live :: proc(svc: ^Service, rec: domain.Remote_Bridge) -> bool {
	if rec.enrol_nonce == "" do return false
	now, now_ok := platform.rfc3339_to_unix_ms(platform.clock_now(svc.clock))
	exp, exp_ok := platform.rfc3339_to_unix_ms(rec.enrol_expires_at)
	return now_ok && exp_ok && now < exp
}

ENABLE_ENROLMENT_NOT_CURRENT :: "enrolment_not_current"
