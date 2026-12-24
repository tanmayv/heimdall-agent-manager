package taskv2

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:thread"
import virtual "core:mem/virtual"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import agent "odin_test:hub/service/agent"
import project "odin_test:hub/service/project"
import jsonx "odin_test:lib/jsonx"
import lockorder "odin_test:lib/lockorder"

// M1 tests: leases, timers, matcher, wake delivery. Everything runs against a
// real sqlite file with the fake clock; timers are driven with fire_due(now).

// ---- fixture extensions ---------------------------------------------------------

Wake_Log :: struct {
 service: agent.Agent_Service,
 registry: project.Bridge_Runtime_Registry,
 provider_impl: sqlite.Provider_Repo_SQLite,
 providers: iface.Provider_Repository,
 project_impl: sqlite.Project_Repo_SQLite,
 projects: iface.Project_Repository,
 content_impl: sqlite.Content_Repo_SQLite,
 content: iface.Content_Repository,

	cmds: [dynamic]Wake_Command,
	// The log outlives the engine's scratch scopes (on_bridge_hello runs on a
	// per-call arena), so it owns its copies on the allocator it was created with.
	allocator: runtime.Allocator,
}

wake_log_observe :: proc(ctx: rawptr, cmd: Wake_Command) {
	log := (^Wake_Log)(ctx)
	context.allocator = log.allocator
	append(&log.cmds, Wake_Command{bridge_id = strings.clone(cmd.bridge_id), chain_id = strings.clone(cmd.chain_id), body_json = strings.clone(cmd.body_json)})
}

wake_log_destroy :: proc(log: ^Wake_Log) {
	context.allocator = log.allocator
	for c in log.cmds { delete(c.bridge_id); delete(c.chain_id); delete(c.body_json) }
	delete(log.cmds)
}

wake_log_reset :: proc(log: ^Wake_Log) {
	context.allocator = log.allocator
	for c in log.cmds { delete(c.bridge_id); delete(c.chain_id); delete(c.body_json) }
	clear(&log.cmds)
}

// wake_log_runs_for returns true when any captured wake_agent run[] names inst.
wake_log_has_run :: proc(log: ^Wake_Log, inst: string) -> bool {
	for c in log.cmds {
		if run, ok := jsonx.extract_raw_array(c.body_json, "run", false, context.temp_allocator); ok && strings.contains(run, fmt.tprintf(`"agent_instance_id":"%s"`, inst)) do return true
	}
	return false
}

wake_log_has_stop :: proc(log: ^Wake_Log, inst: string) -> bool {
	for c in log.cmds {
		if jsonx.extract_string(c.body_json,"type","",true,context.temp_allocator)=="stop_agent" {
			if jsonx.extract_string(c.body_json,"agent_instance_id","",false,context.temp_allocator)==inst do return true
		}
		if stop, ok := jsonx.extract_raw_array(c.body_json, "stop", false, context.temp_allocator); ok && strings.contains(stop, fmt.tprintf(`"%s"`, inst)) do return true
	}
	return false
}

lease_fixture :: proc(t: ^testing.T, tag: string, stop_before := "") -> (^Fixture, ^Wake_Log, bool) {
	fx, ok := fixture_open(t, tag, stop_before)
	log := new(Wake_Log)
	log.allocator = context.allocator
	log.cmds = make([dynamic]Wake_Command)
	log.providers = sqlite.new_provider_repository(&log.provider_impl, &fx.conn)
 log.projects = sqlite.new_project_repository(&log.project_impl, &fx.conn)
 log.content = sqlite.new_content_repository(&log.content_impl, &fx.conn)
 sink := project.Bridge_Command_Sink{send_runtime_command=proc(ctx:rawptr, cmd:project.Runtime_Command)->(bool,domain.Domain_Error){return true,{}}}
 log.service = agent.new_agent_service_with_runtime(&fx.agents, &fx.bridges, &log.projects, &log.content, &fx.repo, sink, &log.registry, &fx.clock, &fx.ids)
 log.service.providers = &log.providers
 // Same seed-row translation as fx.svc (fixture_wire); runtime integration
 // cases set both fakes to nil.
 log.service.fixture_start_fact = fixture_process_fact
 fx.svc.agent_service = &log.service
 fx.svc.bridge_command_sink = sink
 fx.svc.wake_observer = wake_log_observe
	fx.svc.wake_observer_ctx = rawptr(log)
	init_task_metrics()
	return fx, log, ok
}

// Confirming_Bridge answers a confirmed start (`launch_agent` with
// confirm_start) the way the Bridge does: the child reports start-success,
// then the command result names the new generation and its pid.
Confirming_Bridge :: struct {
	fx: ^Fixture,
	launches: int,
}

confirming_bridge_attach :: proc(log: ^Wake_Log, bridge: ^Confirming_Bridge) {
	log.service.bridge_command_sink.ctx = bridge
	log.service.bridge_command_sink.send_runtime_command_wait = proc(ctx: rawptr, cmd: project.Runtime_Command, _: int) -> (string, bool, domain.Domain_Error) {
		b := (^Confirming_Bridge)(ctx)
		if !jsonx.extract_bool(cmd.body_json, "confirm_start", false, true) do return "", false, domain.domain_error(.Validation_Failed, "unexpected fixture command")
		id := jsonx.extract_string(cmd.body_json, "agent_instance_id", "", false, context.temp_allocator)
		row, found, _ := iface.agent_get_instance(&b.fx.agents, id)
		if !found do return "", false, domain.domain_error(.Not_Found, "unknown instance")
		defer domain.agent_instance_destroy(&row)
		ready, ok, err := agent.mark_instance_start_success(b.fx.svc.agent_service, {kind = .Instance_Token, user_id = string(row.owner_user_id), agent_instance_id = id}, row.run_count)
		defer domain.agent_instance_destroy(&ready)
		if !ok do return "", false, err
		b.launches += 1
		return fmt.aprintf(`{{"ok":true,"command_id":"%s","payload":{{"status":"succeeded","result":{{"agent_instance_id":"%s","expected_run_count":%d,"process_pid":43,"runtime_status":"running"}}}}}}`, cmd.command_id, id, row.run_count), true, {}
	}
}

lease_fixture_close :: proc(fx: ^Fixture, log: ^Wake_Log) {
	project.bridge_runtime_registry_destroy(&log.registry)
	wake_log_destroy(log)
	free(log)
	fixture_close(fx)
}

seed_bridge :: proc(fx: ^Fixture, id: string, online := true) {
 if fx.svc.agent_service != nil {
  service := fx.svc.agent_service
  if online do _, _, _ = project.bridge_runtime_registry_accept_live(service.bridge_runtime_registry, id, false, "", "u1")
  if service.providers != nil {
   _, _ = iface.bridge_provider_status_upsert(service.providers, {bridge_id=id, provider="claude", state="present"})
   _, _ = iface.bridge_provider_setting_upsert(service.providers, {bridge_id=id, provider="claude", enabled=true})
  }
 }

	now := platform.clock_now(&fx.clock)
	_, _, _ = iface.bridge_save_bridge(&fx.bridges, domain.Bridge{bridge_id = id, owner_user_id = "u1", machine_hostname = id, status = .Online if online else .Offline, capabilities_json = `{"capabilities":[{"provider":"claude","models":["claude-fable-5-1","claude-opus-5-5","claude-sonnet-5-5"],"default_model":"claude-opus-5-5"}],"provider":"claude","default_model":"claude-opus-5-5"}`, created_at = now, updated_at = now})
}

set_bridge_status :: proc(fx: ^Fixture, id: string, online: bool) {
	b, ok, _ := iface.bridge_get_bridge(&fx.bridges, id)
	if !ok do return
	if online && fx.svc.agent_service != nil do _, _, _ = project.bridge_runtime_registry_accept_live(fx.svc.agent_service.bridge_runtime_registry, id, false, "", "u1")
 b.status = .Online if online else .Offline
	_, _, _ = iface.bridge_save_bridge(&fx.bridges, b)
}

seed_agent :: proc(fx: ^Fixture, id: string) {
	now := platform.clock_now(&fx.clock)
	_, _, _ = iface.agent_save(&fx.agents, domain.Agent{agent_id = id, owner_user_id = "u1", name = id, slug = id, template_id = domain.TEMPLATE_EMPTY_ID, state = .Active, created_at = now, updated_at = now})
}

seed_instance :: proc(fx: ^Fixture, chain: domain.Task_Chain, id, agent_id, bridge_id, runtime_status: string, role := "worker") -> domain.Agent_Instance {
	now := platform.clock_now(&fx.clock)
	inst := domain.Agent_Instance{agent_instance_id = id, owner_user_id = "u1", agent_id = agent_id, bridge_id = bridge_id, display_name = id, provider = "claude", model = "claude-opus-5-5", chain_id = string(chain.chain_id), runtime_status = runtime_status, activity_status = "idle", created_at = now, updated_at = now, last_seen_at = now}
	saved, _, _ := iface.agent_save_instance(&fx.agents, inst)
	_, _, _ = iface.taskchain_save_member(&fx.repo, domain.Task_Chain_Member{chain_id = chain.chain_id, agent_instance_id = id, agent_id = agent_id, owner_user_id = "u1", role = role, created_at = now})
	return saved
}

seed_fleet :: proc(fx: ^Fixture, chain: domain.Task_Chain, agent_id: string, capacity := 1, bridge_id := "", idle_ttl := 0, paused := false, runner := "") {
	now := platform.clock_now(&fx.clock)
	_, _ = iface.taskchain_upsert_fleet(&fx.repo, domain.Task_Chain_Fleet{task_chain_id = chain.chain_id, agent_id = agent_id, capacity = capacity, idle_ttl_seconds = idle_ttl, bridge_id = bridge_id, paused = paused, runner = runner, created_at = now, updated_at = now})
}

seed_directory :: proc(fx: ^Fixture, chain: domain.Task_Chain, id, bridge_id: string, vcs_kind: string = "") {
	now := platform.clock_now(&fx.clock)
	_, _, _ = iface.taskchain_save_directory(&fx.repo, domain.Task_Chain_Directory{directory_id = id, chain_id = chain.chain_id, owner_user_id = "u1", path = fmt.tprintf("/srv/%s", id), bridge_id = bridge_id, vcs_kind = vcs_kind, created_at = now, updated_at = now})
}

// seed_live_chain: Online bridge br_1, coordinator inst_coord (agt_c), the
// chain published+active.
seed_live_chain :: proc(t: ^testing.T, fx: ^Fixture, chain_id: string) -> domain.Task_Chain {
	seed_bridge(fx, "br_1")
	seed_agent(fx, "agt_c")
	seed_agent(fx, "agt_w")
	seed_agent(fx, "agt_r")
	chain := seed_chain(t, fx, chain_id, true)
	chain.coordinator_agent_instance_id = "inst_coord"
	_, _, _ = iface.taskchain_save_chain(&fx.repo, chain)
	seed_instance(fx, chain, "inst_coord", "agt_c", "br_1", "running", "coordinator")
	return chain
}

// publish_task creates + publishes a task through the engine entry points
// (created → published → match) and returns the fresh row.
publish_task :: proc(t: ^testing.T, fx: ^Fixture, chain: domain.Task_Chain, id: string, brief := `{"goal":"g","assignee":"agt_w"}`, priority := domain.Task_Priority.P2, kind := domain.Task_Kind.Task, bridge_pin := "") -> domain.Task {
	task := seed_task(t, fx, chain, id, brief)
	task.priority = priority
	task.kind = kind
	task.bridge_id = bridge_pin
	task.publish_state = .Published
	_, _, _ = iface.taskchain_save_task(&fx.repo, task)
	err := task_created(&fx.svc, task, Actor{kind = ACTOR_USER, id = "u1"})
	testing.expect(t, err.code == .None, fmt.tprintf("task_created %s: %s", id, err.message))
	fresh, _, _ := iface.taskchain_get_task(&fx.repo, task.task_id)
	return fresh
}

get_task :: proc(fx: ^Fixture, id: string) -> domain.Task {
	task, _, _ := iface.taskchain_get_task(&fx.repo, domain.Task_ID(id))
	return task
}

lease_of :: proc(fx: ^Fixture, inst: string) -> (domain.Task_Lease, bool) {
	l, ok, _ := iface.taskchain_get_lease_by_holder(&fx.repo, inst)
	return l, ok
}

// submit_via_release drives the shared release path the M2 `submit` verb sits
// on (release lease → event → refold → stop holder → match).
submit_via_release :: proc(t: ^testing.T, fx: ^Fixture, lease: domain.Task_Lease) {
	u, ok, _ := begin_uow(&fx.svc)
	if !testing.expect(t, ok, "begin uow") do return
	task, rok, rerr := release_in_uow(&fx.svc, &u, lease, Actor{kind = ACTOR_AGENT, id = lease.holder_instance_id}, EV_SUBMITTED, fmt.tprintf(`{{"lease_id":"%s","attempt_no":%d}}`, lease.lease_id, lease.attempt_no), "submitted")
	testing.expect(t, rok, fmt.tprintf("release: %s", rerr.message))
	if rok do _, _ = after_chain_change(&fx.svc, &u, task.chain_id, task.owner_user_id, .Lease_Released)
	_, _ = end_uow(&fx.svc, &u, rok)
}

// Since 64aea49f a generation the lease system is stopping is never
// re-granted in the same unit of work: the next generation waits for the
// bridge's exact, generation-fenced stop receipt. These helpers play a bridge
// that honours the stop, along the production path (bridge_handlers.odin):
// apply_task_stop_receipt, on_match_process_stopped, then the engine turn
// drains the scoped Process_Verified match.

