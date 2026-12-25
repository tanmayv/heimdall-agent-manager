package eventinbox

// C9 (plan task_18f434cd09cee201 rev 2, §2 9.1): `ham-ctl agent sleep --wake-on
// <types> [--until <rfc3339>]`. The calling instance records what wakes it, then
// stops (stop_reason agent_sleep, a non-user stop). While it sleeps it is never
// nudged as running: its events stay pending. Once its process has exited, an
// event of a listed type wakes it like a default wake-worthy event (Event_Wake);
// sleep_until wakes it from the reaper (agent.sweep_sleep_wakes). Any start that
// launches and any user stop clear the sleep (migration agent_sleep_001).
//
// Refusals, in this order (409):
//   holds_active_lease      the caller holds an active lease (a waiting claim is fine)
//   wake_on_not_subscribed  a listed type is delivered by none of the caller's
//                           subscriptions (role defaults and chain watches); sleep
//                           never creates one
//   wake_pending            an event of a listed type is already pending or
//                           unacknowledged for the caller

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import nats "odin_test:lib/nats"

// SLEEP_PENDING_SCAN_LIMIT bounds the stream messages read per subject when
// looking for a pending event of a listed type (as the notice scan does).
SLEEP_PENDING_SCAN_LIMIT :: 256

Sleep_Result :: struct {
	wake_on: []string, // temp-allocated
	until:   string,   // normalized RFC 3339 UTC, temp-allocated; "" = none
}

// notice_wake_decision: notice_wake_worthy's default table, plus, for a sleeping
// instance, any event whose type it listed.
notice_wake_decision :: proc(row: domain.Event_Subscription, obj: json.Object, target: domain.Event_Notice_Target) -> bool {
	if notice_wake_worthy(row, obj, target.is_bot) do return true
	return row.wake_policy == "catalog" && sleep_wake_listed(target.sleep_wake_on, notice_string(obj, "type"))
}

// sleep_wake_listed: typ is in the stored JSON array. Catalog types are plain
// dotted tokens, so the quoted form matches exactly one array element.
sleep_wake_listed :: proc(wake_on, typ: string) -> bool {
	if wake_on == "" || typ == "" do return false
	return strings.contains(wake_on, fmt.tprintf(`"%s"`, typ))
}

// subscription_covers_type: one of the row's filter subjects delivers events of
// catalog type typ. chain.X publishes on ev.<owner>.chain.<chain>.X and task.X on
// ev.<owner>.chain.<chain>.task.<task>.X; owner, chain and task match any value.
subscription_covers_type :: proc(filter_subjects, typ: string) -> bool {
	pattern: []string
	switch {
	case strings.has_prefix(typ, "chain."):
		pattern = []string{"ev", "*", "chain", "*", strings.trim_prefix(typ, "chain.")}
	case strings.has_prefix(typ, "task."):
		pattern = []string{"ev", "*", "chain", "*", "task", "*", strings.trim_prefix(typ, "task.")}
	case:
		return false
	}
	subjects: []string
	if json.unmarshal(transmute([]byte)filter_subjects, &subjects, allocator = context.temp_allocator) != nil do return false
	for subject in subjects {
		if subject_filter_covers(subject, pattern) do return true
	}
	return false
}

@(private = "file")
subject_filter_covers :: proc(filter: string, pattern: []string) -> bool {
	tokens := strings.split(filter, ".", context.temp_allocator)
	for token, i in tokens {
		if token == ">" do return i < len(pattern)
		if i >= len(pattern) do return false
		if token == "*" || pattern[i] == "*" do continue
		if token != pattern[i] do return false
	}
	return len(tokens) == len(pattern)
}

// sleep_parse validates and normalizes the request: 1+ catalog types (deduplicated,
// in the order given) and an optional future until at most 7 days ahead.
sleep_parse :: proc(input: contracts.Agent_Sleep_Input, now: time.Time) -> (result: Sleep_Result, err: domain.Domain_Error) {
	types := make([dynamic]string, 0, len(input.wake_on), context.temp_allocator)
	for raw in input.wake_on {
		typ := strings.trim_space(raw)
		if !contracts.event_catalog_type(typ) do return {}, domain.domain_error(.Validation_Failed, fmt.tprintf("--wake-on: %q is not a catalog event type", typ), `{"code":"invalid_wake_on"}`)
		seen := false
		for prior in types do if prior == typ do seen = true
		if !seen do append(&types, typ)
	}
	if len(types) == 0 do return {}, domain.domain_error(.Validation_Failed, "--wake-on needs at least one catalog event type", `{"code":"invalid_wake_on"}`)
	result.wake_on = types[:]
	if input.until == "" do return result, {}
	until, ok := platform.parse_rfc3339_utc(input.until)
	if !ok do return {}, domain.domain_error(.Validation_Failed, "--until must be an RFC 3339 time", `{"code":"invalid_until"}`)
	if time.diff(now, until) <= 0 do return {}, domain.domain_error(.Validation_Failed, "--until must be in the future", `{"code":"invalid_until"}`)
	if time.diff(now, until) > time.Duration(contracts.AGENT_SLEEP_MAX_DAYS) * 24 * time.Hour {
		return {}, domain.domain_error(.Validation_Failed, fmt.tprintf("--until must be at most %d days ahead", contracts.AGENT_SLEEP_MAX_DAYS), `{"code":"invalid_until"}`)
	}
	result.until = platform.format_rfc3339_utc(until)
	return result, {}
}

