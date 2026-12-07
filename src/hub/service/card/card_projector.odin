package card

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:strings"
import "core:mem/virtual"
import "core:sync"
import contracts "odin_test:contracts"
import events "odin_test:hub/service/events"
import dbt "odin_test:hub/platform/dbtelemetry"
import content "odin_test:hub/service/content"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import taskchain_service "odin_test:hub/service/taskchain"
import auth_service "odin_test:hub/service/auth"
import taskv2 "odin_test:hub/service/taskv2"
import jsonx "odin_test:lib/jsonx"

// Attention card projector (attention deck v1).
//
// Action cards are the canonical envelope for what needs the user. This file
// keeps two kinds of source-backed card in step with their source, write-through:
//
//   task_validation  crd_task_<task_id>         a task awaiting the user's review
//   message_options  crd_msg_<agent_instance_id> the latest standalone chat question
//
// The taskchain and content services report writes through
// contracts.Attention_Notifier (see init_attention). Triggers also mark every
// changed source (migration 289) and a committed projection clears its mark, so
// the periodic recheck (reconcile_attention_changed) finds exactly what a
// notification missed. A daily full check (reconcile_attention) backs both.
//
// CONSISTENCY. A projection never trusts its caller: it takes only ids, re-reads
// the CURRENT source and computes the card from that. Projections are serialized
// by projector_mutex, and every write is a compare-and-set on the (status,
// source_marker) it read, retried after a re-read when the row moved. A late or
// out-of-order notification therefore always writes current state, and a card
// write that lands concurrently from outside the projector (accept, reject,
// discard) is never silently overwritten. A projector UoW takes the shared
// transaction gate BEFORE projector_mutex; notifications run after outer commit.
//
// PRECEDENCE, for a source that still qualifies:
//   - an accepted or rejected card stands while the source_marker is unchanged; a
//     CHANGED marker (new source state) reactivates;
//   - a card the user deleted (discarded) returns only with a different request
//     (card_discard.odin), however often the source row is rewritten;
//   - a system-retired (resolved) card comes back.
// In the cards policy's delete mode, an archived chain's tickets and questions do
// not qualify (card_source.odin).
// A source that stops qualifying retires a pending card to
// resolved and leaves a user-decided one alone, so accept can still write
// accepted over a resolved row it caused itself.

ATTENTION_TASK_CARD_PREFIX    :: "crd_task_"
ATTENTION_MESSAGE_CARD_PREFIX :: "crd_msg_"
// Same id the legacy list-time provider used, so reject_card's memory path
// (which strips this prefix) keeps working for projected cards.
ATTENTION_MEMORY_CARD_PREFIX  :: "crd_mem_"

// ATTENTION_CAS_ATTEMPTS bounds the re-read/recompute loop when the row keeps
// moving underneath (only possible under a write storm on one card).
ATTENTION_CAS_ATTEMPTS :: 4

// Card_Changed_Hook is told about every card write that can change what the
// attention deck shows (wired to the live attention_changed event).
Card_Changed_Hook :: struct {
	ctx:     rawptr,
	changed: proc(ctx: rawptr, owner_user_id: string, kind: string, card_id: string),
	// An arrival still updates the deck, but also carries live-only sound metadata.
	arrived: proc(ctx: rawptr, owner_user_id, kind, card_id: string, arrival: events.Attention_Card_Arrival),
	// The owner's latest announced version (see events.Attention_Debouncer).
	version: proc(ctx: rawptr, owner_user_id: string) -> (epoch: string, version: u64),
}

// init_attention wires the projector: it needs the attention repository and
// exposes s.attention_notifier for the source services to call.
init_attention :: proc(s: ^Card_Service, repo: ^iface.Attention_Repository) {
	if s == nil do return
	s.attention_repo = repo
	s.attention_notifier = contracts.Attention_Notifier{ctx = rawptr(s), notify = attention_notifier_proc}
}

attention_notifier_proc :: proc(ctx: rawptr, owner_user_id: string, source_kind: string, source_id: string) {
	s := (^Card_Service)(ctx)
	ok: bool
	err: domain.Domain_Error
	switch source_kind {
	case contracts.ATTENTION_SOURCE_TASK:
		ok, err = project_task_card(s, domain.User_ID(owner_user_id), domain.Task_ID(source_id), live = true)
	case contracts.ATTENTION_SOURCE_AGENT_MESSAGE:
		ok, err = project_message_card(s, domain.User_ID(owner_user_id), source_id)
	case contracts.ATTENTION_SOURCE_MEMORY:
		ok, err = project_memory_card(s, domain.User_ID(owner_user_id), source_id, live = true)
	case contracts.ATTENTION_SOURCE_ASSIGNMENT:
		c, found, _ := iface.card_get(s.cards, domain.Card_ID(source_id))
		kind := c.kind if found else ATTENTION_KIND_AGENT_BLOCKER
		notify_card_changed(s, domain.User_ID(owner_user_id), kind, domain.Card_ID(source_id))
		return
	case:
		return
	}
	// Fire-and-forget by contract: log, and let reconciliation repair it.
	if !ok do fmt.eprintfln("ham-hub WARN attention projection failed kind=%s id=%s: %s", source_kind, source_id, err.message)
}

attention_task_card_id :: proc(task_id: domain.Task_ID) -> domain.Card_ID {
	return domain.Card_ID(fmt.tprintf("%s%s", ATTENTION_TASK_CARD_PREFIX, string(task_id)))
}

attention_memory_card_id :: proc(memory_id: string) -> domain.Card_ID {
	return domain.Card_ID(fmt.tprintf("%s%s", ATTENTION_MEMORY_CARD_PREFIX, memory_id))
}

attention_message_card_id :: proc(agent_instance_id: string) -> domain.Card_ID {
	return domain.Card_ID(fmt.tprintf("%s%s", ATTENTION_MESSAGE_CARD_PREFIX, agent_instance_id))
}

