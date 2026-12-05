package main

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import vm "core:mem/virtual"
import platform "odin_test:hub/platform"
import vault "odin_test:lib/vault"

RECALL_HINT_MAX_AGE :: 30*time.Second
RECALL_HINT_CAPACITY :: 128
RECALL_HINT_WORKERS :: 4
RECALL_HINT_NOTICE :: "recall_hint"

Recall_Hint_Request :: struct {
	instance, conversation, message, created_at: string,
	queued: time.Tick,
	serial: u64,
}
Recall_Hint_Entry :: struct {
	req: Recall_Hint_Request,
	phase: enum { Pending, Running, Finished },
	replied, deliverable: bool,
}
Recall_Hint_Queue :: struct {
	mu: sync.Mutex,
	stop, accepting: bool,
	serial: u64,
	entries: [dynamic]Recall_Hint_Entry,
}
bridge_hint_queue: Recall_Hint_Queue

Recall_Hint_Result :: enum {
	Sent, Expired, Duplicate, Full, Not_Ready, Missing_Message, Replied,
	Missing_Scope, Vault_Locked, Invalid_Body, No_Relevant_Hit, Deadline, Queue_Failed, Query_Error,
}

bridge_hint_log :: proc(req: Recall_Hint_Request, queued, query_time: time.Duration,
	candidates: int, result: Recall_Hint_Result) {
	if !recall_timing_enabled() do return
	fmt.eprintfln("recall_hint request=%d queued_ms=%d query_ms=%d candidates=%d sent=%d reason=%d",
		req.serial, i64(queued)/i64(time.Millisecond), i64(query_time)/i64(time.Millisecond), candidates, int(result == .Sent), int(result))
}

bridge_hint_delete :: proc(req: Recall_Hint_Request) {
	a := runtime.default_allocator()
	delete(req.instance, a)
	delete(req.conversation, a)
	delete(req.message, a)
	delete(req.created_at, a)
}

bridge_hint_copy :: proc(req: Recall_Hint_Request, a: runtime.Allocator) -> Recall_Hint_Request {
	out := req
	out.instance = strings.clone(req.instance, a)
	out.conversation = strings.clone(req.conversation, a)
	out.message = strings.clone(req.message, a)
	out.created_at = strings.clone(req.created_at, a)
	return out
}

bridge_hint_remaining :: proc(req: Recall_Hint_Request, at: time.Time, tick: time.Tick) -> time.Duration {
	remaining := RECALL_HINT_MAX_AGE - time.tick_diff(req.queued, tick)
	if req.created_at == "" do return remaining // PTY edge does not carry a timestamp
	created, valid := platform.parse_rfc3339_utc(req.created_at)
	return min(remaining, RECALL_HINT_MAX_AGE - time.diff(created, at)) if valid else 0
}

bridge_hint_expired :: proc(req: Recall_Hint_Request, at: time.Time, tick: time.Tick) -> bool {
	return bridge_hint_remaining(req, at, tick) <= 0
}

bridge_hint_enqueue :: proc(instance, conversation, message, created_at: string) {
	if !bridge_config.recall_message_context_enabled || instance == "" || conversation == "" || message == "" do return
	req := Recall_Hint_Request{instance, conversation, message, created_at, time.tick_now(), 0}
	_, _ = bridge_hint_offer(&bridge_hint_queue, req)
}

bridge_hint_offer :: proc(q: ^Recall_Hint_Queue, req: Recall_Hint_Request) -> (Recall_Hint_Result, bool) {
	// Best effort: never block ingress behind a worker or vault transition.
	if !sync.mutex_try_lock(&q.mu) do return .Not_Ready, false
	defer sync.mutex_unlock(&q.mu)
	if !q.accepting do return .Not_Ready, false
	for entry in q.entries {
		if entry.req.instance == req.instance && entry.req.conversation == req.conversation &&
		   entry.req.message == req.message { return .Duplicate, false }
	}
	if len(q.entries) >= RECALL_HINT_CAPACITY do return .Full, false
	copy := bridge_hint_copy(req, runtime.default_allocator())
	q.serial += 1
	copy.serial = q.serial
	append(&q.entries, Recall_Hint_Entry{req=copy})
	return .Sent, true
}