// bridge_confirm_stop confirms the stop of the instance's current generation
// and runs the rematch it queues.
bridge_confirm_stop :: proc(fx: ^Fixture, inst_id: string) -> bool {
	cur, found, _ := iface.agent_get_instance(&fx.agents, inst_id)
	if !found do return false
	defer domain.agent_instance_destroy(&cur)
	command := agent.task_stop_command_id(inst_id, cur.run_count)
	defer delete(command)
	result := strings.concatenate({`{"ok":true,"command_id":"`, command, `","payload":{"status":"succeeded","result":{"agent_instance_id":"`, inst_id, `","expected_run_count":`, fmt.tprintf("%d", cur.run_count), `,"runtime_status":"stopped"}}}`}, context.temp_allocator)
	row, applied := agent.apply_task_stop_receipt(fx.svc.agent_service, cur.bridge_id, command, result, cur.owner_user_id)
	defer domain.agent_instance_destroy(&row)
	if !applied do return false
	on_match_process_stopped(&fx.svc, row)
	for len(fx.svc.pending_match_probes) > 0 do drain_match_probe(&fx.svc)
	return true
}

confirm_stop_and_rematch :: proc(t: ^testing.T, fx: ^Fixture, inst_id: string, loc := #caller_location) -> bool {
	return testing.expectf(t, bridge_confirm_stop(fx, inst_id), "stop receipt for %s applies", inst_id, loc = loc)
}

// confirm_pending_stops: the bridge confirms every outstanding lease-system
// stop in the chain (a lease stop intent, no task, not yet confirmed).
// Returns how many stops it confirmed.
confirm_pending_stops :: proc(fx: ^Fixture, chain: domain.Task_Chain) -> int {
	insts, _ := iface.agent_list_instances_by_chain(&fx.agents, chain.owner_user_id, string(chain.chain_id))
	defer domain.agent_instances_destroy(insts)
	n := 0
	for inst in insts {
		if !lease_stop_reason(inst.stop_reason) || inst.current_task_id != "" || inst.status_message == "pty_stop_confirmed" do continue
		if bridge_confirm_stop(fx, inst.agent_instance_id) do n += 1
	}
	return n
}

count_events :: proc(fx: ^Fixture, task_id, kind: string) -> int {
	evs, _ := iface.taskchain_list_events_by_task(&fx.repo, domain.Task_ID(task_id), "u1")
	n := 0
	for e in evs do if e.kind == kind do n += 1
	return n
}

last_event_payload :: proc(fx: ^Fixture, task_id, kind: string) -> string {
	evs, _ := iface.taskchain_list_events_by_task(&fx.repo, domain.Task_ID(task_id), "u1")
	for i := len(evs) - 1; i >= 0; i -= 1 do if evs[i].kind == kind do return evs[i].payload_json
	return ""
}

// ---- matcher: grants + wake ---------------------------------------------------------

@(test)
test_start_success_wins_late_dispatch_failure_without_new_generation :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t,"life6_readiness")
	defer lease_fixture_close(fx,log)
	if !ok do return
	chain := seed_live_chain(t,fx,"chain_life6_readiness")
	seed_fleet(fx,chain,"agt_w")
	seed_instance(fx,chain,"inst_w1","agt_w","br_1","stopped")
	_ = publish_task(t,fx,chain,"task_1")
	before, held := lease_of(fx,"inst_w1")
	if !testing.expect(t,held) do return
	inst, _, _ := iface.agent_get_instance(&fx.agents,"inst_w1")
	testing.expect_value(t,inst.run_count,1)
	testing.expect_value(t,len(log.cmds),1)
	first_command := strings.clone(log.cmds[0].body_json)
	defer delete(first_command)
	testing.expect(t,strings.contains(first_command,`"run_count":1`))
	on_start_success(&fx.svc,inst)
	wake_log_reset(log)
	on_dispatch_failed(&fx.svc,before.lease_id,"delayed send error after readiness")
	after, still_held := lease_of(fx,"inst_w1")
	testing.expect(t,still_held)
	testing.expect_value(t,after.lease_id,before.lease_id)
	testing.expect(t,after.confirmed_at!="")
	testing.expect_value(t,after.phase,"active")
	testing.expect_value(t,get_task(fx,"task_1").state,domain.Task_State.In_Progress)
	current, _, _ := iface.agent_get_instance(&fx.agents,"inst_w1")
	testing.expect_value(t,current.run_count,1)
	testing.expect_value(t,len(log.cmds),0)
	testing.expect_value(t,log.registry.active_instances,1)
}

// Ports test_dynamic_fleet_scheduling_and_queuing_lifecycle: an idle warm
// worker gets the lease (wake run[] with lease_id + pack), capacity 1 queues the
// rest, and when the slot frees the P0 task goes first.
@(test)
test_matcher_grants_idle_worker_and_queues_by_priority :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "m_sched")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_s")
	seed_fleet(fx, chain, "agt_w", capacity = 1)
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")

	t1 := publish_task(t, fx, chain, "task_1", priority = .P1)
	testing.expect_value(t, t1.state, domain.Task_State.In_Progress)
	testing.expect_value(t, t1.attempt_no, 1)
	lease, held := lease_of(fx, "inst_w1")
	testing.expect(t, held, "inst_w1 holds the lease")
	testing.expect_value(t, lease.task_id, t1.task_id)
	testing.expect_value(t, lease.kind, domain.LEASE_KIND_WORK)
	testing.expect_value(t, lease.bridge_id, "br_1")
	testing.expect_value(t, lease.delivery, domain.LEASE_DELIVERY_WAKE)
	testing.expect(t, lease.confirmed_at == "", "wake lease starts unconfirmed")
	inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
	testing.expect_value(t, inst.current_task_id, "task_1")
	testing.expect_value(t, inst.current_task_role, domain.Current_Task_Role.Work)
	// wake_agent carries the lease + pack, one command for br_1 × chain
	testing.expect(t, wake_log_has_run(log, "inst_w1"), "wake run[] names inst_w1")
	if len(log.cmds) > 0 {
		body := log.cmds[len(log.cmds)-1].body_json
		testing.expect(t, strings.contains(body, fmt.tprintf(`"lease_id":"%s"`, lease.lease_id)), "run entry carries lease_id")
		testing.expect(t, strings.contains(body, `"pack":{"version":1`), "run entry carries the context pack")
		testing.expect(t, strings.contains(body, `"role":"worker"`), "role worker")
		testing.expect(t, strings.contains(body, `"agent_id":"agt_w"`), "enriched descriptor agent_id")
		testing.expect(t, !strings.contains(body, `"agent_instance_id":"inst_coord"`) && !wake_log_has_stop(log, "inst_coord"), "coordinator never in run[]/stop[]")
	}
	// capacity 1 → the next two tasks wait
	t2 := publish_task(t, fx, chain, "task_2", priority = .P2)
	t3 := publish_task(t, fx, chain, "task_3", priority = .P0)
	testing.expect_value(t, t2.state, domain.Task_State.Ready)
	testing.expect_value(t, t3.state, domain.Task_State.Ready)
	testing.expect(t, strings.contains(get_task(fx, "task_1").brief_json, "goal"), "brief kept")
	// submit task_1 → holder stopped, P0 task_3 granted to the same (now free) instance
	submit_via_release(t, fx, lease)
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.Done) // no reviewers, no user approval
	testing.expect(t, wake_log_has_stop(log, "inst_w1"), "completion stops the holder before any re-grant")
	wake_log_reset(log)
	confirm_stop_and_rematch(t, fx, "inst_w1")
	testing.expect_value(t, get_task(fx, "task_3").state, domain.Task_State.In_Progress)
	testing.expect_value(t, get_task(fx, "task_2").state, domain.Task_State.Ready)
	l3, held3 := lease_of(fx, "inst_w1")
	testing.expect(t, held3 && l3.task_id == "task_3", "inst_w1 re-leased on the P0 task")
	testing.expect(t, wake_log_has_run(log, "inst_w1"), "re-wake (fresh context) for the new lease")
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "an instance in run[] is never also in stop[]")
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "sched")
}

@(test)
test_gate_never_granted :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "m_gate")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_g")
	seed_fleet(fx, chain, "agt_w")
	inst := seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	// Gates are workflow-generated; manual tickets cannot change kind.
	_, defined, define_err := workflow_define(&fx.svc, "u1", `{"schema":"workflow.v1","name":"gate_fixture","stages":[{"key":"approve","kind":"gate","approver":"user"}]}`)
	if !testing.expect(t, defined, define_err.message) do return
	run, ran, run_err := workflow_run(&fx.svc, "u1", Actor{kind = ACTOR_USER, id = "u1"}, Workflow_Run_Input{chain_id = string(chain.chain_id), ref = "gate_fixture", request_id = "gate_fixture"})
	if !testing.expect(t, ran, run_err.message) do return
	wf, _, _ := workflow_context(&fx.svc, run.run_id, "u1")
	tasks, _ := workflow_execution_tasks(&fx.svc, wf)
	if !testing.expect(t, len(tasks) == 1, "one generated gate") do return
	gate := tasks[0]
	// A gate awaits a decision and is never ready or leased to a worker.
	testing.expect_value(t, gate.state, domain.Task_State.In_Review)
	_, held := lease_of(fx, "inst_w1")
	testing.expect(t, !held, "matcher skips gates")
	// a direct grant is refused even for a (hypothetically) ready gate
	forced := gate
	forced.state = .Ready
	u, _, _ := begin_uow(&fx.svc)
	_, gok, gerr := grant_in_uow(&fx.svc, &u, Grant_Request{chain = chain, task = forced, instance = inst, kind = domain.LEASE_KIND_WORK, placement = Placement{bridge_id = "br_1"}, actor = hub_actor()})
	_, _ = end_uow(&fx.svc, &u, false)
	testing.expect(t, !gok && gerr.code == .Conflict, "grant_in_uow refuses gates")
	// lease.next from the worker: none
	res, nok, _ := lease_next(&fx.svc, contracts.Auth_Context{kind = .Instance_Token, user_id = "u1", agent_instance_id = "inst_w1"}, Lease_Next_Input{})
	testing.expect(t, nok && res.status == "none", "lease.next finds nothing on a gate-only chain")
}

@(test)
test_one_work_lease_per_directory :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "m_dir")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_d")
	seed_directory(fx, chain, "dir_1", "br_1")
	seed_fleet(fx, chain, "agt_w", capacity = 3)
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_w2", "agt_w", "br_1", "idle")
	t1 := publish_task(t, fx, chain, "task_1")
	t2 := publish_task(t, fx, chain, "task_2")
	testing.expect_value(t, t1.state, domain.Task_State.In_Progress)
	testing.expect_value(t, t2.state, domain.Task_State.Ready) // second worker is free but the directory is busy
	leases, _ := iface.taskchain_list_leases_by_chain(&fx.repo, chain.chain_id)
	testing.expect_value(t, len(leases), 1)
	// a second bridge with its own directory gets its own lease
	seed_bridge(fx, "br_2")
	seed_directory(fx, chain, "dir_2", "br_2")
	seed_instance(fx, chain, "inst_w3", "agt_w", "br_2", "idle")
	seed_fleet(fx, chain, "agt_w", capacity = 3) // fleet_changed trigger
	testing.expect(t, fleet_changed(&fx.svc, chain).code == .None, "fleet_changed")
	// task_2 has no pin: placement follows the reusable instance on br_2,
	// whose directory is free (REQ-SCHED-31).
	testing.expect_value(t, get_task(fx, "task_2").state, domain.Task_State.In_Progress)
	l2, held := lease_of(fx, "inst_w3")
	testing.expect(t, held && l2.bridge_id == "br_2" && l2.task_id == "task_2", "unpinned task placed on br_2's free directory")
	// Both directories are now busy: a task pinned to either bridge waits.
	t3 := publish_task(t, fx, chain, "task_3", bridge_pin = "br_2")
	testing.expect_value(t, t3.state, domain.Task_State.Ready)
	leases, _ = iface.taskchain_list_leases_by_chain(&fx.repo, chain.chain_id)
	testing.expect_value(t, len(leases), 2)
}

@(test)
test_per_lease_worktrees_lifts_directory_cap :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "m_wt")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_wt")
	// Seed a directory with vcs_kind = "git" (supports per-lease worktrees, M5)
	seed_directory(fx, chain, "dir_git", "br_1", "git")
	seed_fleet(fx, chain, "agt_w", capacity = 4)
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_w2", "agt_w", "br_1", "idle")
	t1 := publish_task(t, fx, chain, "task_1")
	t2 := publish_task(t, fx, chain, "task_2")
	// Under per-lease worktrees, BOTH tasks are granted concurrent work leases!
	testing.expect_value(t, t1.state, domain.Task_State.In_Progress)
	testing.expect_value(t, t2.state, domain.Task_State.In_Progress)
	leases, _ := iface.taskchain_list_leases_by_chain(&fx.repo, chain.chain_id)
	testing.expect_value(t, len(leases), 2)
}

// Ports bridge pinning + live-count scope: a task pinned to br_2 is never
// granted to a br_1 instance; an offline placement bridge holds the task until
// hello.
@(test)
test_bridge_pin_and_offline_hold_until_hello :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "m_pin")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_pin")
	seed_bridge(fx, "br_2", online = false)
	seed_fleet(fx, chain, "agt_w", capacity = 2)
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_w2", "agt_w", "br_2", "idle")
	task := publish_task(t, fx, chain, "task_pinned", bridge_pin = "br_2")
	testing.expect_value(t, task.state, domain.Task_State.Ready)
	testing.expect(t, strings.contains(placement_body(fx, string(task.task_id)), "bridge_offline"), "offline placement is separate from task state")
	_, h1 := lease_of(fx, "inst_w1")
	testing.expect(t, !h1, "br_1 instance never gets a br_2-pinned task")
	// bridge comes online → hello → match
	set_bridge_status(fx, "br_2", true)
	on_bridge_hello(&fx.svc, "br_2", []string{"inst_w2"})
	// The hello sweep stops the orphaned lease-free inst_w2 (no idle_since);
	// its next generation takes the pinned task once that stop is confirmed.
	testing.expect(t, bridge_confirm_stop(fx, "inst_w2"), "stop receipt applies")
	testing.expect_value(t, get_task(fx, "task_pinned").state, domain.Task_State.In_Progress)
	l2, h2 := lease_of(fx, "inst_w2")
	testing.expect(t, h2 && l2.bridge_id == "br_2", "granted on hello to the br_2 instance")
}

// ---- timers ---------------------------------------------------------------------------

