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
import vault "odin_test:lib/vault"

RECALL_HINT_MAX_AGE :: 30*time.Second
RECALL_HINT_CAPACITY :: 128
RECALL_HINT_WORKERS :: 4
RECALL_HINT_NOTICE :: "recall_hint"
// ACP holds a hint-eligible user message in its inbox for at most this long
// while the message's own hint query runs, so a hit joins the same prompt or
// steer (acp_inbox_hint_hold). Covers the Hub freshness fetch plus the
// RECALL_MESSAGE_BUDGET query; a miss or failure releases the message early.
RECALL_HINT_JOIN_BUDGET :: 2500*time.Millisecond

Recall_Hint_Request :: struct {
	instance, conversation, message, created_at: string,
	queued: time.Tick,
	serial: u64,
}
Recall_Hint_Entry :: struct {
	req: Recall_Hint_Request,
	phase: enum { Pending, Running, Finished },
	replied, deliverable, dispatching, topic_usage_pending: bool,
	// The ACP inbox holds this message and the agent has not seen it yet:
	// any agent reply is to an earlier turn, never to this message.
	awaiting: bool,
	vault_generation: i64,
	reset_epoch: u64, // message_recall_resets.epoch when reserved
	citations: [RECALL_MESSAGE_ITEMS]string,
}
Recall_Hint_Queue :: struct {
	mu: sync.Mutex,
	stop, accepting: bool,
	serial: u64,
	trace_rejections: bool,
	rejected: [Recall_Hint_Result]u64,
	entries: [dynamic]Recall_Hint_Entry,
}
bridge_hint_queue: Recall_Hint_Queue

Recall_Hint_Result :: enum {
	Sent, Expired, Duplicate, Full, Not_Ready, Missing_Message, Replied,
	Missing_Scope, Vault_Locked, Invalid_Body, No_Relevant_Hit, Deadline, Queue_Failed, Query_Error, Contended,
	Too_Short, // appended so logged reason numbers stay stable
	Already_Sent, // relevant hits exist, but every one was shown or is queued in this conversation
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
	created, n := time.rfc3339_to_time_utc(req.created_at)
	if n == 0 || n != len(req.created_at) || time.diff(created, at) < -time.Second do return 0
	return min(remaining, RECALL_HINT_MAX_AGE - time.diff(created, at))
}

bridge_hint_expired :: proc(req: Recall_Hint_Request, at: time.Time, tick: time.Tick) -> bool {
	return bridge_hint_remaining(req, at, tick) <= 0
}

// awaiting: the caller (ACP) queues the message after this call and reports
// its dispatch with bridge_hint_note_dispatched.
bridge_hint_enqueue :: proc(instance, conversation, message, created_at: string, awaiting := false) {
	if !bridge_config.recall_message_context_enabled || instance == "" || conversation == "" || message == "" do return
	req := Recall_Hint_Request{instance, conversation, message, created_at, time.tick_now(), 0}
	_, _ = bridge_hint_offer(&bridge_hint_queue, req, awaiting)
}

bridge_hint_offer :: proc(q: ^Recall_Hint_Queue, req: Recall_Hint_Request, awaiting := false) -> (result: Recall_Hint_Result, accepted: bool) {
	defer if !accepted && sync.atomic_load(&q.trace_rejections) do sync.atomic_add(&q.rejected[result], 1)
	// Best effort: never block ingress behind a worker or vault transition.
	if !sync.mutex_try_lock(&q.mu) do return .Contended, false
	defer sync.mutex_unlock(&q.mu)
	if !q.accepting do return .Not_Ready, false
	for entry in q.entries {
		if entry.req.instance == req.instance && entry.req.conversation == req.conversation &&
		   entry.req.message == req.message { return .Duplicate, false }
	}
	if len(q.entries) >= RECALL_HINT_CAPACITY do return .Full, false
	copy := bridge_hint_copy(req, runtime.default_allocator())
	copy.serial = sync.atomic_add(&q.serial, 1)+1
	append(&q.entries, Recall_Hint_Entry{req=copy, awaiting=awaiting})
	return .Sent, true
}

