// Remote bridge vault: the persistent wrap key and the unattended unlock (C3.2, plan
// docs/plans/c3-remote-bridge-runtime-increments.md rev 3 §3.3; docs/remote-bridge-vault.md).
//
// A remote bridge holds a standing keyring wrap sealed to its persistent WRAP key
// (an ECDH P-256 key, distinct from its identity and per-boot unseal keys). The wrap
// private key is generated at first boot and kept on disk only sealed:
//
//   K      = HKDF-SHA256(salt = 32 zero bytes, IKM = state_secret ‖ hub_half,
//                        info = "heimdall-remote-wrap-key/v1|<bridge_id>")
//   sealed = "hrwk1:" hex(iv) ":" hex(AES-256-GCM_K(scalar, AAD = info) ct ‖ tag)
//
// state_secret is the Cloudflare-side secret (fd 3, memory only); hub_half is the
// 32-byte half the hub stores when the approval commits and releases only to an
// authenticated boot of this live identity (GET /api/v1/bridge/self/vault-wrap). So
// neither the saved state blob (it holds the sealed key) nor the hub database alone
// opens the vault.
//
// Every later boot fetches vault-wrap, derives K, opens the wrap key, opens the wrap
// and installs the keyring ONLY against the root pinned in the restored state, with
// the same checks as unseal v2 (owner, stored keyring superset, epoch floor and
// vault.bridge_chain_verify(expected_kind = .Remote_Bridge)) through
// bridge_vault_install_keyring. The chain proof it verifies is the one the approving
// browser delivered with its last unseal (public signed data, kept beside the
// identity as remote_chain_proof). A keyring whose epochs that proof does not attest
// (a rotation no browser has delivered to this bridge yet) is refused: fail closed.
package main

import "core:crypto"
import "core:crypto/aes"
import "core:crypto/ecdh"
import "core:crypto/hkdf"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sync"
import os_random "odin_test:lib/os_random"
import vault "odin_test:lib/vault"

REMOTE_WRAP_KEY_FILE :: "remote_wrap_key"
REMOTE_CHAIN_PROOF_FILE :: "remote_chain_proof"
REMOTE_WRAP_SEAL_PREFIX :: "hrwk1:"
REMOTE_WRAP_KDF_INFO :: "heimdall-remote-wrap-key/v1|"
REMOTE_STATE_SECRET_MIN_BYTES :: 16
REMOTE_HUB_HALF_BYTES :: 32
REMOTE_CHAIN_PROOF_MAX_BYTES :: 256 * 1024
BRIDGE_VAULT_WRAP_PATH :: [?]string{"api", "v1", "bridge", "self", "vault-wrap"}

// ── The wrap keypair (first boot, in memory until it is sealed) ─────────────

@(private = "file")
g_remote_wrap_mu: sync.Mutex
@(private = "file")
g_remote_wrap_priv: ecdh.Private_Key
@(private = "file")
g_remote_wrap_ready: bool

// bridge_remote_wrap_generate draws this bridge's persistent wrap keypair (fail
// closed on randomness). Returns its public key (temp-allocated).
bridge_remote_wrap_generate :: proc() -> (pub_hex: string, ok: bool) {
	sync.mutex_lock(&g_remote_wrap_mu)
	defer sync.mutex_unlock(&g_remote_wrap_mu)
	ecdh.private_key_clear(&g_remote_wrap_priv)
	g_remote_wrap_ready = false
	scalar: [vault.P256_PRIVATE_KEY_BYTES]byte
	defer crypto.zero_explicit(&scalar, size_of(scalar))
	for _ in 0 ..< 8 {
		if !os_random.fill(scalar[:], bridge_unseal_random_source) do return "", false
		if ecdh.private_key_set_bytes(&g_remote_wrap_priv, .SECP256R1, scalar[:]) {
			g_remote_wrap_ready = true
			break
		}
	}
	if !g_remote_wrap_ready do return "", false
	pub: [P256_POINT_SIZE]byte
	ecdh.private_key_public_bytes(&g_remote_wrap_priv, pub[:])
	return vault.hex_encode_lower(pub[:], context.temp_allocator), true
}

