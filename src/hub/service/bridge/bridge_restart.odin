package bridge

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import jsonx "odin_test:lib/jsonx"
import project_service "odin_test:hub/service/project"

// ── Owner-requested restart (REQ-BRR-1..6) ──────────────────────────────────
//
// POST /api/v1/bridges/{id}/restart asks an ONLINE bridge of the caller's own
// account to restart itself and its PTY host. The bridge reuses the update path
// (stop the PTY host with per-agent stop reports, then a detached service
// restart); its next hello resets the bridge_restarting status to idle.
//
// Idempotent: while a restart dispatched by this Hub is in flight (it was sent
// less than BRIDGE_RESTART_JOIN_WINDOW_MS ago and neither the bridge's next hello
// nor its restart_failed report has arrived), another request joins it instead of
// sending a second frame.

Bridge_Restart_Inflight :: struct {
	command_id: string, // heap-owned
	started_ms: i64,
}

// Guarded by bridge_restart_mutex. One entry per bridge at most; stale entries
// are dropped on every request, so the map is bounded by the account's bridges.
@(private = "file")
bridge_restart_mutex: sync.Mutex
@(private = "file")
bridge_restart_inflight: map[string]Bridge_Restart_Inflight

// bridge_restart_allocator owns the in-flight map, its keys and command ids.
// Process-lifetime state: the heap by default, never a request arena. Tests set a
// tracking allocator here (with the map empty) to prove nothing leaks.
bridge_restart_allocator: runtime.Allocator

@(private = "file")
bridge_restart_alloc :: proc() -> runtime.Allocator {
	return bridge_restart_allocator if bridge_restart_allocator.procedure != nil else runtime.heap_allocator()
}

// bridge_restart_inflight_count is the number of restarts this Hub holds as in flight.
bridge_restart_inflight_count :: proc() -> int {
	sync.mutex_lock(&bridge_restart_mutex)
	defer sync.mutex_unlock(&bridge_restart_mutex)
	return len(bridge_restart_inflight)
}

// bridge_restart_audit_hook, when non-nil, receives each audit event instead of
// the stdout logger (tests assert on it).
bridge_restart_audit_hook: proc(outcome, bridge_id, user_id, command_id, request_id, detail: string)

// log_bridge_restart emits one greppable audit line per restart request:
// outcome = dispatched | joined | denied | offline | unsupported | busy | failed.
log_bridge_restart :: proc(outcome, bridge_id, user_id, command_id, request_id, detail: string) {
	if bridge_restart_audit_hook != nil {
		bridge_restart_audit_hook(outcome, bridge_id, user_id, command_id, request_id, detail)
		return
	}
	fmt.printfln(
		"ham-hub bridge_restart outcome=%s bridge_id=%s user_id=%s command_id=%s request_id=%s detail=%q",
		outcome, bridge_id, user_id, command_id, request_id, detail,
	)
}

// bridge_restart_support says whether the bridge can restart itself from here,
// from the features its last hello advertised.
bridge_restart_support :: proc(b: domain.Bridge) -> string {
	features := jsonx.extract_string_array(b.capabilities_json, "features", allocator = context.temp_allocator)
	unavailable := false
	for f in features {
		if f == contracts.BRIDGE_FEATURE_RESTART_V1 do return contracts.BRIDGE_RESTART_SUPPORTED
		if f == contracts.BRIDGE_FEATURE_RESTART_UNAVAILABLE_V1 do unavailable = true
	}
	return contracts.BRIDGE_RESTART_NOT_SERVICE if unavailable else contracts.BRIDGE_RESTART_UPDATE_REQUIRED
}

bridge_restart_command_json :: proc(cmd_id, sealed_op: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "{\"type\":\"")
	strings.write_string(&b, contracts.BRIDGE_RESTART_COMMAND)
	strings.write_string(&b, "\",\"command_id\":\"")
	contracts.write_json_string(&b, cmd_id)
	strings.write_string(&b, "\",\"sealed_op\":\"")
	contracts.write_json_string(&b, sealed_op)
	strings.write_string(&b, "\"}")
	return strings.to_string(b)
}

