package main

import "core:crypto"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"

// A warm query worker keeps the verified model loaded between recall
// queries instead of paying the hash, snapshot and model load for each one.
// Plaintext still crosses only an unnamed local socket. The worker is stopped after
// an idle period, on vault lock, on any protocol error and when the model,
// the worker binary or its reported version changes (a bridge update replaces
// the bundled binary). All worker state is serialized by the vault gate.
BRIDGE_EMBEDDING_QUERY_IDLE :: 5 * time.Minute
BRIDGE_EMBEDDING_QUERY_REPLY_TIMEOUT :: 8 * time.Second

Bridge_Embedding_Query_Worker :: struct {
	process: os.Process,
	channel: ^os.File,
	key: string, // backend, weights, sha256, dims, file identities, version; heap owned
	backend: string, // heap owned
	version: string, // the binary's --version line; heap owned
	executable: Bridge_Embedding_Query_Backend, // the binary this process was started from
	last_used: time.Time,
	live: bool,
	answered: bool, // served at least one query
	// An older worker without --serve-v1 exits at once; skip warm starts for a
	// while so each query does not pay a failed spawn before its one-shot run.
	retry_at: time.Time,
	retry_backend: Bridge_Embedding_Query_Backend,
}

BRIDGE_EMBEDDING_QUERY_START_BACKOFF :: 10 * time.Minute

bridge_embedding_query_worker: Bridge_Embedding_Query_Worker

Bridge_Embedding_Query_Backend :: struct {
	inode: u128,
	size: i64,
	modified: time.Time,
}

bridge_embedding_query_stop :: proc(w: ^Bridge_Embedding_Query_Worker, wait := true) {
	if !w.live do return
	// Closing the channel ends the serve loop; the kill covers a stuck worker.
	os.close(w.channel)
	bridge_model_process_kill(w.process)
	_, _ = os.process_wait(w.process, 2*time.Second if wait else 10*time.Millisecond)
	delete(w.key)
	delete(w.backend)
	delete(w.version)
	w^ = {retry_at = w.retry_at, retry_backend = w.retry_backend}
}

bridge_embedding_query_start :: proc(w: ^Bridge_Embedding_Query_Worker, backend, weights: string,
	key: string, model: contracts.Bridge_Embedding_Model, executable: Bridge_Embedding_Query_Backend = {}) -> bool {
	info, known := bridge_embedding_worker_info(backend)
	if !known || !info.ok || .Serve not_in info.modes do return false
	cwd, cwd_err := os.get_working_directory(context.temp_allocator)
	if cwd_err != nil do return false
	channel, peer := bridge_embedding_query_channel()
	if channel == nil do return false
	defer os.close(peer)
	argv := []string{backend, weights, fmt.tprintf("%d", model.dims), model.sha256, fmt.tprintf("%d", model.bytes), "--serve-v1"}
	process, started := bridge_model_process_start({command = argv, env = {"LANG=C"}, working_dir = cwd,
		stdin = peer, stdout = peer})
	if !started {
		os.close(channel)
		return false
	}
	w^ = {process = process, channel = channel, key = strings.clone(key), backend = strings.clone(backend),
		version = strings.clone(info.version), executable = executable, live = true, last_used = time.now()}
	return true
}