// The factory is wired in production. Nil supports isolated legacy repository
// doubles, as elsewhere in Card_Service; real concurrent fixtures wire it too.
// Beginning before projector_mutex is essential: taskchain/content verbs can
// enter a projector while already owning tx_mutex, while reaper projection does
// not. All paths must therefore be tx_mutex -> projector_mutex -> repository.
Attention_Projection_Kind :: enum {Task, Message, Memory}

project_attention_in_uow :: proc(s: ^Card_Service, owner: domain.User_ID, id: string, kind: Attention_Projection_Kind, live := false) -> (bool, domain.Domain_Error) {
	uow: iface.Unit_Of_Work
	opened := false
	if s.uow_factory != nil {
		var_uow, ok, err := iface.unit_of_work_begin(s.uow_factory)
		if !ok do return false, err
		uow = var_uow
		opened = true
	}
	defer if opened do iface.unit_of_work_rollback(&uow)
	ok: bool
	err: domain.Domain_Error
	{
		lock_tok := dbt.timed_lock(&s.projector_mutex, .Projector)
		defer dbt.timed_unlock(&s.projector_mutex, .Projector, lock_tok)
		switch kind {
		case .Task: ok, err = project_task_card_locked(s, owner, domain.Task_ID(id), &uow, live)
		case .Message:
			ok, err = project_message_card_locked(s, owner, id, &uow)
			if ok {
				tasks, lookup_err := iface.attention_linked_question_tasks(s.attention_repo, owner, id)
				if lookup_err.code != .None {
					ok, err = false, lookup_err
				} else {
					for task_id in tasks {
						ok, err = project_task_card_locked(s, owner, task_id, &uow)
						if !ok do break
					}
				}
			}
		case .Memory: ok, err = project_memory_card_locked(s, owner, id, &uow, live)
		}
	}
	if !ok do return false, err
	if opened {
		// The source was read under this transaction's write lock, so whatever
		// marked it is now reflected. A rollback keeps the mark for the recheck.
		if err = iface.attention_clear_mark(s.attention_repo, {owner, attention_mark_kind(kind), id}); err.code != .None do return false, err
		opened = false // COMMIT consumes the UoW even on failure.
		if committed, commit_err := iface.unit_of_work_commit(&uow); !committed do return false, commit_err
	}
	return true, {}
}

attention_mark_kind :: proc(kind: Attention_Projection_Kind) -> string {
	switch kind {
	case .Task:    return contracts.ATTENTION_SOURCE_TASK
	case .Message: return contracts.ATTENTION_SOURCE_AGENT_MESSAGE
	case .Memory:  return contracts.ATTENTION_SOURCE_MEMORY
	}
	return ""
}

Projection_Changed_Effect :: struct {
	s: ^Card_Service,
	owner: string,
	kind: string,
	card_id: string,
	arrival: events.Attention_Card_Arrival,
}

projection_changed_discard :: proc(ctx: rawptr) {
	e := (^Projection_Changed_Effect)(ctx)
	heap := runtime.default_allocator()
	delete(e.owner, heap)
	delete(e.kind, heap)
	delete(e.card_id, heap)
	delete(e.arrival.request_id, heap)
	delete(e.arrival.message_id, heap)
	free(e, heap)
}

projection_changed_run :: proc(ctx: rawptr) {
	e := (^Projection_Changed_Effect)(ctx)
	defer projection_changed_discard(ctx)
	notify_card_changed(e.s, domain.User_ID(e.owner), e.kind, domain.Card_ID(e.card_id), e.arrival)
}

notify_projection_changed :: proc(s: ^Card_Service, uow: ^iface.Unit_Of_Work, owner: domain.User_ID, kind: string, card_id: domain.Card_ID, arrival: events.Attention_Card_Arrival = {}) {
	if s.card_changed.changed == nil && s.card_changed.arrived == nil do return
	heap := runtime.default_allocator()
	e := new(Projection_Changed_Effect, heap)
	e^ = {s=s, owner=strings.clone(string(owner), heap), kind=strings.clone(kind, heap), card_id=strings.clone(string(card_id), heap),
		arrival={arrival.kind, strings.clone(arrival.request_id, heap), strings.clone(arrival.message_id, heap)}}
	// Nested projections notify only after the caller outer UoW commits; a
	// rollback discards the heap-owned effect without publishing stale cards.
	if iface.unit_of_work_after_commit(uow, {ctx=e, run=projection_changed_run, discard=projection_changed_discard}) do return
	projection_changed_run(e) // nil-UoW repository doubles only
}

// ---------------------------------------------------------------------------
// task_validation

task_user_attention :: proc(s: ^Card_Service, task: domain.Task) -> (taskv2.User_Attention, string) {
	if s == nil || s.taskchains == nil || s.taskchains.engine == nil do return .None, ""
	return taskv2.user_attention(s.taskchains.engine, task)
}

project_task_card :: proc(s: ^Card_Service, owner: domain.User_ID, task_id: domain.Task_ID, live := false) -> (bool, domain.Domain_Error) {
	if s == nil || s.attention_repo == nil || s.cards == nil do return true, domain.Domain_Error{}
	if s.taskchains == nil || s.taskchains.repo == nil do return false, domain.domain_error(.Internal_Error, "taskchain repository is not configured")
	return project_attention_in_uow(s, owner, string(task_id), .Task, live)
}