bridge_hint_take :: proc(q: ^Recall_Hint_Queue, now: time.Time, tick: time.Tick) -> (Recall_Hint_Request, bool) {
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for i := len(q.entries)-1; i >= 0; i -= 1 {
		entry := q.entries[i]
		if entry.phase != .Running && bridge_hint_expired(entry.req, now, tick) {
			if entry.phase == .Pending do bridge_hint_log(entry.req, time.tick_diff(entry.req.queued, tick), 0, 0, .Expired)
			bridge_hint_delete(entry.req)
			ordered_remove(&q.entries, i)
		}
	}
	for &entry in q.entries {
		if entry.phase != .Pending do continue
		busy := false
		for other in q.entries {
			if other.phase == .Running && other.req.instance == entry.req.instance { busy = true; break }
		}
		if busy do continue
		entry.phase = .Running
		return bridge_hint_copy(entry.req, context.temp_allocator), true
	}
	return {}, false
}

bridge_hint_finish :: proc(q: ^Recall_Hint_Queue, serial: u64) {
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for &entry in q.entries {
		if entry.req.serial != serial do continue
		entry.phase = .Finished
		break
	}
}

bridge_hint_ticket :: proc(q: ^Recall_Hint_Queue, serial: u64, authorize := false) -> bool {
	now, tick := time.now(), time.tick_now()
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for &entry in q.entries {
		if entry.req.serial != serial || entry.replied || bridge_hint_expired(entry.req, now, tick) do continue
		if authorize do entry.deliverable = true
		return entry.deliverable || entry.phase == .Running
	}
	return false
}

bridge_hint_note_reply :: proc(instance: string, queue: ^Recall_Hint_Queue = nil) {
	if queue == nil && !bridge_config.recall_message_context_enabled do return
	q := queue if queue != nil else &bridge_hint_queue
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for &entry in q.entries {
		if entry.req.instance == instance do entry.replied = true
	}
}

bridge_hint_notice_current :: proc(instance, id: string) -> bool {
	q := &bridge_hint_queue
	now, tick := time.now(), time.tick_now()
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for entry in q.entries {
		if entry.req.instance == instance && entry.deliverable && !entry.replied &&
		   id == bridge_hint_notice_id(entry.req) {
			return !bridge_hint_expired(entry.req, now, tick)
		}
	}
	return false
}

bridge_hint_wipe :: proc(q: ^Recall_Hint_Queue, accepting: bool) {
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	q.accepting = accepting && q.entries.allocator.procedure != nil && !sync.atomic_load(&q.stop)
	for entry in q.entries do bridge_hint_delete(entry.req)
	clear(&q.entries)
}

// The exact row must be in a bounded, authoritative recent conversation
// window. Any outgoing reply after it is grounds to skip. A missing row
// (e.g. busy conversation paged it out) is never used as proof of no reply.
bridge_hint_find_message :: proc(data: json.Object, req: Recall_Hint_Request) -> (json.Object, Recall_Hint_Result) {
	room, _ := data["conversation"].(json.Object)
	if acp_event_string(room, "conversation_id") != req.conversation ||
	   acp_event_string(room, "agent_instance_id") != req.instance { return nil, .Missing_Message }
	rows, _ := data["messages"].(json.Array)
	target: json.Object
	for value in rows {
		row, _ := value.(json.Object)
		if acp_event_string(row, "message_id") == req.message && recall_chat_message(row) { target = row; break }
	}
	if target == nil do return nil, .Missing_Message
	created := acp_event_string(target, "created_at")
	if created == "" do return nil, .Missing_Message
	for value in rows {
		row, _ := value.(json.Object)
		// Hub timestamps have second precision. An outgoing at the same
		// second may already be the reply, so fail closed on the tie.
		if acp_event_string(row, "direction") == "agent_to_user" &&
		   acp_event_string(row, "created_at") >= created &&
		   acp_event_string(row, "message_status") == "complete" { return nil, .Replied }
	}
	return target, .Sent
}

bridge_hint_fetch :: proc(req: Recall_Hint_Request, rec: Bridge_Local_Agent_Token_Record) -> (json.Object, Recall_Hint_Result) {
	reply := bridge_local_relay_agent_envelope_via(route_path("api", "v1", "agent-actions", "chat", "fetch"), "agent.chat.fetch",
		`{"unread_only":false,"receiver_only":true,"include_outgoing":true,"mark_read":false,"limit":60}`, rec, 1000, bridge_hub_http_send, attempts=1)
	defer delete(reply.body)
	if !reply.ok || reply.status != 200 || len(reply.body) > 2*1024*1024 do return nil, .Missing_Message
	root := acp_event_object(reply.body)
	data, _ := root["data"].(json.Object)
	return bridge_hint_find_message(data, req)
}

