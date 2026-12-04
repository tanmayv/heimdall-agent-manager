package main

import "core:crypto"
import "core:crypto/hmac"
import "core:os"
import "core:strings"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

RECALL_CACHE_DOMAIN :: "heimdall/recall-embedding/v1/"
RECALL_CACHE_MAX_DIMS :: 1024
RECALL_CACHE_MAX_TOKEN :: 8192

// The existing vault scope owns retirement, prune and uninstall cleanup.
bridge_recall_cache_dir :: proc(bridge_id: string) -> string {
	scope, scoped := keystore_scope_name(bridge_id)
	if !scoped do return ""
	root, ok := bridge_vault_bridge_dir(scope, context.temp_allocator)
	if !ok do return ""
	return strings.concatenate({root, "recall-embeddings"}, context.temp_allocator)
}

recall_cache_purge :: proc(dir: string) -> bool {
	if dir == "" do return true
	info, err := os.lstat(dir, context.temp_allocator)
	if err == .Not_Exist do return true
	if err != nil do return false
	if info.type != .Directory do return os.remove(dir) == nil
	return os.remove_all(dir) == nil
}

// Use a keyed content digest so somebody inspecting the cache cannot test
// guesses about private document text against filenames. Always hash the
// exact input to inference (after trimming and truncation), not a row ID.
recall_cache_identity :: proc(fingerprint, text: string, kr: ^vault.Vault_Keyring) -> (id: [32]byte) {
	key, ok := vault.keyring_key_for_epoch(kr, kr.current_epoch)
	if !ok do return
	buf: [len(RECALL_CACHE_DOMAIN)+size_of(vault.Vault_Id)+4+64+RECALL_DOCUMENT_BYTES]byte
	defer crypto.zero_explicit(&buf, size_of(buf))
	n := copy(buf[:], RECALL_CACHE_DOMAIN)
	n += copy(buf[n:], kr.vault_id[:])
	for shift in 0..<4 {
		buf[n] = byte(kr.current_epoch >> u32(shift*8))
		n += 1
	}
	n += copy(buf[n:], fingerprint)
	n += copy(buf[n:], text)
	hmac.sum(.SHA256, id[:], buf[:n], key)
	return
}

recall_cache_read :: proc(path: string, buf: []byte) -> (data: []byte, ok: bool) {
	info, stat_err := os.lstat(path, context.temp_allocator)
	if stat_err != nil || info.type != .Regular || info.size <= 0 || info.size > i64(len(buf)) do return nil, false
	f, err := os.open(path)
	if err != nil do return nil, false
	defer os.close(f)
	data = buf[:int(info.size)]
	n, read_err := os.read_full(f, data)
	if n != len(data) || (read_err != nil && read_err != .EOF) do return nil, false
	extra: [1]byte
	if extra_n, extra_err := os.read(f, extra[:]); extra_n != 0 || (extra_err != nil && extra_err != .EOF) do return nil, false
	return data, true
}

// There is at most one model/key generation per scope. An empty selection
// disables the cache. Failed disk operations leave inference usable.
recall_cache_select :: proc(dir, fingerprint: string, kr: ^vault.Vault_Keyring) -> bool {
	if dir == "" do return false
	if fingerprint == "" {
		_ = recall_cache_purge(dir)
		return false
	}
	if kr == nil || len(fingerprint) != 64 do return false
	if _, key_ok := vault.keyring_key_for_epoch(kr, kr.current_epoch); !key_ok do return false
	marker := strings.concatenate({dir, "/generation"}, context.temp_allocator)
	expected := recall_cache_identity(fingerprint, "", kr)
	buf: [32]byte
	if info, err := os.lstat(dir, context.temp_allocator); err == nil && info.type == .Directory {
		if data, ok := recall_cache_read(marker, buf[:]); ok && len(data) == len(expected) && buf == expected do return true
	}
	return recall_cache_purge(dir) && bridge_retry_atomic_write(marker, expected[:])
}

recall_cache_path :: proc(dir: string, identity: [32]byte) -> string {
	id := identity
	return strings.concatenate({dir, "/", vault.hex_encode_lower(id[:], context.temp_allocator)}, context.temp_allocator)
}