@(test)
test_elapsed_time_and_api_activity_keep_assignment :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t_ttl")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_t_ttl")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1")
	confirm_holder(fx, "inst_w1")
	lease, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held, "leased") do return

	wake_log_reset(log)
	fixture_advance(fx, 600)
	touch_instance(&fx.svc, "inst_w1")
	moved, _ := lease_of(fx, "inst_w1")
	testing.expect_value(t, moved.expires_at, "")
	testing.expect_value(t, moved.last_beat_at, lease.last_beat_at)
	fixture_advance(fx, LEASE_HARD_CAP_SECONDS * 2)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	after, still := lease_of(fx, "inst_w1")
	testing.expect(t, still && after.lease_id == lease.lease_id, "time and unrelated API activity preserve assignment")
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.In_Progress)
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_EXPIRED), 0)
	testing.expect_value(t, count_events(fx, "task_1", EV_BLOCKED), 0)
	testing.expect_value(t, len(log.cmds), 0)
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "durable elapsed")
}

@(test)
test_progress_notes_do_not_create_deadlines :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t_cap")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_t_cap")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1")
	confirm_holder(fx, "inst_w1")
	lease, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held, "leased") do return

	testing.expect_value(t, lease.expires_at, "")
	testing.expect_value(t, lease.hard_deadline_at, "")
	for i in 0..<13 {
		fixture_advance(fx, 300)
		l, hok, _ := lease_heartbeat(&fx.svc, inst_auth("inst_w1"), Lease_Heartbeat_Input{note = "progress"})
		testing.expect(t, hok && l.lease_id == lease.lease_id, fmt.tprintf("progress note %d preserves assignment", i))
		testing.expect_value(t, l.expires_at, "")
		testing.expect_value(t, l.hard_deadline_at, "")
		_ = fire_due(&fx.svc, now_ms(&fx.clock))
	}
	testing.expect_value(t, count_events(fx, "task_1", EV_HEARTBEAT), 13)
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_EXPIRED), 0)
	testing.expect_value(t, get_task(fx, "task_1").attempt_no, lease.attempt_no)
}

@(test)
test_grant_unconfirmed_resends_once_then_blocks_dispatch :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t_unconf")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_unconf")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1")
	lease, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held, "leased") do return
	testing.expect_value(t, len(log.cmds), 1)
	wake_log_reset(log)
	// 180 s: no start-success → re-send once
	fixture_advance(fx, GRANT_UNCONFIRMED_SECONDS + 1)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect(t, wake_log_has_run(log, "inst_w1"), "wake re-sent once")
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_RESENT), 1)
	l, still := lease_of(fx, "inst_w1")
	testing.expect(t, still && l.lease_id == lease.lease_id, "lease kept after resend")
	// another 180 s: still unconfirmed → dispatch block, without spending work budget
	fixture_advance(fx, GRANT_UNCONFIRMED_SECONDS + 1)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	blocked := get_task(fx, "task_1")
	testing.expect_value(t, blocked.state, domain.Task_State.Backlog)
	testing.expect(t, strings.contains(blocked.blocked_on_json, `"kind":"agent_not_running"`) && strings.contains(blocked.blocked_on_json, "startup was not confirmed"), "unconfirmed delivery blocks with a reason")
	waiting, held_after_timeout := lease_of(fx, "inst_w1")
	testing.expect(t, held_after_timeout && waiting.phase == "waiting", "failed startup retains ownership without automatic retry")
	attempts, _ := iface.taskchain_list_attempts_by_task(&fx.repo, blocked.task_id, "u1")
	testing.expect(t, len(attempts) == 1 && !attempts[0].counts_toward_budget, "unconfirmed startup is non-counting")
	// Explicit retry grants again; start-success confirms it and stops the clock.
	_, answered, _ := task_answer(&fx.svc, blocked, Actor{kind = ACTOR_USER, id = "u1"}, "fixed startup")
	testing.expect(t, answered, "explicit retry unblocks")
	l2, held2 := lease_of(fx, "inst_w1")
	if testing.expect(t, held2 && l2.lease_id != lease.lease_id, "re-granted a new lease") {
		inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
		on_start_success(&fx.svc, inst)
		l3, _ := lease_of(fx, "inst_w1")
		testing.expect(t, l3.confirmed_at != "", "confirmed by start-success")
		fixture_advance(fx, GRANT_UNCONFIRMED_SECONDS * 2 + 2)
		_ = fire_due(&fx.svc, now_ms(&fx.clock))
		l4, held4 := lease_of(fx, "inst_w1")
		testing.expect(t, held4 && l4.lease_id == l3.lease_id, "confirmed lease is not expired by the unconfirmed timers")
	}
}

// Outside a savepoint no move_effects has created the stops key, so the flush
// sees a run with no stops entry at all.
@(test)
test_unconfirmed_redelivery_outside_savepoint_flushes_run_without_stops :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t_unconf_flat")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_unconf_flat")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1")
	lease, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held && lease.confirmed_at == "", "unconfirmed lease") do return
	wake_log_reset(log)
	u, opened, err := begin_uow(&fx.svc)
	if !testing.expect(t, opened, err.message) do return
	effect_wake_lease(&fx.svc, &u, lease, get_task(fx, "task_1"))
	testing.expect_value(t, len(u.effects.runs), 1)
	testing.expect_value(t, len(u.effects.stops), 0)
	committed, cerr := end_uow(&fx.svc, &u, true)
	testing.expect(t, committed, cerr.message)
	testing.expect_value(t, len(log.cmds), 1)
	testing.expect(t, wake_log_has_run(log, "inst_w1"), "wake re-sent")
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "no stop sent")
}

// A savepoint that only queued stops merges into a parent with no runs for that
// key; a parent restart of the same instance still wins over the stop.
@(test)
test_move_effects_merges_stops_without_parent_runs :: proc(t: ^testing.T) {
	inst := domain.Agent_Instance{agent_instance_id = "inst_w1", bridge_id = "br_1", run_count = 3}
	key := strings.concatenate({"br_1", "\x00", "chain_1"}, context.temp_allocator)
	parent, child: Uow
	defer destroy_effects(&parent.effects)
	effect_stop(&child, inst, "chain_1", STOP_REASON_IDLE_TTL)
	move_effects(&parent.effects, &child.effects)
	stops, has := parent.effects.stops[key]
	if testing.expect(t, has && len(stops) == 1, "stop merged") {
		testing.expect_value(t, stops[0].instance_id, "inst_w1")
		testing.expect_value(t, stops[0].run_count, 3)
	}

	restarting, stopping: Uow
	defer destroy_effects(&restarting.effects)
	run_key := effects_key(&restarting.effects, "br_1", "chain_1")
	runs := make([dynamic]Lease_Wake)
	append(&runs, Lease_Wake{agent_instance_id = "inst_w1"})
	restarting.effects.runs[run_key] = runs
	effect_stop(&stopping, inst, "chain_1", STOP_REASON_IDLE_TTL)
	move_effects(&restarting.effects, &stopping.effects)
	testing.expect_value(t, len(restarting.effects.stops[key]), 0)
}

@(test)
test_idle_ttl_stops_stranded_instance :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t_idle")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_idle")
	seed_fleet(fx, chain, "agt_w", idle_ttl = 120)
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1")
	lease, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held, "leased") do return
	// submit: task_1 has no review roles, so it goes straight to done and the
	// holder is stopped by task completion (T8), not by the submit itself.
	wake_log_reset(log)
	submit_via_release(t, fx, lease)
	testing.expect(t, wake_log_has_stop(log, "inst_w1"), "task completion stops the holder")
	// Simulate the bridge not honouring it (instance still live) → idle_ttl fires a stop again.
	wake_log_reset(log)
	fixture_advance(fx, 121)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect(t, wake_log_has_stop(log, "inst_w1"), "idle_ttl stop[] for a stranded live instance")
	// never the coordinator
	testing.expect(t, !wake_log_has_stop(log, "inst_coord"), "coordinator exempt")
	// an instance that picked up a new lease meanwhile is left alone (the
	// bridge finally confirms the stop, so a new generation can be granted)
	testing.expect(t, bridge_confirm_stop(fx, "inst_w1"), "stop receipt applies")
	wake_log_reset(log)
	_ = publish_task(t, fx, chain, "task_2")
	_, held2 := lease_of(fx, "inst_w1")
	testing.expect(t, held2, "re-leased")
	fixture_advance(fx, 121)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect(t, !wake_log_has_stop(log, "inst_w1"), "idle_ttl is a no-op for a lease holder")
}

@(test)
test_ready_unclaimed_alert_and_blocked_realert :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "t_alerts")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_alerts")
	// no fleet → nobody can take it
	_ = publish_task(t, fx, chain, "task_1")
	fixture_advance(fx, READY_UNCLAIMED_SECONDS + 1)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect_value(t, count_events(fx, "task_1", EV_READY_UNCLAIMED), 1)
	// blocked on human (block event) → 24 h re-alert, re-armed
	task := get_task(fx, "task_1")
	u, _, _ := begin_uow(&fx.svc)
	_, _, _, _ = record_event(&fx.svc, &u, task, hub_actor(), EV_BLOCKED, `{"attempt_no":0,"waiting_on":{"kind":"human","reason":"need a decision"}}`)
	_, _ = end_uow(&fx.svc, &u, true)
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.Backlog)
	fixture_advance(fx, BLOCKED_REALERT_SECONDS + 1)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect_value(t, count_events(fx, "task_1", EV_BLOCKED_REALERT), 1)
	fixture_advance(fx, BLOCKED_REALERT_SECONDS + 1)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect_value(t, count_events(fx, "task_1", EV_BLOCKED_REALERT), 2)
}

// ---- chokepoints ------------------------------------------------------------------------

// A delayed terminal hook must not revoke the recovered process's claim.
@(test)
test_delayed_terminal_hook_preserves_recovered_holder :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c_terminal_recovered")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_terminal_recovered")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1")
	confirm_holder(fx, "inst_w1")
	original, held := lease_of(fx, "inst_w1")
	testing.expect(t, held)
	inst, found, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
	testing.expect(t, found)
	inst.runtime_status = "running"
	_, saved, _ := iface.agent_save_instance(&fx.agents, inst)
	testing.expect(t, saved)
	wake_log_reset(log)
	on_instance_terminal(&fx.svc, "inst_w1")
	current, still_held := lease_of(fx, "inst_w1")
	testing.expect(t, still_held && current.lease_id == original.lease_id && current.phase == original.phase)
	testing.expect_value(t, count_events(fx, "task_1", EV_BLOCKED), 0)
	testing.expect(t, !wake_log_has_run(log, "inst_w1") && !wake_log_has_stop(log, "inst_w1"))
}

// A confirmed dead holder parks without spending the attempt budget.
@(test)
test_instance_terminal_blocks_until_explicit_retry :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c_term")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_term")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1")
	confirm_holder(fx, "inst_w1")
	inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
	inst.runtime_status = "stopped"
	_, _, _ = iface.agent_save_instance(&fx.agents, inst)
	wake_log_reset(log)
	on_instance_terminal(&fx.svc, "inst_w1")
	_, held := lease_of(fx, "inst_w1")
	parked := get_task(fx, "task_1")
	testing.expect(t, held && parked.state == .Backlog && is_agent_not_running_block(parked.blocked_on_json), "dead holder parks on user while retaining ownership")
	testing.expect(t, !wake_log_has_run(log, "inst_w1") && !wake_log_has_stop(log, "inst_w1"), "dead process is not automatically restarted or stopped")
	testing.expect_value(t, parked.attempt_no, 1)
	on_instance_terminal(&fx.svc, "inst_w1")
	testing.expect_value(t, count_events(fx, "task_1", EV_BLOCKED), 1)
	// The retained claim's Start is a confirmed relaunch (start_instance_confirmed).
	bridge := Confirming_Bridge{fx = fx}
	confirming_bridge_attach(log, &bridge)
	gen := inst.run_count
	started, err := start_task_agent(&fx.svc, contracts.Auth_Context{kind = .Session, user_id = "u1"}, parked.task_id)
	testing.expectf(t, started && err.code == .None && bridge.launches == 1, "explicit user retry dispatches warm instance (%v %s)", err.code, err.message)
	relaunched, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
	testing.expect_value(t, relaunched.run_count, gen + 1)
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "term")
}

// A generic user start/restart: the agent's own start-success recovers the
// parked task with no second ticket answer; a duplicate signal is a no-op.
// Since 64aea49f any live process answers the block: the readiness flag is not
// required (user decision 2026-11-28, T2).
@(test)
test_start_success_recovers_matching_agent_block :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c_ready")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_ready")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1")
	confirm_holder(fx, "inst_w1")
	inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
	inst.runtime_status = "stopped"
	_, _, _ = iface.agent_save_instance(&fx.agents, inst)
	on_instance_terminal(&fx.svc, "inst_w1")
	if !testing.expect(t, is_agent_not_running_block(get_task(fx, "task_1").blocked_on_json), "dead holder parks") do return
	// A live (still starting) process already answers the block.
	inst.runtime_status = "starting"
	_, _, _ = iface.agent_save_instance(&fx.agents, inst)
	on_start_success(&fx.svc, inst)
	_, held := lease_of(fx, "inst_w1")
	testing.expect(t, held && get_task(fx, "task_1").blocked_on_json == "", "a live process answers and regrants")
	// Readiness and a duplicate signal are no-ops.
	inst.runtime_status = "running"
	_, _, _ = iface.agent_save_instance(&fx.agents, inst)
	on_start_success(&fx.svc, inst)
	on_start_success(&fx.svc, inst)
	leases, _ := iface.taskchain_list_leases_by_chain(&fx.repo, chain.chain_id)
	testing.expect_value(t, len(leases), 1)
	testing.expect_value(t, count_events(fx, "task_1", EV_ANSWERED), 1)
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "ready")
}

