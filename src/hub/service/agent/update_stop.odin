package agent

import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

// The status_message of an instance whose process a bridge update stopped
// (F5). Like pty_stop_confirmed it is a confirmed exit: agent_liveness answers
// Exited without a probe until the next start clears it.
BRIDGE_UPDATE_STOPPED_STATUS :: "bridge_update_stopped"

Bridge_Update_Stop_Report :: struct {
	agent_instance_id: string `json:"agent_instance_id"`,
	launch_epoch:      string `json:"launch_epoch"`,
	run_count:         int    `json:"run_count"`,
	pid:               i32    `json:"pid"`,
	reason:            string `json:"reason"`,
}

// Only call for a frame from the current authenticated connection, inside the
// caller's UoW. The bridge sends this only after it stopped the PTY host and
// verified the recorded process is gone. The report is fenced by the durable
// generation (run_count and launch_epoch): a replay after a relaunch, a report
// for another bridge or owner, or one for an instance already confirmed stopped
// changes nothing (applied=false). Returns an owned clone of the saved row.
apply_bridge_update_stop :: proc(service: ^Agent_Service, bridge_id: string, owner: domain.User_ID, report: Bridge_Update_Stop_Report) -> (domain.Agent_Instance, bool) {
	if service == nil || report.agent_instance_id == "" || report.run_count <= 0 || report.pid <= 0 || report.reason != "bridge_update" do return {}, false
	inst, found, _ := iface.agent_get_instance(service.agents, report.agent_instance_id)
	if !found do return {}, false
	defer domain.agent_instance_destroy(&inst)
	if inst.owner_user_id != owner || inst.bridge_id != bridge_id || inst.run_count != report.run_count || inst.launch_epoch != report.launch_epoch ||
	   inst.runtime_status == "terminated" {
		return {}, false
	}
	// Already a confirmed exit of this generation: nothing to add.
	if inst.stopped_at != "" && instance_runtime_is_terminal(inst.runtime_status) &&
	   (inst.status_message == BRIDGE_UPDATE_STOPPED_STATUS || inst.status_message == "pty_stop_confirmed" || inst.status_message == "pty_child_exited" ||
	    inst.status_message == "missing_from_pty_roster" || inst.status_message == "orphan_reaped") {
		return {}, false
	}
	next := inst
	next.runtime_status, next.startup_status, next.activity_status = "stopped", "stopped", "idle"
	next.status_message = BRIDGE_UPDATE_STOPPED_STATUS
	next.last_error_json = ""
	next.updated_at = platform.clock_now(service.clock)
	next.stopped_at = next.updated_at
	clear_instance_current_task(&next)
	saved, applied, _ := iface.agent_save_instance_guarded(service.agents, next, inst.run_count, inst.launch_epoch, inst.configuration_revision)
	if !applied do return {}, false
	log_runtime_terminal_transition(saved, inst.runtime_status, "apply_bridge_update_stop", BRIDGE_UPDATE_STOPPED_STATUS)
	defer if saved.runtime_transport != inst.runtime_transport do delete(saved.runtime_transport)
	return domain.agent_instance_clone(saved), true
}