// Error messages the UI shows as they are: plain, and saying what to do.
BRIDGE_RESTART_OFFLINE_MESSAGE :: "This bridge is offline, so it can't be restarted from here. Start it on its machine."
BRIDGE_RESTART_UPDATE_REQUIRED_MESSAGE :: "This bridge's version can't restart from here. Update the bridge, then try again."
BRIDGE_RESTART_NOT_SERVICE_MESSAGE :: "This bridge isn't running as a background service, so it can't restart itself. Restart it on its machine."
BRIDGE_RESTART_UPDATING_MESSAGE :: "This bridge is installing an update. Wait for it to finish, then try again."
BRIDGE_RESTART_SEAL_MESSAGE :: "Unlock your vault on this device to restart the bridge."

// send_bridge_restart asks an online bridge of the caller's own account to
// restart. Only a user session of the owning account may ask (another account
// gets the owner check's Not_Found, a bridge token Forbidden). Returns the command
// id (allocated with the context allocator) and joined=true when an in-flight
// restart was joined rather than a new frame sent.
send_bridge_restart :: proc(
	service: ^Bridge_Service,
	auth: contracts.Auth_Context,
	bridge_id: string,
	registry: ^project_service.Bridge_Runtime_Registry = nil,
	sink_override: project_service.Bridge_Command_Sink = {},
	sealed_op: string = "",
) -> (
	command_id: string,
	joined: bool,
	ok: bool,
	err: domain.Domain_Error,
) {
	if strings.trim_space(bridge_id) == "" {
		return "", false, false, domain.domain_error(.Validation_Failed, "bridge_id is required")
	}
	if !contracts.is_user_auth(auth) {
		return "", false, false, domain.domain_error(.Forbidden, "user authentication required to restart a bridge")
	}
	// The bridge opens and checks the seal; the Hub only refuses an obvious miss early.
	if strings.trim_space(sealed_op) == "" || !contracts.sealed_op_relayable(sealed_op) {
		return "", false, false, domain.domain_error(.Validation_Failed, BRIDGE_RESTART_SEAL_MESSAGE)
	}
	bridge, found, get_err := get_bridge(service, auth, bridge_id)
	if !found do return "", false, false, get_err
	defer domain.bridge_destroy(&bridge)
	if bridge.status == .Revoked {
		return "", false, false, domain.domain_error(.Bridge_Revoked, "bridge is revoked")
	}
	if !project_service.bridge_is_connected(registry, bridge) {
		return "", false, false, domain.domain_error(.Bridge_Offline, BRIDGE_RESTART_OFFLINE_MESSAGE)
	}
	switch bridge_restart_support(bridge) {
	case contracts.BRIDGE_RESTART_UPDATE_REQUIRED:
		return "", false, false, domain.domain_error(.Unprocessable_Entity, BRIDGE_RESTART_UPDATE_REQUIRED_MESSAGE)
	case contracts.BRIDGE_RESTART_NOT_SERVICE:
		return "", false, false, domain.domain_error(.Unprocessable_Entity, BRIDGE_RESTART_NOT_SERVICE_MESSAGE)
	}

	sync.mutex_lock(&bridge_restart_mutex)
	defer sync.mutex_unlock(&bridge_restart_mutex)
	now_ms, _ := platform.rfc3339_to_unix_ms(platform.clock_now(service.clock))
	bridge_restart_inflight_prune(now_ms)
	// The in-flight entry, read under the lock, is the authority: the row above was
	// read before the lock, so a concurrent request may not see the restart yet.
	// An entry ends on the bridge's next hello, its restart_failed report or the
	// join window, so a live entry always means a restart is still under way.
	if entry, has := bridge_restart_inflight[bridge.bridge_id]; has {
		return strings.clone(entry.command_id), true, true, {}
	}
	restarting := bridge.update_status == contracts.BRIDGE_RESTART_STATUS_RESTARTING
	if !restarting && bridge_update_status_active(bridge.update_status) {
		return "", false, false, domain.domain_error(.Conflict, BRIDGE_RESTART_UPDATING_MESSAGE)
	}

	sink := service.bridge_command_sink
	if sink.send_runtime_command == nil && sink_override.send_runtime_command != nil {
		sink = sink_override
	}
	// generate_id is temp-allocated; the caller owns (and deletes) the result.
	cmd_id := strings.clone(platform.generate_id(service.ids, "cmd_rst_") if service.ids != nil else "cmd_rst_default")
	cmd_json := bridge_restart_command_json(cmd_id, sealed_op)
	defer delete(cmd_json)
	sent, send_err := project_service.bridge_command_send_runtime(
		sink,
		project_service.Runtime_Command{bridge_id = bridge.bridge_id, command_id = cmd_id, body_json = cmd_json},
	)
	if !sent {
		delete(cmd_id)
		return "", false, false, send_err
	}

	// The row shows the restart until the bridge's next hello (or its failure report).
	delete(bridge.update_status)
	bridge.update_status = strings.clone(contracts.BRIDGE_RESTART_STATUS_RESTARTING)
	delete(bridge.update_message)
	bridge.update_message = strings.clone("Restart requested")
	bridge.update_progress = 0
	delete(bridge.update_error)
	bridge.update_error = strings.clone("")
	delete(bridge.updated_at)
	bridge.updated_at = strings.clone(platform.clock_now(service.clock))
	saved, saved_ok, _ := iface.bridge_save_bridge(service.repo, bridge)
	if saved_ok {
		// The repository returns the same owned value; the deferred destroy frees it once.
		bridge = saved
	}
	heap := bridge_restart_alloc()
	if bridge_restart_inflight == nil do bridge_restart_inflight = make(map[string]Bridge_Restart_Inflight, heap)
	// Never overwrite: a map set keeps the old key and drops the old value, which
	// would leak both heap strings. (Unreachable after the join check; kept as a guard.)
	bridge_restart_inflight_drop(bridge.bridge_id)
	bridge_restart_inflight[strings.clone(bridge.bridge_id, heap)] = {command_id = strings.clone(cmd_id, heap), started_ms = now_ms}
	return cmd_id, false, true, {}
}