// An owed reviewer whose only instance the user stopped is surfaced once as an
// agent_not_running block (no silent starvation, no replacement launch); the
// user's later start of that instance recovers the review with no answer.
@(test)
test_unplaceable_reviewer_blocks_until_ready :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c_rev_block")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_rev_block")
	seed_fleet(fx, chain, "agt_w")
	seed_fleet(fx, chain, "agt_r")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	r := seed_instance(fx, chain, "inst_r1", "agt_r", "br_1", "stopped")
	r.stopped_by = agent.STOPPED_BY_USER
	_, _, _ = iface.agent_save_instance(&fx.agents, r)
	_ = publish_task(t, fx, chain, "task_1", brief = `{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r"]}`)
	confirm_holder(fx, "inst_w1")
	_, sok, serr := lease_submit(&fx.svc, inst_auth("inst_w1"), Submit_Input{summary = "v1", vcs_json = `{"head":"h1","dirty":false}`})
	if !testing.expect(t, sok, fmt.tprintf("submit: %s", serr.message)) do return
	parked := get_task(fx, "task_1")
	testing.expect(t, parked.state == .Backlog && strings.contains(parked.blocked_on_json, `"agent_id":"agt_r"`), "unplaceable reviewer is surfaced")
	_, r_held := lease_of(fx, "inst_r1")
	testing.expect(t, !r_held, "user-stopped reviewer is not granted")
	// The user starts it (clears the stop); its readiness resumes the review.
	r.stopped_by = ""
	r.runtime_status = "running"
	_, _, _ = iface.agent_save_instance(&fx.agents, r)
	on_start_success(&fx.svc, r)
	rl, rh := lease_of(fx, "inst_r1")
	testing.expect(t, rh && rl.kind == domain.LEASE_KIND_REVIEW, "review re-granted on readiness")
	testing.expect_value(t, count_events(fx, "task_1", EV_BLOCKED), 1)
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "rev_block")
}

@(test)
test_bridge_hello_stops_orphan_without_lease :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c_hello")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_hello")
	seed_fleet(fx, chain, "agt_w", capacity = 2)
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_w2", "agt_w", "br_1", "running")
	_ = publish_task(t, fx, chain, "task_1")
	confirm_holder(fx, "inst_w1")
	lease, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held, "w1 leased") do return
	// Bridge disconnects: instances go `unreachable`, the bridge Offline. That is
	// absence, not death — the lease stays (B2).
	bridge_disconnect(fx, "br_1")
	l_after, still := lease_of(fx, "inst_w1")
	testing.expect(t, still && l_after.lease_id == lease.lease_id, "disconnect alone keeps the lease")
	// An extended outage preserves the durable assignment.
	fixture_advance(fx, LEASE_HARD_CAP_SECONDS * 2)
	wake_log_reset(log)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.In_Progress)
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_EXPIRED), 0)
	leases_mid, _ := iface.taskchain_list_leases_by_chain(&fx.repo, chain.chain_id)
	testing.expect(t, len(leases_mid) == 1 && leases_mid[0].lease_id == lease.lease_id, "outage retains original owner")
	testing.expect_value(t, len(log.cmds), 0)
	// Reconnect: both workers still report active (the orphan w1 kept running).
	wake_log_reset(log)
	bridge_reconnect(fx, "br_1", []string{"inst_coord", "inst_w1", "inst_w2"})
	on_bridge_hello(&fx.svc, "br_1", []string{"inst_coord", "inst_w1", "inst_w2"})
	// The proven outage block is answered by the hello itself; a duplicate
	// hello finds nothing to answer and grants no second lease.
	testing.expect_value(t, get_task(fx, "task_1").blocked_on_json, "")
	on_bridge_hello(&fx.svc, "br_1", []string{"inst_coord", "inst_w1", "inst_w2"})
	// exactly one holder, the other stopped; never the coordinator
	holder := ""
	if l, h := lease_of(fx, "inst_w1"); h && l.task_id == "task_1" do holder = "inst_w1"
	if l, h := lease_of(fx, "inst_w2"); h && l.task_id == "task_1" do holder = "inst_w2"
	testing.expect(t, holder != "", "task re-granted on hello")
	leases_end, _ := iface.taskchain_list_leases_by_chain(&fx.repo, chain.chain_id)
	testing.expect_value(t, len(leases_end), 1)
	other := "inst_w2" if holder == "inst_w1" else "inst_w1"
	testing.expect(t, !wake_log_has_run(log, holder), "retained holder does not receive a duplicate grant")
	testing.expect(t, wake_log_has_stop(log, other), "lease-less live worker stopped on hello")
	testing.expect(t, !wake_log_has_stop(log, "inst_coord"), "coordinator never stopped")
}

// bridge_disconnect mirrors bridge_ws_disconnect: bridge Offline, every active
// instance `unreachable`, then the terminal chokepoint for each (after unlock).
bridge_disconnect :: proc(fx: ^Fixture, bridge_id: string) {
	set_bridge_status(fx, bridge_id, false)
	insts, _ := iface.agent_list_instances_by_bridge(&fx.agents, bridge_id)
	for inst in insts {
		if inst.runtime_status != "running" && inst.runtime_status != "idle" && inst.runtime_status != "busy" do continue
		row := inst
		row.runtime_status = "unreachable"
		row.updated_at = platform.clock_now(&fx.clock)
		_, _, _ = iface.agent_save_instance(&fx.agents, row)
		on_instance_terminal(&fx.svc, inst.agent_instance_id)
	}
}

// bridge_reconnect mirrors the hello path before on_bridge_hello: bridge
// Online, reported-active instances back to running.
bridge_reconnect :: proc(fx: ^Fixture, bridge_id: string, active: []string) {
	set_bridge_status(fx, bridge_id, true)
	for id in active {
		inst, ok, _ := iface.agent_get_instance(&fx.agents, id)
		if !ok do continue
		inst.runtime_status = "running"
		inst.last_seen_at = platform.clock_now(&fx.clock)
		_, _, _ = iface.agent_save_instance(&fx.agents, inst)
	}
}

// B2: a WS blip under the TTL is invisible to the lease system.
@(test)
test_bridge_blip_under_ttl_keeps_lease :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c_blip")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_blip")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1")
	confirm_holder(fx, "inst_w1")
	lease, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held, "leased") do return
	wake_log_reset(log)
	bridge_disconnect(fx, "br_1")
	fixture_advance(fx, 60)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	bridge_reconnect(fx, "br_1", []string{"inst_coord", "inst_w1"})
	on_bridge_hello(&fx.svc, "br_1", []string{"inst_coord", "inst_w1"})
	same, still := lease_of(fx, "inst_w1")
	testing.expect(t, still && same.lease_id == lease.lease_id, "same lease after the blip")
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_EXPIRED), 0)
	testing.expect_value(t, get_task(fx, "task_1").attempt_no, 1)
	testing.expect(t, !wake_log_has_stop(log, "inst_w1") && !wake_log_has_run(log, "inst_w1"), "holder neither stopped nor restarted")
	// A REAL death reported while the bridge is Online still expires at once.
	// A projected status is not evidence; the bridge's generation-bound
	// roster is (drain_instance_terminal_probes: instance gone, bridge Online).
	inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
	on_instance_terminal(&fx.svc, "inst_w1", &inst, same.lease_id, absence = .missing_from_pty_roster)
	testing.expect_value(t, count_events(fx, "task_1", EV_BLOCKED), 1)
	testing.expect(t, is_agent_not_running_block(get_task(fx, "task_1").blocked_on_json), "dead holder blocks when bridge is online")
}

// B3: cancelling a leased task reclaims the lease and never re-grants it.
@(test)
test_cancel_leased_task_leaves_no_lease_and_stops_holder :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c_cancel_leased")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_cl")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	task := publish_task(t, fx, chain, "task_1")
	confirm_holder(fx, "inst_w1")
	_, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held, "leased") do return
	wake_log_reset(log)
	testing.expect(t, cancel_task(&fx.svc, get_task(fx, "task_1"), Actor{kind = ACTOR_USER, id = "u1"}, "scope cut").code == .None, "cancel")
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.Cancelled)
	leases, _ := iface.taskchain_list_leases_by_task(&fx.repo, task.task_id)
	testing.expect_value(t, len(leases), 0)
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_EXPIRED), 1)
	testing.expect(t, strings.contains(last_event_payload(fx, "task_1", EV_LEASE_EXPIRED), `"reason":"replaced"`), "administrative revocation does not spend the failure budget")
	testing.expect(t, strings.contains(last_event_payload(fx, "task_1", EV_LEASE_EXPIRED), `"administrative_reason":"scope cut"`), "revocation preserves the cancellation reason")
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_GRANTED), 1)
	testing.expect(t, wake_log_has_stop(log, "inst_w1"), "holder stopped")
	testing.expect(t, !wake_log_has_run(log, "inst_w1"), "holder NOT re-woken")
	inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
	testing.expect(t, inst.current_task_id == "", "pointer cleared")
	attempts, _ := iface.taskchain_list_attempts_by_task(&fx.repo, task.task_id, "u1")
	testing.expect(t, len(attempts) == 1 && attempts[0].ended_at != "", "single attempt, closed")
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "cancel leased")
}

// B1: the single allowed lock order is tx_mutex → connection state_mutex. A
// unit of work begun while a state_mutex is held is a violation.
@(test)
test_lock_order_uow_under_state_mutex_is_a_violation :: proc(t: ^testing.T) {
	when ODIN_DEBUG {
		// begin would panic by design; only the bookkeeping is checked here.
		lockorder.state_mutex_enter()
		testing.expect(t, lockorder.state_mutex_held(), "held")
		lockorder.state_mutex_leave()
		testing.expect(t, !lockorder.state_mutex_held(), "released")
	} else {
		fx, ok := fixture_open(t, "lockorder")
		defer fixture_close(fx)
		if !ok do return
		before := lockorder.violations
		lockorder.state_mutex_enter()
		u, bok, _ := begin_uow(&fx.svc)
		lockorder.state_mutex_leave()
		if bok do _, _ = end_uow(&fx.svc, &u, false)
		testing.expect_value(t, lockorder.violations, before + 1)
		// the normal order is silent
		u2, bok2, _ := begin_uow(&fx.svc)
		if bok2 do _, _ = end_uow(&fx.svc, &u2, false)
		testing.expect_value(t, lockorder.violations, before + 1)
	}
}

// confirm_holder: the holder's start-success (confirms a wake-delivered lease).
confirm_holder :: proc(fx: ^Fixture, inst_id: string) {
	inst, ok, _ := iface.agent_get_instance(&fx.agents, inst_id)
	if ok do on_start_success(&fx.svc, inst)
}

lease_of_id :: proc(fx: ^Fixture, inst: string) -> string {
	l, ok := lease_of(fx, inst)
	return l.lease_id if ok else ""
}

@(test)
test_chain_cancel_reclaims_leases :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c_cancel")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_cancel")
	seed_fleet(fx, chain, "agt_w", capacity = 2)
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_w2", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1")
	_ = publish_task(t, fx, chain, "task_2", bridge_pin = "br_1")
	leases, _ := iface.taskchain_list_leases_by_chain(&fx.repo, chain.chain_id)
	testing.expect_value(t, len(leases), 2)
	wake_log_reset(log)
	chain.status = .Cancelled
	_, _, _ = iface.taskchain_save_chain(&fx.repo, chain)
	testing.expect(t, chain_closed(&fx.svc, chain, Actor{kind = ACTOR_USER, id = "u1"}, true).code == .None, "chain_closed")
	after, _ := iface.taskchain_list_leases_by_chain(&fx.repo, chain.chain_id)
	testing.expect_value(t, len(after), 0)
	testing.expect(t, wake_log_has_stop(log, "inst_w1") && wake_log_has_stop(log, "inst_w2"), "both holders stopped")
	testing.expect(t, !wake_log_has_stop(log, "inst_coord"), "coordinator exempt")
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.Cancelled)
	testing.expect_value(t, get_task(fx, "task_2").state, domain.Task_State.Cancelled)
	// timers of the closed chain are no-ops
	fixture_advance(fx, LEASE_HARD_CAP_SECONDS + 1)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_EXPIRED), 1) // only chain_closed
	for inst_id in ([]string{"inst_w1", "inst_w2"}) {
		inst, _, _ := iface.agent_get_instance(&fx.agents, inst_id)
		testing.expect(t, inst.current_task_id == "", "pointer cleared")
	}
}

@(test)
test_dep_added_to_started_work_is_rejected_without_releasing_lease :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "c_dep")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_dep")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	a := publish_task(t, fx, chain, "task_a")
	testing.expect_value(t, a.state, domain.Task_State.In_Progress)
	b := publish_task(t, fx, chain, "task_b")
    _, accepted, err := work_dependency_add(&fx.svc, "u1", Actor{kind = ACTOR_USER, id = "u1"}, chain.chain_id,
        domain.Work_Item_Ref{kind = domain.WORK_ITEM_TASK, id = string(a.task_id)},
        domain.Work_Item_Ref{kind = domain.WORK_ITEM_TASK, id = string(b.task_id)})
    testing.expect(t, !accepted && err.code == .Conflict, "started work input contract is immutable")
    lease, held := lease_of(fx, "inst_w1")
    testing.expect(t, held && lease.task_id == a.task_id, "original lease retained")
    testing.expect_value(t, get_task(fx, "task_a").state, domain.Task_State.In_Progress)
    edges, _ := iface.taskchain_list_work_dependencies(&fx.repo, chain.chain_id, "u1")
    testing.expect(t, len(edges) == 0, "rejection leaves no edge")
    assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "rejected dependency")
}

// ---- reviews ------------------------------------------------------------------------------