// bridge_remote_wrap_forget wipes the in-memory wrap key (after it is sealed, or on
// a failed enrolment).
bridge_remote_wrap_forget :: proc() {
	sync.mutex_lock(&g_remote_wrap_mu)
	defer sync.mutex_unlock(&g_remote_wrap_mu)
	ecdh.private_key_clear(&g_remote_wrap_priv)
	g_remote_wrap_ready = false
}

// ── The split key and the sealed wrap key ───────────────────────────────────

// remote_wrap_kdf derives K from the state secret and the hub half (64 lowercase hex).
// False on a short state secret or a malformed half: nothing is derived from them.
remote_wrap_kdf :: proc(state_secret, hub_half_hex, bridge_id: string, out: ^[32]byte) -> bool {
	if len(state_secret) < REMOTE_STATE_SECRET_MIN_BYTES || !keystore_bridge_id_ok(bridge_id) do return false
	if len(hub_half_hex) != REMOTE_HUB_HALF_BYTES * 2 || !vault.is_lower_hex(hub_half_hex) do return false
	ikm := make([]byte, len(state_secret) + REMOTE_HUB_HALF_BYTES, context.temp_allocator)
	defer crypto.zero_explicit(raw_data(ikm), len(ikm))
	copy(ikm, state_secret)
	if !vault.hex_decode_into(ikm[len(state_secret):], hub_half_hex) do return false
	salt: [32]byte
	info := strings.concatenate({REMOTE_WRAP_KDF_INFO, bridge_id}, context.temp_allocator)
	hkdf.extract_and_expand(.SHA256, salt[:], ikm, transmute([]byte)info, out[:])
	return true
}

// remote_wrap_seal seals a wrap private scalar under key (iv: 12 random bytes).
remote_wrap_seal :: proc(scalar: []byte, key: []byte, bridge_id: string, iv: []byte, allocator := context.allocator) -> (string, bool) {
	if len(scalar) != vault.P256_PRIVATE_KEY_BYTES || len(key) != 32 || len(iv) != vault.NONCE_BYTES do return "", false
	aad := strings.concatenate({REMOTE_WRAP_KDF_INFO, bridge_id}, context.temp_allocator)
	ct: [vault.P256_PRIVATE_KEY_BYTES + vault.TAG_BYTES]byte
	defer crypto.zero_explicit(&ct, size_of(ct))
	gcm: aes.Context_GCM
	aes.init_gcm(&gcm, key)
	defer aes.reset_gcm(&gcm)
	aes.seal_gcm(&gcm, ct[:len(scalar)], ct[len(scalar):], iv, transmute([]byte)aad, scalar)
	return strings.concatenate({REMOTE_WRAP_SEAL_PREFIX, vault.hex_encode_lower(iv, context.temp_allocator), ":", vault.hex_encode_lower(ct[:], context.temp_allocator)}, allocator), true
}

// remote_wrap_open opens remote_wrap_seal's output into out. False on any mismatch
// (wrong K, another bridge's sealed key, tampering).
remote_wrap_open :: proc(text: string, key: []byte, bridge_id: string, out: ^[vault.P256_PRIVATE_KEY_BYTES]byte) -> bool {
	t := strings.trim_space(text)
	if !strings.has_prefix(t, REMOTE_WRAP_SEAL_PREFIX) || len(key) != 32 do return false
	parts := strings.split(t[len(REMOTE_WRAP_SEAL_PREFIX):], ":", context.temp_allocator)
	if len(parts) != 2 || len(parts[0]) != vault.NONCE_BYTES * 2 || len(parts[1]) != (vault.P256_PRIVATE_KEY_BYTES + vault.TAG_BYTES) * 2 do return false
	if !vault.is_lower_hex(parts[0]) || !vault.is_lower_hex(parts[1]) do return false
	iv: [vault.NONCE_BYTES]byte
	ct: [vault.P256_PRIVATE_KEY_BYTES + vault.TAG_BYTES]byte
	if !vault.hex_decode_into(iv[:], parts[0]) || !vault.hex_decode_into(ct[:], parts[1]) do return false
	aad := strings.concatenate({REMOTE_WRAP_KDF_INFO, bridge_id}, context.temp_allocator)
	gcm: aes.Context_GCM
	aes.init_gcm(&gcm, key)
	defer aes.reset_gcm(&gcm)
	n := vault.P256_PRIVATE_KEY_BYTES
	if !aes.open_gcm(&gcm, out[:], iv[:], transmute([]byte)aad, ct[:n], ct[n:]) {
		crypto.zero_explicit(out, size_of(out^))
		return false
	}
	return true
}

