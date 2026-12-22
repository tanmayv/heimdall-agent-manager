package http

// GET /api/v1/bridge/self/vault-wrap (C11.4, P-cloud3 §4.2).
//
// A remote bridge (vault kind remote_bridge) must unlock at boot with no device
// online. It authenticates with its own bridge bearer token and receives its standing
// keyring wrap plus the hub's half of its split wrap key. It needs both: the wrap is
// sealed to its persistent wrap key, and that private key is sealed under
// KDF(its Cloudflare-side secret, hub half). The service refuses everything else (a
// local bridge, a retired, revoked or superseded identity, a stale wrap) and audits
// every release before it happens. The half is in this response only: never logged,
// never in another endpoint.

import vault "odin_test:lib/vault"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import bridge_service "odin_test:hub/service/bridge"
import vd "odin_test:hub/service/vault_directory"
import rb "odin_test:hub/service/remote_bridge"

Bridge_Vault_Unlock_Wire :: struct {
	device_id:         string,
	directory_version: i64,
	current_epoch:     i64,
	wrap:              vault.Wrap_Wire,
	hub_half:          string,
}

bridge_vault_unlock_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	bridge_auth, bridge_ok, refusal := require_bridge_bearer(h, req)
	if !bridge_ok do return refusal
	if h.vault == nil do return respond_error(domain.domain_error(.Internal_Error, "the vault directory is not configured"), req.request_id)
	bridge, found, lookup_err := iface.bridge_get_bridge(h.bridges.repo, bridge_auth.bridge_id)
	if !found do return respond_error(lookup_err, req.request_id)
	defer domain.bridge_destroy(&bridge)
	// A revoked or plan-disabled bridge gets nothing (its token should already be
	// dead; this is the second lock).
	if bridge.revoked_at != "" do return respond_error(domain.domain_error(.Forbidden, "this bridge is revoked"), req.request_id)
	if plan_err := bridge_service.check_bridge_plan(h.bridges, bridge); plan_err.code != .None do return respond_error(plan_err, req.request_id)
	// C1.3: a REMOTE bridge (decided from the bridge: its kind or its vault identity)
	// gets its wrap only when the owner's record names it in an active state. A remote
	// bridge no record names is refused. Local bridges keep the vault's own refusal.
	if h.remote_bridges != nil {
		identity_kind, kerr := vd.bridge_identity_kind(h.vault, string(bridge.owner_user_id), bridge.bridge_id)
		if kerr.code != .None do return respond_error(kerr, req.request_id)
		remote, rerr := rb.is_remote_bridge(h.remote_bridges, bridge.bridge_id, identity_kind)
		if rerr.code != .None do return respond_error(rerr, req.request_id)
		if remote {
			allowed, aerr := rb.unlock_allowed(h.remote_bridges, bridge.owner_user_id, bridge.bridge_id)
			if aerr.code != .None do return respond_error(aerr, req.request_id)
			if !allowed do return respond_error(domain.domain_error(.Forbidden, "this remote bridge is not active"), req.request_id)
		}
	} else {
		return respond_error(domain.domain_error(.Internal_Error, "remote bridges are not configured"), req.request_id)
	}
	unlock, err := vd.release_remote_unlock(h.vault, string(bridge.owner_user_id), bridge.bridge_id)
	if err.code != .None do return respond_error(err, req.request_id)
	w, w_ok := vault.wrap_wire_from_signed_json(unlock.wrap.wrap_json, context.temp_allocator)
	if !w_ok do return respond_error(domain.domain_error(.Internal_Error, "the stored wrap is malformed"), req.request_id)
	return vault_respond(Bridge_Vault_Unlock_Wire{
		device_id = unlock.device_id, directory_version = unlock.directory_version, current_epoch = unlock.current_epoch,
		wrap = w, hub_half = unlock.hub_half,
	}, req)
}
