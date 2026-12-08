package main

// Sealed replies: a read reply that names files, lists a directory or carries
// repository history or diffs leaves this bridge as one vault envelope, so the Hub
// relays it without reading it. Only the routing fields stay in the clear:
//
//   {"type","command_id","ok","error","sealed":"vault:v2:..."}
//
// `sealed` is the whole reply JSON, sealed with this bridge's keyring under the
// content label (the same seal fs_read_file and fs_grep use for content). The user's
// device opens it (src/ui/utils/sealedReply.ts). A locked vault or a failed seal
// fails closed: the reply carries only the error, never the plaintext.

import "core:encoding/json"
import vault "odin_test:lib/vault"

Bridge_Sealed_Reply_Wire :: struct {
	type:       string,
	command_id: string,
	ok:         bool,
	error:      json.Value,
	sealed:     string,
}

Bridge_Sealed_Reply_Refused_Wire :: struct {
	type:       string,
	command_id: string,
	ok:         bool,
	error:      Bridge_Result_Error,
}

// bridge_seal_reply wraps a reply built by a *_json builder. The caller owns the result.
bridge_seal_reply :: proc(plain: string, allocator := context.allocator) -> string {
	parsed, perr := json.parse_string(plain, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	obj, is_obj := parsed.(json.Object)
	type, command_id: string
	if perr == nil && is_obj {
		if s, ok := obj["type"].(json.String); ok do type = string(s)
		if s, ok := obj["command_id"].(json.String); ok do command_id = string(s)
	}
	if perr != nil || !is_obj || type == "" {
		return bridge_sealed_reply_refused(type, command_id, "encryption_failed", "Could not encrypt the reply", allocator)
	}
	status, kr := bridge_fs_vault_snapshot()
	defer vault.keyring_wipe(&kr)
	if status != .Unlocked {
		return bridge_sealed_reply_refused(type, command_id, "vault_locked", "Bridge vault is locked. Unseal required.", allocator)
	}
	token, sealed_ok := bridge_encrypt_vault_text(plain, &kr, context.temp_allocator)
	if !sealed_ok {
		return bridge_sealed_reply_refused(type, command_id, "encryption_failed", "Could not encrypt the reply", allocator)
	}
	wire := Bridge_Sealed_Reply_Wire{type = type, command_id = command_id, sealed = token}
	if ok, has := obj["ok"].(json.Boolean); has do wire.ok = bool(ok)
	// The error stays in the clear (codes and fixed messages only), so a device that
	// cannot open the seal still shows why a read failed.
	wire.error = obj["error"]
	return bridge_wire_json(wire, allocator)
}

bridge_sealed_reply_refused :: proc(type, command_id, cause, message: string, allocator := context.allocator) -> string {
	return bridge_wire_json(Bridge_Sealed_Reply_Refused_Wire{type = type, command_id = command_id, ok = false, error = bridge_result_error(cause, message)}, allocator)
}
