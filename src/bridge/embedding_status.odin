package main

import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"

// Live progress the bridge settings page shows: model download, vector backfill and the
// last failure. Reasons are fixed text, never prompt or index content.

BRIDGE_EMBEDDING_DOWNLOAD_FAILED :: "The model download failed. It is retried in a minute."
BRIDGE_EMBEDDING_PIN_MISMATCH :: "The downloaded model did not match its SHA-256 pin. It is retried in a minute."
BRIDGE_EMBEDDING_WORKER_FAILED :: "The embedding worker failed. It is retried in a minute."
BRIDGE_EMBEDDING_BATCH_FAILED :: "The embedding worker could not build vectors. It is retried shortly."

Bridge_Embedding_Progress :: struct {
	mu: sync.Mutex,
	stage: string, // heap allocator; the model download staging file while it runs
	last_error: string, // one of the fixed reasons above, or ""
}

bridge_embedding_progress: Bridge_Embedding_Progress

bridge_embedding_note_error :: proc(reason: string, progress: ^Bridge_Embedding_Progress = nil) {
	p := progress if progress != nil else &bridge_embedding_progress
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	p.last_error = reason
}

bridge_embedding_clear_error :: proc(progress: ^Bridge_Embedding_Progress = nil) {
	bridge_embedding_note_error("", progress)
}

bridge_embedding_download_begin :: proc(stage: string, progress: ^Bridge_Embedding_Progress = nil) {
	p := progress if progress != nil else &bridge_embedding_progress
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	delete(p.stage, runtime.heap_allocator())
	p.stage = strings.clone(stage, runtime.heap_allocator())
}

bridge_embedding_download_end :: proc(progress: ^Bridge_Embedding_Progress = nil) {
	p := progress if progress != nil else &bridge_embedding_progress
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	delete(p.stage, runtime.heap_allocator())
	p.stage = ""
}

// downloading is true while a fetch runs; bytes is how much has arrived so
// far. httpc streams into "<stage>.part" and renames it to the stage file
// once complete, before the digest check.
bridge_embedding_download_progress :: proc(progress: ^Bridge_Embedding_Progress = nil) -> (bytes: i64, downloading: bool, last_error: string) {
	p := progress if progress != nil else &bridge_embedding_progress
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	last_error = p.last_error
	if p.stage == "" do return
	downloading = true
	part := strings.concatenate({p.stage, ".part"}, context.temp_allocator)
	for path in ([2]string{part, p.stage}) {
		if info, err := os.stat(path, context.temp_allocator); err == nil do bytes = max(bytes, info.size)
	}
	return
}

Bridge_Embedding_Status_Facts :: struct {
	configured: bool,
	unsupported: string, // platform or worker reason
	downloading: bool,
	weights_ready: bool,
	last_error: string,
	vectors_ready: bool,
	waiting: bool, // idle_only holds vector building back while agents run
}

// off, unsupported, downloading, waiting, building, ready or error.
bridge_embedding_state :: proc(f: Bridge_Embedding_Status_Facts) -> string {
	if !f.configured do return "off"
	if f.unsupported != "" do return "unsupported"
	if f.downloading do return "downloading"
	if f.last_error != "" do return "error"
	if !f.weights_ready do return "downloading" // queued for the next use
	if f.vectors_ready do return "ready"
	if f.waiting do return "waiting"
	return "building"
}

// Counts for the current model's vectors. Never waits for an index writer.
bridge_embedding_vector_progress :: proc(state: ^Task_Chain_Search_State, fingerprint: string) -> (built, total: i64, ready: bool) {
	if fingerprint == "" || !sync.rw_mutex_try_shared_lock(&state.mutex) do return
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	index := &state.index
	if state.vault_locked || index.db == nil || index.vector_fingerprint != fingerprint do return
	count :: proc(index: ^Task_Chain_Search_Index, query: cstring) -> i64 {
		stmt: Task_Chain_Search_Stmt
		if sqlite3_prepare_v2(index.db, query, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return 0
		defer sqlite3_finalize(stmt)
		if sqlite3_step(stmt) != TASK_CHAIN_SEARCH_SQLITE_ROW do return 0
		return sqlite3_column_int64(stmt, c.int(0))
	}
	total = count(index, "SELECT count(*) FROM task_chain_search_docs")
	built = count(index, "SELECT count(*) FROM recall_vectors v JOIN task_chain_search_docs d ON d.rowid=v.rowid")
	return built, total, index.vector_ready
}

// Fills the status fields of a config reply. The legacy status word stays
// for older UIs.
bridge_embedding_fill_status :: proc(reply: ^contracts.Bridge_Embedding_Result, dir: string,
	cfg: contracts.Bridge_Embedding_Config, model: contracts.Bridge_Embedding_Model) {
	reply.status = bridge_embedding_status(dir, cfg)
	facts := Bridge_Embedding_Status_Facts{configured = cfg.tier != "none" && model.id != ""}
	// Legacy "busy" is also a running batch holding the runtime; only the
	// idle rule itself means waiting.
	facts.waiting = reply.status == "busy" && cfg.idle_only && !bridge_recall_embed_allowed(cfg)
	if !facts.configured {
		reply.state = bridge_embedding_state(facts)
		return
	}
	reply.download_total = model.bytes
	facts.unsupported = bridge_embedding_platform_unsupported()
	if facts.unsupported == "" {
		choice := bridge_embedding_choose_worker(dir, bridge_embedding_bundle_dir())
		switch choice.source {
		case .Bundle: reply.worker = "bundle"
		case .Profile: reply.worker = "profile"
		case .None: facts.unsupported = choice.reason
		}
		reply.worker_version = choice.info.version
	}
	bytes, downloading, last_error := bridge_embedding_download_progress()
	facts.downloading, facts.last_error = downloading, last_error
	weights := bridge_app_join(dir, "/", model.sha256, ".gguf")
	switch reply.status {
	case "ready": facts.weights_ready = true
	case "unavailable": if facts.last_error == "" do facts.last_error = BRIDGE_EMBEDDING_WORKER_FAILED
	case:
		// Busy, locked or pending: a complete file of the pinned size is
		// enough to show progress; inference still verifies the digest.
		if info, err := os.stat(weights, context.temp_allocator); err == nil && info.type == .Regular && info.size == model.bytes {
			facts.weights_ready = true
		}
	}
	reply.download_bytes = model.bytes if facts.weights_ready && !downloading else bytes
	reply.vectors_built, reply.vectors_total, facts.vectors_ready = bridge_embedding_vector_progress(&bridge_task_chain_search_state, model.sha256)
	reply.state = bridge_embedding_state(facts)
	reply.last_error = facts.unsupported if reply.state == "unsupported" else facts.last_error
}
