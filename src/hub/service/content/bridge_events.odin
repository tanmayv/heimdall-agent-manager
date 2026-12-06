package content

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import events "odin_test:hub/service/events"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import vault "odin_test:lib/vault"

// Registry of event types a Bridge may send (REQ-TOPQ-4). Add an entry here
// and, when it emits, a matching actions EVENT_DESCRIPTORS entry so it can be
// an automation trigger (a test enforces the pair).
Bridge_Data_Kind :: enum { Id, Enum, Int, Bool, Vault_Token, Id_List }
Bridge_Owned :: enum { None, Chain, Task }

Bridge_Data_Key :: struct {
	key: string,
	kind: Bridge_Data_Kind,
	required: bool,
	values: []string, // Enum
	max_len: int,     // Id, Id_List items and Vault_Token; 0 = default
	max_items: int,   // Id_List; 0 = BRIDGE_EVENT_LIST_MAX
	owned: Bridge_Owned,
	// Kept for the apply hook but left out of the emitted event, e.g. data too
	// large for an automation snapshot.
	stored_only: bool,
}

// Runs inside the event's unit of work. A non-empty reason rejects the event
// and nothing is stored; err aborts it as internal_error.
Bridge_Event_Apply :: proc(uow: ^iface.Unit_Of_Work, owner, bridge_id: string, event: contracts.Bridge_Event) -> (reason: string, err: domain.Domain_Error)

Bridge_Event_Type :: struct {
	type, scope: string, // type starts with scope + "."
	entity_kinds: []string, // chain | task | bridge
	data_keys: []Bridge_Data_Key,
	emit: bool,
	daily_cap: int, // per owner and type; 0 = no cap
	apply: Bridge_Event_Apply,
}

// BRIDGE_EVENT_TYPES (the registry) is in knowledge_check_events.odin.

BRIDGE_EVENT_ID_MAX :: 128
BRIDGE_EVENT_TOKEN_MAX :: 4096
BRIDGE_EVENT_LIST_MAX :: 64

bridge_event_type_find :: proc(types: []Bridge_Event_Type, name: string) -> (^Bridge_Event_Type, bool) {
	for &t in types do if t.type == name do return &t, true
	return nil, false
}

// Ids end up in NATS subjects: no dots, wildcards or whitespace.
bridge_event_id_ok :: proc(value: string, max_len := BRIDGE_EVENT_ID_MAX) -> bool {
	if len(value) == 0 || len(value) > max_len do return false
	for c in transmute([]u8)value {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == ':'
		if !ok do return false
	}
	return true
}

// Stateless checks; ownership needs the unit of work.
bridge_event_validate :: proc(t: ^Bridge_Event_Type, event: contracts.Bridge_Event) -> bool {
	if !bridge_event_id_ok(event.idempotency_key, 200) || !bridge_event_id_ok(event.entity.id) do return false
	if len(event.occurred_at) > 40 do return false
	kind_ok := false
	for k in t.entity_kinds do kind_ok = kind_ok || k == event.entity.kind
	if !kind_ok do return false
	object, is_object := event.data.(json.Object)
	if !is_object && event.data != nil do return false
	for key, value in object {
		decl: ^Bridge_Data_Key
		for &d in t.data_keys do if d.key == key do decl = &d
		if decl == nil || !bridge_event_value_ok(decl, value) do return false
	}
	for d in t.data_keys do if d.required && !(d.key in object) do return false
	return true
}

@(private = "file")
bridge_event_value_ok :: proc(d: ^Bridge_Data_Key, value: json.Value) -> bool {
	switch d.kind {
	case .Id:
		s, ok := value.(json.String)
		return ok && bridge_event_id_ok(string(s), d.max_len if d.max_len > 0 else BRIDGE_EVENT_ID_MAX)
	case .Enum:
		s, ok := value.(json.String)
		if !ok do return false
		for v in d.values do if v == string(s) do return true
		return false
	case .Int:
		#partial switch n in value {
		case json.Integer: return true
		case json.Float: return math.trunc(f64(n)) == f64(n) && abs(f64(n)) < 1e15
		}
		return false
	case .Bool:
		_, ok := value.(json.Boolean)
		return ok
	case .Vault_Token:
		s, ok := value.(json.String)
		return ok && recall_completion_envelope(string(s), d.max_len if d.max_len > 0 else BRIDGE_EVENT_TOKEN_MAX)
	case .Id_List:
		items, ok := value.(json.Array)
		if !ok || len(items) > (d.max_items if d.max_items > 0 else BRIDGE_EVENT_LIST_MAX) do return false
		for item in items {
			s, is_string := item.(json.String)
			if !is_string || !bridge_event_id_ok(string(s), d.max_len if d.max_len > 0 else BRIDGE_EVENT_ID_MAX) do return false
		}
		return true
	}
	return false
}

