#+build !windows
package main

// C3.2 (plan docs/plans/c3-remote-bridge-runtime-increments.md rev 3 §3.3, §3.4, row
// 3.2): remote first boot, first pin, unattended unlock and the report, bridge side.
// The hub is faked through Remote_Enrol_Deps; the browser's unseal v2 goes through the
// real bridge_unseal_decrypt_and_verify, and the standing wrap is a real ECDH wrap.

import "base:runtime"
import "core:c"
import "core:crypto"
import "core:crypto/ecdh"
import "core:crypto/ecdsa"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import vault "odin_test:lib/vault"

@(private = "file")
RE_S :: "ABCD-EFGH-JKLM-NP"
@(private = "file")
RE_SALT :: "00112233445566778899aabbccddeeff"
@(private = "file")
RE_HUB :: "http://keystore.test.invalid:1" // the test keystore scope's hub
@(private = "file")
RE_STATE_SECRET :: "cf-state-secret-0123456789abcdef"
@(private = "file")
RE_HUB_HALF :: "5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a"
@(private = "file")
RE_OTHER_HALF :: "a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5"
@(private = "file")
RE_BOOT_TOKEN :: "boot-token-c32"
@(private = "file")
RE_START_ID :: "start_c32"
@(private = "file")
RE_KEY_2 :: "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"

// ---- Fixture -----------------------------------------------------------------------

@(private = "file")
RE_Fixture :: struct {
	sb:               Bridge_Vault_Test_Sandbox,
	id:               string,
	saved_boot:       Remote_Boot,
	saved_active:     bool,
	saved_daemon_id:  string,
	saved_daemon_url: string,
	saved_send:       Remote_Report_Send,
	saved_exit:       proc(code: int),
}

// Captured by the report and exit seams (tests hold bridge_test_config_mutex).
@(private = "file")
re_reports: [dynamic]Remote_Report_Wire
@(private = "file")
re_exit_code: int

@(private = "file")
re_capture_report :: proc(api_base: string, body: Remote_Report_Wire) -> bool {
	context.allocator = runtime.heap_allocator()
	append(&re_reports, Remote_Report_Wire{owner = strings.clone(body.owner), start_id = strings.clone(body.start_id), boot_token = strings.clone(body.boot_token), reason = strings.clone(body.reason)})
	return true
}

@(private = "file")
re_open :: proc(t: ^testing.T, label: string) -> (f: RE_Fixture, ok: bool) {
	f.sb = bridge_vault_test_sandbox_open(t, label) or_return
	f.id, _ = keystore_test_bridge_ids()
	keystore_lock_and_purge(f.id)
	_ = keystore_delete_identity_key(f.id)
	bridge_unseal_forget_identity()
	unseal_nonce_cache_clear(&g_unseal_nonce_cache)
	bridge_pairing_disarm()
	f.saved_boot, f.saved_active = bridge_remote, sync.atomic_load(&bridge_remote_active)
	f.saved_daemon_id, f.saved_daemon_url = bridge_config.daemon_id, bridge_config.daemon_url
	f.saved_send, f.saved_exit = bridge_remote_report_send, bridge_remote_exit
	heap := runtime.heap_allocator()
	// S and the salt arrive heap-allocated from fd 3 (they are wiped in place).
	bridge_remote = Remote_Boot{
		owner = TEST_VAULT_USER_ID, hub_url = RE_HUB, state_url = "http://127.0.0.1:9/v1/c/usr/state", state_token = "statetok",
		boot_token = RE_BOOT_TOKEN, start_id = RE_START_ID, state_secret = RE_STATE_SECRET,
		pair_code = strings.clone(RE_S, heap), pair_salt = strings.clone(RE_SALT, heap),
	}
	sync.atomic_store(&bridge_remote_active, true)
	bridge_remote_report_send = re_capture_report
	bridge_remote_exit = proc(code: int) {re_exit_code = code}
	re_exit_code = -1
	clear(&re_reports)
	bridge_config.daemon_id = f.id
	bridge_config.daemon_url = RE_HUB
	return f, true
}

@(private = "file")
re_close :: proc(f: ^RE_Fixture) {
	keystore_lock_and_purge(f.id)
	_ = keystore_delete_identity_key(f.id)
	bridge_unseal_forget_identity()
	unseal_nonce_cache_clear(&g_unseal_nonce_cache)
	bridge_pairing_disarm()
	bridge_remote_wrap_forget()
	bridge_remote = f.saved_boot
	sync.atomic_store(&bridge_remote_active, f.saved_active)
	bridge_config.daemon_id, bridge_config.daemon_url = f.saved_daemon_id, f.saved_daemon_url
	bridge_remote_report_send, bridge_remote_exit = f.saved_send, f.saved_exit
	bridge_remote_report_reason = .None
	_ = bridge_keystore_set_hub("")
	bridge_vault_test_sandbox_close(&f.sb)
}

// ---- The fake hub and approving browser --------------------------------------------

@(private = "file")
RE_Pin_Mode :: enum {
	Good,             // the approver's unseal v2 with its pair_mac (remote kind)
	No_Pair_Mac,      // a first unseal without a pair_mac
	Forged_Pair_Mac,  // a pair_mac not under S
	Local_Kind,       // a valid pair_mac, but the approval names a local bridge
	Substituted_Root, // the hub's own root and vault, with the approver's pair_mac
}

@(private = "file")
RE_Hub :: struct {
	now_ms:          i64,
	approve_on_poll: int, // 0: never
	idle_status:     Bridge_Enroll_Poll_Status,
	polls:           int,
	authorizes:      int,
	req:             Bridge_Authorize_Request,
	derive_code:     string,
	derive_ctx:      vault.Pair_Context,
	id:              string,
	kr:              vault.Vault_Keyring,
	mode:            RE_Pin_Mode,
	completes:       int,
	unseal_ok:       bool,
	unseal_msg:      string,
	hub_half:        string,
	wrap_body:       string,
	vault_wraps:     int,
	saves:           int,
	blob:            []byte, // heap
	wrap_fail_first: int,    // the first N vault-wrap answers are wrap_fail_status
	wrap_fail_status: int,
}

