package vault

// Sealed provider credential (C3.3, plan docs/plans/c3-remote-bridge-runtime-increments.md
// §3.5, REQ-CLD-9). A cloud bridge's Claude sign-in (a `claude setup-token` OAuth token or
// an API key) is stored on the hub as a v2 token under its own AAD:
//
//   heimdall-provider-credential-v1|<owner_user_id>|<provider>|<kind>
//
// kind is `oauth_token` or `api_key`. The hub never holds a key: it stores and returns the
// token, and checks only the AAD the writer declares (provider_credential_aad). The bridge
// (and C6's browser flow, through sealVaultEnvelope with the same AAD) seal; only the
// bridge opens, with its keyring, in memory. The shared vector is
// tests/fixtures/provider_credential_envelope.json (a TEST key only).

import "core:crypto"
import "core:strings"
import os_random "odin_test:lib/os_random"

PROVIDER_CREDENTIAL_INFO :: "heimdall-provider-credential-v1"
PROVIDER_CREDENTIAL_KIND_OAUTH_TOKEN :: "oauth_token"
PROVIDER_CREDENTIAL_KIND_API_KEY :: "api_key"
// The only provider a remote bridge runs today (C6 `remote_claude_only`).
PROVIDER_CREDENTIAL_PROVIDER_CLAUDE :: "claude"
// A token is a few hundred bytes; the envelope bound leaves room and keeps rows small.
PROVIDER_CREDENTIAL_MAX_ENVELOPE_BYTES :: 16 * 1024

provider_credential_kind_valid :: proc(kind: string) -> bool {
	return kind == PROVIDER_CREDENTIAL_KIND_OAUTH_TOKEN || kind == PROVIDER_CREDENTIAL_KIND_API_KEY
}

// provider_credential_aad builds the AAD; ok=false for an empty or unsafe part or an
// unknown kind (no part may carry the '|' separator).
provider_credential_aad :: proc(owner_user_id, provider, kind: string, allocator := context.allocator) -> (aad: string, ok: bool) {
	if owner_user_id == "" || len(owner_user_id) > 256 || !valid_id_value(owner_user_id) do return "", false
	if provider == "" || len(provider) > 64 || !valid_id_value(provider) do return "", false
	if !provider_credential_kind_valid(kind) do return "", false
	return strings.concatenate({PROVIDER_CREDENTIAL_INFO, "|", owner_user_id, "|", provider, "|", kind}, allocator), true
}

// provider_credential_envelope_well_formed: a canonical v2 token within the size bound.
// The hub's "ciphertext only" check (it cannot authenticate without a key).
provider_credential_envelope_well_formed :: proc(envelope: string) -> bool {
	if len(envelope) == 0 || len(envelope) > PROVIDER_CREDENTIAL_MAX_ENVELOPE_BYTES do return false
	_, _, payload, res := envelope_parse(envelope, context.temp_allocator)
	if res != .Ok do return false
	crypto.zero_explicit(raw_data(payload), len(payload))
	return len(payload) > HEADER_BYTES
}

// provider_credential_seal_with_nonce is the deterministic core (the fixture).
provider_credential_seal_with_nonce :: proc(plaintext: []byte, key: []byte, vault_id: Vault_Id, epoch: u32, owner_user_id, provider, kind: string, nonce: []byte, allocator := context.allocator) -> (token: string, ok: bool) {
	aad, aad_ok := provider_credential_aad(owner_user_id, provider, kind, context.temp_allocator)
	if !aad_ok do return "", false
	return seal_with_nonce_aad(plaintext, key, vault_id, epoch, nonce, transmute([]byte)aad, allocator)
}

// provider_credential_seal seals under kr's current epoch with a fresh CSPRNG nonce.
provider_credential_seal :: proc(plaintext: []byte, kr: ^Vault_Keyring, owner_user_id, provider, kind: string, allocator := context.allocator, random_source := os_random.DEFAULT_SOURCE) -> (token: string, ok: bool) {
	if kr == nil do return "", false
	key, key_ok := keyring_key_for_epoch(kr, kr.current_epoch)
	if !key_ok do return "", false
	nonce: [NONCE_BYTES]byte
	if !os_random.fill(nonce[:], random_source) do return "", false
	return provider_credential_seal_with_nonce(plaintext, key, kr.vault_id, kr.current_epoch, owner_user_id, provider, kind, nonce[:], allocator)
}

// provider_credential_open authenticates token for (owner, provider, kind) in kr's vault.
// Any held epoch opens it (the credential outlives rotations until it is replaced).
// The caller wipes the plaintext.
provider_credential_open :: proc(token: string, kr: ^Vault_Keyring, owner_user_id, provider, kind: string, allocator := context.allocator) -> (plaintext: []byte, ok: bool) {
	if kr == nil do return nil, false
	vault_id, epoch, payload, res := envelope_parse(token, context.temp_allocator)
	if res != .Ok do return nil, false
	defer crypto.zero_explicit(raw_data(payload), len(payload))
	if vault_id != kr.vault_id do return nil, false
	key, key_ok := keyring_key_for_epoch(kr, epoch)
	if !key_ok do return nil, false
	aad, aad_ok := provider_credential_aad(owner_user_id, provider, kind, context.temp_allocator)
	if !aad_ok do return nil, false
	return open_payload_with_key_aad(payload, key, transmute([]byte)aad, allocator)
}
