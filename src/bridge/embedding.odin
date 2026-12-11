package main

import "core:crypto"
import "core:crypto/hash"
import "core:fmt"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import vault "odin_test:lib/vault"
import ws "odin_test:lib/ws"

BRIDGE_EMBEDDING_INPUT_MAX :: 4096

Bridge_Embedding_Runtime :: struct {
	model: contracts.Bridge_Embedding_Model,
	failed: contracts.Bridge_Embedding_Model,
	retry_at: time.Time,
}

bridge_embedding_runtime: Bridge_Embedding_Runtime
bridge_embedding_mu: sync.Mutex
// The gate covers vault checks and the bounded local worker, never download
// or disk cache setup. Lock and shutdown take it before purging the key.
Bridge_Embedding_Vault_Gate :: struct {
	mu: sync.Mutex,
	generation: u64, // changes even when a lock is followed by a same-epoch unlock
	foreground: int, // atomic; queued plus running query embedding work
}

Bridge_Embedding_Admission :: struct {
	generation: u64,
	epoch: u32,
}

bridge_embedding_vault_gate: Bridge_Embedding_Vault_Gate

// Starts a lock boundary. The vault lifecycle caller holds gate.mu through
// key purge and then releases it, so stale admissions can never enter.
bridge_embedding_begin_vault_lock :: proc(gate: ^Bridge_Embedding_Vault_Gate, worker: ^Bridge_Embedding_Query_Worker = nil) {
	sync.mutex_lock(&gate.mu)
	gate.generation += 1
	// The warm query worker handles plaintext; it ends with the key.
	bridge_embedding_query_stop(worker if worker != nil else &bridge_embedding_query_worker)
}

bridge_embedding_admit :: proc(gate: ^Bridge_Embedding_Vault_Gate, epoch: proc() -> u32 = bridge_current_vault_epoch, wait: bool = false) -> Bridge_Embedding_Admission {
	if wait do sync.mutex_lock(&gate.mu)
	else if !sync.mutex_try_lock(&gate.mu) do return {}
	defer sync.mutex_unlock(&gate.mu)
	return {gate.generation, epoch()}
}

// An admitted query may wait for the one bounded batch already in flight.
// While a query is queued or preparing, no new background batch takes the
// gate ahead of it. Vault lock/config changes still take the gate normally.
bridge_embedding_background_enter :: proc(gate: ^Bridge_Embedding_Vault_Gate) -> bool {
	if sync.atomic_load(&gate.foreground) != 0 || !sync.mutex_try_lock(&gate.mu) do return false
	if sync.atomic_load(&gate.foreground) != 0 {
		sync.mutex_unlock(&gate.mu)
		return false
	}
	return true
}

bridge_embedding_foreground_admit :: proc(gate: ^Bridge_Embedding_Vault_Gate,
	epoch: proc() -> u32 = bridge_current_vault_epoch) -> Bridge_Embedding_Admission {
	sync.atomic_add(&gate.foreground, 1)
	return bridge_embedding_admit(gate, epoch, wait = true)
}

bridge_embedding_foreground_leave :: proc(gate: ^Bridge_Embedding_Vault_Gate) {
	sync.atomic_sub(&gate.foreground, 1)
}

bridge_embedding_dir :: proc() -> string {
	tokens := bridge_agent_token_store_path()
	defer delete(tokens)
	return strings.concatenate({tokens[:strings.last_index_byte(tokens, '/')], "/embedding"}, context.temp_allocator)
}

bridge_embedding_config :: proc(dir: string) -> contracts.Bridge_Embedding_Config {
	disabled := contracts.Bridge_Embedding_Config{tier = "none"}
	path := bridge_app_join(dir, "/settings.json")
	info, stat_err := os.stat(path, context.temp_allocator)
	if stat_err != nil || info.type != .Regular || info.size > 4096 do return disabled
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return disabled
	cfg, ok := contracts.bridge_embedding_parse(string(data))
	return cfg if ok else disabled
}