@(private = "file")
re_deps :: proc(h: ^RE_Hub) -> Remote_Enrol_Deps {
	return Remote_Enrol_Deps{
		ctx = h,
		now_ms = proc(ctx: rawptr) -> i64 {return (^RE_Hub)(ctx).now_ms},
		sleep_ms = proc(ctx: rawptr, ms: int) {(^RE_Hub)(ctx).now_ms += i64(ms)},
		derive = proc(ctx: rawptr, code: string, c: vault.Pair_Context) -> (vault.Pair_Keys, bool) {
			h := (^RE_Hub)(ctx)
			h.derive_code = strings.clone(code, context.temp_allocator)
			h.derive_ctx = vault.Pair_Context{kind = strings.clone(c.kind, context.temp_allocator), hub_origin = strings.clone(c.hub_origin, context.temp_allocator), pair_salt = strings.clone(c.pair_salt, context.temp_allocator)}
			// The stretch itself is pinned by the vault vectors; start from its output.
			return test_pair_keys(), true
		},
		authorize = proc(ctx: rawptr, api_base: string, req: Bridge_Authorize_Request) -> (out: Bridge_Authorize_Response, status: int, ok: bool) {
			h := (^RE_Hub)(ctx)
			h.authorizes += 1
			h.req = req
			// The request borrows the boot values, which are wiped in place later.
			h.req.pair_salt = strings.clone(req.pair_salt, context.temp_allocator)
			h.req.pair_hub_origin = strings.clone(req.pair_hub_origin, context.temp_allocator)
			out.data.device_code = "dc_c32"
			out.data.interval = 5
			out.data.expires_in = 900
			return out, 200, true
		},
		poll = proc(ctx: rawptr, api_base, device_code, verifier, epoch: string) -> (Bridge_Enroll_Poll_Status, Bridge_Enroll_Credential, int) {
			h := (^RE_Hub)(ctx)
			h.polls += 1
			if h.approve_on_poll > 0 && h.polls >= h.approve_on_poll {
				return .Approved, Bridge_Enroll_Credential{bridge_id = h.id, owner_user_id = TEST_VAULT_USER_ID, access_token = "hba_c32.secret", enrollment_pending = true}, 0
			}
			return h.idle_status, {}, 0
		},
		complete = proc(ctx: rawptr, cred: Bridge_Enroll_Credential, api_base: string, deadline_ms: i64) -> bool {
			h := (^RE_Hub)(ctx)
			h.completes += 1
			h.unseal_ok, h.unseal_msg = re_browser_unseal(h)
			if h.unseal_ok do h.wrap_body = re_wrap_body(&h.kr, h.req.bridge_wrap_public_key, bridge_identity_public_key_hex(h.id), h.hub_half)
			return h.unseal_ok
		},
		vault_wrap = proc(ctx: rawptr, api_base, access_token: string) -> (int, string, bool) {
			h := (^RE_Hub)(ctx)
			h.vault_wraps += 1
			if h.wrap_fail_first > 0 {
				h.wrap_fail_first -= 1
				return h.wrap_fail_status, "{}", true
			}
			if h.wrap_body == "" do return 403, "{}", true
			return 200, h.wrap_body, true
		},
		save = proc(ctx: rawptr) -> bool {
			h := (^RE_Hub)(ctx)
			h.saves += 1
			// The packer names entries relative to the root as listed; resolve /tmp's
			// symlink (macOS) so the listing and the root agree.
			home := os.get_env("HOME", context.temp_allocator)
			if real := posix.realpath(strings.clone_to_cstring(home, context.temp_allocator)); real != nil {
				home = strings.clone(string(real), context.temp_allocator)
				posix.free(real)
			}
			blob, _, ok := remote_state_pack(home, runtime.heap_allocator())
			h.blob = blob
			return ok
		},
	}
}

@(private = "file")
re_now :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private = "file")
re_nonce_counter: int

@(private = "file")
re_nonce :: proc() -> string {
	re_nonce_counter += 1
	return fmt.tprintf("n_c32_%d_%d", re_now(), re_nonce_counter)
}

// re_root_vault_id: the vault id of an account root scalar.
@(private = "file")
re_root :: proc(scalar_hex: string) -> (priv: ecdsa.Private_Key, pub_hex: string, dev_id: string) {
	scalar: [32]byte
	_ = vault.hex_decode_into(scalar[:], scalar_hex)
	_ = ecdsa.private_key_set_bytes(&priv, .SECP256R1, scalar[:])
	pub: [65]byte
	ecdsa.private_key_public_bytes(&priv, pub[:])
	pub_hex = vault.hex_encode_lower(pub[:], context.temp_allocator)
	dev_id, _ = vault.device_id_from_sign_pub(pub_hex, context.temp_allocator)
	return
}

// re_browser_unseal: the approving browser's delivery over unseal v2 (or a hostile
// hub's), through the real bridge path.
@(private = "file")
re_browser_unseal :: proc(h: ^RE_Hub) -> (bool, string) {
	now := re_now()
	opts := Test_Unseal_Options{subject_kind = "remote_bridge"}
	kr := h.kr
	switch h.mode {
	case .Good:
	case .No_Pair_Mac:
		opts.no_pair_mac = true
	case .Forged_Pair_Mac:
		opts.pair_mac_override = strings.repeat("ab", 32, context.temp_allocator)
	case .Local_Kind:
		opts.subject_kind = "bridge"
	case .Substituted_Root:
		// The hub's own genesis and vault, with the pair_mac the approver made for the
		// real root (the hub has no S, so it cannot make one for its own).
		opts.pair_mac_override = test_pair_mac(test_chain_proof(h.id, &h.kr, TEST_ACCOUNT_ROOT_SCALAR, "remote_bridge"))
		opts.root_scalar = TEST_ACCOUNT_ROOT_OTHER
		_, other_pub, _ := re_root(TEST_ACCOUNT_ROOT_OTHER)
		kr.vault_id, _ = vault.vault_id_from_root_sign_pub(other_pub)
	}
	payload := test_create_unseal_v2_payload(h.id, &kr, now, re_nonce(), opts)
	defer delete(payload)
	return bridge_unseal_decrypt_and_verify(payload, h.id, now)
}