@(private = "file")
remote_vault_file_path :: proc(bridge_id, name: string) -> (string, bool) {
	if !keystore_bridge_id_ok(bridge_id) do return "", false
	dir, ok := bridge_vault_bridge_dir(bridge_id, context.temp_allocator)
	if !ok do return "", false
	return strings.concatenate({dir, name}, context.temp_allocator), true
}

// remote_wrap_key_path: the sealed wrap key, beside the identity in the bridge's 0700
// config directory (.config/heimdall/bridges/<bridge_id>/, in the saved state).
remote_wrap_key_path :: proc(bridge_id: string) -> (string, bool) {
	return remote_vault_file_path(bridge_id, REMOTE_WRAP_KEY_FILE)
}

remote_chain_proof_path :: proc(bridge_id: string) -> (string, bool) {
	return remote_vault_file_path(bridge_id, REMOTE_CHAIN_PROOF_FILE)
}

// bridge_remote_store_chain_proof keeps the chain proof of an accepted unseal (public,
// signed data) for the next unattended unlock. 0600 file, atomic replace.
bridge_remote_store_chain_proof :: proc(bridge_id: string, proof_value: json.Value) -> bool {
	path, ok := remote_chain_proof_path(bridge_id)
	if !ok do return false
	data, err := json.marshal(proof_value, allocator = context.temp_allocator)
	if err != nil || len(data) == 0 || len(data) > REMOTE_CHAIN_PROOF_MAX_BYTES do return false
	return bridge_retry_atomic_write(path, data)
}

// ── vault-wrap ──────────────────────────────────────────────────────────────

// Remote_Vault_Wrap is the data of GET /api/v1/bridge/self/vault-wrap.
Remote_Vault_Wrap :: struct {
	device_id:         string,
	directory_version: i64,
	current_epoch:     i64,
	wrap:              json.Value,
	hub_half:          string,
}

// remote_vault_wrap_decode reads the API envelope {"data": {...}} (temp-allocated).
remote_vault_wrap_decode :: proc(body: string) -> (vw: Remote_Vault_Wrap, ok: bool) {
	env: struct {
		data: Remote_Vault_Wrap,
	}
	if !vault.wire_decode(body, &env) do return {}, false
	vw = env.data
	if vw.device_id == "" || vw.wrap == nil || len(vw.hub_half) != REMOTE_HUB_HALF_BYTES * 2 || !vault.is_lower_hex(vw.hub_half) do return {}, false
	return vw, true
}

// bridge_remote_seal_wrap_key (first boot, step 5): seal the in-memory wrap private
// key under K = KDF(state_secret, hub_half) and persist it. The wrap the hub released
// must be for this bridge's own directory identity and open with that key, so a
// sealed key is never written for a wrap it cannot open.
bridge_remote_seal_wrap_key :: proc(bridge_id, state_secret: string, vw: ^Remote_Vault_Wrap) -> (ok: bool, err_msg: string) {
	owner := bridge_enrolled_owner_user_id(bridge_id)
	identity := bridge_identity_public_key_hex(bridge_id)
	if owner == "" || identity == "" do return false, "this bridge has no committed identity"
	own_device, dev_ok := vault.device_id_from_sign_pub(identity, context.temp_allocator)
	if !dev_ok || vw.device_id != own_device do return false, "vault-wrap names another device than this bridge's identity"
	kw, _, w_ok := vault.wrap_from_value(vw.wrap, context.temp_allocator)
	if !w_ok || kw.recipient_device_id != own_device do return false, "vault-wrap is malformed or not addressed to this bridge"
	key: [32]byte
	defer crypto.zero_explicit(&key, size_of(key))
	if !remote_wrap_kdf(state_secret, vw.hub_half, bridge_id, &key) do return false, "the state secret or hub half is unusable"
	scalar: [vault.P256_PRIVATE_KEY_BYTES]byte
	defer crypto.zero_explicit(&scalar, size_of(scalar))
	{
		sync.mutex_lock(&g_remote_wrap_mu)
		defer sync.mutex_unlock(&g_remote_wrap_mu)
		if !g_remote_wrap_ready do return false, "no wrap key in memory"
		kr, opened := vault.wrap_open(&kw, owner, &g_remote_wrap_priv)
		vault.keyring_wipe(&kr)
		if !opened do return false, "the standing wrap does not open with this bridge's wrap key"
		ecdh.private_key_bytes(&g_remote_wrap_priv, scalar[:])
	}
	iv: [vault.NONCE_BYTES]byte
	if !os_random.fill(iv[:], bridge_unseal_random_source) do return false, "no randomness to seal the wrap key"
	sealed, s_ok := remote_wrap_seal(scalar[:], key[:], bridge_id, iv[:], context.temp_allocator)
	if !s_ok do return false, "the wrap key could not be sealed"
	path, p_ok := remote_wrap_key_path(bridge_id)
	if !p_ok || !bridge_retry_atomic_write(path, transmute([]byte)sealed) do return false, "the sealed wrap key could not be written"
	return true, ""
}