bridge_embedding_verify :: proc(path: string, spec: contracts.Bridge_Embedding_Model) -> bool {
	info, stat_err := os.stat(path, context.temp_allocator)
	if stat_err != nil || info.type != .Regular || info.size != spec.bytes do return false
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	ctx: hash.Context
	hash.init(&ctx, .SHA256)
	buf: [65536]byte
	read: i64
	for read < spec.bytes {
		n, e := os.read(f, buf[:min(i64(len(buf)), spec.bytes - read)])
		if (e != nil && e != .EOF) || n <= 0 do return false
		hash.update(&ctx, buf[:n])
		read += i64(n)
	}
	if n, e := os.read(f, buf[:1]); n != 0 || (e != nil && e != .EOF) do return false
	digest: [32]byte
	hash.final(&ctx, digest[:])
	return vault.hex_encode_lower(digest[:], context.temp_allocator) == spec.sha256
}

// Called under bridge_embedding_mu. Only public model weights touch disk. The
// first load, including after restart, checks size and digest before llama.cpp.
bridge_embedding_fetch :: proc(dir: string, m: contracts.Bridge_Embedding_Model) -> string {
	path := bridge_app_join(dir, "/", m.sha256, ".gguf")
	if bridge_embedding_verify(path, m) do return path
	stage := bridge_app_join(path, ".download")
	bridge_embedding_download_begin(stage)
	defer bridge_embedding_download_end()
	defer os.remove(stage)
	url, url_err := httpc.parse_url("https://huggingface.co")
	if url_err != .None do return ""
	status, err := httpc.download_to_file({
		method = .GET, url = url,
		path = {"CompendiumLabs", m.repository, "resolve", m.revision, m.file},
		max_redirects = 5, timeout_ms = 180_000, stall_timeout_ms = 15_000,
		max_response_bytes = int(m.bytes),
	}, stage)
	if err != .None || status != 200 {
		bridge_embedding_note_error(BRIDGE_EMBEDDING_DOWNLOAD_FAILED)
		return ""
	}
	if !bridge_embedding_verify(stage, m) {
		bridge_embedding_note_error(BRIDGE_EMBEDDING_PIN_MISMATCH)
		return ""
	}
	if os.rename(stage, path) != nil {
		bridge_embedding_note_error(BRIDGE_EMBEDDING_DOWNLOAD_FAILED)
		return ""
	}
	bridge_embedding_clear_error()
	return path
}

bridge_embedding_prepare :: proc(rt: ^Bridge_Embedding_Runtime, dir: string, m: contracts.Bridge_Embedding_Model) -> string {
	if bridge_embedding_backend_path(dir) == "" do return ""
	path := bridge_app_join(dir, "/", m.sha256, ".gguf")
	if rt.failed.id == m.id && time.diff(time.now(), rt.retry_at) > 0 do return ""
	if rt.model.id == m.id {
		// Do not carry readiness across a modified or vanished cache entry.
		if bridge_embedding_verify(path, m) do return path
		rt^ = {}
		return "" // fall back now; provision the pinned artifact on the next use
	}
	path = bridge_embedding_fetch(dir, m)
	if path == "" {
		rt^ = {failed = m, retry_at = time.time_add(time.now(), time.Minute)}
		return ""
	}
	rt^ = {model = m}
	return path
}

bridge_embedding_run :: proc(backend, weights, text: string, out: []f32, model: contracts.Bridge_Embedding_Model) -> (ok, retry: bool) {
	if !bridge_embedding_input_valid(text) || len(out) == 0 || len(out) != model.dims || len(out) > 1024 do return false, true
	if !bridge_embedding_worker_supports(backend, .Single) do return false, false
	cwd, cwd_err := os.get_working_directory(context.temp_allocator)
	if cwd_err != nil do return false, false
	// The input is at most 4 KiB, within the default pipe capacity on Linux
	// (64 KiB) and macOS (16 KiB), so the write cannot block before the child
	// starts reading. No prompt material is in argv or the environment.
	r, w, err := os.pipe()
	if err != nil do return false, false
	defer os.close(r)
	n, write_err := os.write(w, transmute([]byte)text)
	os.close(w)
	if n != len(text) || write_err != nil do return false, false
	bytes := len(out) * size_of(f32)
	result := bridge_app_exec({backend, weights, fmt.tprintf("%d", len(out)), model.sha256, fmt.tprintf("%d", model.bytes)}, {
		cwd = cwd, stdin = r, env = {"LANG=C"}, output_limit = bytes, sensitive = true, timeout = 8 * time.Second,
	})
	defer if len(result.output) > 0 do crypto.zero_explicit(raw_data(result.output), len(result.output))
	if result.end == .Busy || (result.end == .Exited && result.exit_code == 2) do return false, true
	if result.end != .Exited || result.exit_code != 0 || len(result.output) != bytes do return false, false
	copy((cast([^]byte)raw_data(out))[:bytes], transmute([]byte)result.output)
	return true, false
}

