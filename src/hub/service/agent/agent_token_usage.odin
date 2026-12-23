package agent

// Per-instance token usage from bridge status frames (T3r). The latest
// snapshot replaces the stored one; a finished run's final usage is added to
// the lifetime totals once per run (the repository's conditional UPDATE is the
// de-dup guard, keyed by run_count). No history is kept (migration 125 intent).
//
// Consumption (token usage accuracy chain, REQ-USE-3/7): a final's optional
// consumption and cost ride on the same guarded UPDATE. A run that ended
// without a final (unclean exit, bridge crash) is recovered when the next run's
// snapshot arrives: the stored, still-uncounted snapshot of the older run is
// promoted to that run's final (same guard, so exactly once) before it is
// overwritten.

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"

Token_Usage_Apply_Result :: struct {
	snapshot_saved: bool,
	totals_added:   bool, // a final, or a promoted stale snapshot, was counted
	attributed:     bool, // a task bucket gained usage (REQ-TTU-2)
}

// Token_Usage_Attribution is what task-level attribution (REQ-TTU-2, plan
// 4.1.2-4.1.3) needs beyond the frame, read by the caller before the write:
// the claim the instance holds now (task_leases by holder, any phase; never
// agent_instances.current_task_id) and whether it is its chain's coordinator.
// This package does not read task claims itself (it must not import taskv2).
Token_Usage_Attribution :: struct {
	claim:           Maybe(domain.Task_Token_Claim),
	coordinator:     bool,
	activity_status: string,
}

// apply_bridge_token_usage handles the token members of one
// agent_instance_status frame from bridge_id. usage_raw / final_raw are the raw
// token_usage / token_usage_final objects ("" when absent). Invalid objects are
// ignored. All writes are scoped to instances pinned to bridge_id.
//
// Order matters: the final is counted first, so a frame that carries both a
// final for run N and the snapshot of run N+1 counts run N from its accurate
// final, and the promotion below then finds run N already counted.
//
// With a repository that has apply_token_frame (SQLite), the whole frame,
// including the task bucket attribution, is one transaction. Repository
// doubles without it keep the earlier three-call path and attribute nothing.
apply_bridge_token_usage :: proc(service: ^Agent_Service, bridge_id, instance_id, usage_raw, final_raw: string, attribution := Token_Usage_Attribution{}) -> (res: Token_Usage_Apply_Result, err: domain.Domain_Error) {
	if service == nil || service.agents == nil || bridge_id == "" || instance_id == "" do return
	if service.agents.apply_token_frame != nil {
		frame := iface.Agent_Token_Frame{instance_id = instance_id, bridge_id = bridge_id, claim = attribution.claim,
			coordinator = attribution.coordinator, activity_status = attribution.activity_status}
		if final_raw != "" {
			if f, ok := domain.agent_token_usage_from_json(final_raw); ok && f.run_count > 0 do frame.has_final, frame.final = true, f
		}
		if usage_raw != "" {
			if u, ok := domain.agent_token_usage_from_json(usage_raw); ok {
				frame.has_snapshot, frame.snapshot = true, u
				frame.snapshot_json = domain.agent_token_usage_json(u, context.temp_allocator)
			}
		}
		if !frame.has_final && !frame.has_snapshot do return
		frame.now = platform.clock_now(service.clock)
		out, ferr := iface.agent_apply_token_frame(service.agents, frame)
		if ferr.code != .None do return {}, ferr
		return Token_Usage_Apply_Result{snapshot_saved = out.snapshot_saved, totals_added = out.totals_added, attributed = out.attributed}, {}
	}
	if final_raw != "" {
		if f, ok := domain.agent_token_usage_from_json(final_raw); ok && f.run_count > 0 {
			res.totals_added, err = iface.agent_add_token_totals(service.agents, instance_id, bridge_id, f.run_count, domain.agent_token_run_totals_from(f))
			if err.code != .None do return
		}
	}
	if usage_raw != "" {
		if u, ok := domain.agent_token_usage_from_json(usage_raw); ok {
			promoted: bool
			promoted, err = promote_stale_token_snapshot(service, bridge_id, instance_id, u.run_count)
			if err.code != .None do return
			if promoted do res.totals_added = true
			canonical := domain.agent_token_usage_json(u, context.temp_allocator)
			now := platform.clock_now(service.clock)
			res.snapshot_saved, err = iface.agent_update_token_usage(service.agents, instance_id, bridge_id, canonical, now)
			if err.code != .None do return
		}
	}
	return
}

// promote_stale_token_snapshot counts the stored snapshot as its run's final
// when a snapshot of a newer run (new_run) is about to replace it and that
// older run was never counted. The repository guard makes it exactly once, also
// against a late final for the same run. Runs of unknown generation (run_count
// 0, pre-T3r bridges) are never promoted.
@(private = "file")
promote_stale_token_snapshot :: proc(service: ^Agent_Service, bridge_id, instance_id: string, new_run: int) -> (bool, domain.Domain_Error) {
	if new_run <= 0 || service.agents.get_instance == nil do return false, {}
	inst, found, err := iface.agent_get_instance(service.agents, instance_id)
	if err.code != .None || !found do return false, err
	defer domain.agent_instance_destroy(&inst)
	if inst.bridge_id != bridge_id || inst.token_usage_json == "" do return false, {}
	stored, ok := domain.agent_token_usage_from_json(inst.token_usage_json)
	if !ok || stored.run_count <= 0 || stored.run_count >= new_run do return false, {}
	if inst.has_token_totals && stored.run_count <= inst.token_totals_last_run do return false, {}
	return iface.agent_add_token_totals(service.agents, instance_id, bridge_id, stored.run_count, domain.agent_token_run_totals_from(stored))
}