// re_wrap_body: GET vault-wrap's answer, a real standing wrap of kr sealed to the
// bridge's wrap public key and signed by the account root (the approver).
@(private = "file")
re_wrap_body :: proc(kr: ^vault.Vault_Keyring, wrap_pub_hex, identity_hex, hub_half: string, recipient_override := "") -> string {
	dev, _ := vault.device_id_from_sign_pub(identity_hex, context.temp_allocator)
	if recipient_override != "" do dev = recipient_override
	eph: ecdh.Private_Key
	defer ecdh.private_key_clear(&eph)
	_ = ecdh.private_key_generate(&eph, .SECP256R1)
	eph_pub: [P256_POINT_SIZE]byte
	ecdh.private_key_public_bytes(&eph, eph_pub[:])
	raw: [P256_POINT_SIZE]byte
	_ = vault.hex_decode_into(raw[:], wrap_pub_hex)
	peer: ecdh.Public_Key
	_ = ecdh.public_key_set_bytes(&peer, .SECP256R1, raw[:])
	shared: [32]byte
	defer crypto.zero_explicit(&shared, size_of(shared))
	_ = ecdh.ecdh(&eph, &peer, shared[:])
	iv: [vault.NONCE_BYTES]byte
	crypto.rand_bytes(iv[:])
	owner := vault.keyring_user_id(kr)
	aad, _ := vault.wrap_aad(owner, dev, 7, kr.current_epoch, context.temp_allocator)
	ct, tag := test_aes_gcm_hkdf_seal(shared[:], vault.WRAP_INFO, iv[:], aad, test_keyring_bytes(kr))
	root, _, root_id := re_root(TEST_ACCOUNT_ROOT_SCALAR)
	defer ecdsa.private_key_clear(&root)
	kw := vault.Keyring_Wrap{
		alg = vault.WRAP_ALG_ECDH_P256_HKDF_AES, recipient_device_id = dev, directory_version = 7, current_epoch = kr.current_epoch,
		ephemeral_public_key = vault.hex_encode_lower(eph_pub[:], context.temp_allocator), iv = vault.hex_encode_lower(iv[:], context.temp_allocator),
		ciphertext = strings.concatenate({ct, tag}, context.temp_allocator), wrapped_by_device_id = root_id,
	}
	stmt, _ := vault.wrap_statement(&kw, owner, context.temp_allocator)
	sig, _ := vault.sign_p256(&root, transmute([]byte)stmt)
	sig_text, _ := vault.signature_object(&sig, context.temp_allocator)
	signed, _ := vault.wrap_signed_json(&kw, sig_text, context.temp_allocator)
	identity_dev, _ := vault.device_id_from_sign_pub(identity_hex, context.temp_allocator)
	return strings.concatenate({`{"data":{"device_id":"`, identity_dev, `","directory_version":7,"current_epoch":`, fmt.tprintf("%d", kr.current_epoch), `,"wrap":`, signed, `,"hub_half":"`, hub_half, `"}}`}, context.temp_allocator)
}

@(private = "file")
re_hub_free :: proc(h: ^RE_Hub) {
	vault.keyring_wipe(&h.kr)
	delete(h.blob, runtime.heap_allocator())
	h.blob = nil
}

@(private = "file")
re_hub :: proc(f: ^RE_Fixture) -> RE_Hub {
	return RE_Hub{now_ms = bridge_now_unix_ms(), approve_on_poll = 1, idle_status = .Pending, id = f.id, kr = test_keyring_from_hex(TEST_VAULT_KEY_HEX, 1), hub_half = RE_HUB_HALF}
}

// re_enrol runs a successful first boot.
@(private = "file")
re_enrol :: proc(t: ^testing.T, f: ^RE_Fixture, h: ^RE_Hub) -> bool {
	r := bridge_remote_enrol_first_boot(re_deps(h))
	return testing.expectf(t, r.outcome == .Enrolled, "first boot enrolled: %v %s (unseal: %s)", r.outcome, r.message, h.unseal_msg)
}

// re_restart: what a container restart leaves: the saved files (identity, floor and
// chain proof; the sealed wrap key), and no keyring (@u is gone), no pairing.
@(private = "file")
re_restart :: proc(f: ^RE_Fixture) {
	keystore_lock_and_purge(f.id)
	bridge_unseal_forget_identity()
	bridge_pairing_disarm()
	bridge_remote_wrap_forget()
}

@(private = "file")
re_fetch_body: string
@(private = "file")
re_fetch_status: int
@(private = "file")
re_fetch_calls: int

@(private = "file")
re_fetch :: proc(ctx: rawptr, api_base, access_token: string) -> (int, string, bool) {
	re_fetch_calls += 1
	return re_fetch_status, re_fetch_body, true
}

@(private = "file")
re_unlock :: proc(body: string, status := 200) -> (Remote_Unlock_Outcome, string) {
	re_fetch_body, re_fetch_status, re_fetch_calls = body, status, 0
	return bridge_remote_unlock_at_start(re_fetch, proc(ms: int) {})
}

@(private = "file")
re_has_keyring :: proc(id: string) -> bool {
	kr, ok := keystore_read_vault_keyring(id)
	vault.keyring_wipe(&kr)
	return ok
}

// ---- Tests ----------------------------------------------------------------------------

@(test)
test_remote_first_boot_enrols_as_remote_bridge_with_the_browsers_s_and_saves_the_pin :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f, ok := re_open(t, "c32-first"); if !ok do return
	defer re_close(&f)
	h := re_hub(&f); defer re_hub_free(&h)
	if !re_enrol(t, &f, &h) do return
	// The browser's S and salt, kind remote_bridge, bound to the hub's pairing origin.
	origin, _ := bridge_hub_pair_origin(RE_HUB, context.temp_allocator)
	testing.expect_value(t, h.derive_code, RE_S)
	testing.expect_value(t, h.derive_ctx.kind, "remote_bridge")
	testing.expect_value(t, h.derive_ctx.pair_salt, RE_SALT)
	testing.expect_value(t, h.derive_ctx.hub_origin, origin)
	// One grant (no reissue), kind remote_bridge, with a distinct persistent wrap key.
	testing.expect_value(t, h.authorizes, 1)
	testing.expect_value(t, h.req.bridge_device_kind, "remote_bridge")
	testing.expect(t, vault.valid_p256_public_hex(h.req.bridge_wrap_public_key), "wrap key sent")
	testing.expect(t, h.req.bridge_wrap_public_key != h.req.bridge_public_key && h.req.bridge_wrap_public_key != h.req.bridge_identity_public_key, "wrap key distinct")
	testing.expect_value(t, h.req.pair_salt, RE_SALT)
	testing.expect_value(t, h.req.pair_hub_origin, origin)
	// Pinned by the approver's unseal; the wrap key sealed; one save with both in it.
	testing.expect(t, h.unseal_ok, "the approver's unseal pinned the root")
	testing.expect(t, bridge_account_fingerprint(f.id) != "", "account root pinned")
	testing.expect_value(t, h.vault_wraps, 1)
	testing.expect_value(t, h.saves, 1)
	wrap_path, _ := remote_wrap_key_path(f.id)
	proof_path, _ := remote_chain_proof_path(f.id)
	testing.expect(t, os.exists(wrap_path) && os.exists(proof_path), "sealed wrap key and chain proof persisted")
	testing.expectf(t, strings.contains(string(h.blob), REMOTE_WRAP_KEY_FILE) && strings.contains(string(h.blob), REMOTE_CHAIN_PROOF_FILE), "both are in the first saved blob (%d bytes)", len(h.blob))
	if info, err := os.stat(wrap_path, context.temp_allocator); err == nil {
		testing.expect(t, info.mode & os.Permissions{.Read_Group, .Write_Group, .Read_Other, .Write_Other} == {}, "sealed wrap key is 0600")
	}
	sealed, _ := os.read_entire_file(wrap_path, context.temp_allocator)
	testing.expect(t, strings.has_prefix(string(sealed), REMOTE_WRAP_SEAL_PREFIX), "only the sealed form is on disk")
	// S is wiped and nothing may pin again.
	testing.expect_value(t, bridge_remote.pair_code, "")
	testing.expect(t, !bridge_pairing_is_armed(), "pair keys disarmed")
}

