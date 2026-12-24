package agent

import "core:crypto/sha2"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import budget "odin_test:lib/budget"
import os_random "odin_test:lib/os_random"

// Seats (docs/plans/external-agents.md section 11.2): how an agent with no
// Bridge holds an external instance. The owner issues a one-time join code;
// the agent's own environment exchanges it once for a seat token; ham-ctl
// direct mode sends that token as its bearer to the agent-actions routes a
// Bridge relays, and the Hub resolves it to the same Instance_Token context
// (with no bridge). Only SHA-256 digests of both secrets are stored.

SEAT_SECRET_BYTES :: 32

// The one refusal every bad code or token gets, so a caller learns nothing
// about which part was wrong.
@(private = "file")
seat_refusal :: proc(what: string) -> domain.Domain_Error {
	return domain.domain_error(.Unauthenticated, what)
}

@(private = "file")
seat_digest :: proc(secret: string) -> string {
	h: sha2.Context_256
	d: [32]byte
	sha2.init_256(&h)
	sha2.update(&h, transmute([]byte)secret)
	sha2.final(&h, d[:])
	hex := "0123456789abcdef"
	out := make([]byte, 64, context.temp_allocator)
	for b, i in d {
		out[i * 2] = hex[b >> 4]
		out[i * 2 + 1] = hex[b & 15]
	}
	return string(out)
}

@(private = "file")
seat_equal :: proc(a, b: string) -> bool {
	if len(a) != len(b) do return false
	diff: byte
	for i in 0 ..< len(a) do diff |= a[i] ~ b[i]
	return diff == 0
}

// seat_secret draws SEAT_SECRET_BYTES from the OS CSPRNG as unpadded
// base64url; ok=false means no usable randomness and nothing may be issued.
@(private = "file")
seat_secret :: proc() -> (string, bool) {
	buf: [SEAT_SECRET_BYTES]byte
	if !os_random.fill(buf[:]) do return "", false
	alphabet := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
	b := strings.builder_make(context.temp_allocator)
	acc: u32
	bits: uint
	for v in buf {
		acc = (acc << 8) | u32(v)
		bits += 8
		for bits >= 6 {
			bits -= 6
			strings.write_byte(&b, alphabet[(acc >> bits) & 63])
		}
		acc &= (1 << bits) - 1
	}
	if bits > 0 do strings.write_byte(&b, alphabet[(acc << (6 - bits)) & 63])
	return strings.to_string(b), true
}

// issue_external_join_code makes a new one-time join code for an attached
// external instance. It revokes the instance's earlier seat, so a code is also
// how the owner rotates a leaked token. The code is returned once and never
// stored.
issue_external_join_code :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string) -> (contracts.External_Seat_Join_Code, bool, domain.Domain_Error) {
	if auth.kind == .Instance_Token || auth.kind == .Bridge_Token do return {}, false, domain.domain_error(.Forbidden, "an agent cannot issue a join code")
	current, ok, err := get_external_instance(service, auth, instance_id)
	if !ok do return {}, false, err
	defer domain.agent_instance_destroy(&current.instance)
	if current.external.state != domain.EXTERNAL_STATE_ATTACHED do return {}, false, domain.domain_error(.Conflict, "this external agent is detached", domain.EXTERNAL_ERR_DETACHED)
	now := platform.clock_now(service.clock)
	expires, exp_ok := platform.expires_at_after_seconds_from(now, contracts.SEAT_JOIN_CODE_TTL_SECONDS)
	if !exp_ok do return {}, false, domain.domain_error(.Internal_Error, "the clock is unavailable")
	secret, secret_ok := seat_secret()
	if !secret_ok do return {}, false, domain.domain_error(.Internal_Error, "no randomness for a join code")
	seat_id := platform.generate_id(service.ids, "seat_")
	if seat_id == "" do return {}, false, domain.domain_error(.Internal_Error, "could not name the seat")
	seat := domain.Agent_Instance_Seat{
		seat_id = seat_id, agent_instance_id = instance_id, owner_user_id = current.external.owner_user_id,
		join_code_hash = seat_digest(secret), join_expires_at = expires, created_by = "user", created_at = now,
	}
	if ierr := service.externals.seat_issue(service.externals.ctx, seat); ierr.code != .None do return {}, false, ierr
	code := strings.concatenate({contracts.SEAT_JOIN_CODE_PREFIX, seat_id, ".", secret}, context.temp_allocator)
	return contracts.External_Seat_Join_Code{agent_instance_id = instance_id, seat_id = seat_id, join_code = code, expires_at = expires}, true, {}
}

