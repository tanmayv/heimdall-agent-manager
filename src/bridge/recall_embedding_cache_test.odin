package main

import "core:crypto"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

@(test)
recall_cache_restores_a_rebuilt_index_without_the_worker :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "ham-recall-cache-", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	model := contracts.BRIDGE_EMBEDDING_MODELS[0]
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	pass := 0
	for pass < 2 {
		index, opened := task_chain_search_index_open()
		if !testing.expect(t, opened) do return
		defer task_chain_search_index_close(&index)
		if !testing.expect(t, recall_index_set_model(&index, model.sha256)) do return
		// A different identity/revision after reopening still has the same content.
		id := "first-row" if pass == 0 else "different-row"
		if !testing.expect(t, task_chain_search_index_upsert(&index, {
			kind = "task", id = id, title = "synthetic secret zirconium", source_revision = i64(pass+1),
		})) { return }
		batch: Recall_Embedding_Batch
		defer crypto.zero_explicit(&batch.data, size_of(batch.data))
		if !testing.expect(t, recall_index_next_batch(&index, &batch) && batch.encoded == 1) do return

		writer :: proc(backend, weights: string, model: contracts.Bridge_Embedding_Model, batch: ^Recall_Embedding_Batch) -> (string, bool) {
			if batch.encoded != 1 do return "", false
			buf := make([]byte, 1+model.dims*size_of(f32), context.temp_allocator)
			buf[0] = 1
			v: f32 = 1
			copy(buf[1:], (cast(^[4]byte)&v)^[:])
			return string(buf), true
		}
		if pass == 0 {
			_, cold := recall_resolve_embedding_batch(&batch, model, dir, &kr, "", "")
			testing.expect_value(t, cold, Recall_Batch_Result.Needs_Worker)
		}
		backend := "fake" if pass == 0 else ""
		output, status := recall_resolve_embedding_batch(&batch, model, dir, &kr, backend, "", writer)
		defer if len(output) > 0 do crypto.zero_explicit(raw_data(output), len(output))
		if !testing.expect(t, status == .Ready && len(output) > 1 && output[0] == 1) do return
		if !testing.expect(t, recall_index_store_batch(&index, &batch, output, model.dims)) do return
		filter := Task_Chain_Search_Filter{kinds = "task"}
		hits, found := task_chain_search_index_query_filtered(&index, "zirconium", filter, 4)
		defer task_chain_search_hits_destroy(hits)
		testing.expect(t, found && len(hits) == 1 && hits[0].id == id)
		pass += 1
	}
}

@(test)
recall_cache_rejects_tampering_and_cross_content_replay :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "ham-recall-cache-auth-", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	fingerprint := contracts.BRIDGE_EMBEDDING_MODELS[0].sha256
	if !testing.expect(t, recall_cache_select(dir, fingerprint, &kr)) do return
	a := recall_cache_identity(fingerprint, "synthetic apple", &kr)
	b := recall_cache_identity(fingerprint, "synthetic berry", &kr)
	vector := [8]byte{1, 200, 50, 100, 200, 40, 1, 3}
	recall_cache_store(dir, a, &kr, vector[:])
	disk, read_err := os.read_entire_file(recall_cache_path(dir, a), context.temp_allocator)
	if !testing.expect(t, read_err == nil && vault.is_armored(string(disk))) do return
	testing.expect(t, !strings.contains(string(disk), string(vector[:])) && !strings.contains(string(disk), "synthetic apple"))
	out: [8]byte
	testing.expect(t, recall_cache_load(dir, a, &kr, out[:]) && out == vector)
	testing.expect(t, os.write_entire_file(recall_cache_path(dir, b), disk) == nil)
	testing.expect(t, !recall_cache_load(dir, b, &kr, out[:]), "valid ciphertext for another content identity is not a hit")
	disk[len(disk)-8] = 'B' if disk[len(disk)-8] == 'A' else 'A'
	testing.expect(t, os.write_entire_file(recall_cache_path(dir, a), disk) == nil)
	testing.expect(t, !recall_cache_load(dir, a, &kr, out[:]), "an altered token is not a hit")
	testing.expect(t, os.write_entire_file(recall_cache_path(dir, a), vector[:]) == nil)
	testing.expect(t, !recall_cache_load(dir, a, &kr, out[:]), "raw bytes are never accepted")
}

