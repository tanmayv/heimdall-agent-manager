package main

import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"

@(test)
test_embedding_model_cache_rejects_corruption :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "ham-embedding-", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	path := bridge_app_join(dir, "/model.gguf")
	spec := contracts.Bridge_Embedding_Model{
		bytes = 3, sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
	}
	testing.expect(t, !bridge_embedding_verify(path, spec), "no cache entry falls back")
	testing.expect(t, os.write_entire_file(path, []byte{97, 98, 99}) == nil)
	testing.expect(t, bridge_embedding_verify(path, spec), "accept an exact match")
	testing.expect(t, os.write_entire_file(path, []byte{97, 98, 100}) == nil)
	testing.expect(t, !bridge_embedding_verify(path, spec), "reject a byte change at the same size")
	testing.expect(t, os.write_entire_file(path, []byte{97, 98}) == nil)
	testing.expect(t, !bridge_embedding_verify(path, spec), "reject a partial transfer")
	testing.expect(t, os.write_entire_file(path, []byte{97, 98, 99, 0}) == nil)
	testing.expect(t, !bridge_embedding_verify(path, spec), "reject an appended payload")
}

@(test)
test_embedding_disabled_or_missing_backend_is_lexical :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "ham-embedding-fallback-", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	cfg := bridge_embedding_config(dir)
	testing.expect_value(t, bridge_embedding_status(dir, cfg), "disabled")
	selected, spec, ok := contracts.bridge_embedding_selection({tier = "small"})
	testing.expect(t, ok)
	testing.expect_value(t, bridge_embedding_status(dir, selected), "unsupported")
	rt: Bridge_Embedding_Runtime
	testing.expect_value(t, bridge_embedding_prepare(&rt, dir, spec), "")
	testing.expect(t, !os.exists(bridge_app_join(dir, "/", spec.sha256, ".gguf")))
}

@(test)
test_embedding_rejects_embedded_or_malformed_vault_armor :: proc(t: ^testing.T) {
	for text in ([]string{"vault:v1:test", "ordinary text with a vault:v2:invalid suffix", ""}) {
		buf := [4]f32{1, 2, 3, 4}
		digest, ok := bridge_embed_plaintext(text, buf[:])
		testing.expect(t, !ok && digest == "" && buf == [4]f32{}, "no stale result escapes fallback")
	}
}

@(test)
test_embedding_worker_input_and_output_use_pipes :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		dir, err := os.mkdir_temp("", "ham-embedding-pipe-", context.temp_allocator)
		if !testing.expect(t, err == nil) do return
		defer os.remove_all(dir)
		path := bridge_app_join(dir, "/worker")
		// Permit only the public arguments. Print one native float32 (1.0) in
		// each supported byte order to make sure all bytes cross the pipe.
		worker := `#!/bin/sh
[ "$1" = --version ] && { echo 'ham-embedding protocol=1 modes=single'; exit 0; }
[ "$#" = 4 ] && [ "$1" = public.gguf ] && [ "$2" = 2 ] && [ "$3" = synthetic-pin ] && [ "$4" = 3 ] || exit 1
IFS= read -r text
[ "$text" = "synthetic prompt" ] || exit 1
printf '\000\000\200\077\077\200\000\000'
`
		testing.expect(t, os.write_entire_file(path, worker, {.Read_User, .Write_User, .Execute_User}) == nil)
		buf: [2]f32
		ok, _ := bridge_embedding_run(path, "public.gguf", "synthetic prompt\n", buf[:], {dims = 2, sha256 = "synthetic-pin", bytes = 3})
		testing.expect(t, ok && (buf[0] == 1 || buf[1] == 1))
	}
}

@(test)
test_embedding_replaced_or_deleted_prepared_weights_are_not_ready :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		dir, err := os.mkdir_temp("", "ham-embedding-cache-", context.temp_allocator)
		if !testing.expect(t, err == nil) do return
		defer os.remove_all(dir)
		spec := contracts.Bridge_Embedding_Model{
			id = "test-model", bytes = 3, sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
		}
		path := bridge_app_join(dir, "/", spec.sha256, ".gguf")
		replacement := bridge_app_join(dir, "/replacement")
		// Answers only the handshake; inference is not launched in this test.
		testing.expect(t, os.write_entire_file(bridge_app_join(dir, "/ham-embedding"),
			"#!/bin/sh\necho 'ham-embedding protocol=1 modes=single,--batch-v1'\n", {.Read_User, .Write_User, .Execute_User}) == nil)
		rt: Bridge_Embedding_Runtime
		for replace in ([?]bool{true, false}) {
			testing.expect(t, os.write_entire_file(path, "abc") == nil)
			testing.expect_value(t, bridge_embedding_prepare(&rt, dir, spec), path)
			testing.expect_value(t, bridge_embedding_cached_status(&rt, dir, spec.id), "ready")
			if replace {
				testing.expect(t, os.write_entire_file(replacement, "def") == nil)
				testing.expect(t, os.rename(replacement, path) == nil)
			} else {
				testing.expect(t, os.remove(path) == nil)
			}
			// Status and the warm preparation path independently reject it.
			warm := rt
			testing.expect_value(t, bridge_embedding_cached_status(&rt, dir, spec.id), "pending")
			testing.expect_value(t, bridge_embedding_prepare(&warm, dir, spec), "")
			testing.expect_value(t, warm.model.id, "")
		}
	}
}