bridge_embedding_input_valid :: proc(text: string) -> bool {
	// Malformed/older armor must not become plaintext merely because it does
	// not authenticate as a current vault token.
	return len(text) > 0 && len(text) <= BRIDGE_EMBEDDING_INPUT_MAX && !strings.contains(text, "vault:") && !bridge_has_vault_token(text)
}

// The admission ticket was captured before public model preparation. The
// caller holds gate.mu through this check, sending plaintext to the worker,
// and validating the result. Inference failure never returns a vector.
bridge_embedding_infer_admitted :: proc(
	gate: ^Bridge_Embedding_Vault_Gate, admission: Bridge_Embedding_Admission,
	backend, weights, text: string, out: []f32, m: contracts.Bridge_Embedding_Model,
	epoch: proc() -> u32 = bridge_current_vault_epoch,
	infer: proc(string, string, string, []f32, contracts.Bridge_Embedding_Model) -> (bool, bool) = bridge_embedding_run,
) -> (ok, retry: bool) {
	if len(out) > 0 do crypto.zero_explicit(raw_data(out), len(out) * size_of(f32))
	if admission.epoch == 0 || admission.generation != gate.generation || admission.epoch != epoch() do return false, true
	inferred, again := infer(backend, weights, text, out, m)
	if !inferred || epoch() != admission.epoch {
		if len(out) > 0 do crypto.zero_explicit(raw_data(out), len(out) * size_of(f32))
		return false, again || inferred
	}
	return true, false
}

// A query embedding serves the agent that asked for it, so it must not wait
// for agents to be idle: the caller is itself a running agent, and recall
// would never leave lexical mode. idle_only defers only the background vector
// pass (bridge_recall_embed_allowed).
bridge_embedding_query_admits :: proc(cfg: contracts.Bridge_Embedding_Config, model: contracts.Bridge_Embedding_Model, dims: int) -> bool {
	return model.id != "" && dims == model.dims
}

// Bridge-local interface for hybrid retrieval. Call with authenticated,
// decrypted text only. false means use lexical search. Fingerprint binds the
// result to exact weights. The caller owns the RAM buffer and must neither log
// nor persist it unencrypted. A caller maintaining an index must purge it at
// the vault-lock boundary and confirm the vault generation before publishing.
bridge_embed_plaintext :: proc(text: string, out: []f32) -> (fingerprint: string, ok: bool) {
	if len(out) > 0 do crypto.zero_explicit(raw_data(out), len(out) * size_of(f32))
	if !bridge_embedding_input_valid(text) do return "", false
	gate := &bridge_embedding_vault_gate
	admission := bridge_embedding_foreground_admit(gate)
	defer bridge_embedding_foreground_leave(gate)
	if admission.epoch == 0 do return "", false
	dir := bridge_embedding_dir()
	cfg, m, _ := contracts.bridge_embedding_selection(bridge_embedding_config(dir))
	if !bridge_embedding_query_admits(cfg, m, len(out)) do return "", false
	backend := bridge_embedding_backend_path(dir)
	if backend == "" do return "", false
	// A live worker already owns a hash-verified, sealed snapshot of these
	// weights. Check its key and configuration before cold preparation. Worker
	// start and one-shot fallback still verify the full artifact.
	if inferred, stop := bridge_embedding_try_warm_query(gate, admission, dir, cfg, backend,
		bridge_app_join(dir, "/", m.sha256, ".gguf"), text, out, m); stop {
		return m.sha256 if inferred else "", inferred
	}
	has_runtime := sync.mutex_try_lock(&bridge_embedding_mu)
	defer if has_runtime do sync.mutex_unlock(&bridge_embedding_mu)
	weights := bridge_app_join(dir, "/", m.sha256, ".gguf")
	if has_runtime {
		weights = bridge_embedding_prepare(&bridge_embedding_runtime, dir, m)
		if weights == "" do return "", false
	} else {
		// Public-weight preparation may already be running. If the file is
		// present, the query worker still independently verifies its snapshot.
		info, err := os.stat(weights, context.temp_allocator)
		if err != nil || info.type != .Regular || info.size != m.bytes do return "", false
	}
	sync.mutex_lock(&bridge_embedding_vault_gate.mu)
	defer sync.mutex_unlock(&bridge_embedding_vault_gate.mu)
	if cfg != bridge_embedding_config(dir) do return "", false
	inferred, retry := bridge_embedding_infer_admitted(
		gate, admission, backend, weights, text, out, m,
		infer = bridge_embedding_run_query,
	)
	if !inferred {
		if !retry && has_runtime {
			bridge_embedding_runtime = {failed = m, retry_at = time.time_add(time.now(), time.Minute)}
			bridge_embedding_note_error(BRIDGE_EMBEDDING_WORKER_FAILED)
		}
		return "", false
	}
	if cfg != bridge_embedding_config(dir) {
		crypto.zero_explicit(raw_data(out), len(out) * size_of(f32))
		return "", false
	}
	bridge_embedding_clear_error()
	return m.sha256, true
}

