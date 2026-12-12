package agent

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import placement "odin_test:hub/service/placement"

// Make-before-break handoff, Hub side. When a launch continues an earlier run
// whose process is still alive on the same Bridge, the Bridge moves that
// process aside instead of closing it (see src/bridge/run_drain.odin) and the
// old process gets two minutes to write its handoff note. The Hub's part:
//
//   - the old run's launch token (hit_<id>~<old epoch>) is accepted for the
//     note write only, and only until the deadline. Every other call with it
//     is refused exactly as before, so the old process cannot act for the
//     instance in any other way;
//   - the note is stamped with the old run's run_count, so it is shown to the
//     new run and hidden from the old one;
//   - after the deadline, or when the drain is fenced, the old token is
//     refused again and a late note is dropped.
//
// The allowance is in memory: a Hub restart ends every drain early, which
// only drops a late note (the new run catches up from the chat either way).
//
// A drain is fenced (never opened, or closed at once) when the old process
// cannot or must not write: it is not running, it is on another or an offline
// Bridge, its provider is out of quota (provider failover), the person forced
// the switch, or the person stopped the agent.

HUB_RUN_DRAIN_MS :: 120_000

Hub_Draining_Run :: struct {
	assertion: string,
	run_count: int,
	until_ms: i64,
}

@(private = "file")
hub_run_drain_mutex: sync.Mutex
@(private = "file")
hub_run_drains: map[string]Hub_Draining_Run

// The registry outlives every request (start_begin runs on a scratch arena),
// so it always uses the process heap.
@(private = "file")
hub_run_drain_allocator :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

hub_run_drain_now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

// hub_run_drain_open lets the run that held old_epoch write its handoff note
// until now_ms + HUB_RUN_DRAIN_MS. One drain per instance: a newer one
// replaces it (the bridge has already closed the older process).
hub_run_drain_open :: proc(instance_id, old_epoch: string, run_count: int, now_ms: i64) {
	if instance_id == "" || old_epoch == "" || run_count <= 0 do return
	context.allocator = hub_run_drain_allocator()
	assertion := strings.concatenate({"hit_", instance_id, "~", old_epoch})
	sync.mutex_lock(&hub_run_drain_mutex)
	defer sync.mutex_unlock(&hub_run_drain_mutex)
	hub_run_drain_remove_locked(instance_id)
	if hub_run_drains == nil do hub_run_drains = make(map[string]Hub_Draining_Run)
	hub_run_drains[strings.clone(instance_id)] = {assertion = assertion, run_count = run_count, until_ms = now_ms + HUB_RUN_DRAIN_MS}
}

// hub_run_drain_fence ends the instance's drain now; a later note is refused.
hub_run_drain_fence :: proc(instance_id: string) {
	sync.mutex_lock(&hub_run_drain_mutex)
	defer sync.mutex_unlock(&hub_run_drain_mutex)
	hub_run_drain_remove_locked(instance_id)
}

// hub_run_drain_match reports the draining run a relay token belongs to. It
// never matches the instance's current token: callers check that first.
hub_run_drain_match :: proc(instance_id, relay_token: string, now_ms: i64) -> (run_count: int, ok: bool) {
	if instance_id == "" || relay_token == "" do return 0, false
	sync.mutex_lock(&hub_run_drain_mutex)
	defer sync.mutex_unlock(&hub_run_drain_mutex)
	run, found := hub_run_drains[instance_id]
	if !found do return 0, false
	if now_ms >= run.until_ms {
		hub_run_drain_remove_locked(instance_id)
		return 0, false
	}
	if run.assertion != relay_token do return 0, false
	return run.run_count, true
}

hub_run_drain_count :: proc() -> int {
	sync.mutex_lock(&hub_run_drain_mutex)
	defer sync.mutex_unlock(&hub_run_drain_mutex)
	return len(hub_run_drains)
}

hub_run_drain_reset :: proc() {
	context.allocator = hub_run_drain_allocator()
	sync.mutex_lock(&hub_run_drain_mutex)
	defer sync.mutex_unlock(&hub_run_drain_mutex)
	for key, run in hub_run_drains {
		delete(run.assertion)
		delete(key)
	}
	delete(hub_run_drains)
	hub_run_drains = nil
}

@(private = "file")
hub_run_drain_remove_locked :: proc(instance_id: string) {
	if instance_id not_in hub_run_drains do return
	key, run := delete_key(&hub_run_drains, instance_id)
	delete(run.assertion, hub_run_drain_allocator())
	delete(key, hub_run_drain_allocator())
}

// bridge_supports_run_drain: the Bridge can move a live old run aside.
bridge_supports_run_drain :: proc(service: ^Agent_Service, bridge_id: string) -> bool {
	if service == nil || service.bridges == nil || bridge_id == "" do return false
	bridge, found, err := iface.bridge_get_bridge(service.bridges, bridge_id)
	if err.code != .None || !found do return false
	defer domain.bridge_destroy(&bridge)
	return placement.bridge_has_feature(bridge, contracts.BRIDGE_FEATURE_RUN_DRAIN_V1) && placement.bridge_has_feature(bridge, contracts.BRIDGE_FEATURE_PTY_LAUNCH_SUPERSEDE_V1)
}

// launch_drain_reason_fences: the old process of a launch for this reason must
// not be asked for a note. A provider failover means the provider failed
// (quota, auth, outage), so the old run cannot write one.
launch_drain_reason_fences :: proc(reason: Start_Reason) -> bool {
	return reason == .Provider_Failover
}

// launch_drain_decide settles whether a continuing launch keeps the old run
// for its handoff note. It opens the drain when it does, fences it otherwise,
// and returns the resume block with source_fenced set to match.
launch_drain_decide :: proc(service: ^Agent_Service, resume: Launch_Resume, instance_id, old_epoch, old_bridge_id, new_bridge_id: string, old_alive, forced: bool, now_ms: i64) -> Launch_Resume {
	out := resume
	if out.reason == .Unspecified {
		hub_run_drain_fence(instance_id)
		return out
	}
	drain := old_alive && !forced && old_epoch != "" && old_bridge_id != "" && old_bridge_id == new_bridge_id &&
		!launch_drain_reason_fences(out.reason) && bridge_supports_run_drain(service, new_bridge_id)
	if drain {
		hub_run_drain_open(instance_id, old_epoch, out.previous_run_count, now_ms)
	} else {
		hub_run_drain_fence(instance_id)
	}
	out.source_fenced = !drain
	return out
}
