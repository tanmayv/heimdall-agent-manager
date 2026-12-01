package taskv2

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"

@(test)
test_workflow_gate_pins_its_direct_plans_at_creation_and_after_restart :: proc(t: ^testing.T) {
	path := fmt.tprintf("%s/.cache/heimdall-tests/ac_gate_pins_%d.db", os.get_env("HOME", context.temp_allocator), os.get_pid())
	defer os.remove(path)
	fx := new(Fixture)
	defer fixture_close(fx)
	conn, opened, open_err := sqlite.open(path)
	if !testing.expect(t, opened, open_err.message) do return
	fx.conn = conn
	if !fixture_clone_migrated_into(t, &fx.conn) do return
	fixture_wire(fx)

	chain := seed_chain(t, fx, "chain_gate_plans", true)
	seed_fleet(fx, chain, "agt_w")
	spec :: `{"schema":"workflow.v1","name":"gate_plans","stages":[
		{"key":"alpha","title":"Alpha","brief":{"assignee":"agt_w","goal":"Write the plan","acceptance":["ready"]}},
		{"key":"beta","title":"Beta","brief":{"assignee":"agt_w","goal":"Write the plan","acceptance":["ready"]}},
		{"key":"no_plan","title":"No plan","brief":{"assignee":"agt_w","goal":"Provide context","acceptance":["ready"]}},
		{"key":"unrelated","title":"Unrelated","brief":{"assignee":"agt_w","goal":"Write another plan","acceptance":["ready"]}},
		{"key":"empty_gate","kind":"gate","approver":"user","depends_on":["no_plan"]},
		{"key":"single_gate","kind":"gate","approver":"user","depends_on":["alpha"]},
		{"key":"multi_gate","kind":"gate","approver":"user","depends_on":["beta","no_plan","alpha"]}
	]}`
	workflow_example_definition(t, fx, "gate_plans", spec)
	run, ran, err := workflow_run(&fx.svc, "u1", {kind = ACTOR_USER, id = "u1"}, {chain_id = string(chain.chain_id), ref = "gate_plans", request_id = "gate_plans"})
	if !testing.expect(t, ran, err.message) do return

	wf, got, werr := workflow_context(&fx.svc, run.run_id, "u1")
	if !testing.expect(t, got, werr.message) do return
	tasks, _ := workflow_execution_tasks(&fx.svc, wf)
	sources := make(map[string]domain.Task)
	defer delete(sources)
	// Seed completed upstream projections and attempt facets. The production
	// stage materializer then creates the gates and dependency rows itself.
	for &task in tasks {
		task.state = .Done
		task.attempt_no = 2
		_, saved, save_err := iface.taskchain_save_task(&fx.repo, task)
		if !testing.expect(t, saved, save_err.message) do return
		sources[task.stage_key] = task
		if task.stage_key != "no_plan" {
			plan, perr := save_facet_verbatim(&fx.svc, task, 2, FACET_PLAN, `{"content":"plan text stays in this facet"}`, FACET_WRITER_AGENT)
			if !testing.expect(t, plan, perr.message) do return
		}
	}
	u, began, begin_err := begin_uow(&fx.svc)
	if !testing.expect(t, began, begin_err.message) do return
	_, materialized, materialize_err := materialize_ready_stages_in_uow(&fx.svc, &u, wf)
	_, commit_err := end_uow(&fx.svc, &u, materialized)
	if !testing.expect(t, materialized && commit_err.code == .None, materialize_err.message) do return

	tasks, _ = workflow_execution_tasks(&fx.svc, wf)
	gates := make(map[string]domain.Task)
	defer delete(gates)
	for task in tasks do if task.kind == .Gate do gates[task.stage_key] = task
	if !testing.expect(t, len(gates) == 3, "all three gate rows were materialized") do return
	testing.expect_value(t, len(gate_plan_pins(gates["empty_gate"])), 0)
	one := gate_plan_pins(gates["single_gate"])
	if testing.expect_value(t, len(one), 1) do testing.expect_value(t, one[0].task_id, sources["alpha"].task_id)
	multi := gates["multi_gate"]
	before := gate_plan_pins(multi)
	if !testing.expect_value(t, len(before), 2) do return
	testing.expect_value(t, before[0].task_id, sources["beta"].task_id)
	testing.expect_value(t, before[1].task_id, sources["alpha"].task_id)
	testing.expect(t, !strings.contains(multi.brief_json, "plan text stays"), "the gate stores references only")

	sqlite.close(&fx.conn)
	fx.conn = {}
	again, reopened, reopen_err := sqlite.open(path)
	if !testing.expect(t, reopened, reopen_err.message) do return
	fx.conn = again
	fixture_wire(fx)
	reloaded, found, reload_err := iface.taskchain_get_task(&fx.repo, multi.task_id)
	if !testing.expect(t, found, reload_err.message) do return
	pins := gate_plan_pins(reloaded)
	if !testing.expect_value(t, len(pins), 2) do return
	testing.expect_value(t, pins[0], before[0])
	testing.expect_value(t, pins[1], before[1])

	superseded, ok, read_err := iface.taskchain_get_task(&fx.repo, pins[1].task_id)
	if !testing.expect(t, ok, read_err.message) do return
	superseded.attempt_no += 1
	_, saved, save_err := iface.taskchain_save_task(&fx.repo, superseded)
	if !testing.expect(t, saved, save_err.message) do return
	_, approved, approve_err := user_review(&fx.svc, contracts.Auth_Context{kind = .Session, user_id = "u1"}, reloaded.task_id, {verdict = "approve"})
	testing.expect(t, !approved && approve_err.code == .Conflict && strings.contains(approve_err.details_json, "stale_gate_plan"), approve_err.message)
	reviews, _ := iface.taskchain_list_reviews_by_task(&fx.repo, reloaded.task_id, reloaded.owner_user_id)
	testing.expect_value(t, len(reviews), 0)
}
