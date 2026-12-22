package http

// GET/PUT /api/v1/bridge/self/provider-credential (C3.3, REQ-CLD-9; plan
// docs/plans/c3-remote-bridge-runtime-increments.md §3.5).
//
// The owner's sealed Claude credential for the cloud bridge. The hub stores and returns
// CIPHERTEXT ONLY (service/provider_credential): it holds no key that opens it.
//   GET  -> 200 {provider, kind, envelope, version, updated_at} with ETag "<version>";
//           If-None-Match "<version>" -> 304 (the bridge refetches on every launch);
//           none stored -> 404.
//   PUT  {provider, kind, aad, envelope} -> 200 {provider, kind, version, updated_at}.
// Both answer only the owner's REMOTE bridge that the active record names, in the
// vault-wrap gate's order (bridge_vault_unlock.odin): bridge bearer (metered) -> not
// revoked -> plan -> remote (bridges.kind or its vault identity kind) -> the owner's
// record names it in an active state. A local bridge or a remote bridge no record names
// is refused. The owner is the authenticated bridge's owner: there is no owner field, so
// another owner's row cannot be named; an envelope sealed for another owner fails the
// AAD check. Every write is audited by the store (migration 398 triggers). The
// envelope is never logged.

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import bridge_service "odin_test:hub/service/bridge"
import pc "odin_test:hub/service/provider_credential"
import rb "odin_test:hub/service/remote_bridge"
import vd "odin_test:hub/service/vault_directory"

Bridge_Provider_Credential_Handlers :: struct {
	bridges:     ^Bridge_Handlers,
	credentials: ^pc.Service,
}

@(private = "file")
Provider_Credential_Wire :: struct {
	provider:   string,
	kind:       string,
	envelope:   string,
	version:    i64,
	updated_at: string,
}

@(private = "file")
Provider_Credential_Stored_Wire :: struct {
	provider:   string,
	kind:       string,
	version:    i64,
	updated_at: string,
}

@(private = "file")
Provider_Credential_Put_Wire :: struct {
	provider: string,
	kind:     string,
	aad:      string,
	envelope: string,
}

// provider_credential_remote_bridge authenticates the caller and admits only the
// owner's remote bridge that the active record names. Returns the owner and bridge id.
@(private = "file")
provider_credential_remote_bridge :: proc(h: ^Bridge_Provider_Credential_Handlers, req: Request) -> (owner: domain.User_ID, bridge_id: string, ok: bool, refusal: Response) {
	if h == nil || h.bridges == nil || h.credentials == nil {
		return "", "", false, respond_error(domain.domain_error(.Internal_Error, "provider credentials are not configured"), req.request_id)
	}
	bridge_auth, bridge_ok, auth_refusal := require_bridge_bearer(h.bridges, req)
	if !bridge_ok do return "", "", false, auth_refusal
	bridge, found, lookup_err := iface.bridge_get_bridge(h.bridges.bridges.repo, bridge_auth.bridge_id)
	if !found do return "", "", false, respond_error(domain.domain_error(.Unauthenticated, "unknown bridge") if lookup_err.code == .None || lookup_err.code == .Not_Found else lookup_err, req.request_id)
	defer domain.bridge_destroy(&bridge)
	if bridge.revoked_at != "" || bridge.status == .Revoked do return "", "", false, respond_error(domain.domain_error(.Forbidden, "this bridge is revoked"), req.request_id)
	if plan_err := bridge_service.check_bridge_plan(h.bridges.bridges, bridge); plan_err.code != .None do return "", "", false, respond_error(plan_err, req.request_id)
	if h.bridges.remote_bridges == nil do return "", "", false, respond_error(domain.domain_error(.Forbidden, "provider credentials are for cloud bridges only"), req.request_id)
	identity_kind := ""
	if h.bridges.vault != nil {
		k, kerr := vd.bridge_identity_kind(h.bridges.vault, string(bridge.owner_user_id), bridge.bridge_id)
		if kerr.code != .None do return "", "", false, respond_error(kerr, req.request_id)
		identity_kind = k
	}
	remote, rerr := rb.is_remote_bridge(h.bridges.remote_bridges, bridge.bridge_id, identity_kind)
	if rerr.code != .None do return "", "", false, respond_error(rerr, req.request_id)
	if !remote do return "", "", false, respond_error(domain.domain_error(.Forbidden, "provider credentials are for cloud bridges only"), req.request_id)
	active, aerr := rb.unlock_allowed(h.bridges.remote_bridges, bridge.owner_user_id, bridge.bridge_id)
	if aerr.code != .None && aerr.code != .Not_Found do return "", "", false, respond_error(aerr, req.request_id)
	if !active do return "", "", false, respond_error(domain.domain_error(.Forbidden, "this cloud bridge is not active"), req.request_id)
	return domain.User_ID(strings.clone(string(bridge.owner_user_id), context.temp_allocator)), strings.clone(bridge.bridge_id, context.temp_allocator), true, {}
}

