package http

// /api/v1/remote-bridge (C6.1; plan docs/plans/c6-settings-onboarding-increments.md
// §3.1): Settings > Remote bridge. Every route answers the signed-in owner's own record
// only (a user session: never a bridge, instance or MCP token), and takes no owner or
// bridge id from the request, so another owner's record cannot be named.
//
//   GET    /remote-bridge             status (creates the 'disabled' record on first use)
//   POST   /remote-bridge/enable      destroy any container, mint an enrol ticket, record
//                                     the marker -> {ticket, nonce, bridge_slot,
//                                     attach_bridge_id, expires_at}; refusals in
//                                     service/remote_bridge/enable.odin
//   POST   /remote-bridge/start       ensure_started(.Now); a Refused answer is a 409
//                                     whose cause is the admission reason
//   POST   /remote-bridge/wake        ensure_started(.After_Backoff) for an automatic
//                                     wake (P-cloud4 RC3: palette recall). Never clears
//                                     a hold; a Refused answer is a 409 like start
//   POST   /remote-bridge/disable     destroy, disabled, revoke tokens, retire the
//                                     identity (hub half deleted), delete the sealed
//                                     credential -> status
//   PUT    /remote-bridge/provider-credential   {provider, kind, aad, envelope}:
//                                     ciphertext only, the AAD bound to this owner and
//                                     provider claude (C3.3's checks); audited
//   DELETE /remote-bridge/provider-credential   audited
//   GET    /remote-bridge/usage       C5.1: {month, hours, limit_hours, percent,
//                                     active_leases, concurrency_cap, alerted} for the
//                                     current UTC month (plan c5-idle-limits §3.1)
//
// The enrol ticket is a one-use bearer credential: it is returned once and never
// logged; the envelope is never returned or logged.
// Not here yet (milestone 2): enable/cancel, takeover, revoke_pending, the expiry pass.

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import auth_service "odin_test:hub/service/auth"
import pc "odin_test:hub/service/provider_credential"
import rb "odin_test:hub/service/remote_bridge"
import vd "odin_test:hub/service/vault_directory"

Remote_Bridge_Handlers :: struct {
	auth:           ^auth_service.Auth_Service,
	bridges:        ^Bridge_Handlers, // the bridge row (label)
	remote_bridges: ^rb.Service,
	worker:         ^rb.Worker_Client,
	signer:         ^rb.Ticket_Signer,
	vault:          ^vd.Service,
	credentials:    ^pc.Service,
	// app.remote_bridge_disable (destroy, disable, revoke, retire, delete the
	// credential); the transport must not import the app.
	disable:        proc(ctx: rawptr, owner: domain.User_ID, actor_id: string) -> domain.Domain_Error,
	disable_ctx:    rawptr,
}

@(private = "file")
Rb_Credential_Wire :: struct {
	kind:       string,
	updated_at: string,
}

@(private = "file")
Rb_Enrolment_Wire :: struct {
	pending:    bool,
	expires_at: string,
}

@(private = "file")
Rb_Status_Wire :: struct {
	state:             string,
	failure_kind:      string,
	bridge_id:         string,
	label:             string,
	worker_configured: bool,
	credential:        Maybe(Rb_Credential_Wire), // null when none is stored
	recovery_ok:       bool,
	destroy_pending:   bool,
	enrolment:         Maybe(Rb_Enrolment_Wire), // null when no ceremony marker is recorded
	// The owner's plan includes the cloud bridge (Hobbyist). false: Enable and every
	// start are refused with plan_required; the record and its state are kept.
	plan_allowed:      bool,
}

@(private = "file")
Rb_Enable_Wire :: struct {
	ticket:           string,
	nonce:            string,
	bridge_slot:      string,
	attach_bridge_id: string,
	expires_at:       string,
}

@(private = "file")
Rb_Start_Wire :: struct {
	status:  string,
	failure: string,
}

@(private = "file")
Rb_Usage_Wire :: struct {
	month:           string,
	hours:           f64,
	limit_hours:     int,
	percent:         int,
	active_leases:   int,
	concurrency_cap: int,
	alerted:         bool,
}

@(private = "file")
Rb_Credential_Put_Wire :: struct {
	provider: string,
	kind:     string,
	aad:      string,
	envelope: string,
}

@(private = "file")
Rb_Credential_Stored_Wire :: struct {
	provider:   string,
	kind:       string,
	version:    i64,
	updated_at: string,
}

// remote_bridge_owner admits only a signed-in user and answers their id.
@(private = "file")
remote_bridge_owner :: proc(h: ^Remote_Bridge_Handlers, req: Request) -> (domain.User_ID, bool, Response) {
	if h == nil || h.remote_bridges == nil || h.credentials == nil {
		return "", false, respond_error(domain.domain_error(.Internal_Error, "remote bridges are not configured"), req.request_id)
	}
	ctx, ok, resp := require_auth(h.auth, req)
	if !ok do return "", false, resp
	if !contracts.is_user_auth(ctx) || ctx.user_id == "" {
		return "", false, respond_error(domain.domain_error(.Forbidden, "cloud bridge settings require a user session"), req.request_id)
	}
	return domain.User_ID(strings.clone(ctx.user_id, context.temp_allocator)), true, {}
}

