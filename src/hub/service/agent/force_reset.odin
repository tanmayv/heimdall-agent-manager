package agent

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import dbt "odin_test:hub/platform/dbtelemetry"
import iface "odin_test:hub/repository/iface"
import placement "odin_test:hub/service/placement"
import project_service "odin_test:hub/service/project"
import jsonx "odin_test:lib/jsonx"

// Force stop and force restart: the operator's way out when the Hub and the
// Bridge disagree about a process. Both ask the Bridge to end whatever runs
// under the instance id, with no liveness probe and no run or pid fence, and
// record the stop only from a typed receipt that proves the process is gone.

// Longer than the Bridge's own launch budget: a launch in progress holds the
// instance's lifecycle lock, and the reset waits for it.
FORCE_RESET_WAIT_MS :: 35_000

@(private = "file")
force_reset_claim :: proc(service: ^Agent_Service, instance_id: string) -> bool {
	sync.mutex_lock(&service.force_reset_mutex)
	defer sync.mutex_unlock(&service.force_reset_mutex)
	for id in service.force_resets do if id == instance_id do return false
	// Outlives the request that claims it.
	heap := runtime.heap_allocator()
	if service.force_resets.allocator.procedure == nil do service.force_resets = make([dynamic]string, heap)
	append(&service.force_resets, strings.clone(instance_id, heap))
	return true
}

@(private = "file")
force_reset_release :: proc(service: ^Agent_Service, instance_id: string) {
	sync.mutex_lock(&service.force_reset_mutex)
	defer sync.mutex_unlock(&service.force_reset_mutex)
	for id, i in service.force_resets do if id == instance_id {
		delete(id, runtime.heap_allocator())
		unordered_remove(&service.force_resets, i)
		return
	}
}

force_stop_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	if e := refuse_external_id(service, instance_id); e.code != .None do return {}, false, e
	if !force_reset_claim(service, instance_id) do return {}, false, domain.domain_error(.Conflict, "a force stop or force restart is already in progress")
	defer force_reset_release(service, instance_id)
	return force_reset_claimed(service, auth, instance_id, user_stop = true)
}

// force_restart_instance resets the instance and starts a new run. It is not a
// user stop: the agent keeps its task claim. When the start fails the process
// is already gone, so the current row is returned with the error and Start
// remains available.
force_restart_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	if e := refuse_external_id(service, instance_id); e.code != .None do return {}, false, e
	if !force_reset_claim(service, instance_id) do return {}, false, domain.domain_error(.Conflict, "a force stop or force restart is already in progress")
	defer force_reset_release(service, instance_id)
	stopped, reset, reset_err := force_reset_claimed(service, auth, instance_id, user_stop = false)
	if !reset do return {}, false, reset_err
	reset_run := stopped.run_count
	when ODIN_TEST { if service.fixture_before_force_start != nil do service.fixture_before_force_start(service) }
	started, _, ok, err := start(service, auth, instance_id, {if_live = .Relaunch, reason = .User_Restart, expected = &stopped})
	if !ok {
		fresh, found, _ := iface.agent_get_instance(service.agents, instance_id)
		if !found do return stopped, false, err
		domain.agent_instance_destroy(&stopped)
		// A lease or message wake may have opened the new run first: the restart
		// asked for exactly that run. Only start_raced means this call opened none;
		// a run whose launch could not be sent is a failure.
		raced := err.code == .Conflict && jsonx.extract_string(err.details_json, "code", "", true, context.temp_allocator) == "start_raced"
		if raced && fresh.run_count > reset_run && fresh.runtime_status != "stopping" && runtime_expected_active(fresh.runtime_status) do return fresh, true, {}
		return fresh, false, err
	}
	domain.agent_instance_destroy(&stopped)
	return started, true, {}
}

