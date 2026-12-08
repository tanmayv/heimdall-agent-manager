package http

import "core:encoding/json"
import "core:fmt"
import "core:sync"
import "core:time"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import bridge_service "odin_test:hub/service/bridge"
import bridge_runtime_service "odin_test:hub/service/bridge_runtime"
import project_service "odin_test:hub/service/project"

// bridge_telemetry_effective reports whether a bridge may collect and send
// telemetry: only while its owner's account switch is on (no row = off) and the
// bridge is not revoked. There is no per-bridge override.
bridge_telemetry_effective :: proc(h: ^Bridge_Handlers, bridge: domain.Bridge) -> bool {
	if bridge.status == .Revoked || h.telemetry.get_default == nil do return false
	value, ok := h.telemetry.get_default(h.telemetry.ctx, string(bridge.owner_user_id))
	return ok && value
}

bridge_telemetry_apply_preference :: proc(h: ^Bridge_Handlers, bridge_id: string, enabled: bool) {
	if !enabled do project_service.fleet_metrics_clear_telemetry(bridge_id)
	if h.bridge_runtime_registry == nil do return
	project_service.bridge_runtime_registry_set_telemetry_enabled(h.bridge_runtime_registry, bridge_id, enabled)
	if !project_service.bridge_runtime_registry_has_live(h.bridge_runtime_registry, bridge_id) do return
	cmd_id := fmt.tprintf("cmd_tel_%d", time.to_unix_nanoseconds(time.now()))
	payload := bridge_set_telemetry_payload(cmd_id, enabled, enabled)
	defer delete(payload)
	_, _ = bridge_runtime_service.send_runtime_command(h.bridge_runtime_registry, project_service.Runtime_Command{
		bridge_id = bridge_id, command_id = cmd_id, body_json = payload,
	})
}

bridge_telemetry_decode :: proc(text: string, now_ms: i64, allocator := context.temp_allocator) -> (batch: contracts.Bridge_Telemetry_Batch, ok: bool) {
	if len(text) > contracts.BRIDGE_TELEMETRY_MAX_BYTES || !utf8.valid_string(text) do return
	// Require an exact JSON object and complete typed payload; the canonical
	// re-encoding below means no arbitrary client-supplied members persist.
	context.allocator = allocator
	parser := json.make_parser_from_string(text, .JSON, true, allocator)
	value, err := json.parse_value(&parser)
	obj, object_ok := value.(json.Object)
	if err != nil || !object_ok || len(obj) != 3 || parser.curr_token.kind != .EOF do return
	rows, rows_ok := obj["rows"].(json.Array)
	if !rows_ok || len(rows) == 0 || len(rows) > contracts.BRIDGE_TELEMETRY_MAX_ROWS do return
	for raw in rows {
		row, row_ok := raw.(json.Object)
		if !row_ok || len(row) < 5 || len(row) > 7 do return
		for key in row {
			switch key {
			case "metric", "provider", "count", "sum", "min", "max", "buckets":
			case: return
			}
		}
		required := [?]string{"metric", "count", "sum", "min", "max"}
		for key in required do if !(key in row) do return
		if _, ok := row["metric"].(json.String); !ok do return
		if _, ok := row["count"].(json.Integer); !ok do return
		quantities := [?]string{"sum", "min", "max"}
		for key in quantities {
			_, is_int := row[key].(json.Integer)
			_, is_float := row[key].(json.Float)
			if !is_int && !is_float do return
		}
	}
	if json.unmarshal_string(text, &batch, allocator = allocator) != nil ||
	   batch.type != contracts.BRIDGE_TELEMETRY_FRAME ||
	   !contracts.telemetry_batch_window_valid(batch.window_start_ms, now_ms) {
		return
	}
	// A newer bridge may send metric names this Hub does not know yet: skip
	// those rows and keep the window. A known row that is invalid still
	// rejects the whole batch.
	known := make([dynamic]contracts.Telemetry_Row, 0, len(batch.rows), allocator)
	for row in batch.rows {
		if _, is_known := contracts.telemetry_metric(row.metric); !is_known do continue
		if !contracts.telemetry_bridge_row_valid(row) do return
		for prior in known do if row.metric == prior.metric && row.provider == prior.provider do return
		append(&known, row)
	}
	if len(known) == 0 do return
	batch.rows = known[:]
	return batch, true
}

bridge_telemetry_receive :: proc(h: ^Bridge_Handlers, connection: ^project_service.Bridge_Runtime_Connection, bridge_id, text: string, now_ms: i64) -> bool {
	if connection == nil || !sync.atomic_load(&connection.telemetry_enabled) || h.telemetry.ingest == nil do return false
	batch, ok := bridge_telemetry_decode(text, now_ms)
	if !ok do return false
	raw, err := json.marshal(batch.rows, allocator = context.temp_allocator)
	if err != nil do return false
	// The repository rechecks the current persistent consent atomically with
	// insertion so a concurrent opt-out cannot race and resurrect samples.
	if !h.telemetry.ingest(h.telemetry.ctx, bridge_id, batch.window_start_ms, string(raw)) do return false
	// /metrics shows only a window the store accepted (one per window per bridge).
	project_service.fleet_metrics_apply_telemetry(bridge_id, batch.window_start_ms, batch.rows)
	return true
}

Telemetry_Default_Body :: struct {
	enabled: bool,
	confirm_delete: bool,
}

bridge_telemetry_default_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	if h.telemetry.get_default == nil || h.telemetry.set_default == nil {
		return respond_error(domain.domain_error(.Internal_Error, "telemetry settings unavailable"), req.request_id)
	}
	owner := string(auth.user_id)
	current, read_ok := h.telemetry.get_default(h.telemetry.ctx, owner)
	if !read_ok do return respond_error(domain.domain_error(.Internal_Error, "could not read telemetry settings"), req.request_id)
	if req.method == "PUT" {
		body: Telemetry_Default_Body
		if !json_key_present(req.body, "enabled") || json.unmarshal_string(req.body, &body, allocator = context.temp_allocator) != nil {
			return respond_error(domain.domain_error(.Validation_Failed, "enabled must be a boolean"), req.request_id)
		}
		if !body.enabled && !body.confirm_delete {
			return respond_error(domain.domain_error(.Validation_Failed, "confirm deletion of stored bridge telemetry"), req.request_id)
		}
		bridges, list_err := bridge_service.list_bridges(h.bridges, auth)
		if list_err.code != .None do return respond_error(list_err, req.request_id)
		defer {
			for &bridge in bridges do domain.bridge_destroy(&bridge)
			delete(bridges)
		}
		if !h.telemetry.set_default(h.telemetry.ctx, owner, body.enabled) {
			return respond_error(domain.domain_error(.Internal_Error, "could not save telemetry settings"), req.request_id)
		}
		current = body.enabled
		// Push the switch to every bridge of this owner (live ones get
		// set_telemetry now; the rest read it from bridge_ready at hello).
		for bridge in bridges {
			if bridge.status != .Revoked do bridge_telemetry_apply_preference(h, bridge.bridge_id, current)
		}
	}
	return respond_success_typed(Telemetry_Default_Body{enabled = current}, req.request_id, auth_ctx_server_time(req))
}