bridge_hint_take :: proc(q: ^Recall_Hint_Queue, now: time.Time, tick: time.Tick) -> (Recall_Hint_Request, bool) {
	expired: [RECALL_HINT_CAPACITY]Recall_Hint_Request
	count := 0
	defer for req in expired[:count] {
		bridge_hint_log(req, time.tick_diff(req.queued, tick), 0, 0, .Expired)
	}
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for i := len(q.entries)-1; i >= 0; i -= 1 {
		entry := q.entries[i]
		if entry.phase != .Running && !entry.dispatching && !entry.topic_usage_pending && bridge_hint_expired(entry.req, now, tick) {
			if entry.phase == .Pending {
				expired[count] = {queued=entry.req.queued,serial=entry.req.serial}
				count += 1
			}
			bridge_hint_entry_delete(entry)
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

// Reports whether a runtime still holds the message for this hint (it must
// be told the join is over).
bridge_hint_finish :: proc(q: ^Recall_Hint_Queue, serial: u64) -> (awaiting: bool) {
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for &entry in q.entries {
		if entry.req.serial != serial do continue
		entry.phase = .Finished
		return entry.awaiting
	}
	return false
}

// A held ACP message waits for this join: release it now (a hit is already
// queued beside it) instead of at RECALL_HINT_JOIN_BUDGET. Never called with
// the queue lock held; a PTY or departed runtime refuses the command.
bridge_hint_complete :: proc(q: ^Recall_Hint_Queue, req: Recall_Hint_Request) {
	if bridge_hint_finish(q, req.serial) do _ = acp_runtime_command(req.instance, "inbox_tick")
}

// Join state of a held message's hint: pending while its query has not
// finished within RECALL_HINT_JOIN_BUDGET. known=false: the queue was busy
// and the caller retries; it never blocks a runtime dispatcher.
bridge_hint_join_pending :: proc(instance, message: string, queue: ^Recall_Hint_Queue = nil) -> (pending, known: bool) {
	q := queue if queue != nil else &bridge_hint_queue
	if !sync.mutex_try_lock(&q.mu) do return false, false
	defer sync.mutex_unlock(&q.mu)
	tick := time.tick_now()
	for entry in q.entries {
		if entry.req.instance != instance || entry.req.message != message do continue
		return entry.awaiting && entry.phase != .Finished && !entry.replied &&
			time.tick_diff(entry.req.queued, tick) < RECALL_HINT_JOIN_BUDGET, true
	}
	return false, true
}

// The runtime handed the message to the agent (dispatched=true) or took it
// back unseen (a rejected steer). Only a seen message can be replied to.
bridge_hint_note_dispatched :: proc(instance, message: string, dispatched := true, queue: ^Recall_Hint_Queue = nil) {
	q := queue if queue != nil else &bridge_hint_queue
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for &entry in q.entries {
		if entry.req.instance == instance && entry.req.message == message do entry.awaiting = !dispatched
	}
}

bridge_hint_awaiting :: proc(q: ^Recall_Hint_Queue, serial: u64) -> bool {
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for entry in q.entries do if entry.req.serial == serial do return entry.awaiting
	return false
}

// The message a queued hint notice belongs to ("" when its ticket is gone).
bridge_hint_notice_message :: proc(instance, notice_id: string, queue: ^Recall_Hint_Queue = nil) -> string {
	q := queue if queue != nil else &bridge_hint_queue
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for entry in q.entries {
		if entry.req.instance == instance && bridge_hint_notice_id(entry.req) == notice_id do return strings.clone(entry.req.message, context.temp_allocator)
	}
	return ""
}

bridge_hint_ticket :: proc(q: ^Recall_Hint_Queue, serial: u64) -> bool {
	now, tick := time.now(), time.tick_now()
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for &entry in q.entries {
		if entry.req.serial != serial || entry.replied || bridge_hint_expired(entry.req, now, tick) do continue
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
		// A reply while the message is still held answers an earlier turn.
		if entry.req.instance == instance && !entry.awaiting do entry.replied = true
	}
}

bridge_hint_notice_current :: proc(instance, id: string, dispatch := false) -> bool {
	q := &bridge_hint_queue
	now, tick := time.now(), time.tick_now()
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for &entry in q.entries {
		if entry.req.instance == instance && entry.deliverable && !entry.replied &&
		   id == bridge_hint_notice_id(entry.req) {
			if bridge_hint_expired(entry.req, now, tick) do return false
			if dispatch do entry.dispatching = true
			return true
		}
	}
	return false
}

bridge_hint_wipe :: proc(q: ^Recall_Hint_Queue, accepting: bool) {
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	q.accepting = accepting && q.entries.allocator.procedure != nil && !sync.atomic_load(&q.stop)
	for entry in q.entries do bridge_hint_entry_delete(entry)
	clear(&q.entries)
}

// The exact row must be in a bounded, authoritative recent conversation
// window. Any outgoing reply after it is grounds to skip. A missing row
// (e.g. busy conversation paged it out) is never used as proof of no reply.
// ignore_replies: the message is still held unseen in an ACP inbox, so any
// outgoing row answers an earlier turn (bridge_hint_note_dispatched).
bridge_hint_find_message :: proc(data: json.Object, req: Recall_Hint_Request, ignore_replies := false) -> (json.Object, Recall_Hint_Result) {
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
	if ignore_replies do return target, .Sent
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
	return bridge_hint_find_message(data, req, ignore_replies = bridge_hint_awaiting(&bridge_hint_queue, req.serial))
}

// hits_found reports whether the lookup returned relevant hits, so a later miss
// counts as found but not sent (recall_telemetry_hint_outcome).
bridge_hint_process :: proc(req: Recall_Hint_Request, query_time: ^time.Duration, trace: ^Recall_Delivery_Trace,
	fetch: proc(Recall_Hint_Request, Bridge_Local_Agent_Token_Record) -> (json.Object, Recall_Hint_Result) = bridge_hint_fetch,
	hits_found: ^bool = nil) -> Recall_Hint_Result {
	q := &bridge_hint_queue
	if bridge_hint_expired(req, time.now(), time.tick_now()) do return .Expired
	if !bridge_hint_ticket(q, req.serial) do return .Replied
	state := &bridge_task_chain_search_state
	generation, unlocked := bridge_recall_index_admission(state)
	if !unlocked do return .Vault_Locked
	rec, found := acp_runtime_current_record(req.instance)
	if !found do return .Not_Ready
	defer { delete(rec.token_hash); delete(rec.agent_instance_id); delete(rec.instance_token) }
	row, status := fetch(req, rec)
	if status != .Sent do return status
	source := req
	if acp_event_string(row, "created_at") != source.created_at do return .Missing_Message
	if bridge_hint_expired(source, time.now(), time.tick_now()) do return .Expired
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
	case .Too_Short: return .Too_Short
	case .Ready:
	case: return .Not_Ready
	}
	if len(hits) == 0 do return .No_Relevant_Hit
	if hits_found != nil do hits_found^ = true
	// A reply could have arrived during inference. No payload leaves the
	// bridge, and a failed freshness check suppresses the advisory hint.
	if _, result := fetch(source, rec); result != .Sent do return result
	if bridge_hint_expired(source, time.now(), time.tick_now()) do return .Expired
	if !sync.rw_mutex_try_shared_lock(&state.mutex) do return .Not_Ready
	if state.vault_locked || state.vault_generation != generation {
		sync.rw_mutex_shared_unlock(&state.mutex)
		return .Vault_Locked
	}
	shown: [RECALL_MESSAGE_ITEMS]Task_Chain_Search_Hit
	count := 0
	pending := bridge_hint_pending_citations(q, source.conversation)
	block := recall_message_render(state, source.conversation, hits, &shown, &count, pending)
	sync.rw_mutex_shared_unlock(&state.mutex)
	if count == 0 do return .Already_Sent if recall_message_any_shown(state, source.conversation, hits, pending) else .No_Relevant_Hit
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
	if !bridge_hint_reserve(q, req.serial, shown[:count], generation=generation) {
		return .Duplicate if bridge_hint_ticket(q, req.serial) else .Replied
	}
	id := bridge_hint_notice_id(req)
	if !bridge_runtime_submit(req.instance, {kind=.Notification, id=id, text=armor, origin=RECALL_HINT_NOTICE}) {
		bridge_hint_notice_resolved(req.instance,id,false)
		return .Queue_Failed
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
		bridge_hint_drain_rejections(q)
		bridge_hint_flush_topic_usage(q, &bridge_task_chain_search_state)
		req, ok := bridge_hint_take(q, time.now(), time.tick_now())
		if !ok { time.sleep(25*time.Millisecond); continue }
		queued := time.tick_since(req.queued)
		query_time: time.Duration
		trace: Recall_Delivery_Trace
		found: bool
		result := bridge_hint_process(req, &query_time, &trace, hits_found = &found)
		recall_telemetry_hint_outcome(result, found)
		bridge_hint_log(req, queued, query_time, trace.candidates, result)
		bridge_hint_complete(q, req)
		free_all(context.temp_allocator)
	}
}

bridge_hint_start :: proc() -> (workers: [RECALL_HINT_WORKERS]^thread.Thread) {
	if !bridge_config.recall_message_context_enabled do return
	q := &bridge_hint_queue
	sync.mutex_lock(&q.mu)
	q.entries = make([dynamic]Recall_Hint_Entry, 0, RECALL_HINT_CAPACITY, runtime.default_allocator())
	q.accepting = true
	sync.atomic_store(&q.trace_rejections, recall_timing_enabled())
	sync.atomic_store(&q.stop, false)
	sync.mutex_unlock(&q.mu)
	for &worker in workers do worker = thread.create_and_start(bridge_hint_worker)
	return
}

bridge_hint_stop :: proc(workers: [RECALL_HINT_WORKERS]^thread.Thread) {
	q := &bridge_hint_queue
	sync.atomic_store(&q.trace_rejections, false)
	sync.atomic_store(&q.stop, true)
	bridge_hint_wipe(q, false)
	for worker in workers {
		if worker == nil do continue
		thread.join(worker)
		thread.destroy(worker)
	}
	bridge_hint_drain_rejections(q)
	sync.mutex_lock(&q.mu)
	delete(q.entries)
	q.entries = nil
	sync.mutex_unlock(&q.mu)
}

bridge_hint_notice_id :: proc(req: Recall_Hint_Request) -> string {
	return fmt.tprintf("recall_hint_%d_%d", req.queued._nsec, req.serial)
}

bridge_hint_keyring :: proc() -> (vault.Vault_Keyring, bool) {
	kr, present, opened := bridge_captured_env_keyring(optional=true)
	if !present do kr, opened = keystore_read_in_memory_vault_keyring(bridge_config.daemon_id, optional=true)
	return kr, opened
}

// Store no prose here. Releasing a pending notice never modifies the seen set.
bridge_hint_entry_delete :: proc(entry: Recall_Hint_Entry) {
	bridge_hint_delete(entry.req)
	for id in entry.citations do delete(id, runtime.default_allocator())
}

bridge_hint_pending_citations :: proc(q: ^Recall_Hint_Queue, conversation: string) -> []string {
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	out := make([dynamic]string, context.temp_allocator)
	for row in q.entries {
		if !row.deliverable || row.replied || row.req.conversation != conversation do continue
		for id in row.citations do if id != "" do append(&out, strings.clone(id, context.temp_allocator))
	}
	return out[:]
}

bridge_hint_reserve :: proc(q: ^Recall_Hint_Queue, serial: u64, hits: []Task_Chain_Search_Hit, index_state: ^Task_Chain_Search_State = nil, generation := i64(-1)) -> bool {
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	now, tick := time.now(), time.tick_now()
	for &row in q.entries {
		if row.req.serial != serial || row.replied || row.deliverable || row.phase != .Running ||
		   bridge_hint_expired(row.req, now, tick) { continue }
		for other in q.entries {
			if !other.deliverable || other.replied || other.req.conversation != row.req.conversation do continue
			for id in other.citations do if id != "" do for hit in hits do if hit.id == id do return false
		}
		// A different dispatch might have committed since the render snapshot.
		// Same lock order as the dispatch path: ticket, then seen set.
		state := index_state if index_state != nil else &bridge_task_chain_search_state
		sync.mutex_lock(&state.message_recall_seen_mu)
		defer sync.mutex_unlock(&state.message_recall_seen_mu)
		seen := state.message_recall_seen[row.req.conversation]
		if seen != nil do for hit in hits do if hit.id in seen^ do return false
		for hit, i in hits[:min(len(hits),len(row.citations))] {
			row.citations[i] = strings.clone(hit.id,runtime.default_allocator())
		}
		row.vault_generation = generation
		row.reset_epoch = state.message_recall_resets.epoch
		row.deliverable = true
		return true
	}
	return false
}

// PTY calls after successful typing, ACP after its driver accepts the prompt.
// Drops share the same ticket resolution and never enter the seen set.
bridge_hint_notice_resolved :: proc(instance, notice_id: string, delivered: bool, queue: ^Recall_Hint_Queue = nil, index_state: ^Task_Chain_Search_State = nil) {
	q := queue if queue != nil else &bridge_hint_queue
	state := index_state if index_state != nil else &bridge_task_chain_search_state
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for &row in q.entries {
		if !row.deliverable || row.req.instance != instance || bridge_hint_notice_id(row.req) != notice_id do continue
		row.deliverable, row.dispatching = false, false
		hits: [RECALL_MESSAGE_ITEMS]Task_Chain_Search_Hit
		num := 0
		for id in row.citations {
			if id == "" do continue
			hits[num].id = id
			num += 1
		}
		if !delivered && num > 0 do recall_telemetry_hint_dropped()
		if delivered && num > 0 {
			recall_telemetry_hint_fired()
			recall_citation_capture_shown(.Message, row.req.message, row.req.conversation, "", row.req.instance, row.citations[:])
			// A fresh session reset this conversation after the notice was
			// reserved: the hint went to (or was meant for) the old context.
			sync.mutex_lock(&state.message_recall_seen_mu)
			if !recall_message_reset_since(state, row.req.conversation, row.reset_epoch) {
				recall_message_remember(state, row.req.conversation, hits[:num], row.req.instance)
			}
			sync.mutex_unlock(&state.message_recall_seen_mu)
		}
		for &id in row.citations {
			// Keep only the delivered topic IDs for a worker to account for.
			// Never take the index write lock from a runtime dispatcher.
			if delivered && row.vault_generation >= 0 && recall_topic_citation_id(id) != "" {
				row.topic_usage_pending = true
				continue
			}
			delete(id,runtime.default_allocator())
			id = ""
		}
		return
	}
}

// Rejected attempts have no queue residence. Atomic counts keep them visible
// even if admission cannot take the queue lock, without I/O on either ingress.
bridge_hint_drain_rejections :: proc(q: ^Recall_Hint_Queue,
	emit: proc(Recall_Hint_Request,time.Duration,time.Duration,int,Recall_Hint_Result) = bridge_hint_log) {
	for reason in Recall_Hint_Result {
		count := sync.atomic_exchange(&q.rejected[reason], 0)
		for _ in 0..<count {
			req: Recall_Hint_Request
			req.serial = sync.atomic_add(&q.serial, 1)+1
			emit(req,0,0,0,reason)
		}
	}
}

// A failed PTY write retains pending input for a retry. Only successful
// typing or a definitive drop resolves the citation reservation.
bridge_hint_notice_retry :: proc(instance, notice_id: string) {
	q := &bridge_hint_queue
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for &row in q.entries {
		if row.dispatching && row.req.instance == instance && bridge_hint_notice_id(row.req) == notice_id {
			row.dispatching = false
			return
		}
	}
}

Recall_Hint_Topic_Usage :: struct {
	generation: i64,
	citations: [RECALL_MESSAGE_ITEMS]string,
}

// Transfer a receipt once. The worker owns the heap IDs after dropping the
// queue lock, so the index write cannot block a notice dispatcher.
bridge_hint_take_topic_usage :: proc(q: ^Recall_Hint_Queue) -> (Recall_Hint_Topic_Usage, bool) {
	sync.mutex_lock(&q.mu)
	defer sync.mutex_unlock(&q.mu)
	for &row in q.entries {
		if !row.topic_usage_pending do continue
		receipt := Recall_Hint_Topic_Usage{row.vault_generation, row.citations}
		row.topic_usage_pending = false
		row.citations = {}
		return receipt, true
	}
	return {}, false
}

bridge_hint_flush_topic_usage :: proc(q: ^Recall_Hint_Queue, state: ^Task_Chain_Search_State) {
	// Bound a worker pass so it returns to waiting hint queries.
	for _ in 0..<RECALL_HINT_CAPACITY {
		receipt, ok := bridge_hint_take_topic_usage(q)
		if !ok do return
		defer for id in receipt.citations do delete(id, runtime.default_allocator())
		sync.rw_mutex_lock(&state.mutex)
		defer sync.rw_mutex_unlock(&state.mutex)
		if state.vault_locked || state.vault_generation != receipt.generation do continue
		for id in receipt.citations do if id != "" do recall_topic_record_use(&state.index, id)
	}
}