bridge_embedding_try_warm_query :: proc(gate: ^Bridge_Embedding_Vault_Gate, admission: Bridge_Embedding_Admission,
	dir: string, cfg: contracts.Bridge_Embedding_Config, backend, weights, text: string,
	out: []f32, model: contracts.Bridge_Embedding_Model) -> (ok, stop: bool) {
	sync.mutex_lock(&gate.mu)
	defer sync.mutex_unlock(&gate.mu)
	if admission.generation != gate.generation || cfg != bridge_embedding_config(dir) do return false, true
	if !bridge_embedding_query_worker.live do return false, false
	inferred, retry := bridge_embedding_infer_admitted(gate, admission, backend, weights, text, out, model,
		infer = bridge_embedding_run_warm_query)
	if cfg != bridge_embedding_config(dir) {
		crypto.zero_explicit(raw_data(out), len(out)*size_of(f32))
		return false, true
	}
	return inferred, inferred || retry
}

bridge_embedding_status :: proc(dir: string, cfg: contracts.Bridge_Embedding_Config) -> string {
	if cfg.tier == "none" do return "disabled"
	if bridge_embedding_backend_path(dir) == "" do return "unsupported"
	if bridge_vault_status() != .Unlocked do return "locked"
	if !bridge_recall_embed_allowed(cfg) do return "busy"
	if !sync.mutex_try_lock(&bridge_embedding_mu) do return "busy"
	defer sync.mutex_unlock(&bridge_embedding_mu)
	return bridge_embedding_cached_status(&bridge_embedding_runtime, dir, cfg.model)
}

// The runtime mutex must be held. A model does not stay ready merely because
// this process verified weights earlier. Inference also verifies its own
// immutable snapshot so a racing replacement cannot change its fingerprint.
bridge_embedding_cached_status :: proc(rt: ^Bridge_Embedding_Runtime, dir, model_id: string) -> string {
	if rt.model.id == model_id && model_id != "" {
		path := bridge_app_join(dir, "/", rt.model.sha256, ".gguf")
		if bridge_embedding_verify(path, rt.model) do return "ready"
		rt^ = {}
	}
	if rt.failed.id == model_id && model_id != "" do return "unavailable"
	return "pending"
}

// Delete the old derived cache before changing the committed selection. If
// cleanup fails, a retry still sees the old selection. If interrupted after
// cleanup but before publishing settings, the old model can rebuild safely.
bridge_embedding_write_config :: proc(dir, cache_dir: string, input: contracts.Bridge_Embedding_Config,
	purge_cache := bridge_vault_purge_dir) -> bool {
	cfg, selected, valid := contracts.bridge_embedding_selection(input)
	if !valid do return false
	data, err := json.marshal(cfg, allocator = context.temp_allocator)
	if err != nil do return false
	gate := &bridge_embedding_vault_gate
	sync.mutex_lock(&gate.mu)
	defer sync.mutex_unlock(&gate.mu)
	_, previous, _ := contracts.bridge_embedding_selection(bridge_embedding_config(dir))
	if (selected.sha256 == "" || selected.sha256 != previous.sha256) && !purge_cache(cache_dir) do return false
	if !bridge_retry_atomic_write(bridge_app_join(dir, "/settings.json"), data) do return false
	if selected.sha256 != previous.sha256 do bridge_embedding_query_stop(&bridge_embedding_query_worker)
	return true
}