// bridge_restart_inflight_prune drops entries older than the join window.
// Caller holds bridge_restart_mutex.
@(private = "file")
bridge_restart_inflight_prune :: proc(now_ms: i64) {
	stale := make([dynamic]string, context.temp_allocator)
	for id, entry in bridge_restart_inflight {
		if now_ms - entry.started_ms >= contracts.BRIDGE_RESTART_JOIN_WINDOW_MS || now_ms < entry.started_ms do append(&stale, id)
	}
	for id in stale do bridge_restart_inflight_drop(id)
}

// Caller holds bridge_restart_mutex.
@(private = "file")
bridge_restart_inflight_drop :: proc(bridge_id: string) {
	if bridge_id not_in bridge_restart_inflight do return
	key, entry := delete_key(&bridge_restart_inflight, bridge_id)
	heap := bridge_restart_alloc()
	delete(key, heap)
	delete(entry.command_id, heap)
}

// bridge_restart_forget drops the in-flight record for one bridge.
bridge_restart_forget :: proc(bridge_id: string) {
	sync.mutex_lock(&bridge_restart_mutex)
	defer sync.mutex_unlock(&bridge_restart_mutex)
	bridge_restart_inflight_drop(bridge_id)
}

// bridge_restart_forget_all frees every in-flight record (tests, shutdown).
bridge_restart_forget_all :: proc() {
	sync.mutex_lock(&bridge_restart_mutex)
	defer sync.mutex_unlock(&bridge_restart_mutex)
	ids := make([dynamic]string, context.temp_allocator)
	for id in bridge_restart_inflight do append(&ids, id)
	for id in ids do bridge_restart_inflight_drop(id)
	delete(bridge_restart_inflight)
	bridge_restart_inflight = nil
}