project_task_card_locked :: proc(s: ^Card_Service, owner: domain.User_ID, task_id: domain.Task_ID, uow: ^iface.Unit_Of_Work, live := false) -> (bool, domain.Domain_Error) {
	task, found, get_err := iface.taskchain_get_task(s.taskchains.repo, task_id)
	// Only a definite "no such task" may retire a card; any other read failure
	// leaves the card untouched (reconciliation retries it).
	if !found && get_err.code != .Not_Found do return false, get_err
	kind := taskv2.User_Attention.None
	badge := ""
	if found && task.owner_user_id == owner do kind, badge = task_user_attention(s, task)
	qualifies := kind != .None
	if qualifies {
		archived, chain_err := cards_hidden_by_archive(s, owner, task.chain_id)
		if chain_err.code != .None do return false, chain_err
		qualifies = !archived
	}
	desired: domain.Card
	if qualifies {
		desired = build_task_card(s, task, kind, badge)
		if source := taskv2.block_question_source(task); kind == .Blocked && source != "" {
			if ok, err := project_linked_question(s, task, source, &desired, uow); !ok do return false, err
		}
	}
	if ok, err := apply_attention_projection(s, owner, attention_task_card_id(task_id), desired, qualifies, uow, live); !ok do return false, err
	return project_placement_card(s, owner, task_id, task, found, uow, live)
}

// build_task_card renders one task's attention card. A review card advertises
// task.review (approve; reject = request changes with a summary), a blocked
// card task.answer (accept with a note). The guard pins the state, the attempt
// and the attention kind, so a card from an older attempt or an earlier block
// cannot act on the task as it is now.
build_task_card :: proc(s: ^Card_Service, task: domain.Task, kind: taskv2.User_Attention, badge: string) -> domain.Card {
	task_id := string(task.task_id)
	state := domain.task_state_string(task.state)
	attention := "review" if kind == .Review else "blocked"

	ops := strings.builder_make(context.temp_allocator)
	if kind == .Review {
		strings.write_string(&ops, `[{"op":"task.review","label":"Approve","args":{"task_id":"`)
	} else if taskv2.is_agent_not_running_block(task.blocked_on_json) {
		strings.write_string(&ops, `[{"op":"agent.start","label":"Start agent","args":{"task_id":"`)
	} else {
		strings.write_string(&ops, `[{"op":"task.answer","label":"Answer","args":{"task_id":"`)
	}
	contracts.write_json_string(&ops, task_id)
	// (No fmt here: fmt reads `}}` as an escaped brace.)
	strings.write_string(&ops, `","attempt_no":`)
	strings.write_int(&ops, task.attempt_no)
	strings.write_string(&ops, `}}]`)

	guard := strings.builder_make(context.temp_allocator)
	strings.write_string(&guard, `{"task_id":"`)
	contracts.write_json_string(&guard, task_id)
	strings.write_string(&guard, `","expected_status":"`)
	contracts.write_json_string(&guard, state)
	strings.write_string(&guard, `","expected_attempt":`)
	strings.write_int(&guard, task.attempt_no)
	strings.write_string(&guard, `,"expected_attention":"`)
	strings.write_string(&guard, attention)
	if kind == .Blocked {
		// Pin WHICH block the card answers: a newer block in the same attempt
		// (the agent asks again) must not take the answer written for this one.
		strings.write_string(&guard, `","expected_block":"`)
		strings.write_string(&guard, attention_block_id(task.blocked_on_json))
	}
	strings.write_string(&guard, `"}`)

	refs := strings.builder_make(context.temp_allocator)
	strings.write_string(&refs, `[{"type":"task","id":"`)
	contracts.write_json_string(&refs, task_id)
	strings.write_string(&refs, `"}]`)

	action_refs := strings.builder_make(context.temp_allocator)
	strings.write_string(&action_refs, `{"chain_id":"`)
	contracts.write_json_string(&action_refs, string(task.chain_id))
	strings.write_string(&action_refs, `","task_id":"`)
	contracts.write_json_string(&action_refs, task_id)
	strings.write_string(&action_refs, `"}`)

	holder := attention_task_holder(s, task)
	excerpt_author, excerpt_body, excerpt_at := attention_task_excerpt(s, task, kind, holder)

	// details: what the deck renders. Vault ciphertext is copied verbatim; the
	// client decrypts. `status` mirrors `state` for older clients.
	details := strings.builder_make(context.temp_allocator)
	strings.write_string(&details, `{"priority":"`)
	contracts.write_json_string(&details, domain.task_priority_string(task.priority))
	strings.write_string(&details, `","status":"`)
	contracts.write_json_string(&details, state)
	strings.write_string(&details, `","state":"`)
	contracts.write_json_string(&details, state)
	strings.write_string(&details, `","attention":"`)
	contracts.write_json_string(&details, attention)
	strings.write_string(&details, `","badge":"`)
	contracts.write_json_string(&details, badge)
	strings.write_string(&details, `","task_kind":"`)
	contracts.write_json_string(&details, domain.task_kind_string(task.kind))
	fmt.sbprintf(&details, `","attempt_no":%d,"block_id":"%s","bridge_id":"`, task.attempt_no, attention_block_id(task.blocked_on_json) if kind == .Blocked else "")
	contracts.write_json_string(&details, task.bridge_id)
	strings.write_string(&details, `","holder_instance_id":"`)
	contracts.write_json_string(&details, holder)
	strings.write_string(&details, `","assignee_name":"`)
	contracts.write_json_string(&details, attention_instance_name(s, holder))
	strings.write_string(&details, `","excerpt":`)
	if excerpt_body != "" {
		strings.write_string(&details, `{"author_name":"`)
		contracts.write_json_string(&details, excerpt_author)
		strings.write_string(&details, `","body":"`)
		contracts.write_json_string(&details, excerpt_body)
		strings.write_string(&details, `","at":"`)
		contracts.write_json_string(&details, excerpt_at)
		strings.write_string(&details, `"}`)
	} else {
		strings.write_string(&details, `null`)
	}
	// A held task keeps its Review card (the user's verdict is still recorded;
	// the gate resumes on release): the deck shows it as held, with the reason.
	if hold, held := taskv2.task_hold_object(task.blocked_on_json); held {
		strings.write_string(&details, `,"held":true,"hold_reason":"`)
		contracts.write_json_string(&details, jsonx.extract_string(hold, "reason", "", true, context.temp_allocator))
		strings.write_string(&details, `"`)
	}
	rationale := "Waiting on your review"
	switch {
	case kind == .Review && task.kind == .Gate: rationale = "Approve the plan to continue"
	case kind == .Blocked:
		rationale = "Agent is asking you"
		// A problem of the system, not an agent's question: the fix card's sentence.
		if s.taskchains != nil && s.taskchains.engine != nil {
			if fix, is_fix := taskv2.fix_card_for(s.taskchains.engine, task); is_fix {
				rationale = fix.sentence
				if fix.error != "" {
					strings.write_string(&details, `,"launch_error":"`)
					contracts.write_json_string(&details, fix.error)
					strings.write_string(&details, `"`)
				}
			}
		}
	}
	strings.write_string(&details, `}`)

	return domain.Card{
		owner_user_id    = task.owner_user_id,
		title            = task.title,
		rationale        = rationale,
		scope            = domain.CARD_SCOPE_TASK,
		provider         = domain.CARD_PROVIDER_TASK_VALIDATION,
		kind             = domain.CARD_KIND_TASK,
		confidence       = 1.0,
		source_refs_json = strings.to_string(refs),
		operations_json  = strings.to_string(ops),
		guard_json       = strings.to_string(guard),
		action_refs_json = strings.to_string(action_refs),
		details_json     = strings.to_string(details),
		// User decision: a task's age is its updated_at.
		attention_since  = task.updated_at,
		// A new state, attention kind, block or attempt reactivates the card.
		source_marker    = attention_compact_task_marker(fmt.tprintf("v2|%s|%s|%s|%d|%s", state, attention, task.blocked_on_json, task.attempt_no, task.updated_at)),
	}
}

