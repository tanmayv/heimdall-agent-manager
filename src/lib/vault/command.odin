package vault

import "core:crypto"
import "core:strconv"
import os_random "odin_test:lib/os_random"

// ── Command envelope ───────────────────────────────────────────────────────
// Specs a bridge EXECUTES (session and run starts, app grants/runs/volume deletes,
// provider profiles, voice secrets, sealed ops) use the ordinary v2 token format
// under a separate AAD:
//
//   "heimdall-vault-v2-cmd|<vault_id>|e<epoch>"
//
// A content token never opens as a command and a command token never opens as
// content. Only a holder of the real keyring seals commands: a delegated keyring
// (a local agent's) is refused, and the agent vault service only produces content
// tokens, so an agent cannot mint anything a bridge would execute.
// The TypeScript mirror is sealCommand/openCommand in src/ui/utils/vaultV2.ts.

COMMAND_AAD_PREFIX :: "heimdall-vault-v2-cmd|"

// command_aad renders "heimdall-vault-v2-cmd|<vault_id>|e<epoch>" into buf (>= 64 bytes).
command_aad :: proc(vault_id: Vault_Id, epoch: u32, buf: []byte) -> []byte {
	n := copy(buf, COMMAND_AAD_PREFIX)
	n += len(vault_id_hex(vault_id, buf[n:]))
	n += copy(buf[n:], "|e")
	digits := strconv.write_uint(buf[n:], u64(epoch), 10)
	return buf[:n + len(digits)]
}

// seal_command_with_nonce is the deterministic core of seal_command (vectors only).
seal_command_with_nonce :: proc(plaintext: []byte, key: []byte, vault_id: Vault_Id, epoch: u32, nonce: []byte, allocator := context.allocator) -> (token: string, ok: bool) {
	aad_buf: [64]byte
	return seal_with_nonce_aad(plaintext, key, vault_id, epoch, nonce, command_aad(vault_id, epoch, aad_buf[:]), allocator)
}

// seal_command seals a command spec under kr's CURRENT epoch with a fresh CSPRNG
// nonce. A delegated keyring has no command seal and is refused.
seal_command :: proc(plaintext: []byte, kr: ^Vault_Keyring, allocator := context.allocator, random_source := os_random.DEFAULT_SOURCE) -> (token: string, ok: bool) {
	if kr == nil || keyring_is_delegated(kr) do return "", false
	key, key_ok := keyring_key_for_epoch(kr, kr.current_epoch)
	if !key_ok do return "", false
	nonce: [NONCE_BYTES]byte
	if !os_random.fill(nonce[:], random_source) do return "", false
	return seal_command_with_nonce(plaintext, key, kr.vault_id, kr.current_epoch, nonce[:], allocator)
}

seal_command_string :: proc(plaintext: string, kr: ^Vault_Keyring, allocator := context.allocator) -> (token: string, ok: bool) {
	return seal_command(transmute([]byte)plaintext, kr, allocator)
}

// open_command opens a command token. With require_epoch non-zero the token must be
// sealed under exactly that epoch (bridges pass their current epoch: the command
// epoch floor). Content tokens fail with .Auth_Failed.
open_command :: proc(token: string, kr: ^Vault_Keyring, require_epoch: u32 = 0, allocator := context.allocator) -> (plaintext: string, result: Open_Result) {
	vault_id, epoch, payload, parse_result := envelope_parse(token, context.temp_allocator)
	if parse_result != .Ok do return "", parse_result
	defer crypto.zero_explicit(raw_data(payload), len(payload))
	if kr == nil || keyring_is_delegated(kr) do return "", .No_Keyring
	if vault_id != kr.vault_id do return "", .Other_Vault
	if require_epoch != 0 && epoch != require_epoch do return "", .Unknown_Epoch
	key, key_ok := keyring_key_for_epoch(kr, epoch)
	if !key_ok do return "", .Unknown_Epoch
	aad_buf: [64]byte
	plain, ok := open_payload_with_key_aad(payload, key, command_aad(vault_id, epoch, aad_buf[:]), allocator)
	if !ok do return "", .Auth_Failed
	return string(plain), .Ok
}