// Ports test_fsm_reviewer_auto_binding_and_jit_on_in_validation (warm variant):
// submit with review_roles → in_review → a reviewer-role fleet instance that is
// NOT the author's template gets a review lease.
@(test)
test_review_lease_granted_excluding_author_template :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "r_review")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_rev")
	seed_fleet(fx, chain, "agt_w", capacity = 2)
	seed_fleet(fx, chain, "agt_r")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_w2", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_r1", "agt_r", "br_1", "idle")
	task := publish_task(t, fx, chain, "task_1", brief = `{"goal":"g","assignee":"agt_w","reviewers":["agt_r"]}`)
	testing.expect_value(t, task.state, domain.Task_State.In_Progress)
	work, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held, "w1 works") do return
	wake_log_reset(log)
	submit_via_release(t, fx, work)
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.In_Review)
	_, w2 := lease_of(fx, "inst_w2")
	testing.expect(t, !w2, "same template as the author never reviews")
	rl, rheld := lease_of(fx, "inst_r1")
	if testing.expect(t, rheld, "reviewer leased") {
		testing.expect_value(t, rl.kind, domain.LEASE_KIND_REVIEW)
		testing.expect_value(t, rl.task_id, task.task_id)
	}
	testing.expect(t, wake_log_has_run(log, "inst_r1"), "reviewer woken")
	if len(log.cmds) > 0 do testing.expect(t, strings.contains(log.cmds[len(log.cmds)-1].body_json, `"role":"reviewer"`), "role reviewer in run entry")
	inst_r, _, _ := iface.agent_get_instance(&fx.agents, "inst_r1")
	testing.expect_value(t, inst_r.current_task_role, domain.Current_Task_Role.Review)
	// review leases do not block the directory rule and are not counted as work
	leases, _ := iface.taskchain_list_leases_by_task(&fx.repo, task.task_id)
	testing.expect_value(t, len(leases), 2)
	for l in leases do if l.kind == domain.LEASE_KIND_WORK do testing.expect_value(t, l.phase, "waiting")
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "review")
}

// ---- lease.next / heartbeat verbs ------------------------------------------------------

@(test)
test_lease_next_inline_grant_idempotent_and_coordinator_none :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "v_next")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_next")
	// No automatic worker row yet; the pulling worker joins after publication.
	task := publish_task(t, fx, chain, "task_1")
	seed_fleet(fx, chain, "agt_w")
	testing.expect_value(t, task.state, domain.Task_State.Ready)
	// a worker appears and pulls
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "running")
	auth := contracts.Auth_Context{kind = .Instance_Token, user_id = "u1", agent_instance_id = "inst_w1"}
	wake_log_reset(log)
	res, nok, nerr := lease_next(&fx.svc, auth, Lease_Next_Input{vcs_base = "abc123"})
	if !testing.expect(t, nok, fmt.tprintf("lease.next: %s", nerr.message)) do return
	testing.expect_value(t, res.status, "granted")
	testing.expect_value(t, res.lease.delivery, domain.LEASE_DELIVERY_INLINE)
	testing.expect(t, res.lease.confirmed_at != "", "inline grant is confirmed at once")
	testing.expect_value(t, res.task.task_id, task.task_id)
	testing.expect(t, strings.contains(res.pack_json, fmt.tprintf(`"lease_id":"%s"`, res.lease.lease_id)) && strings.contains(res.pack_json, `"why":"first_grant"`), "pack built")
	testing.expect(t, !wake_log_has_run(log, "inst_w1"), "the caller is never woken")
	testing.expect(t, strings.contains(last_event_payload(fx, "task_1", EV_ATTEMPT_STARTED), `"vcs_base":"abc123"`), "attempt_started recorded with vcs_base")
	// idempotent: same lease back
	again, aok, _ := lease_next(&fx.svc, auth, Lease_Next_Input{})
	testing.expect(t, aok && again.status == "current" && again.lease.lease_id == res.lease.lease_id, "lease.next returns the held lease")
	testing.expect_value(t, count_events(fx, "task_1", EV_ATTEMPT_STARTED), 1)
	// coordinator → none
	cres, cok, _ := lease_next(&fx.svc, contracts.Auth_Context{kind = .Instance_Token, user_id = "u1", agent_instance_id = "inst_coord"}, Lease_Next_Input{})
	testing.expect(t, cok && cres.status == "none", "coordinator gets none")
	// a user token is refused
	_, uok, uerr := lease_next(&fx.svc, contracts.Auth_Context{kind = .Session, user_id = "u1"}, Lease_Next_Input{})
	testing.expect(t, !uok && uerr.code == .Forbidden, "instance token required")
	// an instance on another chain's user: not found
	_, xok, xerr := lease_next(&fx.svc, contracts.Auth_Context{kind = .Instance_Token, user_id = "u2", agent_instance_id = "inst_w1"}, Lease_Next_Input{})
	testing.expect(t, !xok && xerr.code == .Not_Found, "owner mismatch")
}

@(test)
test_lease_heartbeat_lease_lost_409 :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "v_hb")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_hb")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	auth := contracts.Auth_Context{kind = .Instance_Token, user_id = "u1", agent_instance_id = "inst_w1"}
	_, hok, herr := lease_heartbeat(&fx.svc, auth, Lease_Heartbeat_Input{})
	testing.expect(t, !hok && herr.code == .Conflict && strings.contains(herr.message, "lease_lost"), "no lease → 409 lease_lost")
	_ = publish_task(t, fx, chain, "task_1")
	lease, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held, "leased") do return
	fixture_advance(fx, 60)
	saved, ok2, _ := lease_heartbeat(&fx.svc, auth, Lease_Heartbeat_Input{lease_id = lease.lease_id, note = "halfway"})
	testing.expect(t, ok2 && saved.lease_id == lease.lease_id && saved.expires_at == "", "progress recorded without renewal")
	testing.expect_value(t, count_events(fx, "task_1", EV_HEARTBEAT), 1)
	_, bad, berr := lease_heartbeat(&fx.svc, auth, Lease_Heartbeat_Input{lease_id = "lease_other"})
	testing.expect(t, !bad && berr.code == .Conflict, "wrong lease id → lease_lost")
	// Explicit completion clears authority; stale progress is rejected.
	fixture_advance(fx, LEASE_HARD_CAP_SECONDS + 1)
	_ = fire_due(&fx.svc, now_ms(&fx.clock))
	submit_via_release(t, fx, lease)
	_, lost, lerr := lease_heartbeat(&fx.svc, auth, Lease_Heartbeat_Input{lease_id = lease.lease_id})
	testing.expect(t, !lost && lerr.code == .Conflict, "completed lease → 409 lease_lost")
}

// ---- boot --------------------------------------------------------------------------------

@(test)
test_boot_heals_leaseless_in_progress_and_rearms :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "boot")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_boot")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_1")
	lease, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held, "leased") do return
	// Simulate a crash between lease delete and event: delete the row only.
	_, _ = iface.taskchain_delete_lease(&fx.repo, lease.lease_id)
	testing.expect_value(t, get_task(fx, "task_1").state, domain.Task_State.In_Progress)
	// Fresh service over the same DB (hub restart): empty heap.
	fx.svc.timers = Timer_Service{}
	boot(&fx.svc)
	testing.expect(t, strings.contains(last_event_payload(fx, "task_1", EV_LEASE_EXPIRED), EXPIRE_HUB_RESTART), "healed with hub_restart_no_lease")
	// boot's match_chain re-granted it to the idle worker and armed its timers
	l2, held2 := lease_of(fx, "inst_w1")
	testing.expect(t, held2 && l2.lease_id != lease.lease_id, "re-granted on boot")
	testing.expect(t, timers_armed_count(&fx.svc) >= 1, "startup confirmation armed from columns")
	// second boot over a confirmed lease: no heal, timers rebuilt from columns
	inst, _, _ := iface.agent_get_instance(&fx.agents, "inst_w1")
	on_start_success(&fx.svc, inst)
	fx.svc.timers = Timer_Service{}
	boot(&fx.svc)
	testing.expect_value(t, count_events(fx, "task_1", EV_LEASE_EXPIRED), 1)
	// No expiration timers; the only one rebuilt is the lease's stall watch
	// (lease_stall.odin), which reports silence and never expires the lease.
	testing.expect(t, timers_armed_count(&fx.svc) == 1, "confirmed durable assignment arms only its stall watch")
	for timer in fx.svc.timers.heap do testing.expect(t, timer.kind == .Lease_Stalled && timer.key == l2.lease_id, "only the stall watch is armed")
	l3, held3 := lease_of(fx, "inst_w1")
	testing.expect(t, held3 && l3.lease_id == l2.lease_id, "live lease untouched by boot")
}

// ---- MEM-4: heap keys never alias a request arena -------------------------------------

@(test)
test_timer_heap_keys_not_in_request_arena :: proc(t: ^testing.T) {
	svc := Service{}
	arena: mem.Arena
	backing := make([]byte, 64 * 1024)
	defer delete(backing)
	mem.arena_init(&arena, backing)
	arena_alloc := mem.arena_allocator(&arena)
	{
		context.allocator = arena_alloc
		context.temp_allocator = arena_alloc
		key := strings.clone("lease_request_scoped")
		armed := strings.clone("2026-01-01T00:00:00Z")
		timers_arm(&svc, .Lease_TTL, key, 1000, armed)
		timers_arm(&svc, .Idle_TTL, strings.clone("inst_request_scoped"), 2000, "")
	}
	// Request arena freed: the heap must not reference it.
	mem.arena_free_all(&arena)
	for i in 0..<len(backing) do backing[i] = 0xAA
	ptr_in_arena :: proc(arena: ^mem.Arena, s: string) -> bool {
		if len(s) == 0 do return false
		start := uintptr(raw_data(arena.data))
		end := start + uintptr(len(arena.data))
		p := uintptr(raw_data(s))
		return p >= start && p < end
	}
	due := timers_pop_due(&svc, 5000)
	defer delete(due)
	testing.expect_value(t, len(due), 2)
	for &tm in due {
		testing.expect(t, !ptr_in_arena(&arena, tm.key), "timer key is heap-owned")
		testing.expect(t, !ptr_in_arena(&arena, tm.armed), "timer armed stamp is heap-owned")
		testing.expect(t, tm.key == "lease_request_scoped" || tm.key == "inst_request_scoped", fmt.tprintf("key intact: %q", tm.key))
		timer_destroy(&tm)
	}
	delete(svc.timers.heap)
	_ = runtime.heap_allocator
}

// ---- JIT ------------------------------------------------------------------------------------

// Ports test_dynamic_fleet_jit_provisioning: with no warm instance and live
// count < capacity the matcher prepares a new instance (no network inside the
// UoW), the fleet row's provider/model win, the task pin overrides the bridge
// and the coordinator's project context is inherited; the launch is the wake.
@(test)
test_matcher_jit_provisions_within_capacity :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "jit")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_jit")
	seed_bridge(fx, "br_2")
	// repos the agent service needs
	pr_impl := sqlite.Project_Repo_SQLite{conn = &fx.conn}
	pr_repo := sqlite.new_project_repository(&pr_impl, &fx.conn)
	co_impl := sqlite.Content_Repo_SQLite{conn = &fx.conn}
	co_repo := sqlite.new_content_repository(&co_impl, &fx.conn)
	pv_impl := sqlite.Provider_Repo_SQLite{conn = &fx.conn}
	pv_repo := sqlite.new_provider_repository(&pv_impl, &fx.conn)
	for b in ([]string{"br_1", "br_2"}) {
		_, _ = iface.bridge_provider_status_upsert(&pv_repo, domain.Bridge_Provider_Status{bridge_id = b, provider = "claude", state = "present"})
		_, _ = iface.bridge_provider_setting_upsert(&pv_repo, domain.Bridge_Provider_Setting{bridge_id = b, provider = "claude", enabled = true})
		_, _, _ = iface.agent_save_support(&fx.agents, domain.Agent_Bridge_Support{agent_id = "agt_w", bridge_id = b, owner_user_id = "u1", enabled = true})
	}
	now := platform.clock_now(&fx.clock)
	_, _, _ = iface.project_save(&pr_repo, domain.Project{project_id = "prj_1", owner_user_id = "u1", name = "P", slug = "p", default_path = "/srv/default", state = .Active, created_at = now, updated_at = now})
	_, _, _ = iface.project_save_bridge_path(&pr_repo, domain.Project_Bridge_Path{project_id = "prj_1", bridge_id = "br_2", owner_user_id = "u1", path = "/srv/override", created_at = now, updated_at = now})
	coord, _, _ := iface.agent_get_instance(&fx.agents, "inst_coord")
	coord.project_id = "prj_1"
	_, _, _ = iface.agent_save_instance(&fx.agents, coord)
	registry := project.Bridge_Runtime_Registry{}
	defer project.bridge_runtime_registry_destroy(&registry)
	project.bridge_runtime_registry_mark_live(&registry, "br_1", false, "")
	project.bridge_runtime_registry_mark_live(&registry, "br_2", false, "")
	sent := 0
	sink := project.Bridge_Command_Sink{ctx = rawptr(&sent), send_runtime_command = proc(ctx: rawptr, cmd: project.Runtime_Command) -> (bool, domain.Domain_Error) {
		(^int)(ctx)^ += 1
		return true, domain.Domain_Error{}
	}}
	ag_service := agent.new_agent_service_with_runtime(&fx.agents, &fx.bridges, &pr_repo, &co_repo, &fx.repo, sink, &registry, &fx.clock, &fx.ids)
	ag_service.providers = &pv_repo
	fx.svc.agent_service = &ag_service
	fx.svc.bridge_command_sink = sink

	seed_fleet(fx, chain, "agt_w", capacity = 2)
	f, _ := iface.taskchain_list_fleets_by_chain(&fx.repo, chain.chain_id, "u1")
	f[0].provider = "claude"
	f[0].model = "claude-fable-5-1"
	_, _ = iface.taskchain_upsert_fleet(&fx.repo, f[0])

	task := publish_task(t, fx, chain, "task_jit", bridge_pin = "br_2")
	testing.expect_value(t, task.state, domain.Task_State.In_Progress)
	leases, _ := iface.taskchain_list_leases_by_task(&fx.repo, task.task_id)
	if !testing.expect(t, len(leases) == 1, "one lease") do return
	spawned, iok, _ := iface.agent_get_instance(&fx.agents, leases[0].holder_instance_id)
	if !testing.expect(t, iok, "JIT instance row exists") do return
	testing.expect_value(t, spawned.agent_id, "agt_w")
	testing.expect_value(t, spawned.bridge_id, "br_2")
	testing.expect_value(t, spawned.chain_id, string(chain.chain_id))
	testing.expect_value(t, string(spawned.project_id), "prj_1")
	testing.expect_value(t, spawned.project_path, "/srv/override")
	testing.expect_value(t, spawned.provider, "claude")
	testing.expect_value(t, spawned.model, "claude-fable-5-1")
	testing.expect_value(t, spawned.current_task_id, "task_jit")
	members, _ := iface.taskchain_list_members_by_chain(&fx.repo, chain.chain_id, "u1")
	enrolled := false
	for m in members do if m.agent_instance_id == spawned.agent_instance_id do enrolled = true
	testing.expect(t, enrolled, "JIT instance enrolled as chain member")
	// the launch IS the wake (one send, after commit), not a launch_agent command
	testing.expect_value(t, sent, 1)
	testing.expect(t, wake_log_has_run(log, spawned.agent_instance_id), "wake run[] launches the JIT instance")
	// capacity 2: a second task JITs a second instance; a third waits
	_ = publish_task(t, fx, chain, "task_jit2", bridge_pin = "br_2")
	t3 := publish_task(t, fx, chain, "task_jit3", bridge_pin = "br_2")
	all, _ := iface.taskchain_list_leases_by_chain(&fx.repo, chain.chain_id)
	testing.expect_value(t, len(all), 2)
	testing.expect_value(t, t3.state, domain.Task_State.Ready)
	// fleet provider/model cleared → catalog default on the next JIT
	f2, _ := iface.taskchain_list_fleets_by_chain(&fx.repo, chain.chain_id, "u1")
	f2[0].provider = ""
	f2[0].model = ""
	f2[0].capacity = 3
	_, _ = iface.taskchain_upsert_fleet(&fx.repo, f2[0])
	testing.expect(t, fleet_changed(&fx.svc, chain).code == .None, "fleet_changed")
	all3, _ := iface.taskchain_list_leases_by_chain(&fx.repo, chain.chain_id)
	testing.expect_value(t, len(all3), 3)
	for l in all3 {
		if l.task_id == "task_jit3" {
			third, _, _ := iface.agent_get_instance(&fx.agents, l.holder_instance_id)
			testing.expect_value(t, third.provider, "claude")
			testing.expect_value(t, third.model, "claude-opus-5-5")
		}
	}
	assert_projection_matches_fold(t, fx, chain.chain_id, "u1", "jit")
}

