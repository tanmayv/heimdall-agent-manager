package main

import "core:crypto"
import "core:encoding/json"
import "core:os"
import "core:path/filepath"
import "core:strings"
import c "odin_test:contracts"
import vault "odin_test:lib/vault"
import ws "odin_test:lib/ws"

VOICE_SEAL_MAX :: 64 * 1024

voice_secret_path :: proc(dir, id, version: string) -> string {
	if !strings.has_prefix(id, "vp_") || !c.voice_token_valid(id, 128) || !c.voice_token_valid(version, 64) do return ""
	path, _ := filepath.join({dir, id, version}, context.temp_allocator)
	return path
}

voice_secret_decode :: proc(plain: string, id, bridge_id, version: string) -> (c.Voice_Secret_Op, bool) {
	op: c.Voice_Secret_Op
	if !vault.wire_decode(plain, &op, context.temp_allocator) || op.provider_id != id ||
		op.bridge_id == "" || op.bridge_id != bridge_id || op.version != version {
		return {}, false
	}
	if !c.voice_field_clean(op.body.api_key, 4096) || len(op.body.secret_headers) > 32 do return {}, false
	for header, i in op.body.secret_headers {
		if !c.voice_header_name_valid(header.name) || !c.voice_field_clean(header.value, 4096) do return {}, false
		for prior in op.body.secret_headers[:i] do if strings.equal_fold(prior.name, header.name) do return {}, false
	}
	return op, true
}

voice_secret_put :: proc(dir: string, cmd: c.Voice_Secret_Command, kr: ^vault.Vault_Keyring, bridge_id, boot_id: string, now_ms: i64) -> string {
	path := voice_secret_path(dir, cmd.provider_id, cmd.version)
	if path == "" || len(cmd.sealed) > VOICE_SEAL_MAX do return "voice_bad_request"
	plain, opened := bridge_open_current_epoch_token(cmd.sealed, kr, context.temp_allocator)
	if !opened do return "voice_bad_seal"
	defer crypto.zero_explicit(raw_data(plain), len(plain))
	op, ok := voice_secret_decode(plain, cmd.provider_id, bridge_id, cmd.version)
	if !ok do return "voice_wrong_target"
	if op.boot_id == "" || op.boot_id != boot_id do return "voice_stale_boot"
	if fresh := bridge_enc_spec_check_fresh(op.ts, op.nonce, now_ms); fresh != "" do return "voice_not_fresh"
	// Voice-secret writes are serialized by the bridge command scheduler. A
	// version that might still be selected by the Hub must never be replaced.
	if os.exists(path) do return "voice_version_exists"
	if err := bridge_make_directory_all(filepath.dir(path), {.Read_User, .Write_User, .Execute_User}); err != nil do return "voice_store_failed"
	if !profile_atomic_write(path, transmute([]byte)cmd.sealed) do return "voice_store_failed"
	return ""
}

// Consumers pass the version acknowledged by the Hub, never a fallback from disk.
// A prior-boot file stays readable. A prior-epoch file needs the retained epoch key.
voice_secret_load :: proc(dir, id, bridge_id, version: string, kr: ^vault.Vault_Keyring) -> (c.Voice_Secrets, bool) {
	path := voice_secret_path(dir, id, version)
	if path == "" || kr == nil do return {}, false
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) > VOICE_SEAL_MAX do return {}, false
	// The file holds the user's command token exactly as voice_secret_put accepted
	// it: any held epoch opens it here (no epoch floor). Files stored before the
	// command label existed are content-labelled; they stay readable so an
	// upgrade does not drop configured voice credentials.
	plain, res := vault.open_command(string(data), kr, 0, context.temp_allocator)
	if res != .Ok {
		legacy, legacy_ok := bridge_decrypt_vault_token(string(data), kr, context.temp_allocator)
		if !legacy_ok do return {}, false
		plain = legacy
	}
	defer crypto.zero_explicit(raw_data(plain), len(plain))
	op, ok := voice_secret_decode(plain, id, bridge_id, version)
	if !ok do return {}, false
	return op.body, true
}

bridge_voice_secret_dir :: proc() -> string {
	path, _ := filepath.join({filepath.dir(profile_store_path()), "voice-secrets"}, context.temp_allocator)
	return path
}

bridge_voice_load_secrets :: proc(id, version: string) -> (c.Voice_Secrets, bool) {
	status, kr := bridge_vault_status_and_key()
	defer vault.keyring_wipe(&kr)
	if status != .Unlocked do return {}, false
	return voice_secret_load(bridge_voice_secret_dir(), id, bridge_config.daemon_id, version, &kr)
}

// A discovery seal opens in request memory only and cannot be used to store a secret.
voice_draft_open :: proc(sealed, digest: string, kr: ^vault.Vault_Keyring, bridge_id, boot_id: string, now_ms: i64) -> (c.Voice_Secrets, string) {
	if len(sealed) > VOICE_SEAL_MAX || len(digest) != 64 || !c.voice_token_valid(digest, 64) do return {}, "voice_bad_request"
	plain, opened := bridge_open_current_epoch_token(sealed, kr, context.temp_allocator)
	if !opened do return {}, "voice_bad_seal"
	defer crypto.zero_explicit(raw_data(plain), len(plain))
	op, ok := voice_secret_decode(plain, "voice_discovery", bridge_id, digest)
	if !ok do return {}, "voice_wrong_target"
	if op.boot_id == "" || op.boot_id != boot_id do return {}, "voice_stale_boot"
	if fresh := bridge_enc_spec_check_fresh(op.ts, op.nonce, now_ms); fresh != "" do return {}, "voice_not_fresh"
	return op.body, ""
}

bridge_voice_open_draft :: proc(sealed, digest: string) -> (c.Voice_Secrets, string) {
	status, kr := bridge_vault_status_and_key()
	defer vault.keyring_wipe(&kr)
	if status != .Unlocked do return {}, "voice_locked"
	return voice_draft_open(sealed, digest, &kr, bridge_config.daemon_id, bridge_unseal_boot_id(), bridge_now_unix_ms())
}

bridge_hub_handle_voice_secret_put :: proc(conn: ^ws.Connection, text: string) {
	cmd: c.Voice_Secret_Command
	if json.unmarshal_string(text, &cmd, allocator = context.temp_allocator) != nil || cmd.command_id == "" do return
	status, kr := bridge_vault_status_and_key()
	defer vault.keyring_wipe(&kr)
	err := "voice_locked"
	if status == .Unlocked {
		err = voice_secret_put(bridge_voice_secret_dir(), cmd, &kr, bridge_config.daemon_id, bridge_unseal_boot_id(), bridge_now_unix_ms())
	}
	bytes, jerr := json.marshal(c.Voice_Secret_Result{"voice_secret_put_result", cmd.command_id, err == "", err}, allocator = context.temp_allocator)
	if jerr == nil && conn != nil do _ = bridge_hub_send(conn, string(bytes))
}