@(test)
test_remote_pair_key_mac_uses_the_remote_payload :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f, ok := re_open(t, "c32-mac"); if !ok do return
	defer re_close(&f)
	h := re_hub(&f); defer re_hub_free(&h)
	h.approve_on_poll = 0
	h.idle_status = .Denied
	_ = bridge_remote_enrol_first_boot(re_deps(&h))
	keys := test_pair_keys()
	defer vault.pair_keys_wipe(&keys)
	remote_payload, p_ok := vault.pair_remote_bridge_payload(h.req.bridge_identity_public_key, h.req.bridge_public_key, h.req.bridge_wrap_public_key, h.req.code_challenge, context.temp_allocator)
	want, _ := vault.pair_key_mac_hex(&keys, "remote_bridge", remote_payload, context.temp_allocator)
	testing.expect(t, p_ok && h.req.pair_key_mac == want, "key_mac covers identity | ECDH | wrap | challenge under kind remote_bridge")
	local_payload, _ := vault.pair_bridge_payload(h.req.bridge_identity_public_key, h.req.bridge_public_key, h.req.code_challenge, context.temp_allocator)
	local_mac, _ := vault.pair_key_mac_hex(&keys, "bridge", local_payload, context.temp_allocator)
	testing.expect(t, h.req.pair_key_mac != local_mac, "never the local bridge payload")
	testing.expect_value(t, h.req.pair_lookup, vault.pair_lookup_hex(&keys, context.temp_allocator))
	// A hub that swaps the wrap key breaks the MAC the approver checks.
	swapped, _ := vault.pair_remote_bridge_payload(h.req.bridge_identity_public_key, h.req.bridge_public_key, h.req.bridge_identity_public_key, h.req.code_challenge, context.temp_allocator)
	swapped_mac, _ := vault.pair_key_mac_hex(&keys, "remote_bridge", swapped, context.temp_allocator)
	testing.expect(t, swapped_mac != h.req.pair_key_mac, "a substituted wrap key does not verify")
}

@(test)
test_remote_first_pin_without_a_valid_pair_mac_is_refused :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	for mode in ([]RE_Pin_Mode{.No_Pair_Mac, .Forged_Pair_Mac, .Local_Kind}) {
		f, ok := re_open(t, "c32-pairmac"); if !ok do return
		h := re_hub(&f)
		h.mode = mode
		r := bridge_remote_enrol_first_boot(re_deps(&h))
		testing.expectf(t, r.outcome == .Failed, "%v: not enrolled (%v)", mode, r.outcome)
		testing.expectf(t, !h.unseal_ok, "%v: unseal refused", mode)
		if mode != .Local_Kind do testing.expectf(t, strings.contains(h.unseal_msg, "pairing"), "%v: refused for the pairing proof: %s", mode, h.unseal_msg)
		testing.expectf(t, bridge_account_fingerprint(f.id) == "", "%v: nothing pinned", mode)
		testing.expectf(t, h.vault_wraps == 0 && h.saves == 0, "%v: no vault-wrap, no save", mode)
		wrap_path, _ := remote_wrap_key_path(f.id)
		testing.expectf(t, !os.exists(wrap_path), "%v: no sealed wrap key", mode)
		testing.expect_value(t, len(re_reports), 0)
		re_hub_free(&h)
		re_close(&f)
	}
}

@(test)
test_remote_hub_substituted_root_on_first_boot_is_refused :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f, ok := re_open(t, "c32-root"); if !ok do return
	defer re_close(&f)
	h := re_hub(&f); defer re_hub_free(&h)
	h.mode = .Substituted_Root
	r := bridge_remote_enrol_first_boot(re_deps(&h))
	testing.expectf(t, r.outcome == .Failed && !h.unseal_ok, "a hub-substituted root is refused: %s", h.unseal_msg)
	testing.expect(t, strings.contains(h.unseal_msg, "pairing"), h.unseal_msg)
	testing.expect(t, bridge_account_fingerprint(f.id) == "", "the hub's root is not pinned")
	testing.expect(t, !re_has_keyring(f.id), "no keyring installed")
	testing.expect_value(t, h.saves, 0)
}

@(test)
test_remote_vault_wrap_unlock_with_no_pinned_root_is_refused :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f, ok := re_open(t, "c32-nopin"); if !ok do return
	defer re_close(&f)
	// An enrolled identity whose root was never pinned, holding a valid sealed wrap key,
	// a valid chain proof and a valid wrap: still refused.
	if !testing.expect(t, test_provision_identity(f.id)) do return
	bridge_pairing_disarm()
	kr := test_keyring_from_hex(TEST_VAULT_KEY_HEX, 1)
	defer vault.keyring_wipe(&kr)
	wrap_pub, _ := bridge_remote_wrap_generate()
	body := re_wrap_body(&kr, wrap_pub, bridge_identity_public_key_hex(f.id), RE_HUB_HALF)
	vw, vw_ok := remote_vault_wrap_decode(body)
	if !testing.expect(t, vw_ok) do return
	sealed, msg := bridge_remote_seal_wrap_key(f.id, RE_STATE_SECRET, &vw)
	if !testing.expectf(t, sealed, "seal: %s", msg) do return
	proof, _ := json.parse_string(test_chain_proof(f.id, &kr, TEST_ACCOUNT_ROOT_SCALAR, "remote_bridge"), json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	testing.expect(t, bridge_remote_store_chain_proof(f.id, proof))
	outcome, why := re_unlock(body)
	testing.expectf(t, outcome == .Report_And_Exit && strings.contains(why, "pinned"), "refused: %v %s", outcome, why)
	testing.expect(t, bridge_account_fingerprint(f.id) == "", "an unattended unlock never pins")
	testing.expect(t, !re_has_keyring(f.id), "no keyring installed")
}