@(private = "file")
provider_credential_etag :: proc(version: i64) -> string {
	buf: [32]byte
	return strings.concatenate({"\"", strconv.write_int(buf[:], version, 10), "\""}, context.temp_allocator)
}

bridge_provider_credential_get_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Provider_Credential_Handlers)(ctx)
	owner, _, ok, refusal := provider_credential_remote_bridge(h, req)
	if !ok do return refusal
	cred, found, err := pc.get(h.credentials, owner, pc.PROVIDER_CLAUDE)
	if err.code != .None do return respond_error(err, req.request_id)
	if !found do return respond_error(domain.domain_error(.Not_Found, "no provider credential is stored"), req.request_id)
	etag := provider_credential_etag(cred.version)
	headers := make([]contracts.HTTP_Header, 1, context.temp_allocator)
	headers[0] = contracts.HTTP_Header{name = "ETag", value = etag}
	if inm := strings.trim_space(header_value(req.headers, "If-None-Match")); inm != "" && etag_unquote(inm) == etag_unquote(etag) {
		return Response{status = 304, content_type = "application/json", body = "", headers = headers}
	}
	data, merr := json.marshal(Provider_Credential_Wire{
		provider = cred.provider, kind = cred.kind, envelope = cred.envelope, version = cred.version, updated_at = cred.updated_at,
	}, allocator = context.temp_allocator)
	if merr != nil do return respond_error(domain.domain_error(.Internal_Error, "could not encode the response"), req.request_id)
	resp := respond_success(string(data), req.request_id, auth_ctx_server_time(req))
	resp.headers = headers
	return resp
}

bridge_provider_credential_put_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Provider_Credential_Handlers)(ctx)
	owner, bridge_id, ok, refusal := provider_credential_remote_bridge(h, req)
	if !ok do return refusal
	in_: Provider_Credential_Put_Wire
	if json.unmarshal(transmute([]u8)req.body, &in_, json.Specification.JSON, context.temp_allocator) != nil {
		return respond_error(domain.domain_error(.Validation_Failed, "the body must be {provider, kind, aad, envelope}"), req.request_id)
	}
	stored, err := pc.put(h.credentials, owner, pc.Put_Input{provider = in_.provider, kind = in_.kind, aad = in_.aad, envelope = in_.envelope},
		strings.concatenate({"bridge:", bridge_id}, context.temp_allocator))
	if err.code != .None do return respond_error(err, req.request_id)
	data, merr := json.marshal(Provider_Credential_Stored_Wire{
		provider = stored.provider, kind = stored.kind, version = stored.version, updated_at = stored.updated_at,
	}, allocator = context.temp_allocator)
	if merr != nil do return respond_error(domain.domain_error(.Internal_Error, "could not encode the response"), req.request_id)
	resp := respond_success(string(data), req.request_id, auth_ctx_server_time(req))
	headers := make([]contracts.HTTP_Header, 1, context.temp_allocator)
	headers[0] = contracts.HTTP_Header{name = "ETag", value = provider_credential_etag(stored.version)}
	resp.headers = headers
	return resp
}