@(test)
recall_cache_model_switch_and_vault_purge_remove_stale_entries :: proc(t: ^testing.T) {
	root, err := os.mkdir_temp("", "ham-recall-cache-generation-", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(root)
	dir := bridge_app_join(root, "/recall-embeddings")
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	a, b := contracts.BRIDGE_EMBEDDING_MODELS[0].sha256, contracts.BRIDGE_EMBEDDING_MODELS[1].sha256
	vector := [4]byte{0, 0, 128, 63}
	text :: "same document"
	key := recall_cache_identity(a, text, &kr)
	if !testing.expect(t, recall_cache_select(dir, a, &kr)) do return
	recall_cache_store(dir, key, &kr, vector[:])
	testing.expect(t, os.exists(recall_cache_path(dir, key)))

	if !testing.expect(t, recall_cache_select(dir, b, &kr)) do return
	testing.expect(t, !os.exists(recall_cache_path(dir, key)), "selecting a new model clears the old generation")
	new_id := recall_cache_identity(b, text, &kr)
	testing.expect(t, key != new_id)
	recall_cache_store(dir, new_id, &kr, vector[:])
	testing.expect(t, os.exists(recall_cache_path(dir, new_id)))
	if !testing.expect(t, recall_cache_select(dir, a, &kr)) do return
	testing.expect(t, !os.exists(recall_cache_path(dir, key)) && !os.exists(recall_cache_path(dir, new_id)), "switching back cannot resurrect the discarded generation")
	recall_cache_store(dir, key, &kr, vector[:])
	testing.expect(t, os.exists(recall_cache_path(dir, key)))
	testing.expect(t, bridge_vault_purge_dir(dir) && !os.exists(dir))
}

@(test)
recall_cache_survives_lock_but_vault_reset_removes_the_bridge_scope_cache :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex)
	defer sync.mutex_unlock(&keystore_test_mutex)
	sync.mutex_lock(&task_chain_search_global_test_mutex)
	defer sync.mutex_unlock(&task_chain_search_global_test_mutex)
	defer bridge_task_chain_search_set_vault_locked(false)
	sandbox, ready := bridge_vault_test_sandbox_open(t, "recall-cache")
	if !ready do return
	defer bridge_vault_test_sandbox_close(&sandbox)

	bridge_id, peer_id := keystore_test_bridge_ids()
	prev := keystore_test_set_daemon_id(bridge_id)
	defer keystore_test_set_daemon_id(prev)
	dir := bridge_recall_cache_dir(bridge_id)
	peer := bridge_recall_cache_dir(peer_id)
	if !testing.expect(t, strings.has_prefix(dir, sandbox.dir) && strings.has_prefix(peer, sandbox.dir)) do return
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	fingerprint := contracts.BRIDGE_EMBEDDING_MODELS[0].sha256
	id := recall_cache_identity(fingerprint, "synthetic lifecycle doc", &kr)
	vec := [4]byte{0, 0, 128, 63}
	for path in ([?]string{dir, peer}) {
		if !testing.expect(t, recall_cache_select(path, fingerprint, &kr)) do return
		recall_cache_store(path, id, &kr, vec[:])
		if !testing.expect(t, os.exists(recall_cache_path(path, id))) do return
	}
	bridge_vault_lock()
	_, admitted := bridge_task_chain_search_admission()
	testing.expect(t, !admitted && os.exists(recall_cache_path(dir, id)), "lock closes admission but leaves only sealed entries")
	defer bridge_pairing_disarm()
	if !testing.expect(t, test_provision_identity(bridge_id) && test_store_keyring(bridge_id, TEST_ENC_VAULT_KEY)) do return
	defer keystore_lock_and_purge(bridge_id)
	defer keystore_delete_identity_key(bridge_id)
	defer bridge_unseal_forget_identity()

	reject_delete :: proc(path: string) -> bool { return false }
	Result :: struct { ok: bool, error: struct { code: string } }
	failed := bridge_vault_reset_response("reset", reject_delete)
	defer delete(failed)
	result: Result
	testing.expect(t, json.unmarshal_string(failed, &result, allocator = context.temp_allocator) == nil &&
		!result.ok && result.error.code == "cache_cleanup_failed")
	testing.expect(t, os.exists(recall_cache_path(dir, id)))
	purged_key, key_remains := keystore_read_vault_keyring(bridge_id)
	defer vault.keyring_wipe(&purged_key)
	identity: Bridge_Identity_Record
	defer crypto.zero_explicit(&identity, size_of(identity))
	testing.expect(t, !key_remains && keystore_read_identity(bridge_id, &identity) == .Not_Found, "key and identity are revoked even if the cache cannot be deleted")

	retried := bridge_vault_reset_response("reset")
	defer delete(retried)
	result = {}
	testing.expect(t, json.unmarshal_string(retried, &result, allocator = context.temp_allocator) == nil && result.ok)
	testing.expect(t, !os.exists(dir) && os.exists(recall_cache_path(peer, id)), "retry physically removes this bridge's cache, not its peer's")
}