@(test)
test_remote_s_and_pair_keys_are_never_in_the_blob_or_on_disk :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f, ok := re_open(t, "c32-secrets"); if !ok do return
	defer re_close(&f)
	h := re_hub(&f); defer re_hub_free(&h)
	if !re_enrol(t, &f, &h) do return
	keys := test_pair_keys()
	defer vault.pair_keys_wipe(&keys)
	symbols, _ := strings.remove_all(RE_S, "-", context.temp_allocator)
	needles := []string{
		RE_S, symbols, strings.to_lower(symbols, context.temp_allocator),
		vault.hex_encode_lower(keys.lookup[:], context.temp_allocator), vault.hex_encode_lower(keys.mac_key[:], context.temp_allocator),
		RE_STATE_SECRET, RE_HUB_HALF, RE_BOOT_TOKEN,
	}
	// Every file under HOME (the whole disk the bridge wrote), and the saved blob.
	files := make([dynamic]string, context.temp_allocator)
	walk :: proc(dir: string, out: ^[dynamic]string) {
		infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil do return
		for fi in infos {
			if fi.type == .Directory do walk(fi.fullpath, out)
			else do append(out, fi.fullpath)
		}
	}
	walk(f.sb.dir, &files)
	testing.expect(t, len(files) >= 2, "the bridge wrote its files under HOME")
	for path in files {
		data, _ := os.read_entire_file(path, context.temp_allocator)
		for n in needles do testing.expectf(t, !strings.contains(string(data), n), "%s holds a secret (%d bytes)", path, len(n))
	}
	testing.expect(t, len(h.blob) > 0, "a blob was saved")
	for n in needles do testing.expectf(t, !strings.contains(string(h.blob), n), "the blob holds a secret (%d bytes)", len(n))
	// In memory: S and the salt are wiped, the pair keys disarmed.
	testing.expect_value(t, bridge_remote.pair_code, "")
	testing.expect_value(t, bridge_remote.pair_salt, "")
	testing.expect(t, !bridge_pairing_is_armed(), "pair keys disarmed")
}

@(test)
test_remote_enrolment_not_approved_before_the_code_expires_exits_without_a_report :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	for idle in ([]Bridge_Enroll_Poll_Status{.Pending, .Expired}) {
		f, ok := re_open(t, "c32-expiry"); if !ok do return
		h := re_hub(&f)
		h.approve_on_poll = 0
		h.idle_status = idle
		start := h.now_ms
		r := bridge_remote_enrol_first_boot(re_deps(&h))
		testing.expectf(t, r.outcome == .Not_Approved, "%v: not approved (%v)", idle, r.outcome)
		if idle == .Pending do testing.expectf(t, h.now_ms - start >= i64(vault.PAIR_CODE_TTL_SECONDS) * 1000, "waited the code's lifetime (%d ms)", h.now_ms - start)
		testing.expect_value(t, h.authorizes, 1) // no reissue
		testing.expect_value(t, h.completes, 0)
		testing.expect_value(t, len(re_reports), 0)
		testing.expect_value(t, bridge_remote.pair_code, "")
		testing.expect(t, !bridge_pairing_is_armed(), "pair keys disarmed")
		re_hub_free(&h)
		re_close(&f)
	}
}

@(test)
test_remote_restart_unlocks_from_wrap_hub_half_and_state_secret_with_no_device_online :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f, ok := re_open(t, "c32-restart"); if !ok do return
	defer re_close(&f)
	h := re_hub(&f); defer re_hub_free(&h)
	if !re_enrol(t, &f, &h) do return
	re_restart(&f)
	testing.expect(t, !re_has_keyring(f.id), "locked after the restart")
	completes := h.completes
	outcome, msg := re_unlock(h.wrap_body)
	testing.expectf(t, outcome == .Unlocked, "unlocked: %v %s", outcome, msg)
	testing.expect_value(t, re_fetch_calls, 1)
	testing.expect_value(t, h.completes, completes) // no browser, no unseal
	kr, has := keystore_read_vault_keyring(f.id)
	defer vault.keyring_wipe(&kr)
	testing.expect(t, has && vault.keyring_equal(&kr, &h.kr), "the account keyring is installed")
	testing.expect_value(t, len(re_reports), 0)
}

@(test)
test_remote_after_unlock_the_bridge_has_its_unseal_identity_and_advertises_mcp_transform :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f, ok := re_open(t, "c32-mcp"); if !ok do return
	defer re_close(&f)
	h := re_hub(&f); defer re_hub_free(&h)
	if !re_enrol(t, &f, &h) do return
	re_restart(&f)
	outcome, msg := re_unlock(h.wrap_body)
	if !testing.expectf(t, outcome == .Unlocked, "unlocked: %s", msg) do return
	testing.expect_value(t, bridge_vault_status(), Vault_Status.Unlocked)
	fields := bridge_unseal_hello_fields(f.id)
	_, signed := fields.unseal_key_signature.?
	testing.expect(t, fields.identity_public_key != "" && signed && fields.unseal_boot_id != "", "the hello carries the unseal identity")
	testing.expect(t, slice.contains(BRIDGE_RUNTIME_FEATURES[:], "mcp_transform_v1"), "mcp_transform_v1 advertised")
}