@(test)
test_jit_instance_run_count_is_one :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "jit")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_jit")
	seed_bridge(fx, "br_2")
	// repos the agent service needs
	pr_impl := sqlite.Project_Repo_SQLite{conn = &fx.conn}
	pr_repo := sqlite.new_project_repository(&pr_impl, &fx.conn)
	co_impl := sqlite.Content_Repo_SQLite{conn = &fx.conn}
	co_repo := sqlite.new_content_repository(&co_impl, &fx.conn)
	pv_impl := sqlite.Provider_Repo_SQLite{conn = &fx.conn}
	pv_repo := sqlite.new_provider_repository(&pv_impl, &fx.conn)
	for b in ([]string{"br_1", "br_2"}) {
		_, _ = iface.bridge_provider_status_upsert(&pv_repo, domain.Bridge_Provider_Status{bridge_id = b, provider = "claude", state = "present"})
		_, _ = iface.bridge_provider_setting_upsert(&pv_repo, domain.Bridge_Provider_Setting{bridge_id = b, provider = "claude", enabled = true})
		_, _, _ = iface.agent_save_support(&fx.agents, domain.Agent_Bridge_Support{agent_id = "agt_w", bridge_id = b, owner_user_id = "u1", enabled = true})
	}
	now := platform.clock_now(&fx.clock)
	_, _, _ = iface.project_save(&pr_repo, domain.Project{project_id = "prj_1", owner_user_id = "u1", name = "P", slug = "p", default_path = "/srv/default", state = .Active, created_at = now, updated_at = now})
	_, _, _ = iface.project_save_bridge_path(&pr_repo, domain.Project_Bridge_Path{project_id = "prj_1", bridge_id = "br_2", owner_user_id = "u1", path = "/srv/override", created_at = now, updated_at = now})
	coord, _, _ := iface.agent_get_instance(&fx.agents, "inst_coord")
	coord.project_id = "prj_1"
	_, _, _ = iface.agent_save_instance(&fx.agents, coord)
	registry := project.Bridge_Runtime_Registry{}
	defer project.bridge_runtime_registry_destroy(&registry)
	project.bridge_runtime_registry_mark_live(&registry, "br_1", false, "")
	project.bridge_runtime_registry_mark_live(&registry, "br_2", false, "")
	sent := 0
	sink := project.Bridge_Command_Sink{ctx = rawptr(&sent), send_runtime_command = proc(ctx: rawptr, cmd: project.Runtime_Command) -> (bool, domain.Domain_Error) {
		(^int)(ctx)^ += 1
		return true, domain.Domain_Error{}
	}}
	ag_service := agent.new_agent_service_with_runtime(&fx.agents, &fx.bridges, &pr_repo, &co_repo, &fx.repo, sink, &registry, &fx.clock, &fx.ids)
	ag_service.providers = &pv_repo
	fx.svc.agent_service = &ag_service
	fx.svc.bridge_command_sink = sink

	seed_fleet(fx, chain, "agt_w", capacity = 2)
	f, _ := iface.taskchain_list_fleets_by_chain(&fx.repo, chain.chain_id, "u1")
	f[0].provider = "claude"
	f[0].model = "claude-fable-5-1"
	_, _ = iface.taskchain_upsert_fleet(&fx.repo, f[0])

	task := publish_task(t, fx, chain, "task_jit", bridge_pin = "br_2")
	testing.expect_value(t, task.state, domain.Task_State.In_Progress)
	leases, _ := iface.taskchain_list_leases_by_task(&fx.repo, task.task_id)
	if !testing.expect(t, len(leases) == 1, "one lease") do return
	spawned, iok, _ := iface.agent_get_instance(&fx.agents, leases[0].holder_instance_id)
	if !testing.expect(t, iok, "JIT instance row exists") do return
	testing.expect_value(t, spawned.agent_id, "agt_w")
	testing.expect_value(t, spawned.bridge_id, "br_2")
	testing.expect_value(t, spawned.chain_id, string(chain.chain_id))
	testing.expect_value(t, string(spawned.project_id), "prj_1")
	testing.expect_value(t, spawned.project_path, "/srv/override")
	testing.expect_value(t, spawned.provider, "claude")
	testing.expect_value(t, spawned.model, "claude-fable-5-1")
	testing.expect_value(t, spawned.current_task_id, "task_jit")
	testing.expect_value(t, spawned.run_count, 1)
	testing.expect(t, len(log.cmds)>0 && strings.contains(log.cmds[0].body_json, `"run_count":1`), "launch carries generation one")
}

@(test)
test_explicit_claim_clears_user_stop :: proc(t: ^testing.T) {
 fx, log, ok := lease_fixture(t, "claim_user_stop")
 defer lease_fixture_close(fx, log)
 if !ok do return
 chain := seed_live_chain(t, fx, "chain_claim_user_stop")
 inst := seed_instance(fx, chain, "inst_stopped", "agt_w", "br_1", "stopped")
 inst.stopped_by = "user"
 _, _, _ = iface.agent_save_instance(&fx.agents, inst)
 task := publish_task(t, fx, chain, "task_claim_user_stop", brief=`{"goal":"g","acceptance":["a"],"assignee":"agt_w"}`)
 _, claimed, err := lease_claim(&fx.svc, inst_auth("inst_coord"), {task_id=task.task_id, instance_id=inst.agent_instance_id})
 if !testing.expect(t, claimed, err.message) do return
 current, _, _ := iface.agent_get_instance(&fx.agents, inst.agent_instance_id)
 testing.expect_value(t, current.runtime_status, "launching")
 testing.expect_value(t, current.stopped_by, "")
 replacement := seed_instance(fx,chain,"inst_replacement","agt_w","br_1","stopped")
 replacement.stopped_by="user"
 _,_,_=iface.agent_save_instance(&fx.agents,replacement)
 pending,transferred,terr:=lease_transfer(&fx.svc,inst_auth("inst_coord"),{task_id=task.task_id,instance_id=replacement.agent_instance_id,reason="move stopped worker",request_id="t25_transfer"})
 if !testing.expect(t,transferred,terr.message) do return
 testing.expect_value(t,pending.status,"stop_pending")
 confirm_pending_ownership_stop_for_test(t,fx,task,inst.agent_instance_id)
 next,_,_:=iface.agent_get_instance(&fx.agents,replacement.agent_instance_id)
 testing.expect_value(t,next.runtime_status,"launching")
 testing.expect_value(t,next.stopped_by,"")
}

// Exercise the real grant/savepoint rather than a simulated start ticket.
t25_grant :: proc(t:^testing.T, fx:^Fixture, chain:domain.Task_Chain, task:domain.Task, inst:domain.Agent_Instance, commit:=true)->(domain.Task_Lease,bool,domain.Domain_Error) {
 u, ok, err := begin_uow(&fx.svc)
 if !ok do return {},false,err
 lease, granted, gerr := grant_in_uow(&fx.svc, &u, {
  explicit_identity=true, chain=chain, task=task, instance=inst, kind=domain.LEASE_KIND_WORK,
  delivery=domain.LEASE_DELIVERY_WAKE, placement={bridge_id=inst.bridge_id,provider=inst.provider,model=inst.model},
  actor=hub_actor(),
 })
 _, cerr := end_uow(&fx.svc, &u, granted && commit)
 if gerr.code!=.None do return lease,granted,gerr
 return lease,granted,cerr
}

@(test)
test_grant_rollback_cancels_ticket :: proc(t:^testing.T) {
 fx,log,ok:=lease_fixture(t,"t25_rollback")
 defer lease_fixture_close(fx,log)
 if !ok do return
 chain:=seed_live_chain(t,fx,"chain_t25_rollback")
 inst:=seed_instance(fx,chain,"inst_t25","agt_w","br_1","stopped")
 task:=publish_task(t,fx,chain,"task_t25",brief=`{"goal":"g","acceptance":["a"],"assignee":"agt_w"}`)
 _,granted,err:=t25_grant(t,fx,chain,task,inst,false)
 testing.expect(t,granted,err.message)
 current,_,_:=iface.agent_get_instance(&fx.agents,inst.agent_instance_id)
 testing.expect_value(t,current.run_count,inst.run_count)
 testing.expect_value(t,current.runtime_status,inst.runtime_status)
 testing.expect_value(t,current.start_ref,inst.start_ref)
 testing.expect_value(t,log.registry.active_instances,0)
 testing.expect_value(t,len(log.cmds),0)
 _,held:=lease_of(fx,inst.agent_instance_id)
 testing.expect(t,!held,"rollback removes lease")
}

@(test)
test_grant_send_failure_marks_failed :: proc(t:^testing.T) {
 fx,log,ok:=lease_fixture(t,"t25_send_failure")
 defer lease_fixture_close(fx,log)
 if !ok do return
 chain:=seed_live_chain(t,fx,"chain_t25_send_failure")
 seed_instance(fx,chain,"inst_t25","agt_w","br_1","stopped")
 fx.svc.bridge_command_sink={send_runtime_command=proc(ctx:rawptr,cmd:project.Runtime_Command)->(bool,domain.Domain_Error){return false,domain.domain_error(.Bridge_Offline,"t25 send failed")}}
 seed_fleet(fx,chain,"agt_w")
 task:=publish_task(t,fx,chain,"task_t25")
 current,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
 testing.expect_value(t,current.runtime_status,"failed")
 testing.expect_value(t,log.registry.active_instances,0)
 testing.expect_value(t,task.state,domain.Task_State.Backlog)
 lease,held:=lease_of(fx,"inst_t25")
 testing.expect(t,held && lease.phase==domain.LEASE_PHASE_WAITING)
}

@(test)
test_grant_live_instance_is_nudged :: proc(t:^testing.T) {
 fx,log,ok:=lease_fixture(t,"t25_nudge")
 defer lease_fixture_close(fx,log)
 if !ok do return
 chain:=seed_live_chain(t,fx,"chain_t25_nudge")
 inst:=seed_instance(fx,chain,"inst_t25","agt_w","br_1","running")
 seed_fleet(fx,chain,"agt_w")
 _=publish_task(t,fx,chain,"task_t25")
 current,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
 testing.expect_value(t,current.run_count,inst.run_count)
 testing.expect_value(t,current.start_ref,inst.start_ref)
 testing.expect_value(t,current.launch_epoch,inst.launch_epoch)
 testing.expect_value(t,current.runtime_status,inst.runtime_status)
 testing.expect(t,len(log.cmds)==1 && strings.contains(log.cmds[0].body_json,`"deliver":"nudge"`))
}