bridge_hint_process :: proc(req: Recall_Hint_Request, query_time: ^time.Duration, trace: ^Recall_Delivery_Trace) -> Recall_Hint_Result {
	q := &bridge_hint_queue
	if bridge_hint_expired(req, time.now(), time.tick_now()) do return .Expired
	if !bridge_hint_ticket(q, req.serial) do return .Replied
	state := &bridge_task_chain_search_state
	generation, unlocked := bridge_recall_index_admission(state)
	if !unlocked do return .Vault_Locked
	rec, found := acp_runtime_current_record(req.instance)
	if !found do return .Not_Ready
	defer { delete(rec.token_hash); delete(rec.agent_instance_id); delete(rec.instance_token) }
	row, status := bridge_hint_fetch(req, rec)
	if status != .Sent do return status
	source := req
	source.created_at = acp_event_string(row, "created_at")
	if bridge_hint_expired(source, time.now(), time.tick_now()) do return .Expired
	if !bridge_hint_set_created(q, req.serial, source.created_at) do return .Vault_Locked
	audience := bridge_recall_audience(rec, bridge_hub_http_send, attempts=1)
	if audience.conversation_id != source.conversation do return .Missing_Scope
	owner := bridge_enrolled_owner_user_id_try(bridge_config.daemon_id)
	if owner == "" do return .Not_Ready
	if bridge_hint_expired(source, time.now(), time.tick_now()) do return .Expired
	if !bridge_hint_ticket(q, req.serial) do return .Replied
	started := time.tick_now()
	remaining := bridge_hint_remaining(source, time.now(), started)
	if remaining <= 0 do return .Expired
	deadline := time.tick_add(started, min(RECALL_MESSAGE_BUDGET, remaining))
	hits: []Task_Chain_Search_Hit
	{
		kr, opened := bridge_hint_keyring()
		defer vault.keyring_wipe(&kr)
		if !opened do return .Vault_Locked
		sealed := acp_event_string(row, "body")
		if len(sealed) > 8192 do return .Invalid_Body
		query, err := vault.open(sealed, &kr, context.temp_allocator)
		if err != .Ok do return .Invalid_Body
		defer crypto.zero_explicit(raw_data(query), len(query))
		hits = recall_message_query(state, owner, query, source.message, source.created_at, audience, generation, deadline, trace)
		query_time^ = time.tick_since(started)
		if trace.status == .Ready do bridge_topic_query_capture(.Message_Time,query,"",audience.conversation_id,audience.project_id,generation)
	}
	defer task_chain_search_hits_destroy(hits)
	#partial switch trace.status {
	case .Deadline: return .Deadline
	case .Vault_Locked, .Fenced: return .Vault_Locked
	case .Invalid_Query: return .Invalid_Body
	case .Query_Error: return .Query_Error
	case .Ready:
	case: return .Not_Ready
	}
	if len(hits) == 0 do return .No_Relevant_Hit
	// A reply could have arrived during inference. No payload leaves the
	// bridge, and a failed freshness check suppresses the advisory hint.
	if _, result := bridge_hint_fetch(source, rec); result != .Sent do return result
	if bridge_hint_expired(source, time.now(), time.tick_now()) do return .Expired
	if !sync.rw_mutex_try_shared_lock(&state.mutex) do return .Not_Ready
	if state.vault_locked || state.vault_generation != generation {
		sync.rw_mutex_shared_unlock(&state.mutex)
		return .Vault_Locked
	}
	shown: [RECALL_MESSAGE_ITEMS]Task_Chain_Search_Hit
	count := 0
	block := recall_message_render(state, source.conversation, hits, &shown, &count)
	sync.rw_mutex_shared_unlock(&state.mutex)
	if count == 0 do return .No_Relevant_Hit
	defer crypto.zero_explicit(raw_data(block), len(block))
	// PTY inbox files can be unsealed, so pass armor on both transports.
	// A volatile ticket also fences a queued notice across lock or restart.
	advisory := strings.concatenate({block, "\nOptional reference for the preceding message. This is not a new request."}, context.temp_allocator)
	defer crypto.zero_explicit(raw_data(advisory), len(advisory))
	armor: string
	{
		kr, opened := bridge_hint_keyring()
		defer vault.keyring_wipe(&kr)
		if !opened do return .Vault_Locked
		encrypted: bool
		armor, encrypted = bridge_encrypt_vault_text(advisory, &kr, context.temp_allocator)
		if !encrypted do return .Vault_Locked
	}
	if !bridge_hint_ticket(q, req.serial, authorize=true) do return .Replied
	id := bridge_hint_notice_id(req)
	if !bridge_runtime_submit(req.instance, {kind=.Notification, id=id, text=armor, origin=RECALL_HINT_NOTICE}) do return .Queue_Failed
	// Remember only hints admitted to the runtime. Serialize the short
	// publication with vault generation change, not other agents' searches.
	sync.rw_mutex_shared_lock(&state.mutex)
	if !state.vault_locked && state.vault_generation == generation {
		sync.mutex_lock(&state.message_recall_seen_mu)
		recall_message_remember(state, source.conversation, shown[:count])
		sync.mutex_unlock(&state.message_recall_seen_mu)
	}
	sync.rw_mutex_shared_unlock(&state.mutex)
	if sync.rw_mutex_try_lock(&state.mutex) {
		if !state.vault_locked && state.vault_generation == generation {
			for hit in shown[:count] {
				if hit.kind == "topic-section" do recall_topic_record_use(&state.index,hit.id)
			}
		}
		sync.rw_mutex_unlock(&state.mutex)
	}
	for hit in shown[:count] {
		if hit.kind == "topic-section" do bridge_topic_health_capture(.Topic_Retrieved,hit.id,generation)
	}
	return .Sent
}

