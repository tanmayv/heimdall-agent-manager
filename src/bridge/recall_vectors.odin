package main

import "core:c"
import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

RECALL_BATCH_ROWS :: 64
// Leave headroom in the bounded vault-gated child on the largest tier.
RECALL_LARGE_BATCH_ROWS :: 24

recall_model_batch_rows :: proc(model: contracts.Bridge_Embedding_Model) -> int {
	return RECALL_LARGE_BATCH_ROWS if model.tier == "large" else RECALL_BATCH_ROWS
}
RECALL_DOCUMENT_BYTES :: 480

Recall_Embedding_Batch :: struct {
	data: [BRIDGE_EMBEDDING_INPUT_MAX]byte,
	size, count, encoded: int,
	rows: [RECALL_BATCH_ROWS]Recall_Embedding_Row,
}

Recall_Embedding_Row :: struct {
	rowid, revision: i64,
	encoded_at: int, // -1 when a document was rejected before inference
}

recall_batch_push :: proc(batch: ^Recall_Embedding_Batch, rowid, revision: i64, text: string) -> bool {
	if batch.count == RECALL_BATCH_ROWS do return false
	valid := bridge_embedding_input_valid(text)
	if valid && batch.size + len(text) + 2 > len(batch.data) do return false
	row := Recall_Embedding_Row{rowid, revision, -1}
	if valid {
		row.encoded_at = batch.encoded
		batch.encoded += 1
		put := batch.data[batch.size:]
		put[0] = byte(len(text) & 255)
		put[1] = byte(len(text) >> 8)
		copy(put[2:], transmute([]byte)text)
		batch.size += len(text) + 2
	}
	batch.rows[batch.count] = row
	batch.count += 1
	return true
}

recall_batch_text :: proc(title, body: string, scratch: []byte) -> string {
	if strings.contains(title, "vault:") || strings.contains(body, "vault:") do return ""
	n := 0
	for part in ([?]string{strings.trim_space(title), strings.trim_space(body)}) {
		if part == "" || n == len(scratch) do continue
		if n != 0 {
			scratch[n] = '\n'
			n += 1
		}
		take := min(len(part), len(scratch) - n)
		for take > 0 && take < len(part) && (part[take] & 0xc0) == 0x80 do take -= 1
		copy(scratch[n:], transmute([]byte)part[:take])
		n += take
	}
	return string(scratch[:n])
}

// Both pipes are bounded. Write at most 4 KiB, within the default pipe
// capacity on Linux and macOS, before launching a worker, then read its
// bounded reply via the existing job supervisor.
bridge_embedding_run_batch :: proc(backend, weights: string, model: contracts.Bridge_Embedding_Model,
	batch: ^Recall_Embedding_Batch) -> (string, bool) {
	if batch.encoded == 0 do return "", true
	if !bridge_embedding_worker_supports(backend, .Batch) do return "", false
	cwd, cwd_err := os.get_working_directory(context.temp_allocator)
	if cwd_err != nil do return "", false
	r, w, err := os.pipe()
	if err != nil do return "", false
	defer os.close(r)
	n, write_err := os.write(w, batch.data[:batch.size])
	os.close(w)
	if n != batch.size || write_err != nil do return "", false
	bytes := batch.encoded * (1 + model.dims * size_of(f32))
	result := bridge_app_exec({backend, weights, fmt.tprintf("%d", model.dims), model.sha256, fmt.tprintf("%d", model.bytes), "--batch-v1"}, {
		cwd = cwd, stdin = r, env = {"LANG=C"}, output_limit = bytes, sensitive = true, timeout = 8 * time.Second,
	})
	if result.end != .Exited || result.exit_code != 0 || len(result.output) != bytes {
		if len(result.output) > 0 do crypto.zero_explicit(raw_data(result.output), len(result.output))
		return "", false
	}
	return result.output, true
}

recall_borrow_column :: proc(stmt: Task_Chain_Search_Stmt, col: c.int) -> string {
	p := sqlite3_column_text(stmt, col)
	if p == nil do return ""
	return string(([^]byte)(rawptr(p))[:int(sqlite3_column_bytes(stmt, col))])
}

