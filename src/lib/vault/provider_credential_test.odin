package vault

import "core:encoding/json"
import "core:testing"

PROVIDER_CREDENTIAL_FIXTURE :: #load("../../../tests/fixtures/provider_credential_envelope.json", string)

@(private = "file")
pc_str :: proc(o: json.Object, k: string) -> string { return string(o[k].(json.String)) }

@(private = "file")
pc_fixture_keyring :: proc(root: json.Object) -> (Vault_Keyring, bool) {
	key: [KEY_BYTES]byte
	if !hex_decode_into(key[:], pc_str(root, "epoch_key")) do return {}, false
	vid, vid_ok := vault_id_from_hex(pc_str(root, "vault_id"))
	if !vid_ok do return {}, false
	return keyring_from_single_key(pc_str(root, "owner_user_id"), vid, u32(root["epoch"].(json.Integer)), key[:])
}

// The shared fixture (C3.3 ↔ C6): every case reseals to the same token, opens only under
// its own owner, provider and kind, and is never a content envelope.
@(test)
test_provider_credential_fixture_reseals_and_binds_aad :: proc(t: ^testing.T) {
	v, err := json.parse_string(PROVIDER_CREDENTIAL_FIXTURE, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if !testing.expect(t, err == nil, "fixture parses") do return
	root := v.(json.Object)
	kr, kr_ok := pc_fixture_keyring(root)
	if !testing.expect(t, kr_ok, "fixture keyring") do return
	defer keyring_wipe(&kr)
	owner, provider := pc_str(root, "owner_user_id"), pc_str(root, "provider")
	cases := root["cases"].(json.Array)
	testing.expect_value(t, len(cases), 2)
	for c in cases {
		co := c.(json.Object)
		kind, token, plain := pc_str(co, "kind"), pc_str(co, "token"), pc_str(co, "plaintext")
		aad, aad_ok := provider_credential_aad(owner, provider, kind, context.temp_allocator)
		testing.expect(t, aad_ok)
		testing.expect_value(t, aad, pc_str(co, "aad"))
		nonce := make([]byte, NONCE_BYTES, context.temp_allocator)
		_ = hex_decode_into(nonce, pc_str(co, "nonce"))
		key, _ := keyring_key_for_epoch(&kr, kr.current_epoch)
		resealed, ok := provider_credential_seal_with_nonce(transmute([]byte)plain, key, kr.vault_id, kr.current_epoch, owner, provider, kind, nonce, context.temp_allocator)
		testing.expect(t, ok)
		testing.expect_value(t, resealed, token)
		opened, open_ok := provider_credential_open(token, &kr, owner, provider, kind, context.temp_allocator)
		testing.expect(t, open_ok && string(opened) == plain, "the case opens under its own AAD")
		testing.expect(t, provider_credential_envelope_well_formed(token), "well formed")
		_, as_content := open(token, &kr, context.temp_allocator)
		testing.expect(t, as_content != .Ok, "a provider credential is not a content envelope")
		// A random-nonce seal round-trips.
		fresh, fresh_ok := provider_credential_seal(transmute([]byte)plain, &kr, owner, provider, kind, context.temp_allocator)
		testing.expect(t, fresh_ok && fresh != token)
		back, back_ok := provider_credential_open(fresh, &kr, owner, provider, kind, context.temp_allocator)
		testing.expect(t, back_ok && string(back) == plain)
	}
	for n in root["negative"].(json.Array) {
		no := n.(json.Object)
		_, ok := provider_credential_open(pc_str(no, "token"), &kr, pc_str(no, "owner_user_id"), pc_str(no, "provider"), pc_str(no, "kind"), context.temp_allocator)
		testing.expectf(t, !ok, "%s must not open", pc_str(no, "name"))
	}
	// Unsafe parts and unknown kinds build no AAD; plaintext is not an envelope.
	_, bad_kind := provider_credential_aad(owner, provider, "password", context.temp_allocator)
	_, bad_owner := provider_credential_aad("usr|x", provider, "api_key", context.temp_allocator)
	_, empty_owner := provider_credential_aad("", provider, "api_key", context.temp_allocator)
	testing.expect(t, !bad_kind && !bad_owner && !empty_owner)
	testing.expect(t, !provider_credential_envelope_well_formed("sk-ant-oat01-plaintext"))
	testing.expect(t, !provider_credential_envelope_well_formed(""))
}