// join_external_seat exchanges a join code, once, for a seat token. It needs
// no other credential: the code is the proof.
join_external_seat :: proc(service: ^Agent_Service, join_code: string) -> (contracts.External_Seat_Joined, bool, domain.Domain_Error) {
	if service == nil || service.externals == nil || service.agents == nil do return {}, false, domain.domain_error(.Internal_Error, "external agents are not configured")
	refused := seat_refusal("the join code is invalid, used or expired")
	seat_id, secret, parsed := contracts.seat_secret_split(strings.trim_space(join_code), contracts.SEAT_JOIN_CODE_PREFIX)
	if !parsed do return {}, false, refused
	seat, found, gerr := service.externals.seat_get(service.externals.ctx, seat_id)
	if gerr.code != .None do return {}, false, gerr
	now := platform.clock_now(service.clock)
	code_hash := seat_digest(secret)
	if !found || seat.state != domain.SEAT_STATE_PENDING || !seat_equal(code_hash, seat.join_code_hash) || !(seat.join_expires_at > now) {
		return {}, false, refused
	}
	token_secret, secret_ok := seat_secret()
	if !secret_ok do return {}, false, domain.domain_error(.Internal_Error, "no randomness for a seat token")
	if aerr := service.externals.seat_activate(service.externals.ctx, seat_id, code_hash, seat_digest(token_secret), now); aerr.code != .None {
		if aerr.code == .Unauthenticated do return {}, false, refused
		return {}, false, aerr
	}
	inst, inst_ok, ierr := get_instance_unscoped(service, seat.agent_instance_id)
	if !inst_ok do return {}, false, ierr
	defer domain.agent_instance_destroy(&inst)
	touch_external_instance(service, inst.owner_user_id, inst.agent_instance_id)
	return contracts.External_Seat_Joined{
		agent_instance_id = strings.clone(inst.agent_instance_id, context.temp_allocator), agent_id = strings.clone(inst.agent_id, context.temp_allocator),
		chain_id = strings.clone(inst.chain_id, context.temp_allocator), conversation_id = strings.clone(inst.conversation_id, context.temp_allocator),
		seat_id = seat_id,
		seat_token = strings.concatenate({contracts.SEAT_TOKEN_PREFIX, seat_id, ".", token_secret}, context.temp_allocator),
	}, true, {}
}

// verify_seat_token resolves a seat token to the instance it holds. The seat
// must be active, its instance external and still attached. The context is
// the same Instance_Token context a Bridge relay produces, with no bridge.
verify_seat_token :: proc(service: ^Agent_Service, token: string) -> (contracts.Auth_Context, bool, domain.Domain_Error) {
	if service == nil || service.externals == nil || service.agents == nil do return {}, false, domain.domain_error(.Internal_Error, "external agents are not configured")
	refused := seat_refusal("the seat token is invalid or revoked")
	seat_id, secret, parsed := contracts.seat_secret_split(strings.trim_space(token), contracts.SEAT_TOKEN_PREFIX)
	if !parsed do return {}, false, refused
	seat, found, gerr := service.externals.seat_get(service.externals.ctx, seat_id)
	if gerr.code != .None do return {}, false, gerr
	if !found || seat.state != domain.SEAT_STATE_ACTIVE || !seat_equal(seat_digest(secret), seat.token_hash) do return {}, false, refused
	// The rest of the check is charged to the seat's owner, as the Bridge path is.
	old_db_owner := budget.db_owner_push(seat.owner_user_id)
	defer budget.db_owner_restore(old_db_owner)
	inst, inst_ok, _ := get_instance_unscoped(service, seat.agent_instance_id)
	if !inst_ok do return {}, false, refused
	defer domain.agent_instance_destroy(&inst)
	if !domain.agent_instance_is_external(inst) || string(inst.owner_user_id) != seat.owner_user_id do return {}, false, refused
	ext, ext_found, xerr := service.externals.get(service.externals.ctx, seat.owner_user_id, seat.agent_instance_id)
	if xerr.code != .None do return {}, false, xerr
	if !ext_found || ext.state != domain.EXTERNAL_STATE_ATTACHED do return {}, false, refused
	touch_external_instance(service, inst.owner_user_id, inst.agent_instance_id)
	return contracts.Auth_Context{
		kind = .Instance_Token, user_id = strings.clone(string(inst.owner_user_id), context.temp_allocator),
		agent_instance_id = strings.clone(inst.agent_instance_id, context.temp_allocator), bridge_id = "",
		seat_id = strings.clone(seat.seat_id, context.temp_allocator),
	}, true, {}
}

@(private = "file")
get_instance_unscoped :: proc(service: ^Agent_Service, instance_id: string) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	inst, ok, err := iface.agent_get_instance(service.agents, instance_id)
	if !ok && err.code == .None do err = domain.domain_error(.Not_Found, "agent instance not found")
	return inst, ok, err
}