t25_refusal :: proc(t:^testing.T, kind:int) {
 fx,log,ok:=lease_fixture(t,fmt.tprintf("t25_refusal_%d",kind))
 defer lease_fixture_close(fx,log)
 if !ok do return
 chain:=seed_live_chain(t,fx,"chain_t25_refusal")
 inst:=seed_instance(fx,chain,"inst_t25","agt_w","br_1","stopped")
 inst.stopped_by="user"
 _,_,_=iface.agent_save_instance(&fx.agents,inst)
 switch kind {
 case 0: testing.expect(t,exec_ok(t,fx,"UPDATE bridges SET plan_disabled_at='2026-11-22';"))
 case 1: log.service.bridge_runtime_registry=nil
 case 2:
  log.registry.limits.active_instances_per_owner=1
  generation:=project.bridge_runtime_registry_generation(&log.registry,"br_1")
  _,admitted,qerr:=project.bridge_runtime_instance_apply(&log.registry,"br_1",generation,"occupant","u1","running","idle",1)
  testing.expect(t,admitted,qerr.message)
 case 3: testing.expect(t,exec_ok(t,fx,"UPDATE bridge_provider_settings SET transport='acp';"))
 }
 // A user stop is deliberately excluded by automatic placement; explicit grants
 // must still refuse for the launch reason without clearing that stop mark.
 task:=publish_task(t,fx,chain,"task_t25",brief=`{"goal":"g","acceptance":["a"],"assignee":"agt_w"}`)
 _,granted,err:=t25_grant(t,fx,chain,task,inst)
 testing.expect(t,!granted && err.code!=.None,err.message)
 wants:=[?]domain.Error_Code{.Plan_Limit_Reached,.Bridge_Offline,.Bridge_Busy,.ACP_Unavailable}
 testing.expect_value(t,err.code,wants[kind])
 current,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
 testing.expect_value(t,current.run_count,inst.run_count)
 testing.expect_value(t,current.runtime_status,"stopped")
 testing.expect_value(t,current.stopped_by,"user")
 _,held:=lease_of(fx,"inst_t25");testing.expect(t,!held)
 // The normal matcher records the refused launch reason as placement detail.
 current.stopped_by=""
 _,_,_=iface.agent_save_instance(&fx.agents,current)
 seed_fleet(fx,chain,"agt_w")
 testing.expect_value(t,fleet_changed(&fx.svc,chain,"agt_w").code,domain.Error_Code.None)
 if kind==0 {
  testing.expect(t,strings.contains(placement_body(fx,"task_t25"),"disabled"),"static placement failure carries plan reason")
 } else {
  testing.expect(t,strings.contains(placement_body(fx,"task_t25"),err.message),"placement failure carries start reason")
 }
 if kind==2 {
  generation:=project.bridge_runtime_registry_generation(&log.registry,"br_1")
  _,_,_=project.bridge_runtime_instance_apply(&log.registry,"br_1",generation,"occupant","u1","stopped","idle",2)
  _,granted,err=t25_grant(t,fx,chain,get_task(fx,"task_t25"),current)
  testing.expect(t,granted,err.message)
  testing.expect_value(t,log.registry.active_instances,1)
 }
}
@(test)
test_grant_refused_plan_disabled :: proc(t:^testing.T) {t25_refusal(t,0)}
@(test)
test_grant_refused_no_live_connection :: proc(t:^testing.T) {t25_refusal(t,1)}
@(test)
test_grant_refused_quota :: proc(t:^testing.T) {t25_refusal(t,2)}
@(test)
test_grant_refused_acp_withdrawn :: proc(t:^testing.T) {t25_refusal(t,3)}

t25_run_bytes :: proc(body:string)->string {
 start:=strings.index(body,`"run":[`)
 if start<0 do return ""
 start+=len(`"run":`)
 depth:=0;quoted:=false
 for i:=start;i<len(body);i+=1 {
  c:=body[i]
  if quoted {
   if c==92 {i+=1;continue}
   if c==34 do quoted=false
  } else {
   if c==34 {quoted=true;continue}
   if c==91 || c==123 do depth+=1
   if c==93 || c==125 {depth-=1;if depth==0 do return body[start:i+1]}
  }
 }
 return ""
}
t25_redelivery_scenario :: proc(t:^testing.T, kept:bool) {
 for status in ([]string{"launching","starting","running"}) {
  fx,log,ok:=lease_fixture(t,"t25_redelivery")
  if !ok {lease_fixture_close(fx,log);return}
  chain:=seed_live_chain(t,fx,"chain_t25_redelivery")
  bridge,_,_:=iface.bridge_get_bridge(&fx.bridges,"br_1")
  bridge.capabilities_json=`{"features":["start_agent_v1"]}`
  _,_,_=iface.bridge_save_bridge(&fx.bridges,bridge)
  inst:=seed_instance(fx,chain,"inst_t25","agt_w","br_1","running" if kept else "stopped")
  inst.run_count=7;_,_,_=iface.agent_save_instance(&fx.agents,inst)
  seed_fleet(fx,chain,"agt_w")
  _=publish_task(t,fx,chain,"task_t25")
  if !testing.expect_value(t,len(log.cmds),1) {lease_fixture_close(fx,log);continue}
  original:=strings.clone(t25_run_bytes(log.cmds[0].body_json))
  testing.expect(t,strings.contains(original,`"launch":`),"byte comparison captures the actual run entry")
  current,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
  current.runtime_status=status
  _,_,_=iface.agent_save_instance(&fx.agents,current)
  before:=fmt.tprintf("%#v",current)
  wake_log_reset(log)
  on_bridge_hello(&fx.svc,"br_1",nil)
  boot(&fx.svc)
  fixture_advance(fx,GRANT_UNCONFIRMED_SECONDS+1)
  _=fire_due(&fx.svc,now_ms(&fx.clock))
  testing.expect(t,len(log.cmds)>=3,"hello, boot and timer redeliver")
  for cmd in log.cmds do testing.expect(t,t25_run_bytes(cmd.body_json)==original,"redelivery must preserve exact run bytes")
  after,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
  testing.expect_value(t,fmt.tprintf("%#v",after),before)
  delete(original)
  lease_fixture_close(fx,log)
 }
}
@(test)
test_grant_redelivery_reuses_generation :: proc(t:^testing.T) {t25_redelivery_scenario(t,false)}
@(test)
test_grant_kept_live_redelivery_reuses_nudge :: proc(t:^testing.T) {t25_redelivery_scenario(t,true)}

// Only evidence that the child exited ends its generation. A stored status
// alone is not evidence (64aea49f): see t25_unproven_redelivery.
t25_dead_redelivery :: proc(t:^testing.T, kept:bool) {
 for status_message in ([]string{"pty_child_exited","pty_stop_confirmed"}) {
  fx,log,ok:=lease_fixture(t,"t25_dead_redelivery")
  if !ok {lease_fixture_close(fx,log);return}
  // Real process evidence, not the row-status translation of lease_fixture.
  log.service.fixture_start_fact=nil
  chain:=seed_live_chain(t,fx,"chain_t25_dead_redelivery")
  seeded:=seed_instance(fx,chain,"inst_t25","agt_w","br_1","running" if kept else "stopped")
  seeded.run_count=7;_,_,_=iface.agent_save_instance(&fx.agents,seeded)
  seed_fleet(fx,chain,"agt_w")
  _=publish_task(t,fx,chain,"task_t25")
  lease,held:=lease_of(fx,"inst_t25")
  if !testing.expect(t,held) {lease_fixture_close(fx,log);continue}
  inst,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
  inst.runtime_status="failed"
  inst.status_message=status_message;inst.stopped_at=platform.clock_now(&fx.clock)
  _,_,_=iface.agent_save_instance(&fx.agents,inst)
  testing.expect_value(t,agent.start_process_fact(&log.service,inst).state,agent.Agent_Liveness_State.Exited)
  before:=fmt.tprintf("%#v",inst)
  wake_log_reset(log)
  on_bridge_hello(&fx.svc,"br_1",nil)
  testing.expect(t,!wake_log_has_run(log,"inst_t25"),"dead generation sends nothing")
  current,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
  testing.expect_value(t,fmt.tprintf("%#v",current),before)
  waiting,still:=lease_of(fx,"inst_t25")
  testing.expect(t,still && waiting.lease_id==lease.lease_id && waiting.phase==domain.LEASE_PHASE_WAITING)
  task:=get_task(fx,"task_t25")
  testing.expect_value(t,task.state,domain.Task_State.Backlog)
  testing.expect(t,is_agent_not_running_block(task.blocked_on_json))
  // Explicit operator repair precedes answering the infrastructure block.
  current.runtime_status="stopped";current.last_error_json=""
  _,_,_=iface.agent_save_instance(&fx.agents,current)
  _,answered,err:=task_answer(&fx.svc,task,hub_actor(),"repair completed")
  testing.expect(t,answered,err.message)
  next,held2:=lease_of(fx,"inst_t25")
  current,_,_=iface.agent_get_instance(&fx.agents,"inst_t25")
  testing.expect(t,held2 && next.lease_id!=lease.lease_id,"explicit recovery grants again")
  testing.expect_value(t,current.run_count,inst.run_count+1)
  lease_fixture_close(fx,log)
 }
}
@(test)
test_grant_redelivery_after_child_failed :: proc(t:^testing.T) {t25_dead_redelivery(t,false)}
@(test)
test_grant_kept_live_redelivery_after_child_failed :: proc(t:^testing.T) {t25_dead_redelivery(t,true)}

// A failed or unreachable row with no exit evidence may be a live child: the
// wake is re-sent on the same lease and generation and the claim is kept.
t25_unproven_redelivery :: proc(t:^testing.T, kept:bool) {
 for status in ([]string{"failed","unreachable"}) {
  fx,log,ok:=lease_fixture(t,"t25_unproven_redelivery")
  if !ok {lease_fixture_close(fx,log);return}
  // Real process evidence, not the row-status translation of lease_fixture.
  log.service.fixture_start_fact=nil
  chain:=seed_live_chain(t,fx,"chain_t25_unproven_redelivery")
  seeded:=seed_instance(fx,chain,"inst_t25","agt_w","br_1","running" if kept else "stopped")
  seeded.run_count=7;_,_,_=iface.agent_save_instance(&fx.agents,seeded)
  seed_fleet(fx,chain,"agt_w")
  _=publish_task(t,fx,chain,"task_t25")
  lease,held:=lease_of(fx,"inst_t25")
  if !testing.expect(t,held) {lease_fixture_close(fx,log);continue}
  inst,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
  inst.runtime_status=status
  _,_,_=iface.agent_save_instance(&fx.agents,inst)
  // Nothing is observed about this child, whatever its row reads.
  fx.svc.fixture_process_fact=proc(_:domain.Agent_Instance)->agent.Agent_Liveness {return {reason=.not_observed}}
  wake_log_reset(log)
  on_bridge_hello(&fx.svc,"br_1",nil)
  if testing.expect_value(t,len(log.cmds),1) {
   testing.expect(t,strings.contains(log.cmds[0].body_json,lease.lease_id) && strings.contains(log.cmds[0].body_json,fmt.tprintf(`"run_count":%d`,inst.run_count)),"same lease and generation")
  }
  current,still:=lease_of(fx,"inst_t25")
  testing.expect(t,still && current.lease_id==lease.lease_id && current.phase==domain.LEASE_PHASE_ACTIVE)
  testing.expect_value(t,get_task(fx,"task_t25").state,domain.Task_State.In_Progress)
  after,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
  testing.expect_value(t,after.run_count,inst.run_count)
  lease_fixture_close(fx,log)
 }
}
@(test)
test_grant_redelivery_without_exit_evidence :: proc(t:^testing.T) {t25_unproven_redelivery(t,false)}
@(test)
test_grant_kept_live_redelivery_without_exit_evidence :: proc(t:^testing.T) {t25_unproven_redelivery(t,true)}

@(test)
test_lease_start_agent_entry :: proc(t:^testing.T) {
 fx,log,ok:=lease_fixture(t,"t25_start_entry")
 defer lease_fixture_close(fx,log)
 if !ok do return
 chain:=seed_live_chain(t,fx,"chain_t25_start_entry")
 bridge,_,_:=iface.bridge_get_bridge(&fx.bridges,"br_1")
 bridge.capabilities_json=`{"features":["start_agent_v1"]}`
 _,_,_=iface.bridge_save_bridge(&fx.bridges,bridge)
 seed_instance(fx,chain,"inst_t25","agt_w","br_1","stopped")
 seed_fleet(fx,chain,"agt_w")
 task:=publish_task(t,fx,chain,"task_t25")
 if !testing.expect_value(t,len(log.cmds),1) do return
 body:=log.cmds[0].body_json
 lease,_:=lease_of(fx,"inst_t25")
 testing.expect_value(t,jsonx.extract_string(body,"type","",true,context.temp_allocator),"start_agent")
 for key in ([]string{"task_id","role","lease_id","pack","permission_mode","launch"}) do testing.expect(t,strings.contains(body,fmt.tprintf(`"%s":`,key)),key)
 testing.expect(t,strings.contains(body,string(task.task_id)) && strings.contains(body,lease.lease_id))
}

T25_Race_Job :: struct {
 fx:^Fixture, chain:domain.Task_Chain, task:domain.Task, inst:domain.Agent_Instance,
 manual:bool, opened, raced:bool, detail:string,
}
t25_race_job :: proc(job:^T25_Race_Job) {
 scratch:virtual.Arena
 assert(virtual.arena_init_growing(&scratch)==nil)
 defer virtual.arena_destroy(&scratch)
 context.allocator=virtual.arena_allocator(&scratch)
 context.temp_allocator=context.allocator
 err:domain.Domain_Error
 if job.manual {
  current,ok,e:=agent.start_instance(job.fx.svc.agent_service,{user_id="u1",kind=.Internal_User},job.inst.agent_instance_id,.User_Start)
  job.opened=ok;err=e
  domain.agent_instance_destroy(&current)
 } else {
  _,ok,e:=t25_grant(nil,job.fx,job.chain,job.task,job.inst)
  job.opened=ok;err=e
 }
 job.detail=strings.clone(err.message,runtime.heap_allocator())
 job.raced=err.code==.Conflict && (strings.contains(err.details_json,"start_raced") || strings.contains(err.details_json,"already_running"))
}
@(test)
test_grant_race_with_manual_start :: proc(t:^testing.T) {
 fx,log,ok:=lease_fixture(t,"t25_race")
 defer lease_fixture_close(fx,log)
 if !ok do return
 chain:=seed_live_chain(t,fx,"chain_t25_race")
 _=seed_instance(fx,chain,"inst_t25","agt_w","br_1","stopped")
 sink:=project.Bridge_Command_Sink{ctx=log,send_runtime_command=proc(ctx:rawptr,cmd:project.Runtime_Command)->(bool,domain.Domain_Error){
  wake_log_observe(ctx,{bridge_id=cmd.bridge_id,body_json=cmd.body_json})
  return true,{}
 }}
 fx.svc.bridge_command_sink=sink;log.service.bridge_command_sink=sink
 fx.svc.wake_observer=nil
 for round in 0..<100 {
  inst,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
  inst.runtime_status="stopped";inst.current_task_id="";inst.current_task_role=.None
  _,_,_=iface.agent_save_instance(&fx.agents,inst)
  task:=publish_task(t,fx,chain,fmt.tprintf("task_race_%d",round),brief=`{"goal":"g","acceptance":["a"],"assignee":"agt_w"}`)
  wake_log_reset(log)
  jobs: [2]T25_Race_Job
  jobs[0]={fx=fx,chain=chain,task=task,inst=inst,manual=true}
  jobs[1]={fx=fx,chain=chain,task=task,inst=inst}
  previous:=context.allocator
  context.allocator=runtime.heap_allocator()
  threads: [2]^thread.Thread
  for i in 0..<2 do threads[i]=thread.create_and_start_with_poly_data(&jobs[i],t25_race_job)
  context.allocator=previous
  for th in threads {thread.join(th);thread.destroy(th)}
  testing.expectf(t,jobs[0].opened!=jobs[1].opened,"round %d has exactly one winner; manual=%v (%s), grant=%v (%s)",round,jobs[0].opened,jobs[0].detail,jobs[1].opened,jobs[1].detail)
  testing.expectf(t,jobs[0].raced!=jobs[1].raced,"round %d loser reports start_raced/already_running",round)
  current,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
  testing.expect_value(t,current.run_count,inst.run_count+1)
  testing.expect_value(t,len(log.cmds),1)
  generation:=project.bridge_runtime_registry_generation(&log.registry,"br_1")
  _,_,_=project.bridge_runtime_instance_apply(&log.registry,"br_1",generation,"inst_t25","u1","running","idle",round+1)
  state,found:=project.bridge_runtime_instance_get(&log.registry,"br_1",generation,"inst_t25")
  testing.expect(t,found && !state.reserved,"winner status consumes reservation")
  delete(state.owner_id);delete(state.runtime_status);delete(state.activity_status)
  if lease,held:=lease_of(fx,"inst_t25");held do _,_=iface.taskchain_delete_lease(&fx.repo,lease.lease_id)
  for job in jobs do delete(job.detail,runtime.heap_allocator())
 }
}