// sleep_refuse_in_uow applies refusals 1 and 2 to the caller's current rows.
// subscriptions transfers to the caller on success.
@(private = "file")
sleep_refuse_in_uow :: proc(uow: ^iface.Unit_Of_Work, owner, instance: string, types: []string) -> (subscriptions: []domain.Event_Subscription, err: domain.Domain_Error) {
	inst, found, read_err := iface.agent_get_instance(&uow.repos.agents, instance)
	defer domain.agent_instance_destroy(&inst)
	if read_err.code != .None && read_err.code != .Not_Found do return nil, read_err
	if !found || string(inst.owner_user_id) != owner do return nil, domain.domain_error(.Forbidden, "agent instance required")
	if inst.stopped_by != "" do return nil, domain.domain_error(.Conflict, "the instance was stopped by its owner", `{"code":"stopped_by_user"}`)
	if lease, held, _ := iface.taskchain_get_lease_by_holder(&uow.repos.taskchains, instance); held && lease.phase != domain.LEASE_PHASE_WAITING {
		return nil, domain.domain_error(.Conflict, fmt.tprintf("cannot sleep while holding an active lease on task %s: submit, hand off or block it first", lease.task_id), `{"code":"holds_active_lease"}`)
	}
	repo := uow.repos.event_subscriptions
	rows, list_err := repo.list(repo.ctx, owner, instance)
	if list_err.code != .None do return nil, list_err
	uncovered := make([dynamic]string, 0, len(types), context.temp_allocator)
	for typ in types {
		covered := false
		for row in rows do if subscription_covers_type(row.filter_subjects, typ) {covered = true; break}
		if !covered do append(&uncovered, typ)
	}
	if len(uncovered) > 0 {
		subscription_rows_destroy(rows)
		listed := strings.join(uncovered[:], ", ", context.temp_allocator)
		details, _ := json.marshal(struct {code: string, types: []string}{"wake_on_not_subscribed", uncovered[:]}, allocator = context.temp_allocator)
		return nil, domain.domain_error(.Conflict, fmt.tprintf("no event subscription of this instance delivers %s, so nothing would wake it: watch the chain first (ham-ctl events watch --chain <id>)", listed), string(details))
	}
	return rows, {}
}

@(private = "file")
sleep_refusals :: proc(s: ^Service, owner, instance: string, types: []string) -> ([]domain.Event_Subscription, domain.Domain_Error) {
	uow, began, err := iface.unit_of_work_begin(s.factory)
	if !began do return nil, err
	rows, refused := sleep_refuse_in_uow(&uow, owner, instance, types)
	if refused.code != .None {iface.unit_of_work_rollback(&uow); return nil, refused}
	committed, commit_err := iface.unit_of_work_commit(&uow)
	if !committed {subscription_rows_destroy(rows); return nil, commit_err}
	return rows, {}
}