// Embeds one query through the warm worker. ok=false with retry=true means the
// text is not embeddable; ok=false with retry=false means the worker failed
// and was stopped, so the caller may fall back to a one-shot run.
bridge_embedding_query_infer :: proc(w: ^Bridge_Embedding_Query_Worker, backend, weights, text: string,
	out: []f32, model: contracts.Bridge_Embedding_Model, warm_only: bool = false, deadline := time.Tick{}) -> (ok, retry: bool) {
	if deadline._nsec != 0 && recall_delivery_deadline_passed(deadline) do return false, true
	if !bridge_embedding_input_valid(text) || len(out) == 0 || len(out) != model.dims || len(out) > 1024 do return false, true
	info, err := os.stat(backend, context.temp_allocator)
	if err != nil || info.type != .Regular {
		bridge_embedding_query_stop(w, wait = deadline._nsec == 0)
		return false, false
	}
	executable := Bridge_Embedding_Query_Backend{info.inode, info.size, info.modification_time}
	weights_info, weights_err := os.stat(weights, context.temp_allocator)
	if warm_only && (weights_err != nil || weights_info.type != .Regular || weights_info.size != model.bytes) {
		bridge_embedding_query_stop(w, wait = deadline._nsec == 0)
		return false, false
	}
	artifact := Bridge_Embedding_Query_Backend{weights_info.inode, weights_info.size, weights_info.modification_time}
	// A hint never spawns the --version probe. The live worker's own binary
	// is unchanged only if path and file identity still match, and then so is
	// its version; anything else means an update replaced it.
	version: string
	if warm_only {
		if !w.live || w.backend != backend || w.executable != executable {
			bridge_embedding_query_stop(w, wait = deadline._nsec == 0)
			return false, false
		}
		version = w.version
	} else {
		worker, _ := bridge_embedding_worker_info(backend)
		version = worker.version
	}
	key := fmt.tprintf("%s\x00%s\x00%s\x00%d\x00%v\x00%v\x00%s", backend, weights, model.sha256, model.dims, executable, artifact, version)
	now := time.now()
	if w.live && (w.key != key || bridge_app_process_exited(w.process) ||
		time.diff(w.last_used, now) >= BRIDGE_EMBEDDING_QUERY_IDLE) {
		bridge_embedding_query_stop(w, wait = deadline._nsec == 0)
	}
	if !w.live {
		if warm_only do return false, false
		if w.retry_backend == executable && time.diff(now, w.retry_at) > 0 do return false, false
		if !bridge_embedding_query_start(w, backend, weights, key, model, executable) {
			bridge_embedding_query_backoff(w, executable)
			return false, false
		}
	}
	first := !w.answered
	frame := make([]byte, 2 + len(text), context.temp_allocator)
	defer crypto.zero_explicit(raw_data(frame), len(frame))
	frame[0], frame[1] = byte(len(text) & 0xff), byte(len(text) >> 8)
	copy(frame[2:], text)
	reply := make([]byte, 1 + len(out) * size_of(f32), context.temp_allocator)
	defer crypto.zero_explicit(raw_data(reply), len(reply))
	if !bridge_embedding_query_exchange(w.channel, frame, reply, deadline) || reply[0] > 1 {
		// A worker that never answered its first query is treated as unsupported.
		if first do bridge_embedding_query_backoff(w, executable)
		bridge_embedding_query_stop(w, wait = deadline._nsec == 0)
		return false, false
	}
	w.last_used = time.now()
	w.answered = true
	if reply[0] == 0 do return false, true
	copy((cast([^]byte)raw_data(out))[:len(reply) - 1], reply[1:])
	return true, false
}

bridge_embedding_query_backoff :: proc(w: ^Bridge_Embedding_Query_Worker, executable: Bridge_Embedding_Query_Backend) {
	w.retry_at = time.time_add(time.now(), BRIDGE_EMBEDDING_QUERY_START_BACKOFF)
	w.retry_backend = executable
}

bridge_embedding_run_warm_query :: proc(backend, weights, text: string, out: []f32,
	model: contracts.Bridge_Embedding_Model) -> (bool, bool) {
	return bridge_embedding_query_infer(&bridge_embedding_query_worker, backend, weights, text, out, model, warm_only = true)
}

// Default query inference: the warm worker, then the original one-shot run if
// the worker cannot start or fails (for example an older worker binary).
bridge_embedding_run_query :: proc(backend, weights, text: string, out: []f32, model: contracts.Bridge_Embedding_Model) -> (ok, retry: bool) {
	ok, retry = bridge_embedding_query_infer(&bridge_embedding_query_worker, backend, weights, text, out, model)
	if ok || retry do return
	return bridge_embedding_run(backend, weights, text, out, model)
}

// Called from the recall refresh loop. Never waits for an inference in flight.
bridge_embedding_query_reap :: proc(now: time.Time, w: ^Bridge_Embedding_Query_Worker, gate: ^Bridge_Embedding_Vault_Gate) {
	if !sync.mutex_try_lock(&gate.mu) do return
	defer sync.mutex_unlock(&gate.mu)
	if w.live && (time.diff(w.last_used, now) >= BRIDGE_EMBEDDING_QUERY_IDLE || bridge_app_process_exited(w.process) ||
	   bridge_embedding_query_binary_changed(w)) {
		bridge_embedding_query_stop(w)
	}
}

// True when the file the worker was started from was replaced or removed,
// as a bridge update does. The next query starts the new binary.
bridge_embedding_query_binary_changed :: proc(w: ^Bridge_Embedding_Query_Worker) -> bool {
	if !w.live || w.backend == "" do return false
	identity, exists := bridge_embedding_worker_identity(w.backend)
	return !exists || identity != w.executable
}
