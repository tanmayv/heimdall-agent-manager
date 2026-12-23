package http

// REQ-TTU-3: GET /api/v1/tasks/{id}/token-usage and ?include=tasks on the
// chain token-usage endpoint (task_token_usage_handlers.odin).

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"

@(private = "file")
ttu_bucket :: proc(t: ^testing.T, f: ^wire_fixture, chain, task: string, attempt: int, role, instance, agent: string, input, cache_read: i64, cost_micros: i64 = 0) {
	sql := fmt.tprintf("INSERT INTO task_token_usage (owner_user_id, chain_id, task_id, attempt_no, role, agent_instance_id, agent_id, input_uncached, cache_read, cost_usd_micros, cost_flags, tool_calls, first_at, last_at) VALUES ('%s', '%s', '%s', %d, '%s', '%s', '%s', %d, %d, %d, %d, 1, '2026-12-23T10:0%d:00Z', '2026-12-23T11:00:00Z');",
		f.owner, chain, task, attempt, role, instance, agent, input, cache_read, cost_micros, domain.AGENT_TOKEN_COST_REPORTED, attempt)
	testing.expect(t, sqlite.exec(&f.conn, sql), sql)
}

// ttu_snapshot stores an uncounted consumption snapshot (run 2) as the
// instance's lifetime figure: input + cache_read tokens, cost in micro-USD.
@(private = "file")
ttu_snapshot :: proc(t: ^testing.T, f: ^wire_fixture, instance: string, input, cache_read, cost_micros: i64) {
	inst, _, _ := iface.agent_get_instance(&f.ag_repo, instance)
	inst.run_count = 2
	_, saved, err := iface.agent_save_instance(&f.ag_repo, inst)
	testing.expectf(t, saved, "run_count saved (%s)", err.message)
	_, _ = iface.agent_update_token_usage(&f.ag_repo, instance, f.bridge_pin,
		fmt.tprintf(`{{"tool_calls":4,"est_tokens_total":0,"run_count":2,"consumption":{{"input":%d,"cache_read":%d,"cache_write":0,"output":0,"reasoning":0,"requests":1,"cost_usd_micros":%d,"cost_source":"reported","priced_all":true,"epoch":"ep1"}}}}`, input, cache_read, cost_micros),
		"2026-12-23T11:00:00Z")
}

@(private = "file")
ttu_instance :: proc(t: ^testing.T, f: ^wire_fixture, id, agent, name, status: string) {
	_, ok, err := iface.agent_save_instance(&f.ag_repo, domain.Agent_Instance{agent_instance_id = id, owner_user_id = f.owner, agent_id = agent, bridge_id = f.bridge_pin, display_name = name,
		chain_id = string(f.chain_id), runtime_status = status, startup_status = "ready", run_count = 1, created_at = "2026-12-23T09:00:00Z", updated_at = "2026-12-23T09:00:00Z"})
	testing.expectf(t, ok, "instance %s saved (%s)", id, err.message)
}

@(private = "file")
ttu_agent :: proc(f: ^wire_fixture, id, name: string) {
	_, _, _ = iface.agent_save(&f.ag_repo, domain.Agent{agent_id = id, owner_user_id = f.owner, name = name, slug = id, template_id = domain.TEMPLATE_EMPTY_ID, state = .Active, created_at = "2026-12-23T09:00:00Z", updated_at = "2026-12-23T09:00:00Z"})
}

@(private = "file")
ttu_task :: proc(t: ^testing.T, f: ^wire_fixture, id, title: string, state: domain.Task_State, chain := "") {
	_, saved, err := iface.taskchain_save_task(&f.tc_repo, domain.Task{task_id = domain.Task_ID(id), chain_id = domain.Task_Chain_ID(chain) if chain != "" else f.chain_id, owner_user_id = f.owner, title = title, state = state,
		created_at = "2026-12-23T09:00:00Z", updated_at = "2026-12-23T09:00:00Z"})
	testing.expectf(t, saved, "task %s saved (%s)", id, err.message)
}