// sleep_pending_types lists the listed types with an event pending (not yet
// fetched) or delivered and unacknowledged on one of rows' consumers. Stale
// (resolved) events never reach the agent and do not count. No unit of work is
// open across a NATS request.
@(private = "file")
sleep_pending_types :: proc(s: ^Service, owner, instance: string, rows: []domain.Event_Subscription, types: []string) -> (pending: []string, err: domain.Domain_Error) {
	found := make([dynamic]string, 0, len(types), context.temp_allocator)
	note :: proc(s: ^Service, owner: string, row: domain.Event_Subscription, types: []string, found: ^[dynamic]string, msg: ^nats.Message) -> domain.Domain_Error {
		value, parse_err := json.parse(nats.message_data(msg), parse_integers = true)
		defer json.destroy_value(value)
		if parse_err != nil do return {}
		obj, _ := value.(json.Object)
		typ := notice_string(obj, "type")
		if notice_string(obj, "owner_user_id") != owner || catalog_chain(obj) != row.chain_id do return {}
		listed := false
		for t in types do if t == typ do listed = true
		if !listed do return {}
		for prior in found do if prior == typ do return {}
		generation, _ := obj["topic_generation"].(json.Integer)
		stale, stale_err := is_stale(s, owner, notice_string(obj, "topic_key"), i64(generation))
		if stale_err.code != .None do return stale_err
		if !stale do append(found, strings.clone(typ, context.temp_allocator))
		return {}
	}
	conn, nerr := nats.connect(s.options)
	if nerr.status != 0 do return nil, unavailable()
	defer nats.destroy(conn)
	for row in rows {
		state, state_err := nats.consumer_state(conn, "HEIM_EVENTS", row.consumer_name)
		if state_err.jetstream == JS_CONSUMER_NOT_FOUND do continue // never provisioned: nothing delivered or pending
		if state_err.status != 0 do return nil, unavailable()
		if state.pending > 0 {
			subjects: []string
			if json.unmarshal(transmute([]byte)row.filter_subjects, &subjects, allocator = context.temp_allocator) != nil do continue
			for subject in subjects {
				cursor := state.delivered + 1
				for _ in 0 ..< SLEEP_PENDING_SCAN_LIMIT {
					msg, sequence, next_err := nats.stream_next(conn, "HEIM_EVENTS", subject, cursor)
					if next_err.status == NATS_NOT_FOUND do break
					if next_err.status != 0 do return nil, unavailable()
					cursor = sequence + 1
					note_err := note(s, owner, row, types, &found, msg)
					nats.message_destroy(msg)
					if note_err.code != .None do return nil, note_err
				}
			}
		}
		if state.ack_pending == 0 do continue
		uow, began, begin_err := iface.unit_of_work_begin(s.factory)
		if !began do return nil, begin_err
		repo := uow.repos.event_subscriptions
		unacked, due_err := repo.due_deliveries(repo.ctx, owner, instance, row.subscription_id, "9999")
		if due_err.code != .None {iface.unit_of_work_rollback(&uow); return nil, due_err}
		if committed, commit_err := iface.unit_of_work_commit(&uow); !committed {delivery_rows_destroy(unacked); return nil, commit_err}
		for delivery in unacked {
			msg, get_err := nats.stream_get(conn, "HEIM_EVENTS", u64(delivery.stream_sequence))
			if get_err.jetstream == 10037 do continue // no longer in the stream
			if get_err.status != 0 {delivery_rows_destroy(unacked); return nil, unavailable()}
			note_err := note(s, owner, row, types, &found, msg)
			nats.message_destroy(msg)
			if note_err.code != .None {delivery_rows_destroy(unacked); return nil, note_err}
		}
		delivery_rows_destroy(unacked)
	}
	return found[:], {}
}

// sleep runs the refusals, records the sleep in one unit of work with the final
// refusal checks, then stops the caller through Service.sleep_stop (outside any
// unit of work). A failed stop withdraws the sleep it recorded.
sleep :: proc(s: ^Service, owner, instance: string, input: contracts.Agent_Sleep_Input, now := time.Time{}) -> (result: Sleep_Result, err: domain.Domain_Error) {
	if owner == "" || instance == "" do return {}, domain.domain_error(.Forbidden, "agent instance required")
	now := now
	if now == {} do now = time.now()
	result, err = sleep_parse(input, now)
	if err.code != .None do return {}, err
	types := result.wake_on
	// Refusals 1 and 2 first, so a caller that must not sleep hears why without
	// a NATS round trip; then the pending scan; then all three again, in order,
	// in the unit of work that records the sleep.
	rows, refused := sleep_refusals(s, owner, instance, types)
	if refused.code != .None do return {}, refused
	pending, scan_err := sleep_pending_types(s, owner, instance, rows, types)
	subscription_rows_destroy(rows)
	if scan_err.code != .None do return {}, scan_err
	encoded, _ := json.marshal(types, allocator = context.temp_allocator)
	wake_on := string(encoded)
	uow, began, begin_err := iface.unit_of_work_begin(s.factory)
	if !began do return {}, begin_err
	current, recheck := sleep_refuse_in_uow(&uow, owner, instance, types)
	subscription_rows_destroy(current)
	if recheck.code == .None && len(pending) > 0 {
		listed := strings.join(pending, ", ", context.temp_allocator)
		details, _ := json.marshal(struct {code: string, types: []string}{"wake_pending", pending}, allocator = context.temp_allocator)
		recheck = domain.domain_error(.Conflict, fmt.tprintf("an event of type %s is already waiting for this instance: handle it first (ham-ctl events next)", listed), string(details))
	}
	if recheck.code != .None {iface.unit_of_work_rollback(&uow); return {}, recheck}
	recorded, record_err := iface.agent_set_sleep(&uow.repos.agents, instance, wake_on, result.until)
	if !recorded {
		iface.unit_of_work_rollback(&uow)
		if record_err.code == .None do record_err = domain.domain_error(.Not_Found, "agent instance not found")
		return {}, record_err
	}
	if committed, commit_err := iface.unit_of_work_commit(&uow); !committed do return {}, commit_err
	stop_err := domain.domain_error(.Internal_Error, "agent sleep cannot stop the instance")
	if s.sleep_stop != nil do stop_err = s.sleep_stop(s.notice_ctx, owner, instance)
	if stop_err.code != .None {
		sleep_withdraw(s, instance, wake_on, result.until)
		return {}, stop_err
	}
	return result, {}
}

@(private = "file")
sleep_withdraw :: proc(s: ^Service, instance, wake_on, until: string) {
	uow, began, _ := iface.unit_of_work_begin(s.factory)
	if !began do return
	if _, err := iface.agent_clear_sleep_if(&uow.repos.agents, instance, wake_on, until); err.code != .None {
		iface.unit_of_work_rollback(&uow)
		return
	}
	_, _ = iface.unit_of_work_commit(&uow)
}