bridge_hint_worker :: proc() {
	context.allocator = runtime.heap_allocator()
	arena: vm.Arena
	_ = vm.arena_init_growing(&arena)
	defer vm.arena_destroy(&arena)
	context.temp_allocator = vm.arena_allocator(&arena)
	q := &bridge_hint_queue
	for !sync.atomic_load(&q.stop) {
		req, ok := bridge_hint_take(q, time.now(), time.tick_now())
		if !ok { time.sleep(25*time.Millisecond); continue }
		queued := time.tick_since(req.queued)
		query_time: time.Duration
		trace: Recall_Delivery_Trace
		result := bridge_hint_process(req, &query_time, &trace)
		bridge_hint_log(req, queued, query_time, trace.candidates, result)
		bridge_hint_finish(q, req.serial)
		free_all(context.temp_allocator)
	}
}

bridge_hint_start :: proc() -> (workers: [RECALL_HINT_WORKERS]^thread.Thread) {
	if !bridge_config.recall_message_context_enabled do return
	q := &bridge_hint_queue
	sync.mutex_lock(&q.mu)
	q.entries = make([dynamic]Recall_Hint_Entry, 0, RECALL_HINT_CAPACITY, runtime.default_allocator())
	q.accepting = true
	sync.atomic_store(&q.stop, false)
	sync.mutex_unlock(&q.mu)
	for &worker in workers do worker = thread.create_and_start(bridge_hint_worker)
	return
}

bridge_hint_stop :: proc(workers: [RECALL_HINT_WORKERS]^thread.Thread) {
	q := &bridge_hint_queue
	sync.atomic_store(&q.stop, true)
	bridge_hint_wipe(q, false)
	for worker in workers {
		if worker == nil do continue
		thread.join(worker)
		thread.destroy(worker)
	}
	sync.mutex_lock(&q.mu)
	delete(q.entries)
	q.entries = nil
	sync.mutex_unlock(&q.mu)
}

bridge_hint_notice_id :: proc(req: Recall_Hint_Request) -> string {
	return fmt.tprintf("recall_hint_%d_%d", req.queued._nsec, req.serial)
}

bridge_hint_set_created :: proc(q: ^Recall_Hint_Queue, serial: u64, stamp: string) -> bool {
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	a := runtime.default_allocator()
	for &entry in q.entries {
		if entry.req.serial != serial do continue
		if entry.req.created_at == stamp do return true
		delete(entry.req.created_at, a)
		entry.req.created_at = strings.clone(stamp, a)
		return true
	}
	return false
}

bridge_hint_keyring :: proc() -> (vault.Vault_Keyring, bool) {
	kr, present, opened := bridge_captured_env_keyring(optional=true)
	if !present do kr, opened = keystore_read_in_memory_vault_keyring(bridge_config.daemon_id, optional=true)
	return kr, opened
}