@(private = "file")
force_reset_claimed :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, user_stop: bool) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	lock_tok := dbt.timed_lock(&service.reconfiguration_mutex, .Reconfig)
	held := true
	defer if held do dbt.timed_unlock(&service.reconfiguration_mutex, .Reconfig, lock_tok)
	inst, found, read_err := get_instance(service, auth, instance_id)
	if !found do return {}, false, read_err
	defer domain.agent_instance_destroy(&inst)
	if strings.trim_space(inst.bridge_id) == "" do return {}, false, domain.domain_error(.Bridge_Offline, "agent instance has no bridge")
	// Never record a stop without proof: a copy may still run behind an offline
	// Bridge, and a later start would make it two.
	if !project_service.bridge_runtime_registry_has_live(service.bridge_runtime_registry, inst.bridge_id) {
		return {}, false, domain.domain_error(.Bridge_Offline, "bridge is offline; reconnect it to force stop this agent")
	}
	command_id := platform.generate_id(service.ids, "cmd_force_reset_")
	defer delete(command_id)
	moving, move_err := force_reset_open_reconfiguration(service, inst, command_id)
	if move_err.code != .None do return {}, false, move_err
	supported := force_reset_supported(service, inst.bridge_id)
	dbt.timed_unlock(&service.reconfiguration_mutex, .Reconfig, lock_tok)
	held = false

	// Neither the lifecycle lock nor a transaction may be held across the wait:
	// the websocket reader needs the lock to deliver the reply.
	body := force_reset_command_json(command_id, instance_id, inst.run_count) if supported else stop_command_json(command_id, instance_id, STOP_USER_FORCE, force = true)
	defer delete(body)
	reply, got, send_err := project_service.bridge_command_send_runtime_wait(service.bridge_command_sink, {bridge_id = inst.bridge_id, command_id = command_id, body_json = body}, FORCE_RESET_WAIT_MS)
	defer delete(reply)
	if !got do return {}, false, send_err
	if accepted, refusal := project_service.bridge_reply_refusal(reply, inst.bridge_id); !accepted do return {}, false, refusal
	if !confirmed_stop_receipt(reply, command_id, instance_id, 0) do return {}, false, domain.domain_error(.Conflict, "bridge did not confirm that the process exited")
	// The reader applies this to an open move as well; whichever comes first wins.
	if moving do apply_reconfiguration_command_result(service, inst.bridge_id, command_id, reply)

	lock_tok = dbt.timed_lock(&service.reconfiguration_mutex, .Reconfig)
	held = true
	fresh, fresh_found, fresh_err := get_instance(service, auth, instance_id)
	if !fresh_found do return {}, false, fresh_err
	defer domain.agent_instance_destroy(&fresh)
	if idle, idle_err := reconfiguration_require_idle(service, instance_id); !idle do return {}, false, idle_err
	// Ending a move rewrites the row's epoch; its run and Bridge still bind it.
	if fresh.bridge_id != inst.bridge_id || fresh.run_count != inst.run_count ||
	   (!moving && (fresh.launch_epoch != inst.launch_epoch || fresh.configuration_revision != inst.configuration_revision)) {
		return {}, false, domain.domain_error(.Conflict, "instance changed while it was being force stopped; check its state and retry")
	}
	next := fresh
	next.runtime_status, next.startup_status, next.activity_status = "stopped", "stopped", "idle"
	next.status_message = "pty_stop_confirmed"
	next.last_error_json = ""
	next.updated_at = platform.clock_now(service.clock)
	next.stopped_at = next.updated_at
	// The Bridge refuses a launch older than its newest recorded run. Adopt that
	// run, so the next start is always above it.
	next.run_count = max(next.run_count, force_reset_local_run(reply))
	if user_stop do next.stopped_by = STOPPED_BY_USER
	saved, applied, save_err := iface.agent_save_instance_guarded(service.agents, next, fresh.run_count, fresh.launch_epoch, fresh.configuration_revision)
	if !applied {
		if save_err.code == .None do save_err = domain.domain_error(.Conflict, "instance changed while it was being force stopped; check its state and retry")
		return {}, false, save_err
	}
	defer if saved.runtime_transport != fresh.runtime_transport do delete(saved.runtime_transport)
	log_runtime_terminal_transition(saved, fresh.runtime_status, "force_reset_instance", "pty_stop_confirmed", command_id)
	generation := project_service.bridge_runtime_registry_generation(service.bridge_runtime_registry, saved.bridge_id)
	project_service.bridge_runtime_instance_retire(service.bridge_runtime_registry, saved.bridge_id, generation, instance_id, "stopped", "pty_stop_confirmed", command_id)
	// Replaces whatever stop marker the run carried (for example idle_ttl).
	if recorded, reason_err := iface.agent_set_stop_reason(service.agents, instance_id, string(STOP_USER_FORCE)); !recorded {
		if reason_err.code == .None do reason_err = domain.domain_error(.Internal_Error, "failed to record the force stop")
		return {}, false, reason_err
	}
	if user_stop {
		reconfiguration_cancel_waiting_locked(service, string(saved.owner_user_id), instance_id)
		if service.hooks.on_user_stopped != nil do service.hooks.on_user_stopped(service.hooks.ctx, instance_id)
	}
	row, row_found, row_err := iface.agent_get_instance(service.agents, instance_id)
	if !row_found do return {}, false, row_err
	return row, true, {}
}