@(private = "file")
bridge_event_owned :: proc(uow: ^iface.Unit_Of_Work, owner, bridge_id, kind, id: string) -> (bool, domain.Domain_Error) {
	switch kind {
	case "chain":
		chain, found, err := iface.taskchain_get_chain(&uow.repos.taskchains, domain.Task_Chain_ID(id))
		if err.code != .None && err.code != .Not_Found do return false, err
		return found && string(chain.owner_user_id) == owner, {}
	case "task":
		task, found, err := iface.taskchain_get_task(&uow.repos.taskchains, domain.Task_ID(id))
		if err.code != .None && err.code != .Not_Found do return false, err
		return found && string(task.owner_user_id) == owner, {}
	case "bridge":
		return id == bridge_id, {}
	}
	return false, {}
}

// One event, one transaction: ownership, receipt, daily cap, apply hook and
// outbox emit commit together or not at all. rate_ok is the caller's
// per-Bridge rate decision.
bridge_event_ingest :: proc(s: ^Content_Service, auth: contracts.Auth_Context, event: contracts.Bridge_Event, rate_ok := true, types := BRIDGE_EVENT_TYPES) -> contracts.Bridge_Event_Result {
	result := contracts.Bridge_Event_Result{status = "rejected"}
	if !recall_completion_bridge_auth(auth) {
		result.reason = "foreign_entity"
		return result
	}
	if !rate_ok {
		result.reason = "rate_limited"
		return result
	}
	t, known := bridge_event_type_find(types, event.type)
	if !known {
		result.reason = "unknown_type"
		return result
	}
	if !bridge_event_validate(t, event) {
		result.reason = "invalid_data"
		return result
	}
	result.reason = "internal_error"
	owner, bridge := auth.user_id, auth.bridge_id
	uow, begun, _ := iface.unit_of_work_begin(s.uow_factory)
	if !begun do return result
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)

	owned, owned_err := bridge_event_owned(&uow, owner, bridge, event.entity.kind, event.entity.id)
	if owned_err.code != .None do return result
	if object, _ := event.data.(json.Object); owned {
		for d in t.data_keys {
			if d.owned == .None || !(d.key in object) do continue
			id := string(object[d.key].(json.String))
			owned, owned_err = bridge_event_owned(&uow, owner, bridge, "chain" if d.owned == .Chain else "task", id)
			if owned_err.code != .None do return result
			if !owned do break
		}
	}
	if !owned {
		result.reason = "foreign_entity"
		return result
	}
	outbox := &uow.repos.event_outbox
	if outbox.bridge_receipt_insert == nil do return result
	now := platform.clock_now(s.clock)
	inserted, receipt_err := outbox.bridge_receipt_insert(outbox.ctx, owner, bridge, event.type, event.idempotency_key, now)
	if receipt_err.code != .None do return result
	if !inserted do return {status = "duplicate"}
	if t.daily_cap > 0 {
		parsed, parsed_ok := platform.parse_rfc3339_utc(now)
		if !parsed_ok do return result
		since := platform.format_rfc3339_utc(time.time_add(parsed, -24 * time.Hour))
		count, count_err := outbox.bridge_receipt_count_since(outbox.ctx, owner, event.type, since)
		if count_err.code != .None do return result
		if count > t.daily_cap {
			result.reason = "daily_cap"
			return result
		}
	}
	if t.apply != nil {
		reason, apply_err := t.apply(&uow, owner, bridge, event)
		if apply_err.code != .None do return result
		if reason != "" {
			result.reason = reason
			return result
		}
	}
	event_id := ""
	if t.emit {
		data := "{}"
		if object, is_object := event.data.(json.Object); is_object {
			public := make(json.Object, len(object), context.temp_allocator)
			for key, value in object {
				decl: ^Bridge_Data_Key
				for &d in t.data_keys do if d.key == key do decl = &d
				if decl == nil || !decl.stored_only do public[key] = value
			}
			encoded, encode_err := json.marshal(public, allocator = context.temp_allocator)
			if encode_err != nil do return result
			data = string(encoded)
		}
		emitted, emit_err := events.emit(outbox, s.clock, {
			owner = owner, type = event.type, class = "occurrence",
			entity_kind = event.entity.kind, entity_id = event.entity.id,
			subject = fmt.tprintf("ev.%s.%s.%s.%s", owner, t.scope, event.entity.id, strings.trim_prefix(event.type, strings.concatenate({t.scope, "."}, context.temp_allocator))),
			data = data, actor = fmt.tprintf("bridge:%s", bridge),
		})
		if emit_err.code != .None do return result
		event_id = emitted
	}
	committed, _ := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	if !committed do return result
	return {status = "accepted", event_id = event_id}
}