@(private = "file")
ttu_data :: proc(t: ^testing.T, body: string) -> json.Object {
	v, err := json.parse_string(body, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	testing.expectf(t, err == .None, "valid JSON: %s", body)
	root, _ := v.(json.Object)
	data, _ := root["data"].(json.Object)
	return data
}

@(private = "file")
ttu_total :: proc(o: json.Object, key: string) -> i64 {
	return i64(o[key].(json.Object)["total_tokens"].(json.Integer))
}

// The task endpoint: work and review are separate objects at task, attempt and
// reviewer level; reviewers lists each reviewing agent with its rounds; holders
// carry the instance name and liveness; no waiting figure exists.
@(test)
test_task_token_usage_handler_work_and_review_are_separate :: proc(t: ^testing.T) {
	f := wire_setup(t, "ttu_task")
	defer wire_teardown(f)
	ttu_agent(f, "agt_wire_tb2", "Wire Worker")
	ttu_agent(f, "agt_rev_a", "Spec Reviewer")
	ttu_agent(f, "agt_rev_b", "Code Reviewer")
	ttu_instance(t, f, "inst_rev_a1", "agt_rev_a", "spec #1", "stopped")
	ttu_instance(t, f, "inst_rev_a2", "agt_rev_a", "spec #2", "running")
	ttu_instance(t, f, "inst_rev_b", "agt_rev_b", "code #1", "stopped")
	ttu_task(t, f, "task_ttu", "Sealed title", .In_Review)
	ttu_task(t, f, "task_only_work", "Only work", .In_Progress)
	// Attempt 1: work 1000, reviewed by agt_rev_a (inst_rev_a1: 100).
	// Attempt 2: work 500, reviewed by agt_rev_a (inst_rev_a2: 50) and agt_rev_b (20).
	ttu_bucket(t, f, string(f.chain_id), "task_ttu", 1, "work", f.instance_id, "agt_wire_tb2", 800, 200, 1_500_000)
	ttu_bucket(t, f, string(f.chain_id), "task_ttu", 1, "review", "inst_rev_a1", "agt_rev_a", 100, 0)
	ttu_bucket(t, f, string(f.chain_id), "task_ttu", 2, "work", f.instance_id, "agt_wire_tb2", 500, 0)
	ttu_bucket(t, f, string(f.chain_id), "task_ttu", 2, "review", "inst_rev_a2", "agt_rev_a", 50, 0)
	ttu_bucket(t, f, string(f.chain_id), "task_ttu", 2, "review", "inst_rev_b", "agt_rev_b", 20, 0)
	ttu_bucket(t, f, string(f.chain_id), "task_only_work", 1, "work", f.instance_id, "agt_wire_tb2", 7, 0)

	resp := task_token_usage_handler(&f.th, wire_cookie_request(f, "GET", "/api/v1/tasks/task_ttu/token-usage", ""))
	if !testing.expect_value(t, resp.status, 200) do return
	testing.expect(t, !strings.contains(resp.body, "waiting"), "no waiting figure is exposed")
	testing.expect(t, strings.contains(resp.body, `"cost_usd":1.500000`), "cost is exact decimal USD")
	data := ttu_data(t, resp.body)
	testing.expect_value(t, data["task_id"].(json.String), "task_ttu")
	testing.expect_value(t, data["chain_id"].(json.String), string(f.chain_id))
	testing.expect_value(t, ttu_total(data, "work"), 1500)
	testing.expect_value(t, ttu_total(data, "review"), 170)
	testing.expect_value(t, ttu_total(data, "total"), 1670)
	work := data["work"].(json.Object)
	testing.expect_value(t, work["cost_source"].(json.String), "reported")
	testing.expect_value(t, work["consumed"].(json.Object)["cache_read"].(json.Integer), 200)
	testing.expect(t, work["cache_share"].(json.Float) > 0.13 && work["cache_share"].(json.Float) < 0.14, "cache_share = cache_read / total")
	for k in ([]string{"runs", "context_tokens", "consumption_runs", "legacy_runs"}) {
		_, has := work[k]
		testing.expectf(t, !has, "figures carry no run counter %s", k)
	}

	reviewers := data["reviewers"].(json.Array)
	if !testing.expect_value(t, len(reviewers), 2) do return
	ra := reviewers[0].(json.Object)
	testing.expect_value(t, ra["agent_id"].(json.String), "agt_rev_a")
	testing.expect_value(t, ra["agent_name"].(json.String), "Spec Reviewer")
	testing.expect_value(t, ttu_total(ra, "figures"), 150)
	rounds := ra["rounds"].(json.Array)
	testing.expect_value(t, len(rounds), 2)
	testing.expect_value(t, rounds[1].(json.Object)["attempt_no"].(json.Integer), 2)
	testing.expect_value(t, ttu_total(rounds[1].(json.Object), "figures"), 50)
	testing.expect_value(t, reviewers[1].(json.Object)["agent_name"].(json.String), "Code Reviewer")

	attempts := data["attempts"].(json.Array)
	if !testing.expect_value(t, len(attempts), 2) do return
	a1 := attempts[0].(json.Object)
	testing.expect_value(t, a1["attempt_no"].(json.Integer), 1)
	w1 := a1["work"].(json.Object)
	testing.expect_value(t, ttu_total(w1, "figures"), 1000)
	h := w1["holders"].(json.Array)[0].(json.Object)
	testing.expect_value(t, h["agent_instance_id"].(json.String), f.instance_id)
	testing.expect_value(t, h["display_name"].(json.String), "wire instance")
	testing.expect_value(t, h["live"].(json.Boolean), true)
	testing.expect_value(t, h["first_at"].(json.String), "2026-12-23T10:01:00Z")
	a2 := attempts[1].(json.Object)
	rv2 := a2["review"].(json.Object)
	testing.expect_value(t, ttu_total(rv2, "figures"), 70)
	by := rv2["reviewers"].(json.Array)
	testing.expect_value(t, len(by), 2)
	testing.expect_value(t, by[0].(json.Object)["agent_name"].(json.String), "Spec Reviewer")
	rh := by[0].(json.Object)["holders"].(json.Array)[0].(json.Object)
	testing.expect_value(t, rh["display_name"].(json.String), "spec #2")
	testing.expect_value(t, rh["live"].(json.Boolean), true)
	testing.expect_value(t, by[1].(json.Object)["holders"].(json.Array)[0].(json.Object)["live"].(json.Boolean), false)

	// A task with work only still has a zero review object and empty lists.
	only := task_token_usage_handler(&f.th, wire_cookie_request(f, "GET", "/api/v1/tasks/task_only_work/token-usage", ""))
	od := ttu_data(t, only.body)
	testing.expect_value(t, ttu_total(od, "review"), 0)
	testing.expect_value(t, ttu_total(od, "work"), 7)
	testing.expect_value(t, len(od["reviewers"].(json.Array)), 0)
	a := od["attempts"].(json.Array)[0].(json.Object)
	testing.expect_value(t, ttu_total(a["review"].(json.Object), "figures"), 0)
	testing.expect_value(t, len(a["review"].(json.Object)["reviewers"].(json.Array)), 0)

	// A task that ran before per-task tracking reads as zero, not an error.
	ttu_task(t, f, "task_old", "Before the upgrade", .Done)
	old := task_token_usage_handler(&f.th, wire_cookie_request(f, "GET", "/api/v1/tasks/task_old/token-usage", ""))
	testing.expect_value(t, old.status, 200)
	oldd := ttu_data(t, old.body)
	testing.expect_value(t, ttu_total(oldd, "total"), 0)
	testing.expect_value(t, len(oldd["attempts"].(json.Array)), 0)
}

// Owner scoping: the task and chain reads use the same authorizers as the task
// and chain detail; another owner gets an error and none of the data.
@(test)
test_task_token_usage_handler_owner_scoped :: proc(t: ^testing.T) {
	f := wire_setup(t, "ttu_scope")
	defer wire_teardown(f)
	ttu_task(t, f, "task_scope", "Mine", .In_Progress)
	ttu_bucket(t, f, string(f.chain_id), "task_scope", 1, "work", f.instance_id, "agt_wire_tb2", 999, 0)
	other := wire_cookie_request(f, "GET", "/api/v1/tasks/task_scope/token-usage", "")
	other.headers = http_test_login(t, &f.auth_svc, "ttu_other_owner")
	resp := task_token_usage_handler(&f.th, other)
	testing.expect(t, resp.status >= 400, "another owner cannot read the task's usage")
	testing.expect(t, !strings.contains(resp.body, "999"), "no figure leaks")
	chain_req := wire_cookie_request(f, "GET", fmt.tprintf("/api/v1/task-chains/%s/token-usage", f.chain_id), "")
	chain_req.query = "include=tasks"
	chain_req.headers = other.headers
	cresp := task_chain_token_usage_handler(&f.th, chain_req)
	testing.expect(t, cresp.status >= 400, "another owner cannot read the chain's by_task")
	missing := task_token_usage_handler(&f.th, wire_cookie_request(f, "GET", "/api/v1/tasks/task_nope/token-usage", ""))
	testing.expect(t, missing.status >= 400, "unknown task is rejected")
	// The owner still reads it.
	mine := task_token_usage_handler(&f.th, wire_cookie_request(f, "GET", "/api/v1/tasks/task_scope/token-usage", ""))
	testing.expect_value(t, mine.status, 200)
}

// ttu_strip_by_task removes the trailing by_task member from a chain response.
@(private = "file")
ttu_strip_by_task :: proc(body: string) -> (string, bool) {
	marker :: `,"by_task":`
	start := strings.index(body, marker)
	if start < 0 do return body, false
	depth := 0
	for i := start + len(marker); i < len(body); i += 1 {
		switch body[i] {
		case '{': depth += 1
		case '}':
			depth -= 1
			if depth == 0 do return strings.concatenate({body[:start], body[i + 1:]}, context.temp_allocator), true
		}
	}
	return body, false
}

// ?include=tasks: by_task rows (work and review separate) plus no_task equal the
// chain total, on a chain that predates the migration (only no_task) and after
// buckets exist; without the parameter the bytes are exactly today's.
@(test)
test_task_chain_token_usage_include_tasks_conserves_chain_total :: proc(t: ^testing.T) {
	f := wire_setup(t, "ttu_chain")
	defer wire_teardown(f)
	path := fmt.tprintf("/api/v1/task-chains/%s/token-usage", f.chain_id)
	with_tasks :: proc(f: ^wire_fixture, path: string) -> Request {
		req := wire_cookie_request(f, "GET", path, "")
		req.query = "include=tasks"
		return req
	}

	// A chain from before the upgrade: a counted legacy run, no buckets.
	inst, _, _ := iface.agent_get_instance(&f.ag_repo, f.instance_id)
	inst.run_count = 2
	_, saved, save_err := iface.agent_save_instance(&f.ag_repo, inst)
	testing.expectf(t, saved, "run_count saved (%s)", save_err.message)
	_, _, _ = iface.taskchain_save_chain(&f.tc_repo, domain.Task_Chain{chain_id = "chain_elsewhere", owner_user_id = f.owner, title = "Elsewhere", publish_state = .Draft, status = .Active,
		kind = domain.CHAIN_KIND_MIXED_WORK, created_at = "2026-12-23T09:00:00Z", updated_at = "2026-12-23T09:00:00Z"})
	added, _ :=iface.agent_add_token_totals(&f.ag_repo, f.instance_id, f.bridge_pin, 1, domain.Agent_Token_Run_Totals{context_tokens = 40000, output_tokens = 600, tool_calls = 3})
	testing.expect(t, added)
	plain := task_chain_token_usage_handler(&f.th, wire_cookie_request(f, "GET", path, ""))
	testing.expect_value(t, plain.status, 200)
	testing.expect(t, !strings.contains(plain.body, "by_task"), "no by_task without the parameter")
	resp := task_chain_token_usage_handler(&f.th, with_tasks(f, path))
	testing.expect_value(t, resp.status, 200)
	data := ttu_data(t, resp.body)
	by := data["by_task"].(json.Object)
	testing.expect_value(t, len(by["tasks"].(json.Array)), 0)
	testing.expect_value(t, ttu_total(by, "no_task"), 40600)
	testing.expect_value(t, ttu_total(by, "no_task"), ttu_total(data, "total"))
	testing.expect_value(t, ttu_total(by, "work"), 0)
	testing.expect_value(t, ttu_total(by, "review"), 0)
	_, has_rec := by["reconciliation"]
	testing.expect(t, !has_rec, "no reconciliation when the sums agree")
	stripped, found := ttu_strip_by_task(resp.body)
	testing.expect(t, found, "by_task is present")
	testing.expect_value(t, stripped, plain.body)

	// After the upgrade: the worker's live run and a reviewer's run feed buckets.
	ttu_agent(f, "agt_wire_tb2", "Wire Worker")
	ttu_agent(f, "agt_rev", "Reviewer")
	ttu_instance(t, f, "inst_ttu_rev", "agt_rev", "reviewer #1", "running")
	ttu_snapshot(t, f, f.instance_id, 9000, 1000, 2_000_000)
	ttu_snapshot(t, f, "inst_ttu_rev", 300, 0, 100_000)
	ttu_task(t, f, "task_a", "Ticket A", .In_Review)
	ttu_task(t, f, "task_b", "Ticket B", .Cancelled)
	ttu_task(t, f, "task_far", "Elsewhere", .In_Progress, "chain_elsewhere")
	ttu_bucket(t, f, string(f.chain_id), "task_a", 1, "work", f.instance_id, "agt_wire_tb2", 5000, 1000, 1_000_000)
	ttu_bucket(t, f, string(f.chain_id), "task_a", 1, "review", "inst_ttu_rev", "agt_rev", 200, 0, 50_000)
	ttu_bucket(t, f, string(f.chain_id), "task_a", 2, "work", f.instance_id, "agt_wire_tb2", 1000, 0)
	ttu_bucket(t, f, string(f.chain_id), "task_b", 1, "work", f.instance_id, "agt_wire_tb2", 500, 0)
	ttu_bucket(t, f, string(f.chain_id), "task_far", 1, "work", f.instance_id, "agt_wire_tb2", 100, 0)
	// A bucket paid by another chain is not part of this chain's view.
	ttu_bucket(t, f, "chain_elsewhere", "task_a", 3, "work", "inst_elsewhere", "agt_x", 77777, 0)

	plain = task_chain_token_usage_handler(&f.th, wire_cookie_request(f, "GET", path, ""))
	resp = task_chain_token_usage_handler(&f.th, with_tasks(f, path))
	testing.expect_value(t, resp.status, 200)
	stripped, found = ttu_strip_by_task(resp.body)
	testing.expect(t, found)
	testing.expect_value(t, stripped, plain.body)
	data = ttu_data(t, resp.body)
	by = data["by_task"].(json.Object)
	tasks := by["tasks"].(json.Array)
	if !testing.expect_value(t, len(tasks), 3) do return
	row_sum: i64
	for r in tasks {
		row := r.(json.Object)
		testing.expect_value(t, ttu_total(row, "total"), ttu_total(row, "work") + ttu_total(row, "review"))
		row_sum += ttu_total(row, "total")
	}
	ta := tasks[0].(json.Object)
	testing.expect_value(t, ta["task_id"].(json.String), "task_a")
	testing.expect_value(t, ta["title"].(json.String), "Ticket A")
	testing.expect_value(t, ta["state"].(json.String), domain.task_state_string(.In_Review))
	testing.expect_value(t, ttu_total(ta, "work"), 7000)
	testing.expect_value(t, ttu_total(ta, "review"), 200)
	testing.expect_value(t, ta["attempts"].(json.Integer), 2)
	_, other_chain := ta["task_chain_id"]
	testing.expect(t, !other_chain, "a ticket of this chain has no task_chain_id")
	tb := tasks[1].(json.Object)
	testing.expect_value(t, tb["state"].(json.String), domain.task_state_string(.Cancelled))
	far := tasks[2].(json.Object)
	testing.expect_value(t, far["task_chain_id"].(json.String), "chain_elsewhere")
	testing.expect_value(t, ttu_total(by, "work"), 7600)
	testing.expect_value(t, ttu_total(by, "review"), 200)
	// Conservation: rows + no_task = the unchanged chain total.
	chain_total := ttu_total(data, "total")
	testing.expect_value(t, chain_total, 40600 + 10000 + 300)
	testing.expect_value(t, row_sum + ttu_total(by, "no_task"), chain_total)
	testing.expect_value(t, ttu_total(by, "work") + ttu_total(by, "review") + ttu_total(by, "no_task"), chain_total)
	// Cost too: 2.0 + 0.1 lifetime - (1.0 + 0.05) attributed.
	testing.expect(t, strings.contains(resp.body, `"no_task":{"total_tokens":43100,`), resp.body)
	testing.expect_value(t, by["no_task"].(json.Object)["cost_usd"].(json.Float), 1.05)
	_, has_rec = by["reconciliation"]
	testing.expect(t, !has_rec, "no reconciliation when the sums agree")
}

// A ledger reset leaves buckets above the lifetime figure: the excess is
// reported in reconciliation (never clamped), and tasks + no_task = total + excess.
@(test)
test_task_chain_token_usage_include_tasks_reports_reset_excess :: proc(t: ^testing.T) {
	f := wire_setup(t, "ttu_reset")
	defer wire_teardown(f)
	path := fmt.tprintf("/api/v1/task-chains/%s/token-usage", f.chain_id)
	ttu_snapshot(t, f, f.instance_id, 100, 0, 0)
	ttu_task(t, f, "task_r", "Reset", .In_Progress)
	ttu_bucket(t, f, string(f.chain_id), "task_r", 1, "work", f.instance_id, "agt_wire_tb2", 400, 0)
	testing.expect(t, sqlite.exec(&f.conn, fmt.tprintf("UPDATE agent_instances SET token_reset_excess_input_uncached = 300 WHERE agent_instance_id = '%s';", f.instance_id)))
	req := wire_cookie_request(f, "GET", path, "")
	req.query = "include=tasks"
	resp := task_chain_token_usage_handler(&f.th, req)
	testing.expect_value(t, resp.status, 200)
	data := ttu_data(t, resp.body)
	by := data["by_task"].(json.Object)
	rec := by["reconciliation"].(json.Object)
	testing.expect_value(t, rec["chain_total"].(json.Integer), 100)
	testing.expect_value(t, rec["attributed_total"].(json.Integer), 400)
	testing.expect_value(t, rec["reset_excess"].(json.Integer), 300)
	testing.expect_value(t, rec["unexplained"].(json.Integer), 0)
	testing.expect_value(t, ttu_total(by, "no_task"), 0)
	testing.expect_value(t, ttu_total(by, "work") + ttu_total(by, "no_task"), ttu_total(data, "total") + 300)
}

@(test)
test_task_token_usage_include_tasks_query :: proc(t: ^testing.T) {
	testing.expect(t, task_token_usage_include_tasks("include=tasks"))
	testing.expect(t, task_token_usage_include_tasks("x=1&include=agents,tasks"))
	testing.expect(t, !task_token_usage_include_tasks(""))
	testing.expect(t, !task_token_usage_include_tasks("include=task"))
	testing.expect(t, !task_token_usage_include_tasks("tasks=include"))
}