// An open provider, model or Bridge move owns the runtime. Hand it this stop
// command, so the receipt ends the move as a confirmed recovery stop. Call with
// the lifecycle lock held.
@(private = "file")
force_reset_open_reconfiguration :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, command_id: string) -> (moving: bool, err: domain.Domain_Error) {
	if service.agents.reconfiguration_list == nil do return false, {}
	ops, list_err := iface.instance_reconfiguration_list(service.agents, string(inst.owner_user_id), inst.agent_instance_id, true)
	defer { for &op in ops do domain.instance_reconfiguration_destroy(&op); delete(ops) }
	if list_err.code != .None do return false, list_err
	if len(ops) == 0 do return false, {}
	op := ops[0]
	next := op
	next.stop_command_id = command_id
	stopping, saved, save_err := reconfiguration_advance(service, next, .Recovery_Required, op.source_stopped, op.destination_committed, "force_stopping", "Force stopping the current runtime. Settings unlock after termination is confirmed.")
	if !saved do return false, save_err
	domain.instance_reconfiguration_destroy(&stopping)
	return true, {}
}

@(private = "file")
force_reset_supported :: proc(service: ^Agent_Service, bridge_id: string) -> bool {
	bridge, found, err := iface.bridge_get_bridge(service.bridges, bridge_id)
	if err.code != .None || !found do return false
	defer domain.bridge_destroy(&bridge)
	return placement.bridge_has_feature(bridge, contracts.BRIDGE_FEATURE_FORCE_RESET_AGENT_V1)
}

force_reset_command_json :: proc(command_id, instance_id: string, run_count: int) -> string {
	message_id := strings.concatenate({"msg_", command_id}, context.temp_allocator)
	out, err := json.marshal(contracts.Force_Reset_Agent_Command{
		type = contracts.FORCE_RESET_AGENT_COMMAND, protocol_version = 1, message_id = message_id, command_id = command_id,
		payload = {agent_instance_id = instance_id, run_count = run_count, reason = string(STOP_USER_FORCE)},
	})
	if err != nil do return ""
	return string(out)
}

@(private = "file")
force_reset_local_run :: proc(reply: string) -> int {
	payload, ok := jsonx.extract_raw_object(reply, "payload", true, context.temp_allocator)
	if !ok do return 0
	result, has_result := jsonx.extract_raw_object(payload, "result", true, context.temp_allocator)
	if !has_result do return 0
	return jsonx.extract_int(result, "local_run_count", 0, true)
}