// Guard and reconciliation markers must not copy blocked_on (which can
// contain a complete structured ask). Compare old markers by their digest
// so upgrading does not reopen a decision.
attention_compact_task_marker :: proc(marker: string) -> string {
	// Retention uses the source timestamp to conservatively keep a user
	// decision when a temporary state change could restore the same card.
	last := strings.last_index_byte(marker, '|')
	return fmt.tprintf("v3|%s|%s", auth_service.sha256_hex(marker), marker[last+1:])
}

// attention_current_marker brings a stored task marker to the current format.
attention_current_marker :: proc(marker: string) -> string {
	return attention_compact_task_marker(marker) if strings.has_prefix(marker, "v2|") else marker
}

// attention_block_id identifies one block: a hash of the task's blocked_on
// JSON, which carries the block's since_ms, kind and reason. A hold nested in it
// is not part of the block: holding a ticket asks the user nothing new.
attention_block_id :: proc(blocked_on_json: string) -> string {
	return fmt.tprintf("%08x", hash.fnv32a(transmute([]u8)taskv2.blocked_on_without_hold(blocked_on_json)))
}

// attention_task_holder: the instance that worked the task — the live work
// lease holder, else the holder of the latest lease of any kind.
attention_task_holder :: proc(s: ^Card_Service, task: domain.Task) -> string {
	if s.taskchains == nil || s.taskchains.repo == nil do return ""
	leases, err := iface.taskchain_list_leases_by_task(s.taskchains.repo, task.task_id)
	if err.code != .None do return ""
	for l in leases do if l.kind == domain.LEASE_KIND_WORK && l.holder_instance_id != "" do return l.holder_instance_id
	if s.taskchains.engine == nil do return ""
	return taskv2.last_attempt_holder(s.taskchains.engine, task)
}

// Store no submission or plan text on the card. Legacy blocked questions
// retain their existing excerpt until their rendering path is retired.
attention_task_excerpt :: proc(s: ^Card_Service, task: domain.Task, kind: taskv2.User_Attention, holder: string) -> (author, body, at: string) {
	if kind != .Blocked do return "", "", ""
	if jsonx.has_key(task.blocked_on_json, "user_ask", true) do return "", "", ""
	reason := jsonx.extract_string(task.blocked_on_json, "reason", "", true, context.temp_allocator)
	if reason == "merge_conflict" do reason = "The finished branch did not merge."
	// A code of the hub, not text: the rationale already says it in words.
	if reason == taskv2.RECOVERY_ESCALATED do reason = ""
	if reason == "" do return "", "", ""
	return attention_instance_name(s, holder), reason, task.updated_at
}

attention_instance_name :: proc(s: ^Card_Service, agent_instance_id: string) -> string {
	if agent_instance_id == "" || s.taskchains == nil || s.taskchains.agents == nil do return ""
	inst, ok, _ := iface.agent_get_instance(s.taskchains.agents, agent_instance_id)
	if !ok do return ""
	return inst.display_name
}

// ---------------------------------------------------------------------------
// message_options

project_message_card :: proc(s: ^Card_Service, owner: domain.User_ID, agent_instance_id: string) -> (bool, domain.Domain_Error) {
	if s == nil || s.attention_repo == nil || s.cards == nil do return true, domain.Domain_Error{}
	if agent_instance_id == "" do return true, domain.Domain_Error{}
	return project_attention_in_uow(s, owner, string(agent_instance_id), .Message)
}

project_message_card_locked :: proc(s: ^Card_Service, owner: domain.User_ID, agent_instance_id: string, uow: ^iface.Unit_Of_Work) -> (bool, domain.Domain_Error) {
	msg, found, other_unread, err := iface.attention_latest_actionable_message(s.attention_repo, owner, agent_instance_id)
	if err.code != .None do return false, err
	if found {
		archived, chain_err := question_hidden_by_archive(s, msg)
		if chain_err.code != .None do return false, chain_err
		found = !archived
	}
	desired: domain.Card
	if found do desired = build_message_card(s, msg, other_unread)
	return apply_attention_projection(s, owner, attention_message_card_id(agent_instance_id), desired, found, uow)
}