@(test)
test_remote_wrong_state_secret_or_hub_half_fails_unlock_and_reports :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f, ok := re_open(t, "c32-wrong"); if !ok do return
	defer re_close(&f)
	h := re_hub(&f); defer re_hub_free(&h)
	if !re_enrol(t, &f, &h) do return
	good_body := h.wrap_body
	bad_half, _ := strings.replace_all(good_body, RE_HUB_HALF, RE_OTHER_HALF, context.temp_allocator)
	Case :: struct {name, secret, body: string}
	cases := []Case{
		{"wrong state secret", "cf-state-secret-WRONG-456789abcdef", good_body},
		{"wrong hub half", RE_STATE_SECRET, bad_half},
	}
	for c in cases {
		re_restart(&f)
		clear(&re_reports)
		re_exit_code = -1
		bridge_remote.state_secret = c.secret
		re_fetch_body, re_fetch_status = c.body, 200
		bridge_remote_unlock_or_exit(re_fetch, proc(ms: int) {})
		testing.expectf(t, re_exit_code == 7, "%s: exits (%d)", c.name, re_exit_code)
		testing.expectf(t, !re_has_keyring(f.id), "%s: nothing installed", c.name)
		if testing.expectf(t, len(re_reports) == 1, "%s: one report", c.name) {
			r := re_reports[0]
			testing.expect_value(t, r.reason, "unlock_failed")
			testing.expect_value(t, r.owner, TEST_VAULT_USER_ID)
			testing.expect_value(t, r.start_id, RE_START_ID)
			testing.expect_value(t, r.boot_token, RE_BOOT_TOKEN)
		}
	}
	// The right pair still unlocks; an unreachable hub exits WITHOUT a report.
	re_restart(&f)
	bridge_remote.state_secret = RE_STATE_SECRET
	outcome, msg := re_unlock(good_body)
	testing.expectf(t, outcome == .Unlocked, "right secret and half unlock: %s", msg)
	re_restart(&f)
	clear(&re_reports)
	outcome, _ = re_unlock("", 503)
	testing.expect_value(t, outcome, Remote_Unlock_Outcome.Exit)
	testing.expect_value(t, re_fetch_calls, REMOTE_UNLOCK_ATTEMPTS)
	testing.expect_value(t, len(re_reports), 0)
}

@(test)
test_remote_epoch_floor_and_chain_kind_are_enforced :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f, ok := re_open(t, "c32-floor"); if !ok do return
	defer re_close(&f)
	h := re_hub(&f); defer re_hub_free(&h)
	if !re_enrol(t, &f, &h) do return
	identity := bridge_identity_public_key_hex(f.id)
	store_proof :: proc(id: string, kr: ^vault.Vault_Keyring, kind: string) -> bool {
		v, err := json.parse_string(test_chain_proof(id, kr, TEST_ACCOUNT_ROOT_SCALAR, kind), json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
		return err == nil && bridge_remote_store_chain_proof(id, v)
	}
	// Chain kind: a proof approving this identity as a LOCAL bridge is refused.
	re_restart(&f)
	testing.expect(t, store_proof(f.id, &h.kr, "bridge"))
	outcome, msg := re_unlock(h.wrap_body)
	testing.expectf(t, outcome == .Report_And_Exit, "local-kind proof refused: %s", msg)
	testing.expect(t, !re_has_keyring(f.id), "nothing installed")
	testing.expect(t, store_proof(f.id, &h.kr, "remote_bridge"))
	outcome, msg = re_unlock(h.wrap_body)
	testing.expectf(t, outcome == .Unlocked, "remote-kind proof unlocks: %s", msg)

	// A rotation the stored proof does not attest is refused (fail closed) ...
	two := test_keyring_two_epochs(TEST_VAULT_KEY_HEX, RE_KEY_2)
	defer vault.keyring_wipe(&two)
	wrap_pub := h.req.bridge_wrap_public_key
	two_body := re_wrap_body(&two, wrap_pub, identity, RE_HUB_HALF)
	re_restart(&f)
	outcome, msg = re_unlock(two_body)
	testing.expectf(t, outcome == .Report_And_Exit, "unattested epoch refused: %s", msg)
	// ... and accepted once a proof for it is stored; the floor rises to epoch 2.
	testing.expect(t, store_proof(f.id, &two, "remote_bridge"))
	outcome, msg = re_unlock(two_body)
	testing.expectf(t, outcome == .Unlocked, "rotation with its proof unlocks: %s", msg)

	// Epoch floor: after a restart (no stored keyring), the old epoch-1 wrap with its
	// own valid proof is a rollback below the floor.
	re_restart(&f)
	testing.expect(t, store_proof(f.id, &h.kr, "remote_bridge"))
	outcome, msg = re_unlock(h.wrap_body)
	testing.expectf(t, outcome == .Report_And_Exit && strings.contains(msg, "floor"), "rollback below the floor refused: %s", msg)
	testing.expect(t, !re_has_keyring(f.id), "nothing installed")

	// A wrap addressed to another device is refused before anything is opened.
	other := re_wrap_body(&two, wrap_pub, identity, RE_HUB_HALF, recipient_override = "dev_00000000000000000000000000000000")
	outcome, _ = re_unlock(other)
	testing.expect_value(t, outcome, Remote_Unlock_Outcome.Report_And_Exit)
}

// ---- 410 and 404 without PAIR_* are reported ------------------------------------------

@(private = "file")
RE_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	status:   int,
	th:       ^thread.Thread,
}

@(private = "file")
re_server_start :: proc(s: ^RE_Server, status: int) {
	l, err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	assert(err == nil)
	s.listener, s.status = l, status
	ep, _ := net.bound_endpoint(l)
	s.port = ep.port
	s.th = thread.create_and_start_with_poly_data(s, proc(s: ^RE_Server) {
		client, _, aerr := net.accept_tcp(s.listener)
		if aerr != nil do return
		defer net.close(client)
		buf: [8192]u8
		got := 0
		for got < len(buf) {
			n, rerr := net.recv_tcp(client, buf[got:])
			if rerr != nil || n == 0 do break
			got += n
			if strings.contains(string(buf[:got]), "\r\n\r\n") do break
		}
		body := `{"error":"state"}`
		resp := fmt.tprintf("HTTP/1.1 %d X\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", s.status, len(body), body)
		_, _ = net.send_tcp(client, transmute([]byte)resp)
	})
}

@(private = "file")
re_server_stop :: proc(s: ^RE_Server) {
	thread.join(s.th)
	thread.destroy(s.th)
	net.close(s.listener)
}