recall_index_next_batch :: proc(index: ^Task_Chain_Search_Index, batch: ^Recall_Embedding_Batch, rows := RECALL_BATCH_ROWS) -> bool {
	query: cstring = `SELECT d.rowid, d.source_revision, d.title, d.description
		FROM task_chain_search_docs d LEFT JOIN recall_vectors v ON v.rowid=d.rowid
		WHERE v.rowid IS NULL ORDER BY d.rowid LIMIT ?1`
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(index.db, query, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return false
	defer sqlite3_finalize(stmt)
	if sqlite3_bind_int(stmt, 1, c.int(clamp(rows, 1, RECALL_BATCH_ROWS))) != TASK_CHAIN_SEARCH_SQLITE_OK do return false
	scratch: [RECALL_DOCUMENT_BYTES]byte
	defer crypto.zero_explicit(&scratch, size_of(scratch))
	for {
		switch sqlite3_step(stmt) {
		case TASK_CHAIN_SEARCH_SQLITE_DONE: return true
		case TASK_CHAIN_SEARCH_SQLITE_ROW:
			text := recall_batch_text(recall_borrow_column(stmt, 2), recall_borrow_column(stmt, 3), scratch[:])
			if !recall_batch_push(batch, i64(sqlite3_column_int64(stmt, 0)), i64(sqlite3_column_int64(stmt, 1)), text) do return true
		case: return false
		}
	}
}

recall_index_set_model :: proc(index: ^Task_Chain_Search_Index, fingerprint: string) -> bool {
	if index.vector_fingerprint == fingerprint do return true
	if !task_chain_search_exec(index, "DELETE FROM recall_vectors") do return false
	index.vector_fingerprint = fingerprint
	index.vector_revision += 1
	index.vector_pending = false
	recall_index_set_vector_pending(index, fingerprint != "")
	index.vector_ready = false
	return true
}

recall_index_store_batch :: proc(index: ^Task_Chain_Search_Index, batch: ^Recall_Embedding_Batch, output: string, dims: int) -> bool {
	stride := 1 + dims * size_of(f32)
	if len(output) != batch.encoded * stride do return false
	for i in 0..<batch.encoded do if output[i*stride] > 1 do return false
	if !task_chain_search_exec(index, "BEGIN") do return false
	committed := false
	defer if !committed do _ = task_chain_search_exec(index, "ROLLBACK")
	stmt: Task_Chain_Search_Stmt
	query: cstring = `INSERT OR IGNORE INTO recall_vectors(rowid, embedding)
		SELECT rowid, ?3 FROM task_chain_search_docs WHERE rowid=?1 AND source_revision=?2`
	if sqlite3_prepare_v2(index.db, query, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return false
	defer sqlite3_finalize(stmt)
	empty: byte
	for row in batch.rows[:batch.count] {
		p := rawptr(&empty)
		n: c.int
		if row.encoded_at >= 0 {
			offset := row.encoded_at * stride
			if output[offset] == 1 {
				p = rawptr(raw_data(output[offset+1:]))
				n = c.int(stride - 1)
			}
		}
		if sqlite3_bind_int64(stmt, 1, row.rowid) != TASK_CHAIN_SEARCH_SQLITE_OK ||
		   sqlite3_bind_int64(stmt, 2, row.revision) != TASK_CHAIN_SEARCH_SQLITE_OK ||
		   sqlite3_bind_blob(stmt, 3, p, n, TASK_CHAIN_SEARCH_SQLITE_TRANSIENT) != TASK_CHAIN_SEARCH_SQLITE_OK ||
		   sqlite3_step(stmt) != TASK_CHAIN_SEARCH_SQLITE_DONE ||
		   sqlite3_reset(stmt) != TASK_CHAIN_SEARCH_SQLITE_OK { return false }
	}
	committed = task_chain_search_exec(index, "COMMIT")
	if committed do index.vector_revision += 1
	return committed
}

Recall_Embed_Step :: enum { Stop, Progress, Needs_Worker }

// Each bounded, wiped batch takes the vault gate. The index mutex is released
// for cache I/O and inference so lexical reads can continue. Public weight
// preparation, if needed, runs outside both locks.
bridge_recall_embed_step :: proc(cfg: contracts.Bridge_Embedding_Config, model: contracts.Bridge_Embedding_Model,
	backend, weights: string, admission: Bridge_Embedding_Admission) -> Recall_Embed_Step {
	gate := &bridge_embedding_vault_gate
	if !bridge_embedding_background_enter(gate) do return .Stop
	defer sync.mutex_unlock(&gate.mu)
	if gate.generation != admission.generation || admission.epoch == 0 ||
	   cfg != bridge_embedding_config(bridge_embedding_dir()) { return .Stop }
	kr, unlocked := bridge_read_vault_keyring()
	defer vault.keyring_wipe(&kr)
	if !unlocked || kr.current_epoch != admission.epoch do return .Stop
	state := &bridge_task_chain_search_state
	batch: Recall_Embedding_Batch
	defer crypto.zero_explicit(&batch.data, size_of(batch.data))
	sync.rw_mutex_lock(&state.mutex)
	if state.vault_locked || state.index.db == nil || !recall_index_set_model(&state.index, model.sha256) {
		sync.rw_mutex_unlock(&state.mutex)
		return .Stop
	}
	snapshot := agent_search_snapshot(state)
	got_batch := recall_index_next_batch(&state.index, &batch, recall_model_batch_rows(model))
	recall_index_set_vector_pending(&state.index, !got_batch || batch.count > 0)
	if !state.index.vector_pending {
		state.index.vector_ready = true
		bridge_embedding_build_now_done()
	}
	sync.rw_mutex_unlock(&state.mutex)
	if !got_batch || batch.count == 0 do return .Stop
	result, status := recall_resolve_embedding_batch(&batch, model, bridge_recall_cache_dir(bridge_config.daemon_id), &kr, backend, weights)
	defer if len(result) != 0 do crypto.zero_explicit(raw_data(result), len(result))
	if status == .Needs_Worker do return .Needs_Worker
	if status == .Failed do bridge_embedding_note_error(BRIDGE_EMBEDDING_BATCH_FAILED)
	if status != .Ready || cfg != bridge_embedding_config(bridge_embedding_dir()) do return .Stop
	sync.rw_mutex_lock(&state.mutex)
	defer sync.rw_mutex_unlock(&state.mutex)
	if snapshot != agent_search_snapshot(state) do return .Stop
	if !recall_index_store_batch(&state.index, &batch, result, model.dims) do return .Stop
	bridge_embedding_clear_error()
	return .Progress
}

bridge_recall_embedding_worker :: proc() {
	for !sync.atomic_load(&bridge_hub_traffic_stopped) {
		bridge_recall_embed_run()
		mem.free_all(context.temp_allocator)
		time.sleep(3 * time.Second)
	}
}

// Downloads and verifies the selected model's public weights once per process.
// Never waits: a running query or batch owns the runtime, and an earlier
// failure keeps its one-minute retry delay (prepare). idle_only never gates
// this: the weights are a small public file, only vector building waits.
bridge_embedding_provision_idle :: proc(rt: ^Bridge_Embedding_Runtime, mu: ^sync.Mutex, dir: string,
	model: contracts.Bridge_Embedding_Model, prepare := bridge_embedding_prepare) -> (attempted: bool) {
	if model.id == "" || sync.atomic_load(&bridge_embedding_vault_gate.foreground) != 0 || !sync.mutex_try_lock(mu) do return false
	defer sync.mutex_unlock(mu)
	if rt.model.id == model.id do return false // already prepared; status re-verifies the file
	_ = prepare(rt, dir, model)
	return true
}

// The pending pass may run now: idle_only off, no agent running, vectors
// pending for 24 h, or Build now (embedding_idle.odin).
bridge_recall_embed_allowed :: proc(cfg: contracts.Bridge_Embedding_Config) -> bool {
	if !cfg.idle_only do return true
	state := &bridge_task_chain_search_state
	sync.rw_mutex_shared_lock(&state.mutex)
	since := state.index.vector_pending_since
	sync.rw_mutex_shared_unlock(&state.mutex)
	return bridge_embedding_may_build(cfg, since, override = sync.atomic_load(&bridge_embedding_build_now))
}

// One worker tick's gate. The public weights are provisioned first, whatever
// idle_only says: Settings must never show a download that is only waiting
// for agents to finish. Only the vector pass waits (allowed).
bridge_recall_embed_admit :: proc(dir: string, cfg: contracts.Bridge_Embedding_Config, model: contracts.Bridge_Embedding_Model,
	provision: proc(string, contracts.Bridge_Embedding_Model),
	admitted: proc(contracts.Bridge_Embedding_Model) -> bool,
	allowed: proc(contracts.Bridge_Embedding_Config) -> bool) -> bool {
	if model.id == "" do return false
	provision(dir, model)
	return admitted(model) && allowed(cfg)
}

bridge_recall_embed_run :: proc() {
	dir := bridge_embedding_dir()
	cfg, model, _ := contracts.bridge_embedding_selection(bridge_embedding_config(dir))
	cfg.tier, cfg.model = model.tier, model.id
	admitted :: proc(model: contracts.Bridge_Embedding_Model) -> bool {
		state := &bridge_task_chain_search_state
		sync.rw_mutex_lock(&state.mutex)
		defer sync.rw_mutex_unlock(&state.mutex)
		return !state.vault_locked && state.index.db != nil &&
			recall_index_set_model(&state.index, model.sha256) && state.index.vector_pending
	}
	provision :: proc(dir: string, model: contracts.Bridge_Embedding_Model) {
		_ = bridge_embedding_provision_idle(&bridge_embedding_runtime, &bridge_embedding_mu, dir, model)
	}
	if !bridge_recall_embed_admit(dir, cfg, model, provision, admitted, bridge_recall_embed_allowed) {
		// Keep the recall-hint idle sample fresh while no pass needs it.
		if cfg.idle_only && model.id != "" do _ = bridge_embedding_agents_idle()
		return
	}

	admission := bridge_embedding_admit(&bridge_embedding_vault_gate)
	if admission.epoch == 0 do return
	weights, backend: string
	defer delete(weights)
	defer delete(backend)
	for !sync.atomic_load(&bridge_hub_traffic_stopped) && bridge_recall_embed_allowed(cfg) {
		outcome := bridge_recall_embed_step(cfg, model, backend, weights, admission)
		mem.free_all(context.temp_allocator)
		switch outcome {
		case .Stop: return
		case .Progress: continue
		case .Needs_Worker:
			// A warm cache needs neither the executable nor the public weights
			// verified or downloaded. Prepare lazily, outside the vault gate.
			if sync.atomic_load(&bridge_embedding_vault_gate.foreground) != 0 || !sync.mutex_try_lock(&bridge_embedding_mu) do return
			weights = strings.clone(bridge_embedding_prepare(&bridge_embedding_runtime, bridge_embedding_dir(), model))
			backend = strings.clone(bridge_embedding_backend_path(bridge_embedding_dir()))
			sync.mutex_unlock(&bridge_embedding_mu)
			if weights == "" || backend == "" do return
		}
	}
}