build_message_card :: proc(s: ^Card_Service, msg: domain.Chat_Message, other_unread: int) -> domain.Card {
	refs := strings.builder_make(context.temp_allocator)
	strings.write_string(&refs, `[{"type":"message","id":"`)
	contracts.write_json_string(&refs, msg.message_id)
	strings.write_string(&refs, `"}]`)

	action_refs := strings.builder_make(context.temp_allocator)
	strings.write_string(&action_refs, `{"conversation_id":"`)
	contracts.write_json_string(&action_refs, msg.conversation_id)
	strings.write_string(&action_refs, `","agent_instance_id":"`)
	contracts.write_json_string(&action_refs, msg.sender_agent_instance_id)
	strings.write_string(&action_refs, `","message_id":"`)
	contracts.write_json_string(&action_refs, msg.message_id)
	strings.write_string(&action_refs, `"}`)

	details := strings.builder_make(context.temp_allocator)
	strings.write_string(&details, `{"excerpt":{"author_name":"`)
	contracts.write_json_string(&details, attention_instance_name(s, msg.sender_agent_instance_id))
	strings.write_string(&details, `","body":"`)
	if msg.message_type != "multi_question" do contracts.write_json_string(&details, msg.body)
	strings.write_string(&details, `","at":"`)
	contracts.write_json_string(&details, msg.created_at)
	strings.write_string(&details, `"},"options":`)
	write_message_options(&details, msg.metadata_json)
	strings.write_string(&details, `,"other_unread":`)
	strings.write_int(&details, other_unread)
	strings.write_byte(&details, '}')

	return domain.Card{
		owner_user_id    = msg.owner_user_id,
		title            = "Answer the agent" if msg.message_type == "multi_question" else msg.body,
		rationale        = "Waiting on your reply",
		scope            = domain.CARD_SCOPE_AGENT,
		provider         = domain.CARD_PROVIDER_MESSAGE_OPTIONS,
		kind             = domain.CARD_KIND_MESSAGE,
		confidence       = 1.0,
		source_refs_json = strings.to_string(refs),
		operations_json  = "[]",
		guard_json       = "{}",
		action_refs_json = strings.to_string(action_refs),
		details_json     = strings.to_string(details),
		attention_since  = msg.created_at,
		source_marker    = msg.message_id,
	}
}

// write_message_options copies metadata.options as a JSON array of strings.
// Non-string entries are skipped; the option text itself is plain UI text.
write_message_options :: proc(b: ^strings.Builder, metadata_json: string) {
	strings.write_byte(b, '[')
	defer strings.write_byte(b, ']')
	val, err := json.parse_string(metadata_json, allocator = context.temp_allocator)
	if err != .None do return
	obj, is_obj := val.(json.Object)
	if !is_obj do return
	arr, is_arr := obj["options"].(json.Array)
	if !is_arr do return
	n := 0
	for item in arr {
		text, is_str := item.(json.String)
		if !is_str do continue
		if n > 0 do strings.write_byte(b, ',')
		strings.write_byte(b, '"')
		contracts.write_json_string(b, string(text))
		strings.write_byte(b, '"')
		n += 1
	}
}

// ---------------------------------------------------------------------------
// memory_proposal

// memory_awaits_user: a proposal still pending and not past its expiry.
memory_awaits_user :: proc(m: domain.Memory, now: string) -> bool {
	return m.status == "pending" && (m.expires_at == "" || m.expires_at > now)
}

project_memory_card :: proc(s: ^Card_Service, owner: domain.User_ID, memory_id: string, live := false) -> (bool, domain.Domain_Error) {
	if s == nil || s.attention_repo == nil || s.cards == nil do return true, domain.Domain_Error{}
	if memory_id == "" do return true, domain.Domain_Error{}
	if s.content == nil || s.content.content == nil do return false, domain.domain_error(.Internal_Error, "content repository is not configured")
	return project_attention_in_uow(s, owner, string(memory_id), .Memory, live)
}

project_memory_card_locked :: proc(s: ^Card_Service, owner: domain.User_ID, memory_id: string, uow: ^iface.Unit_Of_Work, live := false) -> (bool, domain.Domain_Error) {
	m, found, get_err := iface.content_get_memory(s.content.content, memory_id)
	// As for tasks: only a definite "no such memory" may retire a card.
	if !found && get_err.code != .Not_Found do return false, get_err
	qualifies := found && m.owner_user_id == owner && memory_awaits_user(m, platform.clock_now(s.clock))
	desired: domain.Card
	if qualifies do desired = build_memory_card(s, m)
	return apply_attention_projection(s, owner, attention_memory_card_id(memory_id), desired, qualifies, uow, live)
}