@(test)
test_remote_410_and_404_without_pair_are_reported :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	Case :: struct {status: int, pair: bool, reason: string}
	cases := []Case{{410, true, "state_lost"}, {404, false, "state_missing"}}
	for c in cases {
		f, ok := re_open(t, "c32-report"); if !ok do return
		srv: RE_Server
		re_server_start(&srv, c.status)
		bridge_remote.state_url = fmt.tprintf("http://127.0.0.1:%d/v1/c/usr/state", srv.port)
		if !c.pair do bridge_remote_wipe_pairing()
		saved_root := bridge_remote_root
		outcome := bridge_remote_restore_at_start(fmt.tprintf("%s/home", f.sb.dir))
		re_server_stop(&srv)
		testing.expectf(t, outcome == .Report_And_Exit, "%d: %v", c.status, outcome)
		code := bridge_remote_boot_failed(outcome)
		testing.expectf(t, code == 4, "%d: exit %d", c.status, code)
		if testing.expectf(t, len(re_reports) == 1, "%d: one report", c.status) {
			r := re_reports[0]
			testing.expect_value(t, r.reason, c.reason)
			testing.expect_value(t, r.owner, TEST_VAULT_USER_ID)
			testing.expect_value(t, r.start_id, RE_START_ID)
			testing.expect_value(t, r.boot_token, RE_BOOT_TOKEN)
		}
		bridge_remote_root = saved_root
		re_close(&f)
	}
	// A 404 WITH the pairing values is a first boot, never reported.
	f, ok := re_open(t, "c32-report-first"); if !ok do return
	defer re_close(&f)
	srv: RE_Server
	re_server_start(&srv, 404)
	bridge_remote.state_url = fmt.tprintf("http://127.0.0.1:%d/v1/c/usr/state", srv.port)
	saved_saver, saved_first := bridge_remote_saver, bridge_remote_first_boot
	outcome := bridge_remote_restore_at_start(fmt.tprintf("%s/home", f.sb.dir))
	re_server_stop(&srv)
	remote_state_saver_stop(&bridge_remote_saver)
	time.sleep(50 * time.Millisecond)
	bridge_remote_saver, bridge_remote_first_boot = saved_saver, saved_first
	sync.atomic_store(&bridge_remote_state_ready, false)
	testing.expect_value(t, outcome, Remote_Boot_Outcome.First_Boot)
	testing.expect_value(t, len(re_reports), 0)
}

// Review round 1, finding 1: only a refusal that is definitive for this identity
// (403 "forbidden": revoked, record not active, no standing wrap; or 404) is reported.
// Rate, budget, timeout and plan refusals exit without a report (retryable).
@(test)
test_remote_vault_wrap_429_and_other_non_definitive_refusals_exit_without_a_report :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f, ok := re_open(t, "c32-nondef"); if !ok do return
	defer re_close(&f)
	h := re_hub(&f); defer re_hub_free(&h)
	if !re_enrol(t, &f, &h) do return
	Case :: struct {status: int, body: string, calls: int}
	exits := []Case{
		{429, `{"error":{"code":"rate_limited"}}`, REMOTE_UNLOCK_ATTEMPTS},
		{408, `{}`, REMOTE_UNLOCK_ATTEMPTS},
		{409, `{"error":{"code":"conflict","message":"limit reached"}}`, 1},
		{403, `{"error":{"code":"plan_limit_reached"}}`, 1},
		{403, `not json`, 1},
		{400, `{"error":{"code":"forbidden"}}`, 1},
	}
	for c in exits {
		re_restart(&f)
		clear(&re_reports)
		re_exit_code = -1
		re_fetch_body, re_fetch_status, re_fetch_calls = c.body, c.status, 0
		bridge_remote_unlock_or_exit(re_fetch, proc(ms: int) {})
		testing.expectf(t, re_exit_code == 5, "%d %s: exit 5 without a report (got %d)", c.status, c.body, re_exit_code)
		testing.expectf(t, len(re_reports) == 0, "%d %s: no report", c.status, c.body)
		testing.expectf(t, re_fetch_calls == c.calls, "%d: %d calls (want %d)", c.status, re_fetch_calls, c.calls)
		testing.expectf(t, !re_has_keyring(f.id), "%d: nothing installed", c.status)
	}
	reports := []Case{{403, `{"error":{"code":"forbidden","message":"this remote bridge is not active"}}`, 1}, {404, `{}`, 1}}
	for c in reports {
		re_restart(&f)
		clear(&re_reports)
		re_exit_code = -1
		re_fetch_body, re_fetch_status, re_fetch_calls = c.body, c.status, 0
		bridge_remote_unlock_or_exit(re_fetch, proc(ms: int) {})
		testing.expectf(t, re_exit_code == 7, "%d: definitive refusal exits 7 (got %d)", c.status, re_exit_code)
		if testing.expectf(t, len(re_reports) == 1, "%d: one report", c.status) do testing.expect_value(t, re_reports[0].reason, "unlock_failed")
	}
}

// Review round 1, finding 2: a browser unseal accepted in the normal runtime (after a
// restore) writes the chain proof and floor, so it must trigger a save.
@(test)
test_remote_accepted_unseal_after_restore_marks_the_saver_dirty :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f, ok := re_open(t, "c32-unseal-save"); if !ok do return
	defer re_close(&f)
	h := re_hub(&f); defer re_hub_free(&h)
	if !re_enrol(t, &f, &h) do return
	re_restart(&f)
	outcome, msg := re_unlock(h.wrap_body)
	if !testing.expectf(t, outcome == .Unlocked, "unlocked: %s", msg) do return
	saved_ready := sync.atomic_load(&bridge_remote_state_ready)
	saved_dirty, saved_saved := bridge_remote_saver.dirty_seq, bridge_remote_saver.saved_seq
	defer {
		sync.atomic_store(&bridge_remote_state_ready, saved_ready)
		bridge_remote_saver.dirty_seq, bridge_remote_saver.saved_seq = saved_dirty, saved_saved
	}
	// The restored runtime: state is ready, nothing pending.
	sync.atomic_store(&bridge_remote_state_ready, true)
	bridge_remote_saver.saved_seq = bridge_remote_saver.dirty_seq
	testing.expect(t, !remote_state_saver_dirty(&bridge_remote_saver), "clean before the unseal")
	ok2, umsg := re_browser_unseal(&h)
	if !testing.expectf(t, ok2, "runtime unseal accepted: %s", umsg) do return
	testing.expect(t, remote_state_saver_dirty(&bridge_remote_saver), "an accepted unseal marks the state dirty")
	// A refused unseal does not.
	bridge_remote_saver.saved_seq = bridge_remote_saver.dirty_seq
	h.mode = .Substituted_Root
	bad, _ := re_browser_unseal(&h)
	testing.expect(t, !bad, "a substituted root is refused")
	testing.expect(t, !remote_state_saver_dirty(&bridge_remote_saver), "a refused unseal leaves the state clean")
}