@(test)
test_embedding_lock_and_same_epoch_unlock_invalidates_request_during_prepare :: proc(t: ^testing.T) {
	same_epoch :: proc() -> u32 { return 7 }
	record_inference :: proc(backend, weights, text: string, out: []f32, model: contracts.Bridge_Embedding_Model) -> (bool, bool) {
		out[0] = 1
		return true, false
	}
	gate: Bridge_Embedding_Vault_Gate
	stale := bridge_embedding_admit(&gate, same_epoch)
	// Model preparation is outside the gate. Simulate a full lock boundary
	// and a subsequent unlock that resolves to the original key epoch.
	bridge_embedding_begin_vault_lock(&gate)
	sync.mutex_unlock(&gate.mu)
	fresh := bridge_embedding_admit(&gate, same_epoch)
	testing.expect(t, stale.epoch == fresh.epoch && stale.generation != fresh.generation)
	out := [2]f32{42, 42}
	sync.mutex_lock(&gate.mu)
	defer sync.mutex_unlock(&gate.mu)
	ok, _ := bridge_embedding_infer_admitted(&gate, stale, "worker", "weights", "old session", out[:], {}, same_epoch, record_inference)
	testing.expect(t, !ok && out == [2]f32{}, "no vector from the old vault session")
	ok, _ = bridge_embedding_infer_admitted(&gate, fresh, "worker", "weights", "new session", out[:], {}, same_epoch, record_inference)
	testing.expect(t, ok && out == [2]f32{1, 0}, "the new admission may infer")
}


@(test)
test_embedding_foreground_is_admitted_ahead_of_next_backfill_batch :: proc(t: ^testing.T) {
	State :: struct {
		gate: Bridge_Embedding_Vault_Gate,
		admission: Bridge_Embedding_Admission,
		admitted, finish: sync.Sema,
	}
	state: State
	if !testing.expect(t, bridge_embedding_background_enter(&state.gate)) do return
	worker := thread.create_and_start_with_poly_data(&state, proc(s: ^State) {
		epoch :: proc() -> u32 { return 7 }
		s.admission = bridge_embedding_foreground_admit(&s.gate, epoch)
		sync.sema_post(&s.admitted)
		sync.sema_wait(&s.finish)
		bridge_embedding_foreground_leave(&s.gate)
	})
	if !testing.expect(t, worker != nil) {
		sync.mutex_unlock(&state.gate.mu)
		return
	}
	defer {
		sync.sema_post(&state.finish)
		thread.join(worker)
		thread.destroy(worker)
	}
	// Wait for the ticket, while deterministically holding the currently
	// running batch. No sleep or scheduler timing assumption.
	start := time.tick_now()
	for sync.atomic_load(&state.gate.foreground) == 0 && time.tick_since(start) < time.Second do thread.yield()
	queued := sync.atomic_load(&state.gate.foreground)
	sync.mutex_unlock(&state.gate.mu)
	testing.expect_value(t, queued, 1)
	sync.sema_wait(&state.admitted)
	testing.expect_value(t, state.admission.epoch, u32(7))
	if next_batch := bridge_embedding_background_enter(&state.gate); next_batch {
		sync.mutex_unlock(&state.gate.mu)
		testing.expect(t, !next_batch, "a queued/running query must have priority over the next batch")
	}
}

// EMB-6: an index with nothing to embed never requests a worker, so the idle
// provisioner must fetch the weights once, and never block or repeat.
@(test)
test_embedding_provision_idle_prepares_once_without_waiting :: proc(t: ^testing.T) {
	@(static) calls: int
	calls = 0
	fake_prepare :: proc(rt: ^Bridge_Embedding_Runtime, dir: string, m: contracts.Bridge_Embedding_Model) -> string {
		calls += 1
		rt^ = {model = m}
		return "weights"
	}
	model := contracts.Bridge_Embedding_Model{id = "bge-small", sha256 = "abc", bytes = 3}
	rt: Bridge_Embedding_Runtime
	mu: sync.Mutex
	testing.expect(t, !bridge_embedding_provision_idle(&rt, &mu, "/nonexistent", {}, fake_prepare), "no selected model: nothing to provision")
	testing.expect_value(t, calls, 0)
	testing.expect(t, bridge_embedding_provision_idle(&rt, &mu, "/nonexistent", model, fake_prepare), "an unprepared model is provisioned")
	testing.expect_value(t, calls, 1)
	testing.expect_value(t, rt.model.id, "bge-small")
	testing.expect(t, !bridge_embedding_provision_idle(&rt, &mu, "/nonexistent", model, fake_prepare), "a prepared model is not fetched again")
	testing.expect_value(t, calls, 1)
	other := Bridge_Embedding_Runtime{}
	sync.mutex_lock(&mu)
	testing.expect(t, !bridge_embedding_provision_idle(&other, &mu, "/nonexistent", model, fake_prepare), "a busy runtime is skipped, not waited for")
	sync.mutex_unlock(&mu)
	testing.expect_value(t, calls, 1)
}
