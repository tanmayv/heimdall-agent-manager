package main

import "base:runtime"
import "core:crypto"
import os_random "odin_test:lib/os_random"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

TOPIC_QUERY_RETENTION :: 90 * 24 * time.Hour
TOPIC_QUERY_WINDOW :: 30 * 24 * time.Hour
TOPIC_QUERY_FILENAME :: "query-v1-"
TOPIC_QUERY_DOMAIN :: "heimdall-topic-query/v1\x00"
TOPIC_QUERY_MAX_RECORD :: 16384

Topic_Query_Kind :: enum { Recall, Prior_Work, Message_Time, Topic_Retrieved, Topic_Cited }

Topic_Query_Observation :: struct {
	kind: Topic_Query_Kind,
	query, task_id, conversation_id, project_id: string,
	at_ns: i64,
}

topic_query_log_dir :: proc() -> string {
	root := bridge_shell_data_dir()
	defer delete(root)
	return strings.concatenate({root, "/topic-query-log"}, context.temp_allocator)
}

// Only the retention timestamp and a random suffix appear in filenames.
// The payload binds the timestamp so moving a record cannot extend its life.
topic_query_log_seal :: proc(input: Topic_Query_Observation, kr: ^vault.Vault_Keyring) -> (string,bool) {
	if !recall_query_input_valid(input.query) || !prompt_recall_plain(input.query) ||
	   input.at_ns <= 0 || len(input.task_id) > 128 || len(input.conversation_id) > 128 ||
	   len(input.project_id) > 128 { return "",false }
	raw, err := json.marshal(input, allocator=context.temp_allocator)
	if err != nil do return "",false
	defer crypto.zero_explicit(raw_data(raw), len(raw))
	message := strings.concatenate({TOPIC_QUERY_DOMAIN, string(raw)}, context.temp_allocator)
	defer crypto.zero_explicit(raw_data(message), len(message))
	sealed, sealed_ok := vault.seal_string(message, kr, context.temp_allocator)
	if !sealed_ok || len(sealed) > TOPIC_QUERY_MAX_RECORD do return "",false
	return sealed,true
}

topic_query_log_store :: proc(dir, sealed: string, at_ns: i64) -> bool {
	nonce: [16]byte
	if !os_random.fill(nonce[:]) do return false
	path := fmt.tprintf("%s/%s%d-%s", dir, TOPIC_QUERY_FILENAME, at_ns,
		vault.hex_encode_lower(nonce[:], context.temp_allocator))
	return bridge_retry_atomic_write(path, transmute([]byte)sealed)
}

topic_query_log_write :: proc(dir: string, input: Topic_Query_Observation, kr: ^vault.Vault_Keyring) -> bool {
	sealed, ok := topic_query_log_seal(input,kr)
	return ok && topic_query_log_store(dir,sealed,input.at_ns)
}

topic_query_log_stamp :: proc(name: string) -> (i64, bool) {
	if !strings.has_prefix(name, TOPIC_QUERY_FILENAME) do return 0, false
	tail := name[len(TOPIC_QUERY_FILENAME):]
	sep := strings.index_byte(tail, '-')
	if sep <= 0 do return 0, false
	suffix := tail[sep+1:]
	if len(suffix) != 32 && !(len(suffix) == 36 && strings.has_suffix(suffix, ".tmp")) do return 0, false
	for ch in suffix[:32] {
		if !(ch >= '0' && ch <= '9') && !(ch >= 'a' && ch <= 'f') do return 0, false
	}
	stamp, ok := strconv.parse_i64(tail[:sep], 10)
	return stamp, ok && stamp > 0
}

// Pruning needs no key and also expires sealed partial writes left by crashes.
// An observation at the exact window boundary is still eligible.
topic_query_log_scan :: proc(dir: string, now: time.Time, kr: ^vault.Vault_Keyring = nil,
	window := TOPIC_QUERY_WINDOW) -> ([]Topic_Query_Observation, bool) {
	out := make([dynamic]Topic_Query_Observation, 0, 64, context.temp_allocator)
	files, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if err == .Not_Exist do return nil, true
	if err != nil do return nil, false
	ok := true
	now_ns := time.to_unix_nanoseconds(now)
	for file in files {
		if file.type != .Regular do continue
		stamp, valid := topic_query_log_stamp(file.name)
		if !valid || stamp > now_ns do continue
		path := strings.concatenate({dir, "/", file.name}, context.temp_allocator)
		age := now_ns - stamp
		if age > i64(TOPIC_QUERY_RETENTION) {
			if remove_err := os.remove(path); remove_err != nil && remove_err != .Not_Exist do ok = false
			continue
		}
		if kr == nil || age > i64(window) || strings.has_suffix(file.name, ".tmp") do continue
		buffer: [TOPIC_QUERY_MAX_RECORD]byte
		token, read := recall_cache_read(path, buffer[:])
		if !read do continue
		message, opened := vault.open(string(token), kr, context.temp_allocator)
		if opened != .Ok do continue
		defer crypto.zero_explicit(raw_data(message), len(message))
		if !strings.has_prefix(message, TOPIC_QUERY_DOMAIN) do continue
		record: Topic_Query_Observation
		if json.unmarshal_string(message[len(TOPIC_QUERY_DOMAIN):], &record,
			allocator=context.temp_allocator) != nil || record.at_ns != stamp ||
			!recall_query_input_valid(record.query) || !prompt_recall_plain(record.query) { continue }
		append(&out, record)
	}
	return out[:], ok
}