// bridge_remote_unlock_with (every later boot): open the standing wrap with the
// sealed wrap key and install its keyring against the pinned root. Nothing is
// installed unless every check passes.
bridge_remote_unlock_with :: proc(bridge_id, state_secret: string, vw: ^Remote_Vault_Wrap) -> (ok: bool, err_msg: string) {
	// Only against a root pinned by the approver's unseal (first boot). Checked first,
	// before any key material is touched.
	floor, floor_status := keystore_read_epoch_floor(bridge_id)
	if floor_status != .Found || !floor.root.set do return false, "no account root is pinned; vault-wrap unlock refused"
	owner := bridge_enrolled_owner_user_id(bridge_id)
	identity := bridge_identity_public_key_hex(bridge_id)
	if owner == "" || identity == "" do return false, "this bridge has no identity"
	own_device, dev_ok := vault.device_id_from_sign_pub(identity, context.temp_allocator)
	if !dev_ok || vw.device_id != own_device do return false, "vault-wrap names another device than this bridge's identity"
	kw, _, w_ok := vault.wrap_from_value(vw.wrap, context.temp_allocator)
	if !w_ok || kw.recipient_device_id != own_device || i64(kw.current_epoch) != vw.current_epoch do return false, "vault-wrap is malformed or not addressed to this bridge"
	path, p_ok := remote_wrap_key_path(bridge_id)
	if !p_ok do return false, "no sealed wrap key path"
	sealed, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil do return false, "the sealed wrap key is missing"
	key: [32]byte
	defer crypto.zero_explicit(&key, size_of(key))
	if !remote_wrap_kdf(state_secret, vw.hub_half, bridge_id, &key) do return false, "the state secret or hub half is unusable"
	scalar: [vault.P256_PRIVATE_KEY_BYTES]byte
	defer crypto.zero_explicit(&scalar, size_of(scalar))
	if !remote_wrap_open(string(sealed), key[:], bridge_id, &scalar) do return false, "the sealed wrap key does not open (wrong state secret or hub half)"
	priv: ecdh.Private_Key
	defer ecdh.private_key_clear(&priv)
	if !ecdh.private_key_set_bytes(&priv, .SECP256R1, scalar[:]) do return false, "the sealed wrap key is not a P-256 key"
	kr, opened := vault.wrap_open(&kw, owner, &priv)
	defer vault.keyring_wipe(&kr)
	if !opened do return false, "the standing wrap does not open with this bridge's wrap key"
	proof_path, pp_ok := remote_chain_proof_path(bridge_id)
	if !pp_ok do return false, "no chain proof path"
	proof_text, proof_err := os.read_entire_file(proof_path, context.temp_allocator)
	if proof_err != nil || len(proof_text) == 0 || len(proof_text) > REMOTE_CHAIN_PROOF_MAX_BYTES do return false, "no chain proof is stored for this bridge"
	proof, perr := json.parse(proof_text, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != nil do return false, "the stored chain proof is malformed"
	return bridge_vault_install_keyring(bridge_id, identity, &kr, proof, "", allow_first_pin = false)
}
