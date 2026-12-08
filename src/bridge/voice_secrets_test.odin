package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import c "odin_test:contracts"
import vault "odin_test:lib/vault"


@(test)
test_voice_draft_seal_binds_configuration_bridge_boot_and_purpose :: proc(t: ^testing.T) {
	kr := test_keyring_from_hex(TEST_VAULT_KEY_HEX)
	defer vault.keyring_wipe(&kr)
	now := bridge_now_unix_ms()
	op := c.Voice_Secret_Op{provider_id = "voice_discovery", bridge_id = "brg_test_a", boot_id = "boot_a",
		version = strings.repeat("a", 64, context.temp_allocator), nonce = "voice-probe-test-binding-nonce",
		ts = now, body = {api_key = "transient-fixture-key"}}
	body, jerr := json.marshal(op, allocator = context.temp_allocator)
	if !testing.expect(t, jerr == nil) do return
	sealed, ok := vault.seal_command_string(string(body), &kr, context.temp_allocator)
	if !testing.expect(t, ok) do return
	_, changed := voice_draft_open(sealed, strings.repeat("b", 64, context.temp_allocator), &kr, op.bridge_id, op.boot_id, now)
	testing.expect_value(t, changed, "voice_wrong_target")
	_, moved := voice_draft_open(sealed, op.version, &kr, "brg_test_b", op.boot_id, now)
	testing.expect_value(t, moved, "voice_wrong_target")
	_, rebooted := voice_draft_open(sealed, op.version, &kr, op.bridge_id, "boot_b", now)
	testing.expect_value(t, rebooted, "voice_stale_boot")
	secret, err := voice_draft_open(sealed, op.version, &kr, op.bridge_id, op.boot_id, now)
	testing.expect_value(t, err, "")
	testing.expect(t, secret.api_key == op.body.api_key)
	_, replay := voice_draft_open(sealed, op.version, &kr, op.bridge_id, op.boot_id, now)
	testing.expect_value(t, replay, "voice_not_fresh")
	// It can't pass the persisted credential decoder even with the same digest.
	_, valid := voice_secret_decode(string(body), "vp_saved", op.bridge_id, op.version)
	testing.expect(t, !valid)
}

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
	sealed, ok := vault.seal_command_string(string(bytes), &kr, context.temp_allocator)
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

	// A file stored before the command label existed (content-labelled) still loads.
	legacy_op := op
	legacy_op.version = "v0"
	legacy_bytes, _ := json.marshal(legacy_op, allocator = context.temp_allocator)
	legacy_sealed, legacy_ok := vault.seal_string(string(legacy_bytes), &kr, context.temp_allocator)
	if !testing.expect(t, legacy_ok) do return
	if !testing.expect(t, profile_atomic_write(voice_secret_path(dir, op.provider_id, "v0"), transmute([]byte)legacy_sealed)) do return
	old_saved, old_loaded := voice_secret_load(dir, op.provider_id, op.bridge_id, "v0", &kr)
	testing.expect(t, old_loaded && old_saved.api_key == const_key, "a pre-upgrade content-labelled voice file still loads")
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
		sealed, ok := vault.seal_command_string(string(body), kr, context.temp_allocator)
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
