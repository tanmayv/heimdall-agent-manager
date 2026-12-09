package main

import "core:crypto"
import "core:os"
import "core:strings"
import "core:sync"

// LOCAL DEVELOPMENT ONLY: a keystore of 0600 files instead of the OS store.
//
// A local stack (scripts/local-dev.sh) rebuilds ham-bridge on every start, and an
// ad-hoc re-signed binary is a new app to the macOS Keychain: its first read of the
// previous build's item blocks in SecKeychainFindGenericPassword until someone clicks
// "Allow" on the machine's screen, so the bridge never connects. Built with
// -define:HAM_KEYSTORE_FILE=true (only scripts/local-dev.sh passes it), every
// keystore item (keyring, identity, epoch floor and their previous copies) is a file
//
//   $HEIMDALL_KEYSTORE_DIR/<slot>-<scope name>     (mode 0600, directory 0700)
//
// written through a temp file + fsync + rename. The scope name (keystore_scope.odin)
// still binds each item to one bridge id AND one hub. A release or installed build
// cannot enable this: the define is a compile-time constant that defaults to false,
// and HEIMDALL_KEYSTORE_DIR is ignored without it. The files are plaintext key
// material, as acceptable as the seed approver key a local hub already keeps on disk.
HAM_KEYSTORE_FILE :: #config(HAM_KEYSTORE_FILE, false)

KEYSTORE_FILE_DIR_ENV :: "HEIMDALL_KEYSTORE_DIR"
KEYSTORE_FILE_MAX_BYTES :: 1 << 20

@(private = "file")
keystore_file_mu: sync.Mutex

// keystore_file_dir: $HEIMDALL_KEYSTORE_DIR, else <state>/heimdall-local/keystore.
// "" when neither can be named (nothing is then written or found: fail closed).
keystore_file_dir :: proc() -> string {
	if dir, ok := os.lookup_env(KEYSTORE_FILE_DIR_ENV, context.temp_allocator); ok && strings.trim_space(dir) != "" {
		return strings.trim_space(dir)
	}
	if state, ok := os.lookup_env("XDG_STATE_HOME", context.temp_allocator); ok && state != "" {
		return strings.concatenate({state, "/heimdall-local/keystore"}, context.temp_allocator)
	}
	if home, ok := os.lookup_env("HOME", context.temp_allocator); ok && home != "" {
		return strings.concatenate({home, "/.local/state/heimdall-local/keystore"}, context.temp_allocator)
	}
	return ""
}

keystore_file_path :: proc(dir: string, slot: Keystore_Slot, name: string) -> (string, bool) {
	if dir == "" || name == "" || len(name) > 160 do return "", false
	for c in transmute([]byte)name {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok do return "", false
	}
	slot_name: string
	switch slot {
	case .Keyring:              slot_name = "keyring"
	case .Identity:             slot_name = "identity"
	case .Epoch_Floor:          slot_name = "epoch-floor"
	case .Identity_Previous:    slot_name = "identity-previous"
	case .Epoch_Floor_Previous: slot_name = "epoch-floor-previous"
	}
	return strings.concatenate({dir, "/", slot_name, "-", name}, context.temp_allocator), true
}

keystore_file_write :: proc(dir: string, slot: Keystore_Slot, name: string, data: []byte) -> int {
	if len(data) == 0 || len(data) > KEYSTORE_FILE_MAX_BYTES do return -1
	path, ok := keystore_file_path(dir, slot, name)
	if !ok do return KEYSTORE_ERR_BAD_BRIDGE_ID
	sync.mutex_lock(&keystore_file_mu)
	defer sync.mutex_unlock(&keystore_file_mu)
	if mk := bridge_make_directory_all(dir, {.Read_User, .Write_User, .Execute_User}); mk != nil && !os.exists(dir) do return -1
	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	_ = os.remove(tmp)
	f, open_err := os.open(tmp, {.Write, .Create, .Excl, .Trunc}, {.Read_User, .Write_User})
	if open_err != nil do return -1
	n, write_err := os.write(f, data)
	sync_err := os.sync(f)
	os.close(f)
	if write_err != nil || n != len(data) || sync_err != nil || os.rename(tmp, path) != nil {
		_ = os.remove(tmp)
		return -1
	}
	return 0
}

keystore_file_read :: proc(dir: string, slot: Keystore_Slot, name: string, dst: []byte) -> (n: int, status: Keystore_Read_Status) {
	path, ok := keystore_file_path(dir, slot, name)
	if !ok do return 0, .Error
	sync.mutex_lock(&keystore_file_mu)
	defer sync.mutex_unlock(&keystore_file_mu)
	if !os.exists(path) do return 0, .Not_Found
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return 0, .Error
	defer {
		crypto.zero_explicit(raw_data(data), len(data))
		delete(data)
	}
	if len(data) == 0 || len(data) > len(dst) do return 0, .Error
	copy(dst, data)
	return len(data), .Found
}

keystore_file_delete :: proc(dir: string, slot: Keystore_Slot, name: string) -> bool {
	path, ok := keystore_file_path(dir, slot, name)
	if !ok do return false
	sync.mutex_lock(&keystore_file_mu)
	defer sync.mutex_unlock(&keystore_file_mu)
	if !os.exists(path) do return true
	return os.remove(path) == nil
}
