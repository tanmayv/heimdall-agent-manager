package contracts

import "core:encoding/json"

BRIDGE_EMBEDDING_CONFIG_COMMAND :: "embedding_config"
BRIDGE_EMBEDDING_CONFIG_RESULT :: "embedding_config_result"

Bridge_Embedding_Config :: struct {
	tier, model: string,
	idle_only: bool,
}

Bridge_Embedding_Model :: struct {
	tier, id, repository, revision, file, sha256: string,
	dims: int,
	bytes: i64,
	quantization, license: string,
}

BRIDGE_EMBEDDING_MODELS :: [?]Bridge_Embedding_Model{
	{"small", "bge-small-en-v1.5", "bge-small-en-v1.5-gguf", "d32f8c040ea3b516330eeb75b72bcc2d3a780ab7", "bge-small-en-v1.5-q4_k_m.gguf", "363a0a4855dff6c653e06efe3209157debcf7f74e52d0d7c71e2747cd523043e", 384, 24808576, "Q4_K_M", "MIT"},
	{"medium", "bge-base-en-v1.5", "bge-base-en-v1.5-gguf", "24914efdfa9ee54e815c3fcaa78a617031251c5c", "bge-base-en-v1.5-q4_k_m.gguf", "74aebb552ea73b271d3b9c709923b4b7633b304fbc897a0498e52a180c3a9da9", 768, 68348448, "Q4_K_M", "MIT"},
	{"large", "bge-large-en-v1.5", "bge-large-en-v1.5-gguf", "03b9bf107964236f1de7c217f866d1bf27ea677d", "bge-large-en-v1.5-q4_k_m.gguf", "c55f590f8e557ae698a6ecfdbe0bf62ce292f0db94c861d0dfd177e4bd01f700", 1024, 207833664, "Q4_K_M", "MIT"},
}

// Accept a tier's registered default or that model's exact ID, never a path or URL.
bridge_embedding_selection :: proc(config: Bridge_Embedding_Config) -> (Bridge_Embedding_Config, Bridge_Embedding_Model, bool) {
	if config.tier == "none" && config.model == "" do return config, {}, true
	for m in BRIDGE_EMBEDDING_MODELS {
		if config.tier == m.tier && (config.model == "" || config.model == m.id) {
			out := config
			out.model = m.id
			return out, m, true
		}
	}
	return {}, {}, false
}

// Refuse stale/unknown behavioral keys and missing/non-boolean idle_only.
bridge_embedding_parse :: proc(input: string) -> (Bridge_Embedding_Config, bool) {
	v, err := json.parse_string(input, allocator = context.temp_allocator)
	o, ok := v.(json.Object)
	if err != nil || !ok do return {}, false
	tier, tier_ok := o["tier"].(json.String)
	idle, idle_ok := o["idle_only"].(json.Boolean)
	model: json.String
	for key in o {
		switch key {
		case "model":
			model, ok = o[key].(json.String)
			if !ok do return {}, false
		case "tier", "idle_only":
		case: return {}, false
		}
	}
	if !tier_ok || !idle_ok do return {}, false
	cfg, _, valid := bridge_embedding_selection({string(tier), string(model), bool(idle)})
	return cfg, valid
}

Bridge_Embedding_Command :: struct {
	type, command_id: string,
	write: bool,
	config: Bridge_Embedding_Config,
	// Build now: the pending vector pass runs even while agents are busy
	// (idle_only). One-shot; it ends when the pass completes.
	build_now: bool,
}

Bridge_Embedding_Result :: struct {
	type, command_id: string,
	ok: bool,
	config: Bridge_Embedding_Config,
	// disabled | locked | unsupported | pending | busy | ready | unavailable
	status: string,
	fingerprint: string,
	models: []Bridge_Embedding_Model,
	// off | downloading | waiting | building | ready | unsupported | error.
	// waiting: idle_only holds vector building while agents run (older UIs
	// fall back to the legacy status word, "busy").
	state: string,
	// Why the state is unsupported or error; empty otherwise.
	last_error: string,
	download_bytes, download_total: i64,
	vectors_built, vectors_total: i64,
	worker: string, // bundle | profile | "" when none is usable
	worker_version: string, // the worker's --version line
}