build_memory_card :: proc(s: ^Card_Service, m: domain.Memory) -> domain.Card {
	ops := strings.builder_make(context.temp_allocator)
	strings.write_string(&ops, `[{"op":"memory.approve","label":"`)
	if m.supersedes != "" {
		contracts.write_json_string(&ops, fmt.tprintf("Approve and supersede %s", m.supersedes))
	} else {
		strings.write_string(&ops, "Approve")
	}
	strings.write_string(&ops, `","args":{"memory_id":"`)
	contracts.write_json_string(&ops, m.memory_id)
	strings.write_string(&ops, `"}}]`)

	guard := strings.builder_make(context.temp_allocator)
	strings.write_string(&guard, `{"memory_proposal_id":"`)
	contracts.write_json_string(&guard, m.memory_id)
	strings.write_string(&guard, `","expected_status":"pending"}`)

	refs := strings.builder_make(context.temp_allocator)
	strings.write_string(&refs, `[{"type":"memory","id":"`)
	contracts.write_json_string(&refs, m.memory_id)
	strings.write_string(&refs, `"}]`)

	action_refs := strings.builder_make(context.temp_allocator)
	strings.write_string(&action_refs, `{"memory_id":"`)
	contracts.write_json_string(&action_refs, m.memory_id)
	strings.write_string(&action_refs, `","agent_instance_id":"`)
	contracts.write_json_string(&action_refs, m.proposed_by_instance_id)
	strings.write_string(&action_refs, `","chain_id":"`)
	contracts.write_json_string(&action_refs, m.proposed_in_chain_id)
	strings.write_string(&action_refs, `"}`)

	// details: what the deck renders. Title/description/body may be vault
	// ciphertext and are copied verbatim (the client decrypts); the scope lists
	// are ids, named at read time by the attention API.
	details := strings.builder_make(context.temp_allocator)
	strings.write_string(&details, `{"type":"`)
	contracts.write_json_string(&details, domain.memory_type_string(m.type))
	strings.write_string(&details, `","title":"`)
	contracts.write_json_string(&details, m.title)
	strings.write_string(&details, `","description":"`)
	contracts.write_json_string(&details, m.description)
	strings.write_string(&details, `","body":"`)
	contracts.write_json_string(&details, m.body)
	strings.write_string(&details, `","expires_at":"`)
	contracts.write_json_string(&details, m.expires_at)
	strings.write_string(&details, `","supersedes":"`)
	contracts.write_json_string(&details, m.supersedes)
	strings.write_string(&details, `","proposer_name":"`)
	contracts.write_json_string(&details, attention_instance_name(s, m.proposed_by_instance_id))
	strings.write_string(&details, `","legacy_scope":`)
	strings.write_string(&details, "true" if content.memory_scope_is_legacy(m) else "false")
	strings.write_string(&details, `,"project_ids":`)
	project_ids := make([]string, len(m.project_ids), context.temp_allocator)
	for p, i in m.project_ids do project_ids[i] = string(p)
	write_json_string_list(&details, project_ids)
	strings.write_string(&details, `,"template_ids":`)
	write_json_string_list(&details, m.template_ids)
	strings.write_string(&details, `,"agent_ids":`)
	write_json_string_list(&details, m.agent_ids)
	strings.write_byte(&details, '}')

	return domain.Card{
		owner_user_id    = m.owner_user_id,
		title            = m.title,
		rationale        = "Waiting on your approval",
		scope            = domain.CARD_SCOPE_MEMORY,
		provider         = domain.CARD_PROVIDER_MEMORY_PROPOSAL,
		kind             = domain.CARD_KIND_MEMORY,
		confidence       = 1.0,
		source_refs_json = strings.to_string(refs),
		operations_json  = strings.to_string(ops),
		guard_json       = strings.to_string(guard),
		action_refs_json = strings.to_string(action_refs),
		details_json     = strings.to_string(details),
		attention_since  = m.created_at,
		// An edit (updated_at) or a new expiry is a new state: it re-opens a
		// decided card, like a new review round on a task.
		source_marker    = fmt.tprintf("%s|%s|%s", m.status, m.updated_at, m.expires_at),
	}
}

write_json_string_list :: proc(b: ^strings.Builder, values: []string) {
	strings.write_byte(b, '[')
	n := 0
	for v in values {
		if v == "" do continue
		if n > 0 do strings.write_byte(b, ',')
		strings.write_byte(b, '"')
		contracts.write_json_string(b, v)
		strings.write_byte(b, '"')
		n += 1
	}
	strings.write_byte(b, ']')
}

// ---------------------------------------------------------------------------
// shared write path

// apply_attention_projection reconciles the stored card cid with the source:
// desired is the card the current source implies (ignored when !qualifies).
// The caller holds projector_mutex.
apply_attention_projection :: proc(s: ^Card_Service, owner: domain.User_ID, cid: domain.Card_ID, desired: domain.Card, qualifies: bool, uow: ^iface.Unit_Of_Work = nil, live := false) -> (bool, domain.Domain_Error) {
	for _ in 0 ..< ATTENTION_CAS_ATTEMPTS {
		now := platform.clock_now(s.clock)
		existing, exists, get_err := iface.card_get(s.cards, cid)
		if !exists && get_err.code != .Not_Found do return false, get_err
		if exists && existing.owner_user_id != owner {
			return false, domain.domain_error(.Forbidden, "attention card belongs to another owner")
		}
		if !exists {
			if !qualifies do return true, domain.Domain_Error{}
			card := desired
			card.card_id = cid
			card.owner_user_id = owner
			card.status = domain.CARD_STATUS_PENDING
			card.created_at = now
			card.updated_at = now
			inserted, err := iface.attention_card_insert_if_absent(s.attention_repo, card)
			if err.code != .None do return false, err
			if inserted {
				notify_projection_changed(s, uow, owner, card.kind, cid, projected_card_arrival({}, card, live))
				return true, domain.Domain_Error{}
			}
			continue // someone inserted it first: re-read and reconcile
		}
		// A Fix clears the source block to allow dispatch. Keep its existing
		// card in Assigned until submission, stop or Take back closes the receipt.
		if a, open, err := attention_lookup_assignment(s, owner, existing); err.code != .None {
			return false, err
		} else if open && a.fix && a.status == "assigned" {
			work, found, err := iface.taskchain_get_task(s.taskchains.repo, a.work_task_id)
			if !found && err.code != .Not_Found do return false, err
			if found && !domain.task_state_is_terminal(work.state) do return true, {}
		}
		next, write := next_attention_card_state(existing, desired, qualifies, now)
		if !write do return true, domain.Domain_Error{}
		changed, err := iface.attention_card_compare_and_set(s.attention_repo, next, existing.status, existing.source_marker)
		if err.code != .None do return false, err
		if changed {
			notify_projection_changed(s, uow, owner, next.kind, cid, projected_card_arrival(existing, next, live))
			return true, domain.Domain_Error{}
		}
	}
	return false, domain.domain_error(.Conflict, "attention card kept changing during projection")
}

