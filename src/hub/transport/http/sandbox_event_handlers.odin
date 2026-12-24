package http

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import agent_service "odin_test:hub/service/agent"
import sandbox_events_service "odin_test:hub/service/sandbox_events"

Sandbox_Event_Frame_Stats :: struct {
	accepted, rejected: int,
}

// bridge_apply_sandbox_event_frame validates a sandbox_event frame and enqueues
// its entries (docs/specs/sandboxed-agents.md §5.10). bridge_id comes from the
// authenticated socket, never from the payload. An entry with an unknown kind,
// no instance, or a plaintext detail is rejected: human content reaches the hub
// only sealed.
bridge_apply_sandbox_event_frame :: proc(svc: ^sandbox_events_service.Service, bridge_id, text: string, now_ms: i64 = 0) -> (stats: Sandbox_Event_Frame_Stats) {
	if svc == nil || len(text) > contracts.SANDBOX_EVENT_MAX_FRAME_BYTES do return
	context.allocator = runtime.heap_allocator()
	received := now_ms if now_ms > 0 else time.to_unix_nanoseconds(time.now()) / 1_000_000
	raw, found, balanced := stats_raw_container(text, "entries", '[', ']')
	if !found || !balanced do return
	rest := raw
	for {
		item, ok := stats_next_object(&rest)
		if !ok do break
		if stats.accepted + stats.rejected >= contracts.SANDBOX_EVENT_MAX_ENTRIES do break
		ta := context.temp_allocator
		kind := json_string(item, "kind", ta)
		instance := json_string(item, "agent_instance_id", ta)
		detail := json_string(item, "detail", ta)
		decision := json_string(item, "decision", ta)
		chain_id := json_string(item, "chain_id", ta)
		project_id := json_string(item, "project_id", ta)
		// Only the sealed detail may carry human content: decision is a fixed
		// vocabulary and the ids are opaque ids (review: no plaintext side channel).
		if !domain.sandbox_event_kind_valid(kind) || !domain.sandbox_event_id_valid(instance, false) ||
		   !domain.sandbox_event_decision_valid(decision) || !domain.sandbox_event_id_valid(chain_id) || !domain.sandbox_event_id_valid(project_id) ||
		   !domain.sandbox_event_detail_acceptable(detail) || len(detail) > 16 * 1024 {
			stats.rejected += 1
			continue
		}
		ts := i64(json_int(item, "ts_ms", 0))
		if ts <= 0 || ts > received + 60_000 do ts = received
		ev := domain.Sandbox_Event{
			bridge_id = strings.clone(bridge_id), agent_instance_id = strings.clone(instance),
			chain_id = strings.clone(chain_id), project_id = strings.clone(project_id),
			kind = strings.clone(kind), decision = strings.clone(decision),
			detail_sealed = strings.clone(detail), count = max(1, json_int(item, "count", 1)), ts_ms = ts, received_at = received,
		}
		if sandbox_events_service.enqueue(svc, ev) do stats.accepted += 1
		else do stats.rejected += 1
	}
	return
}

// GET /api/v1/agent-instances/{id}/sandbox-events?limit=&before_id= : the
// instance's sandbox timeline, newest first, for its owner. Details stay sealed;
// the UI decrypts them with the user's vault key.
list_instance_sandbox_events_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Handlers)(ctx)
	auth, authorized, auth_response := require_auth_any(h.auth, req)
	if !authorized do return auth_response
	instance_id := path_part(req.path, 4)
	inst, found, err := agent_service.get_instance(h.agents, auth, instance_id)
	if !found do return respond_error(err, req.request_id)
	defer domain.agent_instance_destroy(&inst)
	limit := query_int(req.query, "limit", 100)
	before_id := i64(query_int(req.query, "before_id", 0))
	events, list_err := iface.sandbox_event_list_by_instance(h.sandbox_events, inst.owner_user_id, instance_id, limit, before_id)
	if list_err.code != .None do return respond_error(list_err, req.request_id)
	defer { for &e in events do domain.sandbox_event_destroy(&e); delete(events) }
	b := strings.builder_make(context.temp_allocator)
	// The instance's ACTUAL launch mode (its current generation), so the UI badges
	// the instance (a sandbox chain's coordinator runs on the host).
	strings.write_string(&b, `{"launch_mode":"`)
	strings.write_string(&b, iface.agent_instance_launch_mode(h.agents.agents, inst))
	strings.write_string(&b, `","events":[`)
	for e, i in events {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":%d,"bridge_id":"`, e.id); write_handler_json_string(&b, e.bridge_id)
		strings.write_string(&b, `","chain_id":"`); write_handler_json_string(&b, e.chain_id)
		strings.write_string(&b, `","project_id":"`); write_handler_json_string(&b, e.project_id)
		strings.write_string(&b, `","kind":"`); write_handler_json_string(&b, e.kind)
		strings.write_string(&b, `","decision":"`); write_handler_json_string(&b, e.decision)
		strings.write_string(&b, `","detail":"`); write_handler_json_string(&b, e.detail_sealed)
		fmt.sbprintf(&b, `","count":%d,"ts_ms":%d,"received_at":%d}}`, e.count, e.ts_ms, e.received_at)
	}
	strings.write_string(&b, "]")
	if len(events) > 0 do fmt.sbprintf(&b, `,"next_before_id":%d`, events[len(events)-1].id)
	strings.write_string(&b, "}")
	return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req))
}