// Golden ordering and omission rules are those of origin/main's unchanged
// wake_agent_command_json. Normalize generated IDs, catalog hash and pack only.
T25_LEGACY_WAKE_GOLDEN :: `{"type":"wake_agent","protocol_version":1,"command_id":"batch","chain_id":"chain_t25_golden","payload":{"run":[{"agent_instance_id":"inst_t25","task_id":"task_t25","role":"worker","provider":"claude","effective_transport":"pty","catalog_etag":"etag","launch_epoch":"","provider_profile":"claude","model":"claude-opus-5-5","agent_id":"agt_w","agent_name":"agt_w","chain_id":"chain_t25_golden","chain_title":"c","coordinator_agent_instance_id":"inst_coord","lease_id":"lease","permission_mode":"yolo","run_count":1,"pack":{}}],"stop":[]}}`

t25_pack_bytes :: proc(body:string)->string {
 at:=strings.index(body,`"pack":{`)
 if at<0 do return ""
 start:=at+len(`"pack":`)
 depth:=0;quoted:=false
 for i:=start;i<len(body);i+=1 {
  c:=body[i]
  if quoted {
   if c==92 {i+=1;continue}
   if c==34 do quoted=false
  } else {
   if c==34 {quoted=true;continue}
   if c==123 do depth+=1
   if c==125 {depth-=1;if depth==0 do return body[start:i+1]}
  }
 }
 return ""
}
@(test)
test_wake_agent_bytes_unchanged :: proc(t:^testing.T) {
 fx,log,ok:=lease_fixture(t,"t25_golden")
 defer lease_fixture_close(fx,log)
 if !ok do return
 chain:=seed_live_chain(t,fx,"chain_t25_golden")
 seed_instance(fx,chain,"inst_t25","agt_w","br_1","stopped")
 seed_fleet(fx,chain,"agt_w")
 _=publish_task(t,fx,chain,"task_t25")
 if !testing.expect_value(t,len(log.cmds),1) do return
 body:=log.cmds[0].body_json
 pack:=t25_pack_bytes(body)
 if !testing.expect(t,len(pack)>2,"capture real grant pack") do return
 normalized,_:=strings.replace_all(body,pack,"{}",context.temp_allocator)
 command:=jsonx.extract_string(body,"command_id","",true,context.temp_allocator)
 lease,_:=lease_of(fx,"inst_t25")
 etag,etag_err:=iface.provider_catalog_etag(&log.providers)
 testing.expect_value(t,etag_err.code,domain.Error_Code.None)
 if !testing.expect(t,etag!="","catalog hash is present") do return
 normalized,_=strings.replace_all(normalized,command,"batch",context.temp_allocator)
 normalized,_=strings.replace_all(normalized,lease.lease_id,"lease",context.temp_allocator)
 normalized,_=strings.replace_all(normalized,etag,"etag",context.temp_allocator)
 testing.expect_value(t,normalized,T25_LEGACY_WAKE_GOLDEN)
}

@(test)
test_grant_kept_live_redelivery_rejects_replaced_generation :: proc(t:^testing.T) {
 fx,log,ok:=lease_fixture(t,"t25_nudge_replaced")
 defer lease_fixture_close(fx,log)
 if !ok do return
 chain:=seed_live_chain(t,fx,"chain_t25_nudge_replaced")
 seed_instance(fx,chain,"inst_t25","agt_w","br_1","running")
 seed_fleet(fx,chain,"agt_w")
 _=publish_task(t,fx,chain,"task_t25")
 current,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
 current.run_count+=1
 _,_,_=iface.agent_save_instance(&fx.agents,current)
 before:=fmt.tprintf("%#v",current)
 wake_log_reset(log)
 on_bridge_hello(&fx.svc,"br_1",nil)
 testing.expect(t,!wake_log_has_run(log,"inst_t25"))
 after,_,_:=iface.agent_get_instance(&fx.agents,"inst_t25")
 testing.expect_value(t,fmt.tprintf("%#v",after),before)
 lease,held:=lease_of(fx,"inst_t25")
 testing.expect(t,held && lease.phase==domain.LEASE_PHASE_WAITING)
}

@(test)
test_grant_refusal_survives_nonmatcher_reconcile :: proc(t:^testing.T) {
 fx,log,ok:=lease_fixture(t,"t25_refusal_stable")
 defer lease_fixture_close(fx,log)
 if !ok do return
 chain:=seed_live_chain(t,fx,"chain_t25_refusal_stable")
 seed_instance(fx,chain,"inst_t25","agt_w","br_1","stopped")
 seed_fleet(fx,chain,"agt_w")
 log.registry.limits.active_instances_per_owner=1
 generation:=project.bridge_runtime_registry_generation(&log.registry,"br_1")
 _,_,_=project.bridge_runtime_instance_apply(&log.registry,"br_1",generation,"occupant","u1","running","idle",1)
 _=publish_task(t,fx,chain,"task_t25")
 before,found:=get_facet(&fx.svc,get_task(fx,"task_t25"),0,FACET_PLACEMENT)
 if !testing.expect(t,found && strings.contains(before.body_json,"quota")) do return
 notices:=0
 notifier:=contracts.Attention_Notifier{ctx=&notices,notify=proc(ctx:rawptr,owner,kind,id:string){(^int)(ctx)^+=1}}
 fx.svc.attention=&notifier
 // This path runs for all active chains on an unrelated bridge disconnect.
 on_bridge_placement_changed(&fx.svc)
 after,still:=get_facet(&fx.svc,get_task(fx,"task_t25"),0,FACET_PLACEMENT)
 testing.expect(t,still)
 testing.expect_value(t,after.body_json,before.body_json)
 testing.expect_value(t,after.v,before.v)
 testing.expect_value(t,notices,0)
 // A matching pass that retries and succeeds replaces the refused snapshot.
 _,_,_=project.bridge_runtime_instance_apply(&log.registry,"br_1",generation,"occupant","u1","stopped","idle",2)
 testing.expect_value(t,fleet_changed(&fx.svc,chain,"agt_w").code,domain.Error_Code.None)
 _,held:=lease_of(fx,"inst_t25")
 testing.expect(t,held,"quota repair allows a new grant")
 testing.expect_value(t,placement_count(fx,"task_t25"),0)
}

@(test)
test_legacy_unconfirmed_wake_redelivers_without_new_generation :: proc(t:^testing.T) {
 for scenario in 0..<6 {
  // 0-2 live, 3 exited, 4 unreachable (no exit evidence: may be live), 5 replaced.
  statuses:=[?]string{"launching","starting","running","failed","unreachable","running"}
  status:=statuses[scenario]
  resent:=scenario!=3 && scenario!=5
  fx,log,ok:=lease_fixture(t,"t25_legacy_wake")
  if !ok {lease_fixture_close(fx,log);return}
  chain:=seed_live_chain(t,fx,"chain_t25_legacy_wake")
  task:=publish_task(t,fx,chain,"task_t25")
  inst:=seed_instance(fx,chain,"inst_t25","agt_w","br_1",status)
  inst.run_count=7
  if scenario==5 do inst.start_ref="newer_manual_start"
  inst.current_task_id="task_t25";inst.current_task_role=.Work
  _,_,_=iface.agent_save_instance(&fx.agents,inst)
  now:=platform.clock_now(&fx.clock)
  lease:=domain.Task_Lease{lease_id="lease_legacy",task_id=task.task_id,chain_id=chain.chain_id,owner_user_id="u1",holder_instance_id=inst.agent_instance_id,kind=domain.LEASE_KIND_WORK,bridge_id="br_1",provider=inst.provider,model=inst.model,granted_at=now,last_beat_at=now,delivery=domain.LEASE_DELIVERY_WAKE,phase=domain.LEASE_PHASE_ACTIVE,attempt_no=1}
  u,opened,_:=begin_uow(&fx.svc)
  if !testing.expect(t,opened) {lease_fixture_close(fx,log);return}
  _,_,_=iface.taskchain_save_lease(&fx.repo,lease)
  payload:=json_begin()
  json_str(&payload,"lease_id",lease.lease_id);json_str(&payload,"kind",lease.kind)
  json_str(&payload,"instance_id",inst.agent_instance_id);json_int(&payload,"attempt_no",1)
  json_str(&payload,"agent_id",inst.agent_id);json_str(&payload,"delivery",lease.delivery)
  _,_,recorded,err:=record_event(&fx.svc,&u,task,hub_actor(),EV_LEASE_GRANTED,json_end(&payload))
  _,_=end_uow(&fx.svc,&u,recorded)
  testing.expect(t,recorded,err.message)
  before,_,_:=iface.agent_get_instance(&fx.agents,inst.agent_instance_id)
  wake_log_reset(log)
  on_bridge_hello(&fx.svc,"br_1",nil)
  boot(&fx.svc)
  if resent {
   testing.expect(t,len(log.cmds)>=2,"legacy launch is resent by hello and hub startup")
  } else {
   testing.expect(t,!wake_log_has_run(log,inst.agent_instance_id),"ended or replaced legacy child is not resent")
  }
  for cmd in log.cmds do testing.expect(t,strings.contains(cmd.body_json,`"run_count":7`),"legacy generation is reused")
  after,_,_:=iface.agent_get_instance(&fx.agents,inst.agent_instance_id)
  testing.expect_value(t,fmt.tprintf("%#v",after),fmt.tprintf("%#v",before))
  current,held:=lease_of(fx,inst.agent_instance_id)
  testing.expect(t,held && current.lease_id==lease.lease_id)
  if resent {
   testing.expect_value(t,current.phase,domain.LEASE_PHASE_ACTIVE)
   testing.expect_value(t,get_task(fx,"task_t25").state,domain.Task_State.In_Progress)
  } else {
   testing.expect_value(t,current.phase,domain.LEASE_PHASE_WAITING)
   testing.expect_value(t,get_task(fx,"task_t25").state,domain.Task_State.Backlog)
  }
  lease_fixture_close(fx,log)
 }
}

@(test)
test_grant_chain_lookup_failure_settles_ticket :: proc(t:^testing.T) {
 fx,log,ok:=lease_fixture(t,"t25_chain_failure")
 defer lease_fixture_close(fx,log)
 if !ok do return
 chain:=seed_live_chain(t,fx,"chain_t25_chain_failure")
 inst:=seed_instance(fx,chain,"inst_t25","agt_w","br_1","stopped")
 task:=publish_task(t,fx,chain,"task_t25",brief=`{"goal":"g","acceptance":["a"],"assignee":"agt_w"}`)
 u,opened,err:=begin_uow(&fx.svc)
 if !testing.expect(t,opened,err.message) do return
 lease,granted,gerr:=grant_in_uow(&fx.svc,&u,{explicit_identity=true,chain=chain,task=task,instance=inst,kind=domain.LEASE_KIND_WORK,delivery=domain.LEASE_DELIVERY_WAKE,placement={bridge_id="br_1",provider=inst.provider,model=inst.model},actor=hub_actor()})
 if !testing.expect(t,granted,gerr.message) {_,_=end_uow(&fx.svc,&u,false);return}
 // Rebuild the delivery with the same real grant ticket at the failed lookup
 // seam; discard the initial queued entry before testing that failure path.
 key:=effects_key(&u.effects,"br_1",string(chain.chain_id))
 delete(u.effects.runs[key]);delete_key(&u.effects.runs,key)
 getter:=fx.repo.get_chain
 fx.repo.get_chain=proc(ctx:rawptr,id:domain.Task_Chain_ID)->(domain.Task_Chain,bool,domain.Domain_Error){
  return {},false,domain.domain_error(.Internal_Error,"transient chain read")
 }
 effect_wake_lease(&fx.svc,&u,lease,get_task(fx,"task_t25"),u.effects.tickets[0])
 fx.repo.get_chain=getter
 _,cerr:=end_uow(&fx.svc,&u,true)
 testing.expect_value(t,cerr.code,domain.Error_Code.None)
 current,_,_:=iface.agent_get_instance(&fx.agents,inst.agent_instance_id)
 testing.expect_value(t,current.runtime_status,"failed")
 testing.expect_value(t,log.registry.active_instances,0)
 testing.expect(t,!wake_log_has_run(log,inst.agent_instance_id),"no launch on failed lookup")
 waiting,held:=lease_of(fx,inst.agent_instance_id)
 testing.expect(t,held && waiting.phase==domain.LEASE_PHASE_WAITING)
}
