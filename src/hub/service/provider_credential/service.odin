// Sealed provider credential (C3.3, REQ-CLD-9; plan docs/plans/c3-remote-bridge-runtime-increments.md
// §3.5, shared with C6 §3.1/§3.4). The owner's Claude sign-in for the cloud bridge,
// stored as CIPHERTEXT ONLY: a vault v2 token under the AAD
// heimdall-provider-credential-v1|<owner>|<provider>|<kind> (src/lib/vault/provider_credential.odin).
//
// The hub holds no key that opens it, so a write is checked for what the hub CAN see:
//   - provider is `claude` (the only provider a remote bridge runs);
//   - kind is `oauth_token` or `api_key`;
//   - the AAD the writer declares is exactly the one for the AUTHENTICATED owner, that
//     provider and that kind (a token sealed for another owner or kind is refused);
//   - the envelope is a canonical v2 token within the size bound (never plaintext).
// The caller authenticates and authorises the writer (the bridge route: the owner's
// remote bridge the active record names; C6: the signed-in owner) and passes the owner
// and an actor (bridge:<id> or user:<id>) for the audit row the store writes.
package provider_credential

import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import vault "odin_test:lib/vault"

PROVIDER_CLAUDE :: vault.PROVIDER_CREDENTIAL_PROVIDER_CLAUDE

Service :: struct {
	repo:  ^iface.Provider_Credential_Repository,
	clock: ^platform.Clock,
}

new_service :: proc(repo: ^iface.Provider_Credential_Repository, clock: ^platform.Clock) -> Service {
	return Service{repo = repo, clock = clock}
}

Put_Input :: struct {
	provider: string,
	kind:     string,
	aad:      string,
	envelope: string,
}

// validate_put checks a write for owner (no store access). The messages name the
// failed rule only: never the envelope or any part of it.
validate_put :: proc(owner: domain.User_ID, in_: Put_Input) -> domain.Domain_Error {
	if owner == "" do return domain.domain_error(.Unauthenticated, "no owner")
	if in_.provider != PROVIDER_CLAUDE do return domain.domain_error(.Validation_Failed, "only the claude provider credential can be stored")
	if !vault.provider_credential_kind_valid(in_.kind) do return domain.domain_error(.Validation_Failed, "kind must be oauth_token or api_key")
	want, ok := vault.provider_credential_aad(string(owner), in_.provider, in_.kind, context.temp_allocator)
	if !ok || in_.aad != want do return domain.domain_error(.Forbidden, "the envelope is not sealed for this owner, provider and kind")
	if !vault.provider_credential_envelope_well_formed(in_.envelope) do return domain.domain_error(.Validation_Failed, "envelope must be a sealed vault token")
	return {}
}

// put stores (or replaces) the owner's credential after validate_put; the store
// bumps the version and audits the write.
put :: proc(svc: ^Service, owner: domain.User_ID, in_: Put_Input, actor: string) -> (domain.Provider_Credential, domain.Domain_Error) {
	if verr := validate_put(owner, in_); verr.code != .None do return {}, verr
	if actor == "" do return {}, domain.domain_error(.Validation_Failed, "the writer is required for the audit")
	return iface.provider_credential_put(svc.repo, domain.Provider_Credential{
		owner_user_id = owner, provider = in_.provider, kind = in_.kind, envelope = in_.envelope,
		updated_at = platform.clock_now(svc.clock), updated_by = actor,
	})
}

// get returns the owner's credential for provider (found=false when none is stored).
get :: proc(svc: ^Service, owner: domain.User_ID, provider: string) -> (domain.Provider_Credential, bool, domain.Domain_Error) {
	if owner == "" do return {}, false, domain.domain_error(.Unauthenticated, "no owner")
	return iface.provider_credential_get(svc.repo, owner, provider)
}

// delete removes the owner's credential for provider (C6: the owner's DELETE, and
// Disable). false when none was stored; the store audits a delete with actor and the
// time it happened.
delete_credential :: proc(svc: ^Service, owner: domain.User_ID, provider: string, actor: string) -> (bool, domain.Domain_Error) {
	if owner == "" do return false, domain.domain_error(.Unauthenticated, "no owner")
	if actor == "" do return false, domain.domain_error(.Validation_Failed, "the deleter is required for the audit")
	return iface.provider_credential_delete(svc.repo, owner, provider, actor, platform.clock_now(svc.clock))
}
