#+build !windows
package main

import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

// A stand-in for ham-embedding --serve-v1 with dims=1: it answers the
// --version handshake; the first query ("ab", frame of 4 bytes) embeds to
// 1.0, the second is not embeddable, then it waits for stdin to close.
FAKE_EMBEDDING_VERSION :: "[ \"$1\" = --version ] && { echo 'ham-embedding protocol=1 modes=single,--batch-v1,--serve-v1'; exit 0; }\n"
FAKE_SERVE :: "#!/bin/sh\n" + FAKE_EMBEDDING_VERSION + "head -c 4 >/dev/null; printf '\\001\\000\\000\\200\\077'\nhead -c 4 >/dev/null; printf '\\000\\000\\000\\000\\000'\ncat >/dev/null\n"

fake_worker :: proc(t: ^testing.T, script: string) -> (dir, backend: string, ok: bool) {
	err: os.Error
	dir, err = os.mkdir_temp("", "ham-embed-serve-", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	backend = strings.concatenate({dir, "/ham-embedding"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file_from_string(backend, script) == nil) do return
	if !testing.expect(t, os.chmod(backend, {.Read_User, .Write_User, .Execute_User}) == nil) do return
	return dir, backend, true
}

FAKE_MODEL :: contracts.Bridge_Embedding_Model{id = "fake", dims = 1, bytes = 1,
	sha256 = "0000000000000000000000000000000000000000000000000000000000000000"}

@(test)
embedding_query_worker_serves_queries_and_stops_when_idle :: proc(t: ^testing.T) {
	dir, backend, ok := fake_worker(t, FAKE_SERVE)
	if !ok do return
	defer os.remove_all(dir)
	w: Bridge_Embedding_Query_Worker
	defer bridge_embedding_query_stop(&w)
	out: [1]f32
	inferred, retry := bridge_embedding_query_infer(&w, backend, "weights", "ab", out[:], FAKE_MODEL)
	if !testing.expect(t, inferred && !retry && w.live) do return
	testing.expect_value(t, out[0], f32(1))
	first_pid := w.process.pid
	// Same worker answers again; "not embeddable" keeps it alive.
	inferred, retry = bridge_embedding_query_infer(&w, backend, "weights", "cd", out[:], FAKE_MODEL)
	testing.expect(t, !inferred && retry && w.live && w.process.pid == first_pid)

	gate: Bridge_Embedding_Vault_Gate
	bridge_embedding_query_reap(time.time_add(time.now(), 30 * time.Second), &w, &gate)
	testing.expect(t, w.live)
	bridge_embedding_query_reap(time.time_add(time.now(), BRIDGE_EMBEDDING_QUERY_IDLE + time.Second), &w, &gate)
	testing.expect(t, !w.live && w.channel == nil && w.key == "")
}

@(test)
embedding_query_worker_stops_on_vault_lock_and_model_change :: proc(t: ^testing.T) {
	dir, backend, ok := fake_worker(t, FAKE_SERVE)
	if !ok do return
	defer os.remove_all(dir)
	w: Bridge_Embedding_Query_Worker
	defer bridge_embedding_query_stop(&w)
	out: [1]f32
	inferred, _ := bridge_embedding_query_infer(&w, backend, "weights", "ab", out[:], FAKE_MODEL)
	if !testing.expect(t, inferred && w.live) do return
	gate: Bridge_Embedding_Vault_Gate
	bridge_embedding_begin_vault_lock(&gate, &w)
	sync.mutex_unlock(&gate.mu)
	testing.expect(t, !w.live)

	// A different model key replaces the running worker.
	inferred, _ = bridge_embedding_query_infer(&w, backend, "weights", "ab", out[:], FAKE_MODEL)
	if !testing.expect(t, inferred) do return
	old_pid := w.process.pid
	other := FAKE_MODEL
	other.sha256 = "1111111111111111111111111111111111111111111111111111111111111111"
	inferred, _ = bridge_embedding_query_infer(&w, backend, "weights", "ab", out[:], other)
	testing.expect(t, inferred && w.live && w.process.pid != old_pid)
}

@(test)
embedding_query_worker_backs_off_when_the_worker_cannot_serve :: proc(t: ^testing.T) {
	// An older worker has no --version handshake and exits at once, so the
	// bridge never sends it --serve-v1.
	dir, backend, ok := fake_worker(t, "#!/bin/sh\nexit 1\n")
	if !ok do return
	defer os.remove_all(dir)
	w: Bridge_Embedding_Query_Worker
	defer bridge_embedding_query_stop(&w)
	out: [1]f32
	inferred, retry := bridge_embedding_query_infer(&w, backend, "weights", "ab", out[:], FAKE_MODEL)
	testing.expect(t, !inferred && !retry && !w.live)
	testing.expect(t, time.diff(time.now(), w.retry_at) > 0)
	// Within the backoff no process is started.
	inferred, retry = bridge_embedding_query_infer(&w, backend, "weights", "ab", out[:], FAKE_MODEL)
	testing.expect(t, !inferred && !retry && !w.live && w.process.pid == 0)
	// Text that must never reach a worker is refused before any start.
	inferred, retry = bridge_embedding_query_infer(&w, backend, "weights", "vault:abc", out[:], FAKE_MODEL)
	testing.expect(t, !inferred && retry)
}

@(test)
embedding_query_worker_dead_peer_write_is_contained :: proc(t: ^testing.T) {
	channel, peer := bridge_embedding_query_channel()
	if !testing.expect(t, channel != nil && peer != nil) do return
	defer os.close(channel)
	endpoints := [?]^os.File{channel, peer}
	for endpoint in endpoints {
		flags := posix.fcntl(posix.FD(os.fd(endpoint)), .GETFD)
		testing.expect(t, flags >= 0 && flags & i32(posix.FD_CLOEXEC) != 0)
	}
	// A synchronously closed peer forces the real send path to fail, without
	// racing a child's exit against the inference liveness check.
	os.close(peer)
	frame := [4]byte{2, 0, 'a', 'b'}
	reply: [5]byte
	testing.expect(t, !bridge_embedding_query_exchange(channel, frame[:], reply[:]))
}

@(test)
embedding_query_worker_replacement_bypasses_old_binary_backoff :: proc(t: ^testing.T) {
	dir, backend, ok := fake_worker(t, "#!/bin/sh\nexit 1\n")
	if !ok do return
	defer os.remove_all(dir)
	w: Bridge_Embedding_Query_Worker
	defer bridge_embedding_query_stop(&w)
	out: [1]f32
	inferred, _ := bridge_embedding_query_infer(&w, backend, "weights", "ab", out[:], FAKE_MODEL)
	if !testing.expect(t, !inferred && time.diff(time.now(), w.retry_at) > 0) do return

	replacement := strings.concatenate({dir, "/replacement"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file_from_string(replacement, FAKE_SERVE) == nil) do return
	if !testing.expect(t, os.chmod(replacement, {.Read_User, .Write_User, .Execute_User}) == nil) do return
	if !testing.expect(t, os.rename(replacement, backend) == nil) do return
	inferred, _ = bridge_embedding_query_infer(&w, backend, "weights", "ab", out[:], FAKE_MODEL)
	testing.expect(t, inferred && w.live && out[0] == 1)
}


@(test)
embedding_warm_query_only_uses_the_matching_loaded_snapshot :: proc(t: ^testing.T) {
	dir, backend, ok := fake_worker(t, FAKE_SERVE)
	if !ok do return
	defer os.remove_all(dir)
	weights := bridge_app_join(dir, "/weights")
	if !testing.expect(t, os.write_entire_file_from_string(weights, "a") == nil) do return
	w: Bridge_Embedding_Query_Worker
	defer bridge_embedding_query_stop(&w)
	out: [1]f32
	inferred, _ := bridge_embedding_query_infer(&w, backend, weights, "ab", out[:], FAKE_MODEL, warm_only = true)
	testing.expect(t, !inferred && !w.live, "warm-only lookup must not start a worker")
	inferred, _ = bridge_embedding_query_infer(&w, backend, weights, "ab", out[:], FAKE_MODEL)
	if !testing.expect(t, inferred && w.live && out[0] == 1) do return
	first_pid := w.process.pid
	retry: bool
	inferred, retry = bridge_embedding_query_infer(&w, backend, weights, "cd", out[:], FAKE_MODEL, warm_only = true)
	testing.expect(t, !inferred && retry && w.live && w.process.pid == first_pid,
		"the warm path reaches the already loaded worker")
	replacement := bridge_app_join(dir, "/replacement")
	if !testing.expect(t, os.write_entire_file_from_string(replacement, "b") == nil && os.rename(replacement, weights) == nil) do return
	inferred, retry = bridge_embedding_query_infer(&w, backend, weights, "ab", out[:], FAKE_MODEL, warm_only = true)
	testing.expect(t, !inferred && !retry && !w.live, "a replaced artifact requires cold verification")
}

@(test)
embedding_query_channel_honors_short_hint_deadline :: proc(t: ^testing.T) {
	channel, peer := bridge_embedding_query_channel()
	if !testing.expect(t, channel != nil && peer != nil) do return
	defer os.close(channel)
	defer os.close(peer)
	// The peer remains connected but never answers, so the only reason to
	// return is the short per-request deadline, not EOF or worker cleanup.
	frame := [4]byte{2, 0, 'a', 'b'}
	reply: [5]byte
	start := time.tick_now()
	testing.expect(t, !bridge_embedding_query_exchange(channel, frame[:], reply[:],
		time.tick_add(start, 15*time.Millisecond)))
	testing.expect(t, time.tick_since(start) < RECALL_MESSAGE_BUDGET)
}