// next_attention_card_state applies the precedence rules (see the file header).
// write=false means the stored card already reflects the source.
next_attention_card_state :: proc(existing, desired: domain.Card, qualifies: bool, now: string) -> (domain.Card, bool) {
	if !qualifies {
		if existing.status != domain.CARD_STATUS_PENDING do return {}, false
		n := existing
		n.status = domain.CARD_STATUS_RESOLVED
		n.updated_at = now
		return n, true
	}

	n := desired
	n.card_id = existing.card_id
	n.owner_user_id = existing.owner_user_id
	n.project_id = existing.project_id
	n.created_at = existing.created_at
	n.ttl_at = "" // source-backed: the source decides its lifetime
	old_marker := existing.source_marker
	if desired.provider == domain.CARD_PROVIDER_TASK_VALIDATION && strings.has_prefix(desired.source_marker, "v3|") {
		old_marker = attention_current_marker(old_marker)
	}
	marker_changed := old_marker != desired.source_marker
	if !carry_discarded(existing, &n) {
		switch existing.status {
		case domain.CARD_STATUS_ACCEPTED, domain.CARD_STATUS_REJECTED:
			n.status = domain.CARD_STATUS_PENDING if marker_changed else existing.status
		case:
			// pending stays pending; resolved (or anything unknown) comes back.
			n.status = domain.CARD_STATUS_PENDING
		}
	}
	if !attention_card_differs(existing, n) do return {}, false
	n.updated_at = now
	return n, true
}

attention_card_differs :: proc(a, b: domain.Card) -> bool {
	return a.status != b.status || a.ttl_at != b.ttl_at ||
		a.title != b.title || a.rationale != b.rationale || a.scope != b.scope ||
		a.provider != b.provider || a.kind != b.kind ||
		a.source_refs_json != b.source_refs_json || a.operations_json != b.operations_json ||
		a.guard_json != b.guard_json || a.action_refs_json != b.action_refs_json ||
		a.details_json != b.details_json || a.attention_since != b.attention_since ||
		a.source_marker != b.source_marker
}

// Task and placement rows reuse IDs across distinct requests. Ignore edits
// to the same request, dismissals, and every read/repair projection. Standalone
// chat questions are announced at actual message creation, not by the projector.
projected_card_arrival :: proc(before, after: domain.Card, live: bool) -> events.Attention_Card_Arrival {
	if !live || after.status != domain.CARD_STATUS_PENDING do return {}
	key := ""
	if after.kind == domain.CARD_KIND_TASK {
		key = attention_request_key(after)
		if before.status == domain.CARD_STATUS_PENDING && attention_request_key(before) == key do return {}
	} else if before.card_id != "" do return {}
	message_id := attention_json_field(after.action_refs_json, "message_id")
	ask := message_id != "" || attention_json_field(after.details_json, "badge") == "question"
	return {("request_answer" if ask else "other"), key, message_id}
}

notify_card_changed :: proc(s: ^Card_Service, owner: domain.User_ID, kind: string, card_id: domain.Card_ID, arrival: events.Attention_Card_Arrival = {}) {
	if s == nil do return
	hook := s.card_changed
	if arrival.kind != "" && hook.arrived != nil {
		hook.arrived(hook.ctx, string(owner), kind, string(card_id), arrival)
	} else if hook.changed != nil {
		hook.changed(hook.ctx, string(owner), kind, string(card_id))
	}
}

// ---------------------------------------------------------------------------
// reconciliation

Attention_Reconcile_Stats :: struct {
	owners:    int,
	projected: int,
	failed:    int, // failed projections AND failed source/card queries
	// What failed last, for the reaper's log line. A string LITERAL plus the
	// error code only: the sweep frees its allocations per owner, so an error
	// message would dangle by the time the caller logs it.
	last_failure:      string,
	last_failure_code: domain.Error_Code,
}

ATTENTION_MARKS_PAGE :: 200

// reconcile_attention_changed re-projects only sources marked as changed (the
// marks a lost notification or a failed projection left behind) and proposals
// that expired. Its cost follows changes, not the number of cards or sources.
reconcile_attention_changed :: proc(s: ^Card_Service) -> Attention_Reconcile_Stats {
	stats: Attention_Reconcile_Stats
	if s == nil || s.attention_repo == nil do return stats
	page_arena, cursor_arena: virtual.Arena
	if virtual.arena_init_growing(&page_arena) != nil || virtual.arena_init_growing(&cursor_arena) != nil {
		virtual.arena_destroy(&page_arena)
		reconcile_failed(&stats, "sweep arena", {})
		return stats
	}
	defer virtual.arena_destroy(&page_arena)
	defer virtual.arena_destroy(&cursor_arena)
	context.allocator = virtual.arena_allocator(&page_arena)
	context.temp_allocator = context.allocator

	// Paging moves past a source that keeps failing; it is retried next time.
	after: iface.Attention_Source_Mark
	for {
		marks, err := iface.attention_list_marks(s.attention_repo, after, ATTENTION_MARKS_PAGE)
		if err.code != .None {
			reconcile_failed(&stats, "list changed sources", err)
			break
		}
		reproject_sources(s, marks, &stats)
		if len(marks) < ATTENTION_MARKS_PAGE do break
		last := marks[len(marks) - 1]
		virtual.arena_free_all(&cursor_arena)
		keep := virtual.arena_allocator(&cursor_arena)
		after = {domain.User_ID(strings.clone(string(last.owner), keep)), strings.clone(last.kind, keep), strings.clone(last.id, keep)}
		virtual.arena_free_all(&page_arena)
	}
	virtual.arena_free_all(&page_arena)
	expired, exp_err := iface.attention_list_expired_memories(s.attention_repo, platform.clock_now(s.clock))
	if exp_err.code != .None {
		reconcile_failed(&stats, "list expired proposals", exp_err)
	} else {
		reproject_sources(s, expired, &stats)
	}
	return stats
}

@(private = "file")
reproject_sources :: proc(s: ^Card_Service, sources: []iface.Attention_Source_Mark, stats: ^Attention_Reconcile_Stats) {
	for m in sources {
		ok: bool
		err: domain.Domain_Error
		switch m.kind {
		case contracts.ATTENTION_SOURCE_TASK:          ok, err = project_task_card(s, m.owner, domain.Task_ID(m.id))
		case contracts.ATTENTION_SOURCE_AGENT_MESSAGE: ok, err = project_message_card(s, m.owner, m.id)
		case contracts.ATTENTION_SOURCE_MEMORY:        ok, err = project_memory_card(s, m.owner, m.id)
		}
		if ok {
			stats.projected += 1
		} else {
			reconcile_failed(stats, "projection", err)
		}
	}
}

