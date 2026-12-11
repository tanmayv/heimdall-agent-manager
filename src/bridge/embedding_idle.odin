package main

import "core:sync"
import "core:time"
import contracts "odin_test:contracts"

// "Build vectors only when the bridge is idle" means no agent is running.
// Unlike the auto-update gate, which restarts the bridge and so waits for
// every PTY session, open terminals (`sh_*`) and `ham-ctl shell run` jobs
// (`run_*`) do not hold embedding back: they are helpers in the supervisor
// gate's roster (supervisor_gate.odin). Downloading the public weights never
// waits for idle (recall_vectors.odin).

// Vectors left pending this long are built even while agents run.
BRIDGE_EMBEDDING_STALE_OVERRIDE :: 24 * time.Hour

Bridge_Embedding_Roster :: proc(allocator := context.allocator) -> ([]Bridge_Gate_Session, bool)

// Build now (Settings): the pending vector pass runs even while agents are
// busy. Cleared when a pass finds nothing left to embed (recall_vectors.odin).
bridge_embedding_build_now: bool // atomic

// Only a pending pass is armed, so a stray press cannot leave the override
// waiting for the next change.
bridge_embedding_request_build_now :: proc(state: ^Task_Chain_Search_State) -> bool {
	sync.rw_mutex_shared_lock(&state.mutex)
	pending := state.index.vector_pending
	sync.rw_mutex_shared_unlock(&state.mutex)
	if pending do sync.atomic_store(&bridge_embedding_build_now, true)
	return pending
}
bridge_embedding_build_now_done :: proc() { sync.atomic_store(&bridge_embedding_build_now, false) }

// True when no agent launch is being prepared, no recorded launch is live and
// the PTY host runs nothing but helper sessions. An unreadable PTY host counts
// as busy: unknown live state cannot authorize background work.
bridge_embedding_agents_idle :: proc(roster: Bridge_Embedding_Roster = bridge_gate_pty_roster) -> bool {
	sync.mutex_lock(&bridge_auto_update_mutex)
	preparing := bridge_auto_update_launches
	sync.mutex_unlock(&bridge_auto_update_mutex)
	if preparing > 0 do return false
	if len(bridge_runtime_live_launch_ids(context.temp_allocator)) != 0 do return false
	// The PTY host survives bridge restarts; the launch map does not.
	sessions, ok := roster(context.temp_allocator)
	if !ok do return false
	for s in sessions do if !s.helper do return false
	return true
}

// Whether background embedding work may run now. idle_only off always may;
// otherwise vectors pending for 24 h or more override busy agents, and so
// does an explicit override (Build now).
bridge_embedding_may_build :: proc(cfg: contracts.Bridge_Embedding_Config, pending_since: time.Time,
	override := false, now := time.Time{}, idle: proc() -> bool = bridge_embedding_agents_idle_default) -> bool {
	if !cfg.idle_only || override do return true
	if bridge_embedding_pending_stale(pending_since, now) do return true
	return idle()
}

bridge_embedding_pending_stale :: proc(pending_since: time.Time, now := time.Time{}) -> bool {
	if pending_since._nsec == 0 do return false
	at := now if now._nsec != 0 else time.now()
	return time.diff(pending_since, at) >= BRIDGE_EMBEDDING_STALE_OVERRIDE
}

bridge_embedding_agents_idle_default :: proc() -> bool {
	return bridge_embedding_agents_idle()
}