topic_query_observations_wipe :: proc(rows: []Topic_Query_Observation) {
	for row in rows {
		for value in ([?]string{row.query, row.task_id, row.conversation_id, row.project_id}) {
			if len(value) > 0 do crypto.zero_explicit(raw_data(value), len(value))
		}
	}
}


// Delay only sealed writes. An unanswered writer cannot hold up a prompt,
// message delivery, recall response, or vault lock on a slow disk.
Topic_Query_Write_Job :: struct {dir, sealed: string, at_ns: i64}
topic_query_writers: int

topic_query_store_worker :: proc(job: Topic_Query_Write_Job) {
	heap := runtime.heap_allocator()
	defer delete(job.dir,heap)
	defer delete(job.sealed,heap)
	defer sync.atomic_add(&topic_query_writers,-1)
	_ = topic_query_log_store(job.dir,job.sealed,job.at_ns)
}

Topic_Query_Pilot :: struct {
	project: string,
	generation, admitted_at: i64,
}
topic_query_pilot: Topic_Query_Pilot
topic_query_pilot_mu: sync.Mutex

topic_query_pilot_set :: proc(project: string, generation: i64, now: time.Time) {
	if !bridge_topic_project_id_valid(project,"proj_") || project == "" do return
	sync.mutex_lock(&topic_query_pilot_mu)
	defer sync.mutex_unlock(&topic_query_pilot_mu)
	heap := runtime.heap_allocator()
	if topic_query_pilot.project != project {
		delete(topic_query_pilot.project,heap)
		topic_query_pilot.project = strings.clone(project,heap)
	}
	topic_query_pilot.generation = generation
	topic_query_pilot.admitted_at = time.to_unix_nanoseconds(now)
}

topic_query_scoped_seal :: proc(pilot: Topic_Query_Pilot, generation: i64, row: Topic_Query_Observation, kr: ^vault.Vault_Keyring) -> (string,bool) {
	if pilot.project == "" || pilot.generation != generation || row.at_ns < pilot.admitted_at ||
	   row.at_ns-pilot.admitted_at > i64(2*time.Hour) { return "",false }
	switch row.kind {
	case .Recall,.Prior_Work,.Message_Time:
		if row.project_id != pilot.project || (row.task_id == "" && row.conversation_id == "") do return "",false
	case .Topic_Retrieved,.Topic_Cited:
		if !contracts.topic_id_valid(row.query) do return "",false
	}
	return topic_query_log_seal(row,kr)
}

// K2 calls this with trusted message delivery scope, not IDs from recall params.
bridge_topic_query_capture :: proc(kind: Topic_Query_Kind, query, task_id, conversation_id, project_id: string,
	expected_generation: i64 = -1) {
	when ODIN_TEST do return // hermetic fixtures exercise seal/store in isolated directories
	if !recall_query_input_valid(query) do return
	gate := &bridge_embedding_vault_gate
	if !sync.mutex_try_lock(&gate.mu) do return
	defer sync.mutex_unlock(&gate.mu)
	state := &bridge_task_chain_search_state
	if !sync.rw_mutex_try_shared_lock(&state.mutex) do return
	defer sync.rw_mutex_shared_unlock(&state.mutex)
	if state.vault_locked || !state.index.recall_ready ||
	   (expected_generation >= 0 && state.vault_generation != expected_generation) { return }
	kr, present, loaded := bridge_captured_env_keyring(optional=true)
	if !present do kr, loaded = keystore_read_in_memory_vault_keyring(bridge_config.daemon_id,optional=true)
	defer vault.keyring_wipe(&kr)
	if !loaded do return
	at_ns := time.to_unix_nanoseconds(time.now())
	if !sync.mutex_try_lock(&topic_query_pilot_mu) do return
	sealed, ok := topic_query_scoped_seal(topic_query_pilot,state.vault_generation,
		{kind,query,task_id,conversation_id,project_id,at_ns},&kr)
	sync.mutex_unlock(&topic_query_pilot_mu)
	if !ok do return
	count := sync.atomic_load(&topic_query_writers)
	if count >= 8 do return
	if _,reserved := sync.atomic_compare_exchange_strong(&topic_query_writers,count,count+1); !reserved do return
	heap := runtime.heap_allocator()
	job := Topic_Query_Write_Job{strings.clone(topic_query_log_dir(),heap),strings.clone(sealed,heap),at_ns}
	if thread.create_and_start_with_poly_data(job,topic_query_store_worker,self_cleanup=true) == nil {
		delete(job.dir,heap)
		delete(job.sealed,heap)
		sync.atomic_add(&topic_query_writers,-1)
	}
}

bridge_topic_health_capture :: proc(kind: Topic_Query_Kind, citation: string, generation: i64 = -1) {
	id := citation if contracts.topic_id_valid(citation) else recall_topic_citation_id(citation)
	if id != "" do bridge_topic_query_capture(kind,id,"","","",generation)
}