recall_cache_load :: proc(dir: string, identity: [32]byte, kr: ^vault.Vault_Keyring, vector: []byte) -> bool {
	id := identity
	token: [RECALL_CACHE_MAX_TOKEN]byte
	data, read_ok := recall_cache_read(recall_cache_path(dir, id), token[:])
	if !read_ok do return false
	plain, status := vault.open(string(data), kr, context.temp_allocator)
	if status != .Ok do return false
	defer crypto.zero_explicit(raw_data(plain), len(plain))
	// Bind the vector to its expected content/model identity inside the seal:
	// moving an otherwise valid token to another row's filename must miss.
	prefix_len := len(RECALL_CACHE_DOMAIN) + len(id)
	if len(plain) != prefix_len + len(vector) || !strings.has_prefix(plain, RECALL_CACHE_DOMAIN) ||
	   plain[len(RECALL_CACHE_DOMAIN):prefix_len] != string(id[:]) { return false }
	copy(vector, plain[prefix_len:])
	return true
}

recall_cache_store :: proc(dir: string, identity: [32]byte, kr: ^vault.Vault_Keyring, vector: []byte) {
	id := identity
	message: [len(RECALL_CACHE_DOMAIN)+32+RECALL_CACHE_MAX_DIMS*size_of(f32)]byte
	defer crypto.zero_explicit(&message, size_of(message))
	if len(vector) > RECALL_CACHE_MAX_DIMS * size_of(f32) do return
	n := copy(message[:], RECALL_CACHE_DOMAIN)
	n += copy(message[n:], id[:])
	n += copy(message[n:], vector)
	token, ok := vault.seal(message[:n], kr, context.temp_allocator)
	if ok do _ = bridge_retry_atomic_write(recall_cache_path(dir, id), transmute([]byte)token)
}

Recall_Batch_Runner :: #type proc(backend, weights: string, model: contracts.Bridge_Embedding_Model, batch: ^Recall_Embedding_Batch) -> (string, bool)
Recall_Batch_Result :: enum { Failed, Ready, Needs_Worker }

// Fill the existing wire slots from sealed hits and send only misses to the
// worker. The caller owns and wipes the returned plaintext vector buffer.
recall_resolve_embedding_batch :: proc(batch: ^Recall_Embedding_Batch, model: contracts.Bridge_Embedding_Model,
	dir: string, kr: ^vault.Vault_Keyring, backend, weights: string,
	run: Recall_Batch_Runner = bridge_embedding_run_batch) -> (output: string, status: Recall_Batch_Result) {
	if model.dims <= 0 || model.dims > RECALL_CACHE_MAX_DIMS do return "", .Failed
	cache := recall_cache_select(dir, model.sha256, kr)
	stride := 1 + model.dims * size_of(f32)
	combined := make([]byte, batch.encoded * stride, context.temp_allocator)
	defer if status != .Ready && len(combined) != 0 do crypto.zero_explicit(raw_data(combined), len(combined))
	misses: Recall_Embedding_Batch
	defer crypto.zero_explicit(&misses.data, size_of(misses.data))
	positions: [RECALL_BATCH_ROWS]int
	ids: [RECALL_BATCH_ROWS][32]byte
	at := 0
	for i in 0..<batch.encoded {
		n := int(batch.data[at]) | int(batch.data[at+1]) << 8
		text := string(batch.data[at+2:at+2+n])
		at += n + 2
		slot := combined[i*stride:][:stride]
		if cache {
			ids[i] = recall_cache_identity(model.sha256, text, kr)
			if recall_cache_load(dir, ids[i], kr, slot[1:]) {
				slot[0] = 1
				continue
			}
		}
		if backend == "" do return "", .Needs_Worker
		positions[misses.encoded] = i
		if !recall_batch_push(&misses, 0, 0, text) do return "", .Failed
	}
	if misses.encoded == 0 do return string(combined), .Ready
	result, ok := run(backend, weights, model, &misses)
	defer if len(result) != 0 do crypto.zero_explicit(raw_data(result), len(result))
	if !ok || len(result) != misses.encoded * stride do return "", .Failed
	for i in 0..<misses.encoded do if result[i*stride] > 1 do return "", .Failed
	for i in 0..<misses.encoded {
		slot := result[i*stride:][:stride]
		j := positions[i]
		copy(combined[j*stride:][:stride], slot)
		if cache && slot[0] == 1 do recall_cache_store(dir, ids[j], kr, transmute([]byte)slot[1:])
	}
	return string(combined), .Ready
}