// what is always a literal: it outlives the sweep's arena.
@(private = "file")
reconcile_failed :: proc(stats: ^Attention_Reconcile_Stats, what: string, err: domain.Domain_Error) {
	stats.failed += 1
	stats.last_failure = what
	stats.last_failure_code = err.code
}

// reconcile_attention is the full check: every source that currently qualifies,
// for every owner (creating missing cards), and every live card (retiring stale
// ones). Run at hub startup and daily, for what no mark covers.
reconcile_attention :: proc(s: ^Card_Service) -> Attention_Reconcile_Stats {
	stats: Attention_Reconcile_Stats
	if s == nil || s.attention_repo == nil do return stats
	// The sweep makes many short-lived allocations on a long-lived thread. Give
	// it a private growing arena (as both allocator and temp allocator), reset
	// after each owner and destroyed at the end, so a sweep leaks nothing and
	// never frees memory that belongs to its caller's temp allocator.
	sweep_arena: virtual.Arena
	if virtual.arena_init_growing(&sweep_arena) != nil {
		reconcile_failed(&stats, "sweep arena", {})
		return stats
	}
	defer virtual.arena_destroy(&sweep_arena)
	context.allocator = virtual.arena_allocator(&sweep_arena)
	context.temp_allocator = context.allocator

	owners_tmp, err := iface.attention_list_owners(s.attention_repo)
	if err.code != .None {
		reconcile_failed(&stats, "list owners", err)
		return stats
	}
	owners := make([]string, len(owners_tmp), runtime.heap_allocator())
	for o, i in owners_tmp do owners[i] = strings.clone(string(o), runtime.heap_allocator())
	defer {
		for o in owners do delete(o, runtime.heap_allocator())
		delete(owners, runtime.heap_allocator())
	}
	free_all(context.allocator)
	for owner in owners {
		stats.owners += 1
		reconcile_attention_owner(s, domain.User_ID(owner), &stats)
		free_all(context.allocator)
	}
	return stats
}

reconcile_attention_owner :: proc(s: ^Card_Service, owner: domain.User_ID, stats: ^Attention_Reconcile_Stats) {
	project_result :: proc(stats: ^Attention_Reconcile_Stats, ok: bool, err: domain.Domain_Error) {
		if ok {
			stats.projected += 1
		} else {
			reconcile_failed(stats, "projection", err)
		}
	}

	task_ids, task_err := iface.attention_list_validation_task_ids(s.attention_repo, owner)
	if task_err.code != .None {
		reconcile_failed(stats, "list validation tasks", task_err)
	} else {
		for id in task_ids {
			ok, err := project_task_card(s, owner, id)
			project_result(stats, ok, err)
		}
	}
	live_tasks, live_task_err := iface.attention_list_live_cards(s.attention_repo, owner, domain.CARD_PROVIDER_TASK_VALIDATION)
	if live_task_err.code != .None {
		reconcile_failed(stats, "list live task cards", live_task_err)
	} else {
		for c in live_tasks {
			id := string(c.card_id)
			if !strings.has_prefix(id, ATTENTION_TASK_CARD_PREFIX) do continue
			ok, err := project_task_card(s, owner, domain.Task_ID(id[len(ATTENTION_TASK_CARD_PREFIX):]))
			project_result(stats, ok, err)
		}
	}
	live_placements, placement_err := iface.attention_list_live_cards(s.attention_repo, owner, CARD_PROVIDER_TASK_PLACEMENT)
	if placement_err.code != .None {
		reconcile_failed(stats, "list placement cards", placement_err)
	} else {
		for c in live_placements {
			id := placement_task_id_from_card(c.card_id)
			if id == "" do continue
			ok, err := project_task_card(s, owner, id)
			project_result(stats, ok, err)
		}
	}

	instance_ids, inst_err := iface.attention_list_actionable_instance_ids(s.attention_repo, owner)
	if inst_err.code != .None {
		reconcile_failed(stats, "list actionable instances", inst_err)
	} else {
		for id in instance_ids {
			ok, err := project_message_card(s, owner, id)
			project_result(stats, ok, err)
		}
	}
	memory_ids, mem_err := iface.attention_list_pending_memory_ids(s.attention_repo, owner)
	if mem_err.code != .None {
		reconcile_failed(stats, "list pending memories", mem_err)
	} else {
		for id in memory_ids {
			ok, err := project_memory_card(s, owner, id)
			project_result(stats, ok, err)
		}
	}
	// Also retires expired proposals (the expiry itself writes nothing).
	live_mems, live_mem_err := iface.attention_list_live_cards(s.attention_repo, owner, domain.CARD_PROVIDER_MEMORY_PROPOSAL)
	if live_mem_err.code != .None {
		reconcile_failed(stats, "list live memory cards", live_mem_err)
	} else {
		for c in live_mems {
			id := string(c.card_id)
			if !strings.has_prefix(id, ATTENTION_MEMORY_CARD_PREFIX) do continue
			ok, err := project_memory_card(s, owner, id[len(ATTENTION_MEMORY_CARD_PREFIX):])
			project_result(stats, ok, err)
		}
	}

	live_msgs, live_msg_err := iface.attention_list_live_cards(s.attention_repo, owner, domain.CARD_PROVIDER_MESSAGE_OPTIONS)
	if live_msg_err.code != .None {
		reconcile_failed(stats, "list live message cards", live_msg_err)
	} else {
		for c in live_msgs {
			id := string(c.card_id)
			if !strings.has_prefix(id, ATTENTION_MESSAGE_CARD_PREFIX) do continue
			ok, err := project_message_card(s, owner, id[len(ATTENTION_MESSAGE_CARD_PREFIX):])
			project_result(stats, ok, err)
		}
	}
}