bridge_embedding_handle_config :: proc(conn: ^ws.Connection, text: string) {
	cmd: contracts.Bridge_Embedding_Command
	if json.unmarshal_string(text, &cmd, allocator = context.temp_allocator) != nil do return
	dir := bridge_embedding_dir()
	ok := true
	if cmd.write {
		ok = bridge_embedding_write_config(dir, bridge_recall_cache_dir(bridge_config.daemon_id), cmd.config)
	}
	if cmd.build_now do bridge_embedding_request_build_now(&bridge_task_chain_search_state)
	cfg, model, _ := contracts.bridge_embedding_selection(bridge_embedding_config(dir))
	models := contracts.BRIDGE_EMBEDDING_MODELS
	reply := contracts.Bridge_Embedding_Result{
		type = contracts.BRIDGE_EMBEDDING_CONFIG_RESULT, command_id = cmd.command_id, ok = ok,
		config = cfg, fingerprint = model.sha256, models = models[:],
	}
	bridge_embedding_fill_status(&reply, dir, cfg, model)
	data, _ := json.marshal(reply, allocator = context.temp_allocator)
	_ = bridge_hub_send(conn, string(data))
}

// Hint queries never start a model, wait for a worker lock or fall back to a
// one-shot inference. A contended or cold embedder simply leaves lexical recall.
bridge_hint_query_vector :: proc(state: ^Task_Chain_Search_State, query: string, buffer: []f32,
	deadline: time.Tick) -> Recall_Query_Vector {
	if !sync.rw_mutex_try_shared_lock(&state.mutex) do return {}
	fingerprint := state.index.vector_fingerprint
	usable := !state.vault_locked && recall_vectors_usable(&state.index)
	sync.rw_mutex_shared_unlock(&state.mutex)
	if !usable || recall_delivery_deadline_passed(deadline) do return {}
	gate := &bridge_embedding_vault_gate
	if !sync.mutex_try_lock(&gate.mu) do return {}
	defer sync.mutex_unlock(&gate.mu)
	w := &bridge_embedding_query_worker
	if !w.live || !w.answered do return {}
	epoch := bridge_current_vault_epoch()
	if epoch == 0 do return {}
	dir := bridge_embedding_dir()
	cfg, model, _ := contracts.bridge_embedding_selection(bridge_embedding_config(dir))
	if model.sha256 != fingerprint || len(buffer) < model.dims || (cfg.idle_only && !bridge_hint_idle_embedding_ready(deadline)) do return {}
	text := strings.concatenate({"Represent this sentence for searching relevant passages: ", query}, context.temp_allocator)
	defer crypto.zero_explicit(raw_data(text), len(text))
	values := buffer[:model.dims]
	// Only a worker already answered for this file; never probe from a hint.
	backend := bridge_embedding_backend_path(dir, probe = false)
	if backend == "" do return {}
	ok, _ := bridge_embedding_query_infer(w, backend,
		bridge_app_join(dir, "/", model.sha256, ".gguf"), text, values, model, warm_only=true, deadline=deadline)
	if !ok || epoch != bridge_current_vault_epoch() || cfg != bridge_embedding_config(dir) do return {}
	return {values, fingerprint}
}

// Never query the PTY host or wait for a launch/refresh from the hint budget.
// A missing or stale idle sample (embedding_idle.odin) leaves the optional
// semantic arm cold.
bridge_hint_idle_embedding_ready :: proc(deadline: time.Tick) -> bool {
	if recall_delivery_deadline_passed(deadline) || !bridge_embedding_idle_recent() do return false
	mu := &bridge_auto_update_mutex
	if !sync.mutex_try_lock(mu) do return false
	preparing := bridge_auto_update_launches
	sync.mutex_unlock(mu)
	if preparing > 0 do return false
	if !sync.mutex_try_lock(&bridge_runtime_mutex) do return false
	defer sync.mutex_unlock(&bridge_runtime_mutex)
	if len(bridge_runtime_launches) != 0 do return false
	return !recall_delivery_deadline_passed(deadline)
}
