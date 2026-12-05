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
// Plaintext still crosses only anonymous pipes. The worker is stopped after
// an idle period, on vault lock, on any protocol error and when the model or
// backend changes. Callers hold bridge_embedding_mu and the vault gate.
BRIDGE_EMBEDDING_QUERY_IDLE :: 5 * time.Minute
BRIDGE_EMBEDDING_QUERY_REPLY_TIMEOUT :: 8 * time.Second

Bridge_Embedding_Query_Worker :: struct {
	process: os.Process,
	to_worker, from_worker: ^os.File,
	key: string, // backend, weights, sha256, dims; heap owned
	last_used: time.Time,
	live: bool,
	answered: bool, // served at least one query
	// An older worker without --serve-v1 exits at once; skip warm starts for a
	// while so each query does not pay a failed spawn before its one-shot run.
	retry_at: time.Time,
}

BRIDGE_EMBEDDING_QUERY_START_BACKOFF :: 10 * time.Minute

bridge_embedding_query_worker: Bridge_Embedding_Query_Worker

bridge_embedding_query_key :: proc(backend, weights: string, model: contracts.Bridge_Embedding_Model) -> string {
	return fmt.tprintf("%s\x00%s\x00%s\x00%d", backend, weights, model.sha256, model.dims)
}

bridge_embedding_query_stop :: proc(w: ^Bridge_Embedding_Query_Worker) {
	if !w.live do return
	// Closing stdin ends the serve loop; the kill covers a stuck worker.
	if w.to_worker != nil do os.close(w.to_worker)
	if w.from_worker != nil do os.close(w.from_worker)
	bridge_model_process_kill(w.process)
	_, _ = os.process_wait(w.process, 2 * time.Second)
	delete(w.key)
	w^ = {retry_at = w.retry_at}
}

bridge_embedding_query_start :: proc(w: ^Bridge_Embedding_Query_Worker, backend, weights: string,
	model: contracts.Bridge_Embedding_Model) -> bool {
	cwd, cwd_err := os.get_working_directory(context.temp_allocator)
	if cwd_err != nil do return false
	in_r, in_w, in_err := os.pipe()
	if in_err != nil do return false
	out_r, out_w, out_err := os.pipe()
	if out_err != nil {
		os.close(in_r)
		os.close(in_w)
		return false
	}
	argv := []string{backend, weights, fmt.tprintf("%d", model.dims), model.sha256, fmt.tprintf("%d", model.bytes), "--serve-v1"}
	process, started := bridge_model_process_start({command = argv, env = {"LANG=C"}, working_dir = cwd,
		stdin = in_r, stdout = out_w, stderr = out_w})
	os.close(in_r)
	os.close(out_w)
	if !started {
		os.close(in_w)
		os.close(out_r)
		return false
	}
	w^ = {process = process, to_worker = in_w, from_worker = out_r,
		key = strings.clone(bridge_embedding_query_key(backend, weights, model)), live = true,
		last_used = time.now(), retry_at = w.retry_at}
	return true
}

// Reads exactly len(buf) bytes or fails at the deadline or on worker exit.
bridge_embedding_query_read :: proc(w: ^Bridge_Embedding_Query_Worker, buf: []byte, deadline: time.Time) -> bool {
	got := 0
	for got < len(buf) {
		ready, ready_err := os.pipe_has_data(w.from_worker)
		if ready_err != nil do return false
		if ready {
			n, err := os.read(w.from_worker, buf[got:])
			if err != nil || n <= 0 do return false
			got += n
			continue
		}
		if bridge_app_process_exited(w.process) || time.diff(time.now(), deadline) <= 0 do return false
		time.sleep(time.Millisecond)
	}
	return true
}

// Embeds one query through the warm worker. ok=false with retry=true means the
// text is not embeddable; ok=false with retry=false means the worker failed
// and was stopped, so the caller may fall back to a one-shot run.
bridge_embedding_query_infer :: proc(w: ^Bridge_Embedding_Query_Worker, backend, weights, text: string,
	out: []f32, model: contracts.Bridge_Embedding_Model) -> (ok, retry: bool) {
	if !bridge_embedding_input_valid(text) || len(out) == 0 || len(out) != model.dims || len(out) > 1024 do return false, true
	key := bridge_embedding_query_key(backend, weights, model)
	if w.live && (w.key != key || bridge_app_process_exited(w.process)) do bridge_embedding_query_stop(w)
	if !w.live {
		if time.diff(time.now(), w.retry_at) > 0 do return false, false
		if !bridge_embedding_query_start(w, backend, weights, model) {
			w.retry_at = time.time_add(time.now(), BRIDGE_EMBEDDING_QUERY_START_BACKOFF)
			return false, false
		}
	}
	first := !w.answered
	frame := make([]byte, 2 + len(text), context.temp_allocator)
	defer crypto.zero_explicit(raw_data(frame), len(frame))
	frame[0], frame[1] = byte(len(text) & 0xff), byte(len(text) >> 8)
	copy(frame[2:], text)
	if n, err := os.write(w.to_worker, frame); err != nil || n != len(frame) {
		bridge_embedding_query_stop(w)
		return false, false
	}
	reply := make([]byte, 1 + len(out) * size_of(f32), context.temp_allocator)
	defer crypto.zero_explicit(raw_data(reply), len(reply))
	if !bridge_embedding_query_read(w, reply, time.time_add(time.now(), BRIDGE_EMBEDDING_QUERY_REPLY_TIMEOUT)) || reply[0] > 1 {
		// A worker that never answered its first query is treated as unsupported.
		if first do w.retry_at = time.time_add(time.now(), BRIDGE_EMBEDDING_QUERY_START_BACKOFF)
		bridge_embedding_query_stop(w)
		return false, false
	}
	w.last_used = time.now()
	w.answered = true
	if reply[0] == 0 do return false, true
	copy((cast([^]byte)raw_data(out))[:len(reply) - 1], reply[1:])
	return true, false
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
	if w.live && (time.diff(w.last_used, now) >= BRIDGE_EMBEDDING_QUERY_IDLE || bridge_app_process_exited(w.process)) {
		bridge_embedding_query_stop(w)
	}
}
