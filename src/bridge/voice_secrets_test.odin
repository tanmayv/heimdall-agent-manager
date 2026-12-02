package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import c "odin_test:contracts"
import vault "odin_test:lib/vault"

// An authenticated edit is only usable by the intended bridge and provider.
// The store survives a reboot, but a different version or bridge cannot load this file.
@(test)
test_voice_secret_store_binding_and_mode :: proc(t: ^testing.T) {
	parent, err := os.temp_directory(context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	root, _ := filepath.join({parent, fmt.tprintf("ham-test-voice-secrets-%d", os.get_pid())}, context.temp_allocator)
	if !testing.expect(t, os.make_directory(root) == nil) do return
	defer os.remove_all(root)
	dir, _ := filepath.join({root, "voice-secrets"}, context.temp_allocator)
	kr := test_keyring_two_epochs(TEST_VAULT_KEY_HEX, "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210")
	defer vault.keyring_wipe(&kr)
	now :: i64(1796225100000)
	const_key :: "fake-voice-key-for-storage-test"
	op := c.Voice_Secret_Op{
		provider_id = "vp_test", bridge_id = "brg_test_a", boot_id = "boot_a", version = "v1",
		nonce = "voice-test-seal-nonce-001", ts = now, body = {api_key = const_key, secret_headers = {{"X-Speech-Token", "fake-header"}}},
	}
	bytes, jerr := json.marshal(op, allocator = context.temp_allocator)
	if !testing.expect(t, jerr == nil) do return
	sealed, ok := bridge_encrypt_vault_text(string(bytes), &kr, context.temp_allocator)
	if !testing.expect(t, ok) do return
	cmd := c.Voice_Secret_Command{provider_id = op.provider_id, version = "v1", sealed = sealed}
	other := cmd
	other.provider_id = "vp_other"
	testing.expect_value(t, voice_secret_put(dir, other, &kr, "brg_test_a", "boot_a", now), "voice_wrong_target")
	testing.expect_value(t, voice_secret_put(dir, cmd, &kr, "brg_test_b", "boot_a", now), "voice_wrong_target")
	testing.expect_value(t, voice_secret_put(dir, cmd, &kr, "brg_test_a", "boot_b", now), "voice_stale_boot")
	testing.expect(t, !os.exists(dir))
	testing.expect_value(t, voice_secret_put(dir, cmd, &kr, "brg_test_a", "boot_a", now), "")
	testing.expect_value(t, voice_secret_put(dir, cmd, &kr, "brg_test_a", "boot_a", now), "voice_not_fresh")

	path := voice_secret_path(dir, op.provider_id, op.version)
	raw, rerr := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, rerr == nil && string(raw) == sealed && !strings.contains(string(raw), const_key))
	when ODIN_OS != .Windows {
		info, serr := os.stat(path, context.temp_allocator)
		testing.expect(t, serr == nil)
		testing.expect_value(t, info.mode, os.Permissions{.Read_User, .Write_User})
	}
	saved, loaded := voice_secret_load(dir, op.provider_id, op.bridge_id, "v1", &kr)
	if testing.expect(t, loaded) {
		testing.expect_value(t, saved.api_key, const_key)
		testing.expect_value(t, saved.secret_headers[0].value, "fake-header")
	}
	_, wrong_bridge := voice_secret_load(dir, op.provider_id, "brg_test_b", "v1", &kr)
	_, wrong_version := voice_secret_load(dir, op.provider_id, op.bridge_id, "v2", &kr)
	testing.expect(t, !wrong_bridge && !wrong_version)
}

// The Hub can miss a bridge ACK or fail to commit after receiving it. It keeps
// requesting its prior version until a new version has actually committed.
@(test)
test_voice_secret_interrupted_rotation_keeps_acknowledged_version :: proc(t: ^testing.T) {
	parent, err := os.temp_directory(context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	root, _ := filepath.join({parent, fmt.tprintf("ham-test-voice-rotation-%d", os.get_pid())}, context.temp_allocator)
	if !testing.expect(t, os.make_directory(root) == nil) do return
	defer os.remove_all(root)
	dir, _ := filepath.join({root, "voice-secrets"}, context.temp_allocator)
	kr := test_keyring_from_hex(TEST_VAULT_KEY_HEX)
	defer vault.keyring_wipe(&kr)

	stage :: proc(t: ^testing.T, dir: string, kr: ^vault.Vault_Keyring, version, nonce, key: string) -> string {
		now :: i64(1796225100000)
		op := c.Voice_Secret_Op{
			provider_id = "vp_rotation", bridge_id = "brg_test_a", boot_id = "boot_a",
			version = version, nonce = nonce, ts = now, body = {api_key = key},
		}
		body, jerr := json.marshal(op, allocator = context.temp_allocator)
		if !testing.expect(t, jerr == nil) do return "test_encode_failed"
		sealed, ok := bridge_encrypt_vault_text(string(body), kr, context.temp_allocator)
		if !testing.expect(t, ok) do return "test_seal_failed"
		cmd := c.Voice_Secret_Command{provider_id = op.provider_id, version = version, sealed = sealed}
		return voice_secret_put(dir, cmd, kr, op.bridge_id, op.boot_id, now)
	}

	committed := "v1"
	testing.expect_value(t, stage(t, dir, &kr, committed, "voice-rotation-case-v1", "mock-old-key"), "")
	testing.expect_value(t, stage(t, dir, &kr, "v2", "voice-rotation-case-v2", "mock-staged-key"), "")
	// Drop the v2 acknowledgement. Both files exist, but the persisted Hub
	// version has not changed and must not silently select the latest file.
	testing.expect(t, os.exists(voice_secret_path(dir, "vp_rotation", "v2")))
	previous, previous_ok := voice_secret_load(dir, "vp_rotation", "brg_test_a", committed, &kr)
	testing.expect(t, previous_ok && previous.api_key == "mock-old-key")

	// Even an independently sealed request with a fresh nonce cannot reuse v1.
	testing.expect_value(t, stage(t, dir, &kr, committed, "voice-rotation-overwrite-v1", "mock-overwrite"), "voice_version_exists")
	previous, previous_ok = voice_secret_load(dir, "vp_rotation", "brg_test_a", committed, &kr)
	testing.expect(t, previous_ok && previous.api_key == "mock-old-key")

	testing.expect_value(t, stage(t, dir, &kr, "v3", "voice-rotation-case-v3", "mock-retried-key"), "")
	committed = "v3" // the retry's acknowledgement arrived and the Hub committed it
	retried, retry_ok := voice_secret_load(dir, "vp_rotation", "brg_test_a", committed, &kr)
	testing.expect(t, retry_ok && retried.api_key == "mock-retried-key")
}
