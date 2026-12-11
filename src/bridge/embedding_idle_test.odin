package main

import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

@(private = "file")
idle_test_roster: []Bridge_Gate_Session
@(private = "file")
idle_test_roster_ok: bool

@(private = "file")
idle_test_list :: proc(allocator := context.allocator) -> ([]Bridge_Gate_Session, bool) {
	return idle_test_roster, idle_test_roster_ok
}

// REQ-SEM-2: open terminals and shell runs are helpers; only agents are busy.
@(test)
test_embedding_agents_idle_counts_only_agents :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	launches := bridge_runtime_test_isolate_launches()
	defer bridge_runtime_test_restore_launches(launches)
	sync.mutex_lock(&auto_test_mutex)
	defer sync.mutex_unlock(&auto_test_mutex)

	idle_test_roster, idle_test_roster_ok = nil, true
	testing.expect(t, bridge_embedding_agents_idle(idle_test_list), "nothing running is idle")
	testing.expect(t, bridge_embedding_idle_recent(), "a passing check opens the hint window")

	helpers := []Bridge_Gate_Session{{instance_id = "sh_terminal", helper = true}, {instance_id = "run_job", helper = true}}
	idle_test_roster = helpers
	testing.expect(t, bridge_embedding_agents_idle(idle_test_list), "a shell session and a shell run are idle")

	agents := []Bridge_Gate_Session{{instance_id = "sh_terminal", helper = true}, {instance_id = "inst_agent"}}
	idle_test_roster = agents
	testing.expect(t, !bridge_embedding_agents_idle(idle_test_list), "a live agent in the PTY host is busy")
	testing.expect(t, !bridge_embedding_idle_recent(), "a failing check closes the hint window")

	idle_test_roster, idle_test_roster_ok = nil, false
	testing.expect(t, !bridge_embedding_agents_idle(idle_test_list), "an unreadable PTY host is busy")
	idle_test_roster_ok = true

	testing.expect(t, bridge_auto_update_launch_enter())
	testing.expect(t, !bridge_embedding_agents_idle(idle_test_list), "a preparing launch is busy")
	bridge_auto_update_launch_leave()

	live := "inst_emb_idle_live"
	bridge_runtime_record_launch({agent_instance_id = live})
	defer bridge_runtime_remove_launch(live)
	bridge_runtime_set_status(live, "running", "idle")
	testing.expect(t, !bridge_embedding_agents_idle(idle_test_list), "a live recorded launch is busy")
	bridge_runtime_set_status(live, "stopped", "idle")
	testing.expect(t, bridge_embedding_agents_idle(idle_test_list), "a dead launch record does not hold embedding")
}

// REQ-SEM-4 (and the override REQ-SEM-3 uses).
@(test)
test_embedding_may_build_overrides :: proc(t: ^testing.T) {
	busy :: proc() -> bool { return false }
	idle :: proc() -> bool { return true }
	now := time.now()
	on := contracts.Bridge_Embedding_Config{tier = "small", idle_only = true}
	off := contracts.Bridge_Embedding_Config{tier = "small"}
	testing.expect(t, bridge_embedding_may_build(off, {}, now = now, idle = busy), "idle_only off always builds")
	testing.expect(t, bridge_embedding_may_build(on, {}, now = now, idle = idle), "idle agents build")
	testing.expect(t, !bridge_embedding_may_build(on, {}, now = now, idle = busy), "busy agents hold a fresh pass")
	recent := time.time_add(now, -23 * time.Hour)
	testing.expect(t, !bridge_embedding_may_build(on, recent, now = now, idle = busy), "23 h pending still waits")
	stale := time.time_add(now, -24 * time.Hour)
	testing.expect(t, bridge_embedding_may_build(on, stale, now = now, idle = busy), "24 h pending builds despite agents")
	testing.expect(t, bridge_embedding_may_build(on, {}, override = true, now = now, idle = busy), "an explicit override builds")
}