@(private = "file")
remote_bridge_json :: proc(v: any, req: Request) -> Response {
	data, err := json.marshal(v, allocator = context.temp_allocator)
	if err != nil do return respond_error(domain.domain_error(.Internal_Error, "could not encode the response"), req.request_id)
	return respond_success(string(data), req.request_id, auth_ctx_server_time(req))
}

@(private = "file")
remote_bridge_recovery_ok :: proc(ctx: rawptr, owner: domain.User_ID) -> (bool, domain.Domain_Error) {
	h := (^Remote_Bridge_Handlers)(ctx)
	if h.vault == nil do return false, {}
	return vd.has_current_recovery_wrap(h.vault, string(owner))
}

// remote_bridge_status_body is GET's answer for owner.
@(private = "file")
remote_bridge_status_body :: proc(h: ^Remote_Bridge_Handlers, owner: domain.User_ID, req: Request) -> Response {
	rec, err := rb.get(h.remote_bridges, owner)
	if err.code != .None do return respond_error(err, req.request_id)
	out := Rb_Status_Wire{
		state = domain.remote_bridge_state_string(rec.state),
		bridge_id = rec.bridge_id,
		failure_kind = rb.record_failure_kind(rec),
		destroy_pending = rb.record_destroy_pending(rec),
		worker_configured = h.worker != nil && h.worker.enabled && h.signer != nil && h.signer.configured,
	}
	if rec.bridge_id != "" && h.bridges != nil && h.bridges.bridges != nil {
		row, found, _ := iface.bridge_get_bridge(h.bridges.bridges.repo, rec.bridge_id)
		if found {
			out.label = strings.clone(row.label, context.temp_allocator)
			domain.bridge_destroy(&row)
		}
	}
	cred, has_cred, cerr := pc.get(h.credentials, owner, pc.PROVIDER_CLAUDE)
	if cerr.code != .None do return respond_error(cerr, req.request_id)
	if has_cred do out.credential = Rb_Credential_Wire{kind = cred.kind, updated_at = cred.updated_at}
	recovery, rerr := remote_bridge_recovery_ok(h, owner)
	if rerr.code != .None do return respond_error(rerr, req.request_id)
	out.recovery_ok = recovery
	plan_allowed, perr := rb.plan_allows(h.remote_bridges, owner)
	if perr.code != .None do return respond_error(perr, req.request_id)
	out.plan_allowed = plan_allowed
	if rec.enrol_nonce != "" {
		now, now_ok := platform.rfc3339_to_unix_ms(platform.clock_now(h.remote_bridges.clock))
		exp, exp_ok := platform.rfc3339_to_unix_ms(rec.enrol_expires_at)
		out.enrolment = Rb_Enrolment_Wire{pending = now_ok && exp_ok && now < exp, expires_at = rec.enrol_expires_at}
	}
	return remote_bridge_json(out, req)
}

remote_bridge_status_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Remote_Bridge_Handlers)(ctx)
	owner, ok, resp := remote_bridge_owner(h, req)
	if !ok do return resp
	return remote_bridge_status_body(h, owner, req)
}

remote_bridge_enable_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Remote_Bridge_Handlers)(ctx)
	owner, ok, resp := remote_bridge_owner(h, req)
	if !ok do return resp
	res, err := rb.enable(h.remote_bridges, owner, h.worker, h.signer, rb.Enable_Deps{ctx = h, recovery_ok = remote_bridge_recovery_ok})
	if err.code != .None do return respond_error(err, req.request_id)
	return remote_bridge_json(Rb_Enable_Wire{
		ticket = res.ticket, nonce = res.nonce, bridge_slot = res.bridge_slot,
		attach_bridge_id = res.attach_bridge_id, expires_at = res.expires_at,
	}, req)
}

// remote_bridge_refusal: a refused start or wake answers 409 with the admission
// reason as its cause, a plan refusal included. Only Enable answers the plan-limit
// 402: start and wake also come from automatic paths (palette recall), which show the
// cause's fixed copy and must not raise the app-wide upgrade prompt each time.
remote_bridge_refusal :: proc(h: ^Remote_Bridge_Handlers, owner: domain.User_ID, failure: string) -> domain.Domain_Error {
	if failure == rb.ADMISSION_PLAN_REQUIRED do return rb.enable_refusal(.Conflict, failure, "the cloud bridge is part of the Hobbyist plan; upgrade to use it")
	return rb.enable_refusal(.Conflict, failure, "the cloud bridge cannot be started right now")
}