// Review round 1, minor: first boot retries a transient vault-wrap failure.
@(test)
test_remote_first_boot_retries_a_transient_vault_wrap_failure :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f, ok := re_open(t, "c32-first-retry"); if !ok do return
	defer re_close(&f)
	h := re_hub(&f); defer re_hub_free(&h)
	h.wrap_fail_first, h.wrap_fail_status = 2, 503
	if !re_enrol(t, &f, &h) do return
	testing.expect_value(t, h.vault_wraps, 3)
	testing.expect_value(t, h.saves, 1)
}

@(test)
test_remote_first_boot_does_not_retry_a_definitive_vault_wrap_refusal :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex); defer sync.mutex_unlock(&keystore_test_mutex)
	f2, ok2 := re_open(t, "c32-first-noretry"); if !ok2 do return
	defer re_close(&f2)
	h2 := re_hub(&f2); defer re_hub_free(&h2)
	h2.wrap_fail_first, h2.wrap_fail_status = 10, 403
	r := bridge_remote_enrol_first_boot(re_deps(&h2))
	testing.expect_value(t, r.outcome, Remote_First_Boot_Outcome.Failed)
	testing.expect_value(t, h2.vault_wraps, 1)
	testing.expect_value(t, h2.saves, 0)
}

// Review round 1, minor: before the re-exec every descriptor but the boot fd is
// close-on-exec (the enroll-only runtime's socket must not reach the new image). In a
// forked child: marking descriptors in the shared test process would touch other tests'.
@(test)
test_remote_reexec_marks_every_descriptor_but_the_boot_fd_close_on_exec :: proc(t: ^testing.T) {
	pid := posix.fork()
	if pid == 0 {
		fds: [2]posix.FD
		if posix.pipe(&fds) != .OK do posix._exit(20)
		for fd in fds do posix.fcntl(fd, .SETFD, posix.fcntl(fd, .GETFD) & ~i32(posix.FD_CLOEXEC))
		_ = remote_reexec_cloexec_except(fds[1])
		if posix.fcntl(fds[0], .GETFD) & i32(posix.FD_CLOEXEC) == 0 do posix._exit(21)
		if posix.fcntl(fds[1], .GETFD) & i32(posix.FD_CLOEXEC) != 0 do posix._exit(22)
		posix._exit(0)
	}
	status: c.int
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	testing.expect(t, posix.WIFEXITED(status), "the child exited")
	testing.expect_value(t, int(posix.WEXITSTATUS(status)), 0)
}

// C3.5b: the re-exec's boot values survive another thread closing "its" fd 3 between
// the pipe and execve (the enroll-only runtime keeps running until execve; fd 3 there
// is one of its descriptors). Deterministic and isolated: a FORKED child (its own
// descriptor table; the test process's fd 3 is never touched) puts a stand-in owner on
// fd 3, makes the boot pipe, closes fd 3 as that owner would, reads the pipe and sends
// what it read to the parent. Only system calls run in the child.
re_boot_pipe_in_child :: proc(t: ^testing.T, payload: string, nofile: int = 0) -> (got: string, child_fd: int, exit: int) {
	result: [2]posix.FD
	if !testing.expect(t, posix.pipe(&result) == .OK, "result pipe") do return "", -1, -1
	pid := posix.fork()
	if pid == 0 {
		posix.close(result[0])
		if nofile > 0 {
			rl := posix.rlimit{rlim_cur = posix.rlim_t(nofile), rlim_max = posix.rlim_t(nofile)}
			if posix.setrlimit(.NOFILE, &rl) != .OK do posix._exit(20)
		}
		owner := posix.open("/dev/null", {})
		if owner < 0 do posix._exit(21)
		if owner != 3 {if posix.dup2(owner, 3) < 0 do posix._exit(22); posix.close(owner)}
		fd, ok, _ := remote_reexec_boot_pipe(transmute([]byte)payload)
		if !ok do posix._exit(23)
		posix.close(3) // the runtime thread closes its own fd 3
		header := [2]u8{u8(int(fd) >> 8), u8(int(fd) & 0xff)}
		posix.write(result[1], &header[0], 2)
		buf: [1024]u8
		for {
			n := posix.read(fd, raw_data(buf[:]), len(buf))
			if n <= 0 do break
			posix.write(result[1], raw_data(buf[:]), uint(n))
		}
		posix._exit(0)
	}
	posix.close(result[1])
	data, _ := uid_helper_read_all(result[0], 64 * 1024)
	posix.close(result[0])
	status: c.int
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	exit = int(posix.WEXITSTATUS(status)) if posix.WIFEXITED(status) else -1
	if len(data) < 2 do return "", -1, exit
	return string(data[2:]), int(data[0]) << 8 | int(data[1]), exit
}

RE_BOOT_PAYLOAD :: "HEIMDALL_REMOTE_OWNER=u\nHEIMDALL_HUB_URL=https://hub.example:443\nHEIMDALL_STATE_URL=https://w.example:443/v1/c/u/state\nHEIMDALL_STATE_TOKEN=tok\n"

@(test)
test_remote_reexec_boot_values_survive_a_runtime_thread_closing_fd_3 :: proc(t: ^testing.T) {
	got, fd, exit := re_boot_pipe_in_child(t, RE_BOOT_PAYLOAD)
	testing.expect_value(t, exit, 0)
	testing.expectf(t, fd >= REMOTE_BOOT_FD_REEXEC_MIN && remote_boot_fd_valid(fd), "the boot fd %d is a fresh high descriptor", fd)
	testing.expect_value(t, got, RE_BOOT_PAYLOAD)
	_, decoded := remote_boot_decode(transmute([]byte)got, context.temp_allocator)
	testing.expect(t, decoded, "the new image decodes the boot values")
}

// C3.5b review: a hard RLIMIT_NOFILE of 1000 or less (F_DUPFD 1000 is EINVAL) still
// gets the values through, on a fresh descriptor from 64.
@(test)
test_remote_reexec_boot_pipe_under_a_low_nofile_limit :: proc(t: ^testing.T) {
	got, fd, exit := re_boot_pipe_in_child(t, RE_BOOT_PAYLOAD, nofile = 256)
	testing.expect_value(t, exit, 0)
	testing.expectf(t, fd >= REMOTE_BOOT_FD_REEXEC_FLOOR && fd < 256 && remote_boot_fd_valid(fd), "the boot fd %d is fresh, from 64", fd)
	testing.expect_value(t, got, RE_BOOT_PAYLOAD)
}