@(test)
test_recall_index_vector_pending_since :: proc(t: ^testing.T) {
	index: Task_Chain_Search_Index
	recall_index_set_vector_pending(&index, true)
	first := index.vector_pending_since
	testing.expect(t, index.vector_pending && first._nsec != 0)
	recall_index_set_vector_pending(&index, true)
	testing.expect(t, index.vector_pending_since == first, "new changes do not reset the age of a pending pass")
	recall_index_set_vector_pending(&index, false)
	testing.expect(t, !index.vector_pending && index.vector_pending_since._nsec == 0)
}

// REQ-SEM-1: the weights are provisioned even when the vector pass may not run.
@(test)
test_recall_embed_admit_provisions_before_idle_gate :: proc(t: ^testing.T) {
	@(static) provisioned: int
	provisioned = 0
	provision :: proc(_: string, _: contracts.Bridge_Embedding_Model) { provisioned += 1 }
	pending :: proc(_: contracts.Bridge_Embedding_Model) -> bool { return true }
	nothing :: proc(_: contracts.Bridge_Embedding_Model) -> bool { return false }
	busy :: proc(_: contracts.Bridge_Embedding_Config) -> bool { return false }
	free :: proc(_: contracts.Bridge_Embedding_Config) -> bool { return true }
	model := contracts.Bridge_Embedding_Model{id = "bge-small", sha256 = "abc", bytes = 3}
	cfg := contracts.Bridge_Embedding_Config{tier = "small", idle_only = true}
	testing.expect(t, !bridge_recall_embed_admit("/nonexistent", cfg, model, provision, pending, busy), "busy agents hold the pass")
	testing.expect_value(t, provisioned, 1)
	testing.expect(t, !bridge_recall_embed_admit("/nonexistent", cfg, model, provision, nothing, free), "nothing pending")
	testing.expect_value(t, provisioned, 2)
	testing.expect(t, bridge_recall_embed_admit("/nonexistent", cfg, model, provision, pending, free))
	testing.expect_value(t, provisioned, 3)
	testing.expect(t, !bridge_recall_embed_admit("/nonexistent", cfg, {}, provision, pending, free), "no model selected")
	testing.expect_value(t, provisioned, 3)
}

// REQ-SEM-3: Build now arms only a pending pass and lets it run while busy.
@(test)
test_embedding_build_now_arms_pending_pass :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	defer bridge_embedding_build_now_done()
	state: Task_Chain_Search_State
	testing.expect(t, !bridge_embedding_request_build_now(&state), "nothing pending: not armed")
	testing.expect(t, !sync.atomic_load(&bridge_embedding_build_now))
	recall_index_set_vector_pending(&state.index, true)
	testing.expect(t, bridge_embedding_request_build_now(&state))
	busy :: proc() -> bool { return false }
	cfg := contracts.Bridge_Embedding_Config{tier = "small", idle_only = true}
	testing.expect(t, bridge_embedding_may_build(cfg, time.now(), override = sync.atomic_load(&bridge_embedding_build_now), idle = busy))
	bridge_embedding_build_now_done()
	testing.expect(t, !bridge_embedding_may_build(cfg, time.now(), override = sync.atomic_load(&bridge_embedding_build_now), idle = busy))
}

// An agent calling recall is itself a running agent. idle_only must hold back
// only the background vector pass, never the caller's query embedding.
@(test)
test_embedding_query_admitted_while_agents_busy :: proc(t: ^testing.T) {
	busy :: proc() -> bool { return false }
	model := contracts.Bridge_Embedding_Model{id = "bge-small", sha256 = "abc", dims = 4, bytes = 3}
	cfg := contracts.Bridge_Embedding_Config{tier = "small", idle_only = true}
	testing.expect(t, !bridge_embedding_may_build(cfg, time.now(), idle = busy), "busy agents still hold the vector pass")
	testing.expect(t, bridge_embedding_query_admits(cfg, model, 4), "busy agents do not block a query embedding")
	testing.expect(t, !bridge_embedding_query_admits(cfg, model, 3), "buffer must match the model's dimensions")
	testing.expect(t, !bridge_embedding_query_admits(cfg, {}, 4), "no model selected")
}