remote_bridge_start_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Remote_Bridge_Handlers)(ctx)
	owner, ok, resp := remote_bridge_owner(h, req)
	if !ok do return resp
	// The owner's Start button: retry at once whatever a recent failure was (shared
	// rules §3). C6.5 adds clear_hold(.User_Stop) in front of it.
	st, err := rb.ensure_started(h.remote_bridges, owner, h.worker, .Now)
	if err.code != .None do return respond_error(err, req.request_id)
	if st.kind == .Refused do return respond_error(remote_bridge_refusal(h, owner, st.failure), req.request_id)
	return remote_bridge_json(Rb_Start_Wire{status = rb.start_status_name(st.kind), failure = st.failure}, req)
}

// remote_bridge_wake_handler: an automatic wake asked by the owner's browser for work
// that needs the cloud bridge (P-cloud4 RC3, REQ-CLD-19/20: palette recall on a sleeping
// cloud bridge). Unlike start it is not an owner Start action: it uses the default
// retry (.After_Backoff, so a recent failure is not retried at once) and it never
// clears a hold (shared rules §3: user_stop is cleared only by an owner UI action), so
// a held bridge answers 409 with its cause and does not start.
remote_bridge_wake_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Remote_Bridge_Handlers)(ctx)
	owner, ok, resp := remote_bridge_owner(h, req)
	if !ok do return resp
	st, err := rb.ensure_started(h.remote_bridges, owner, h.worker, .After_Backoff)
	if err.code != .None do return respond_error(err, req.request_id)
	if st.kind == .Refused do return respond_error(remote_bridge_refusal(h, owner, st.failure), req.request_id)
	return remote_bridge_json(Rb_Start_Wire{status = rb.start_status_name(st.kind), failure = st.failure}, req)
}

remote_bridge_disable_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Remote_Bridge_Handlers)(ctx)
	owner, ok, resp := remote_bridge_owner(h, req)
	if !ok do return resp
	if h.disable == nil do return respond_error(domain.domain_error(.Internal_Error, "disable is not configured"), req.request_id)
	if err := h.disable(h.disable_ctx, owner, string(owner)); err.code != .None do return respond_error(err, req.request_id)
	return remote_bridge_status_body(h, owner, req)
}

remote_bridge_credential_put_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Remote_Bridge_Handlers)(ctx)
	owner, ok, resp := remote_bridge_owner(h, req)
	if !ok do return resp
	in_: Rb_Credential_Put_Wire
	if json.unmarshal(transmute([]u8)req.body, &in_, json.Specification.JSON, context.temp_allocator) != nil {
		return respond_error(domain.domain_error(.Validation_Failed, "the body must be {provider, kind, aad, envelope}"), req.request_id)
	}
	stored, err := pc.put(h.credentials, owner, pc.Put_Input{provider = in_.provider, kind = in_.kind, aad = in_.aad, envelope = in_.envelope},
		strings.concatenate({"user:", string(owner)}, context.temp_allocator))
	if err.code != .None do return respond_error(err, req.request_id)
	return remote_bridge_json(Rb_Credential_Stored_Wire{provider = stored.provider, kind = stored.kind, version = stored.version, updated_at = stored.updated_at}, req)
}

remote_bridge_credential_delete_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Remote_Bridge_Handlers)(ctx)
	owner, ok, resp := remote_bridge_owner(h, req)
	if !ok do return resp
	deleted, err := pc.delete_credential(h.credentials, owner, pc.PROVIDER_CLAUDE, strings.concatenate({"user:", string(owner)}, context.temp_allocator))
	if err.code != .None do return respond_error(err, req.request_id)
	return remote_bridge_json(struct {deleted: bool}{deleted}, req)
}

// remote_bridge_usage_handler: the signed-in owner's usage this UTC month. The owner
// comes from the session only, so the answer is never another owner's.
remote_bridge_usage_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Remote_Bridge_Handlers)(ctx)
	owner, ok, resp := remote_bridge_owner(h, req)
	if !ok do return resp
	u, err := rb.usage_report(h.remote_bridges, owner)
	if err.code != .None do return respond_error(err, req.request_id)
	return remote_bridge_json(Rb_Usage_Wire{
		month = u.month, hours = u.hours, limit_hours = u.limit_hours, percent = u.percent,
		active_leases = u.active_leases, concurrency_cap = u.concurrency_cap, alerted = u.alerted,
	}, req)
}

// instance_activity_bridges is the remote bridge service require_auth tells about an
// agent instance's relayed call (C5.2 idle stop). Set once by the app's wiring; nil
// (tests, hubs without cloud bridges) makes the note a no-op.
instance_activity_bridges: ^rb.Service

set_instance_activity_bridges :: proc(svc: ^rb.Service) {
	instance_activity_bridges = svc
}