@(test)
recall_cache_mixed_batch_embeds_only_changed_content :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "ham-recall-cache-mixed-", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	model := contracts.BRIDGE_EMBEDDING_MODELS[0]
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	if !testing.expect(t, recall_cache_select(dir, model.sha256, &kr)) do return
	hit := recall_cache_identity(model.sha256, "unchanged", &kr)
	vector := make([]byte, model.dims*size_of(f32), context.temp_allocator)
	vector[0] = 42
	recall_cache_store(dir, hit, &kr, vector)

	batch: Recall_Embedding_Batch
	defer crypto.zero_explicit(&batch.data, size_of(batch.data))
	if !testing.expect(t, recall_batch_push(&batch, 1, 2, "changed") &&
	   recall_batch_push(&batch, 2, 2, "vault:v2:malformed") &&
	   recall_batch_push(&batch, 3, 2, "unchanged") && batch.encoded == 2) { return }
	runner :: proc(backend, weights: string, model: contracts.Bridge_Embedding_Model, misses: ^Recall_Embedding_Batch) -> (string, bool) {
		if misses.encoded != 1 || string(misses.data[2:misses.size]) != "changed" do return "", false
		result := make([]byte, 1+model.dims*size_of(f32), context.temp_allocator)
		result[0], result[1] = 1, 99
		return string(result), true
	}
	out, resolved := recall_resolve_embedding_batch(&batch, model, dir, &kr, "fake", "", runner)
	defer if len(out) > 0 do crypto.zero_explicit(raw_data(out), len(out))
	stride := 1 + model.dims * size_of(f32)
	if !testing.expect(t, resolved == .Ready && len(out) == 2*stride) do return
	testing.expect(t, out[0] == 1 && out[1] == 99 && out[stride] == 1 && out[stride+1] == 42, "hits and misses retain their original encoded slots")

	warm, warm_status := recall_resolve_embedding_batch(&batch, model, dir, &kr, "", "")
	defer if len(warm) > 0 do crypto.zero_explicit(raw_data(warm), len(warm))
	testing.expect(t, warm_status == .Ready && warm == out, "the newly computed miss is persisted")
}

@(test)
recall_cache_config_rejects_failed_invalidation_and_retries :: proc(t: ^testing.T) {
	root, err := os.mkdir_temp("", "ham-recall-cache-config-", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(root)
	settings := bridge_app_join(root, "/embedding")
	cache := bridge_app_join(root, "/recall-embeddings")
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)

	for change in ([?]string{"medium", "none"}) {
		if !testing.expect(t, bridge_embedding_write_config(settings, cache, {tier = "small"})) do return
		model := contracts.BRIDGE_EMBEDDING_MODELS[0]
		id := recall_cache_identity(model.sha256, "previous model document", &kr)
		vector: [4]byte
		if !testing.expect(t, recall_cache_select(cache, model.sha256, &kr)) do return
		recall_cache_store(cache, id, &kr, vector[:])
		old_file := recall_cache_path(cache, id)
		if !testing.expect(t, os.exists(old_file)) do return
		reject_delete :: proc(path: string) -> bool { return false }

		testing.expect(t, !bridge_embedding_write_config(settings, cache, {tier = change}, reject_delete),
			"a failed purge cannot be acknowledged as a settings change")
		testing.expect(t, os.exists(old_file) && bridge_embedding_config(settings).tier == "small",
			"the old setting remains committed so a retry still performs invalidation")
		testing.expect(t, bridge_embedding_write_config(settings, cache, {tier = change}))
		testing.expect(t, !os.exists(cache) && bridge_embedding_config(settings).tier == change)
	}
}

@(test)
recall_cache_prune_reports_cleanup_failure_and_retries :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex)
	defer sync.mutex_unlock(&keystore_test_mutex)
	sandbox, ready := bridge_vault_test_sandbox_open(t, "recall-prune")
	if !ready do return
	defer bridge_vault_test_sandbox_close(&sandbox)
	bridge_id, _ := keystore_test_bridge_ids()
	dir := bridge_recall_cache_dir(bridge_id)
	if !testing.expect(t, strings.has_prefix(dir, sandbox.dir)) do return
	if !testing.expect(t, test_store_keyring(bridge_id, TEST_ENC_VAULT_KEY)) do return
	defer keystore_lock_and_purge(bridge_id)
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	defer vault.keyring_wipe(&kr)
	fingerprint := contracts.BRIDGE_EMBEDDING_MODELS[0].sha256
	id := recall_cache_identity(fingerprint, "prunable document", &kr)
	vector: [4]byte
	if !testing.expect(t, recall_cache_select(dir, fingerprint, &kr)) do return
	recall_cache_store(dir, id, &kr, vector[:])
	old_file := recall_cache_path(dir, id)
	if !testing.expect(t, os.exists(old_file)) do return

	reject_delete :: proc(path: string) -> bool { return false }
	testing.expect(t, !bridge_prune_remove(bridge_id, reject_delete), "prune reports incomplete local cleanup")
	key, key_remains := keystore_read_vault_keyring(bridge_id)
	defer vault.keyring_wipe(&key)
	testing.expect(t, !key_remains && os.exists(old_file), "prune still revokes the key")
	testing.expect(t, bridge_prune_remove(bridge_id) && !os.exists(dir), "retry removes the scoped sealed cache")
}
