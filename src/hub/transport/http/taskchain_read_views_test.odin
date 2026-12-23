package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import dbt "odin_test:hub/platform/dbtelemetry"
import iface "odin_test:hub/repository/iface"
import tv2 "odin_test:hub/service/taskv2"

CHAIN_VIEWS_STAMP :: "2026-09-25T10:00:00Z"

chain_views_fixture :: proc(t: ^testing.T) -> ^Cross_Chain_HTTP_Fixture {
	c := xc_setup(t)
	f := c.wire
	_, ok, err := iface.taskchain_save_member(&f.tc_repo, domain.Task_Chain_Member{
		chain_id = f.chain_id, owner_user_id = f.owner, agent_id = "agt_wire_tb2",
		agent_instance_id = f.instance_id, role = "coordinator", created_at = CHAIN_VIEWS_STAMP,
	})
	testing.expect(t, ok, err.message)
	_, ok, err = iface.taskchain_save_directory(&f.tc_repo, domain.Task_Chain_Directory{
		chain_id = f.chain_id, owner_user_id = f.owner, directory_id = "dir_docs", path = "/project",
		vcs_kind = "none", created_at = CHAIN_VIEWS_STAMP, updated_at = CHAIN_VIEWS_STAMP,
	})
	testing.expect(t, ok, err.message)
	_, ok, err = iface.taskchain_save_chain_summary(&f.tc_repo, domain.Chain_Summary{
		chain_id = f.chain_id, owner_user_id = f.owner, body = "Publish after review", line_count = 1, version = 1,
		updated_at = CHAIN_VIEWS_STAMP,
	})
	testing.expect(t, ok, err.message)
	for i in 0..<3 {
		id := fmt.tprintf("task_view_%02d", i)
		row := domain.Task{
			task_id = domain.Task_ID(id), chain_id = f.chain_id, owner_user_id = f.owner,
			title = id, description = "Private detail prose", publish_state = .Published, kind = .Task,
			state = .Done if i == 0 else (.In_Review if i == 1 else .Backlog), priority = .P1,
			attempt_no = 1 if i < 2 else 0, brief_json = `{"goal":"Ship","assignee":"agt_worker","reviewers":["agt_qa"]}`,
			created_at = CHAIN_VIEWS_STAMP, updated_at = CHAIN_VIEWS_STAMP,
		}
		_, ok, err = iface.taskchain_save_task(&f.tc_repo, row)
		testing.expect(t, ok, err.message)
	}
	_, ok, err = iface.taskchain_insert_work_dependency(&f.tc_repo, domain.Work_Dependency{
		dependency_id = "wdep_review", chain_id = f.chain_id, owner_user_id = f.owner,
		dependent = {kind = domain.WORK_ITEM_TASK, id = "task_view_02"},
		prerequisite = {kind = domain.WORK_ITEM_TASK, id = "task_view_01"},
		created_by_kind = "hub", created_at = CHAIN_VIEWS_STAMP,
	})
	testing.expect(t, ok, err.message)
	_, ok, err = iface.taskchain_save_comment(&f.tc_repo, domain.Task_Comment{
		task_id = "task_view_01", chain_id = f.chain_id, owner_user_id = f.owner,
		comment_id = "comment_review", author_agent_instance_id = f.instance_id, body = "Ready for review",
		created_at = CHAIN_VIEWS_STAMP, updated_at = CHAIN_VIEWS_STAMP,
	})
	testing.expect(t, ok, err.message)
	_, ok, err = iface.taskchain_save_lease(&f.tc_repo, domain.Task_Lease{
		task_id = "task_view_01", chain_id = f.chain_id, owner_user_id = f.owner, lease_id = "lease_review_work",
		holder_instance_id = f.instance_id, kind = "work", phase = "waiting", attempt_no = 1,
		granted_at = CHAIN_VIEWS_STAMP, confirmed_at = CHAIN_VIEWS_STAMP,
	})
	testing.expect(t, ok, err.message)
	_, ok, err = iface.taskchain_save_review(&f.tc_repo, domain.Task_Review{
		task_id = "task_view_01", chain_id = f.chain_id, owner_user_id = f.owner, attempt_no = 1,
		role = "agent", reviewer_kind = "agent", reviewer_agent_id = "agt_qa", verdict = "approve",
		created_at = CHAIN_VIEWS_STAMP,
	})
	testing.expect(t, ok, err.message)
	events := []domain.Task_Event{
		{task_id = "task_view_00", kind = tv2.EV_MERGED, payload_json = `{"head":"abcd1234","mode":"fast_forward"}`},
		{task_id = "task_view_01", kind = tv2.EV_REQUIREMENTS_CHANGED, payload_json = `{"revision":2,"reason":"Clarify checks","before":{"goal":"Ship"},"after":{"goal":"Verify and ship"}}`},
	}
	for ev in events {
		event := ev
		event.chain_id, event.owner_user_id, event.actor_kind = f.chain_id, f.owner, "hub"
		_, ok, err = iface.taskchain_append_event(&f.tc_repo, event)
		testing.expect(t, ok, err.message)
	}
	return c
}

@(test)
test_chain_full_views_golden :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := chain_views_fixture(t)
	defer xc_close(c)
	f := c.wire
	base := fmt.tprintf("/api/v1/task-chains/%s", f.chain_id)
	full_req := wire_cookie_request(f, "GET", base, "")
	full_req.query = "view=full"
	detail := task_chain_detail_handler(&f.th, full_req)
	tasks := list_tasks_handler(&f.th, wire_cookie_request(f, "GET", fmt.tprintf("%s/tasks", base), ""))
	task := get_task_handler(&f.th, wire_cookie_request(f, "GET", fmt.tprintf("%s/tasks/task_view_01", base), ""))
	// Captured from the original handlers at 0df1b739. Sort object keys but
	// retain array ordering and every field in the API envelope.
	snapshot, snapshot_err := json.parse_string(#load("taskchain_full_views_golden.json", string), allocator = context.temp_allocator)
	if !testing.expect_value(t, snapshot_err, nil) do return
	expected, _ := snapshot.(json.Array)
	if !testing.expect_value(t, len(expected), 3) do return
	responses := []Response{detail, tasks, task}
	for res, i in responses {
		xc_expect(t, res, 200)
		actual, err := json.parse_string(res.body, allocator = context.temp_allocator)
		if !testing.expect_value(t, err, nil) do continue
		a, _ := json.marshal(actual, JSON_MARSHAL_OPT, allocator = context.temp_allocator)
		b, _ := json.marshal(expected[i], JSON_MARSHAL_OPT, allocator = context.temp_allocator)
		testing.expect_value(t, string(a), string(b))
	}
}

@(test)
test_chain_summary_views_and_list_rollups :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := chain_views_fixture(t)
	defer xc_close(c)
	f := c.wire
	base := fmt.tprintf("/api/v1/task-chains/%s", f.chain_id)
	req := wire_cookie_request(f, "GET", base, "")
	req.query = "view=summary"
	data :: proc(t: ^testing.T, response: Response) -> json.Value {
		xc_expect(t, response, 200)
		root, err := json.parse_string(response.body, parse_integers = true, allocator = context.temp_allocator)
		testing.expect_value(t, err, nil)
		obj, _ := root.(json.Object)
		return obj["data"]
	}
	value := data(t, task_chain_detail_handler(&f.th, req))
	summary, found := value.(json.Object)
	if !testing.expect(t, found) do return
	_, has_tasks := summary["tasks"]
	testing.expect(t, !has_tasks, "chain metadata must omit tasks entirely")
	testing.expect_value(t, summary["summary"].(json.String) or_else "", "Publish after review")
	testing.expect_value(t, len(summary["directories"].(json.Array) or_else nil), 1)
	testing.expect_value(t, len(summary["members"].(json.Array) or_else nil), 1)

	req.path = fmt.tprintf("%s/tasks", base)
	value = data(t, list_tasks_handler(&f.th, req))
	tasks, tasks_ok := value.(json.Array)
	if !testing.expect(t, tasks_ok && len(tasks) == 3) do return
	for row in tasks {
		item, _ := row.(json.Object)
		for field in ([]string{"description", "brief", "leases", "reviews", "requirements", "merge", "comment_summary"}) {
			_, present := item[field]
			testing.expectf(t, !present, "%s is part of the opened ticket, not the summary", field)
		}
		id := item["task_id"].(json.String) or_else ""
		switch id {
		case "task_view_01":
			testing.expect_value(t, item["comment_count"].(json.Integer) or_else 0, 1)
			worker, has_claim := item["worker"].(json.Object)
			if testing.expect(t, has_claim) {
				testing.expect_value(t, worker["holder_instance_id"].(json.String) or_else "", f.instance_id)
				testing.expect_value(t, worker["phase"].(json.String) or_else "", "waiting")
			}
		case "task_view_02":
			testing.expect_value(t, item["blocked"].(json.Boolean) or_else false, true)
		}
	}
	req.query = "view=summary&state=in_review"
	value = data(t, list_tasks_handler(&f.th, req))
	filtered, _ := value.(json.Array)
	testing.expect_value(t, len(filtered), 1)

	req.path = "/api/v1/task-chains"
	req.query = "flat=1"
	value = data(t, list_task_chains_handler(&f.th, req))
	list, _ := value.(json.Array)
	if !testing.expect_value(t, len(list), 1) do return
	chain, _ := list[0].(json.Object)
	testing.expect_value(t, chain["coordinator_name"].(json.String) or_else "", "wire instance")
	testing.expect_value(t, chain["coordinator_agent_instance_id"].(json.String) or_else "", f.instance_id)
	counts, _ := chain["task_counts_by_state"].(json.Object)
	for state in ([]string{"done", "in_review", "backlog"}) {
		testing.expect_value(t, counts[state].(json.Integer) or_else 0, 1)
	}
	testing.expect_value(t, counts["in_progress"].(json.Integer) or_else -1, 0)
}

@(test)
test_chain_read_view_statement_counts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := chain_views_fixture(t)
	defer xc_close(c)
	f := c.wire
	base := fmt.tprintf("/api/v1/task-chains/%s", f.chain_id)
	list := fmt.tprintf("%s/tasks", base)
	one := fmt.tprintf("%s/tasks/task_view_01", base)
	chain_summary := wire_cookie_request(f, "GET", base, "")
	chain_summary.query = "view=summary"
	tasks_summary := wire_cookie_request(f, "GET", list, "")
	tasks_summary.query = "view=summary"
	chain_list := wire_cookie_request(f, "GET", "/api/v1/task-chains", "")
	chain_list.query = "flat=1"
	cases := []struct {
		name: string,
		handler: proc(rawptr, Request) -> Response,
		req: Request,
	}{
		{"chain summary", task_chain_detail_handler, chain_summary},
		{"lean tasks", list_tasks_handler, tasks_summary},
		{"full chain", task_chain_detail_handler, wire_cookie_request(f, "GET", base, "")},
		{"default tasks", list_tasks_handler, wire_cookie_request(f, "GET", list, "")},
		{"task detail", get_task_handler, wire_cookie_request(f, "GET", one, "")},
		{"chain list", list_task_chains_handler, chain_list},
	}
	old_mode := dbt.mode()
	dbt.set_mode(.Basic)
	defer dbt.set_mode(old_mode)
	counts := make([]u64, len(cases))
	for n in ([]int{3, 30}) {
		if n == 30 {
			for i in 3..<30 {
				id := fmt.tprintf("task_view_%02d", i)
				// Every third extra task is in review after an amendment and
				// a withdrawal: its summary review binding must come from the
				// already-loaded events, not a per-row query. (A started task
				// cannot gain a dependency, so only backlog rows get one.)
				if i % 3 == 0 {
					summary_review_task(t, f, id, 2, 2, fmt.tprintf("head%02d", i), withdrawn = true)
				} else {
					xc_task(t, c, id)
					_, ok, err := iface.taskchain_insert_work_dependency(&f.tc_repo, domain.Work_Dependency{
						dependency_id = fmt.tprintf("wdep_%02d", i), chain_id = f.chain_id, owner_user_id = f.owner,
						dependent = {kind = domain.WORK_ITEM_TASK, id = id},
						prerequisite = {kind = domain.WORK_ITEM_TASK, id = "task_view_00"},
						created_by_kind = "hub", created_at = CHAIN_VIEWS_STAMP,
					})
					testing.expect(t, ok, err.message)
				}
				_, ok, err := iface.taskchain_save_comment(&f.tc_repo, domain.Task_Comment{
					task_id = domain.Task_ID(id), chain_id = f.chain_id, owner_user_id = f.owner,
					comment_id = fmt.tprintf("comment_%02d", i), body = "extra task comment",
					created_at = CHAIN_VIEWS_STAMP, updated_at = CHAIN_VIEWS_STAMP,
				})
				testing.expect(t, ok, err.message)
			}
		}
		for tc, i in cases {
			dbt.scope_begin(.Http)
			resp := tc.handler(&f.th, tc.req)
			totals, measured := dbt.scope_end()
			xc_expect(t, resp, 200)
			if !testing.expect(t, measured && totals.statements > 0, tc.name) do continue
			count := u64(totals.statements)
			fmt.println(tc.name, n, "tasks:", count, "statements")
			if n == 3 do counts[i] = count
			else do testing.expectf(t, count == counts[i], "%s statements: 3 tasks=%d, 30 tasks=%d", tc.name, counts[i], count)
		}
	}
	expect_summary_binding(t, summary_rows(t, f)["task_view_03"], 2, 2, "head03")
	testing.expect(t, counts[0] < counts[2], "chain summary skips task queries")
	testing.expect(t, counts[2] <= 15 && counts[4] <= 15, "full reads stay within a small fixed SQL budget")
}


@(test)
test_chain_task_reads_wait_for_prerequisite_merge :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := chain_views_fixture(t)
	defer xc_close(c)
	f := c.wire
	child := xc_task(t, c, "task_needs_merge")
	_, ok, err := iface.taskchain_insert_work_dependency(&f.tc_repo, domain.Work_Dependency{
		dependency_id = "wdep_merge", chain_id = f.chain_id, owner_user_id = f.owner,
		dependent = {kind = domain.WORK_ITEM_TASK, id = string(child.task_id)},
		prerequisite = {kind = domain.WORK_ITEM_TASK, id = "task_view_00"},
		created_by_kind = "hub", created_at = CHAIN_VIEWS_STAMP,
	})
	if !testing.expect(t, ok, err.message) do return
	base := fmt.tprintf("/api/v1/task-chains/%s/tasks", f.chain_id)
	request := wire_cookie_request(f, "GET", base, "")
	request.query = "view=summary"
	expect_readiness :: proc(t: ^testing.T, f: ^wire_fixture, request: Request, child: domain.Task, blocked: bool) {
		res := list_tasks_handler(&f.th, request)
		xc_expect(t, res, 200)
		value, parse_err := json.parse_string(res.body, allocator = context.temp_allocator)
		if !testing.expect_value(t, parse_err, nil) do return
		object, _ := value.(json.Object)
		tasks, _ := object["data"].(json.Array)
		for item in tasks {
			row, _ := item.(json.Object)
			if row["task_id"].(json.String) == string(child.task_id) {
				testing.expect_value(t, row["blocked"].(json.Boolean) or_else false, blocked)
				ready, err := tv2.task_dependencies_ready(f.th.task_engine, child)
				testing.expect(t, err.code == .None && ready == !blocked, "batch view agrees with direct engine predicate")
				return
			}
		}
		testing.expect(t, false, "dependent task present")
	}
	expect_readiness(t, f, request, child, false)
	// A later submission supersedes the old merge result. With a Done-time
	// worktree snapshot the ticket must wait for this submission to land.
	events := []struct {kind, payload: string}{
		{tv2.EV_LEASE_GRANTED, `{"kind":"work"}`},
		{tv2.EV_SUBMITTED, `{}`},
		{tv2.EV_MERGE_SNAPSHOT, `{"applicable":true}`},
	}
	for event in events {
		_, ok, err = iface.taskchain_append_event(&f.tc_repo, domain.Task_Event{
			task_id = "task_view_00", chain_id = f.chain_id, owner_user_id = f.owner,
			actor_kind = "hub", kind = event.kind, payload_json = event.payload,
		})
		testing.expect(t, ok, err.message)
	}
	expect_readiness(t, f, request, child, true)
	_, ok, err = iface.taskchain_append_event(&f.tc_repo, domain.Task_Event{
		task_id = "task_view_00", chain_id = f.chain_id, owner_user_id = f.owner,
		actor_kind = "hub", kind = tv2.EV_MERGED, payload_json = `{"head":"ef123456"}`,
	})
	testing.expect(t, ok, err.message)
	expect_readiness(t, f, request, child, false)
}

// Inline Approve / Request changes on summary-backed views (the chain side
// panel's NEEDS YOU card, TaskCard and TaskDetails) post the review binding
// from ?view=summary rows. Before submitted_revision/submitted_head existed
// those views sent none of it, so an in-review task whose requirements were
// amended (revision > 1) or whose earlier submission was withdrawn failed with
// "review context is stale". requirements_review_guard is unchanged: a stale
// summary or a post-submission amendment is still refused.

// summary_review_task saves an in-review task on `attempt` whose requirements
// were amended to `revision` before that attempt was submitted with `head`.
// `withdrawn` first submits and withdraws the previous attempt.
@(private = "file")
summary_review_task :: proc(t: ^testing.T, f: ^wire_fixture, id: string, attempt, revision: int, head: string, withdrawn := false) {
	_, ok, err := iface.taskchain_save_task(&f.tc_repo, domain.Task{
		task_id = domain.Task_ID(id), chain_id = f.chain_id, owner_user_id = f.owner, title = id,
		publish_state = .Published, kind = .Task, state = .In_Review, priority = .P1, attempt_no = attempt,
		requires_user_approval = true, brief_json = `{"goal":"g","acceptance":["a"]}`,
		created_at = CHAIN_VIEWS_STAMP, updated_at = CHAIN_VIEWS_STAMP,
	})
	testing.expect(t, ok, err.message)
	// The event history must fold to the saved projection: the review verbs
	// re-read it.
	first := attempt - 1 if withdrawn else attempt
	summary_event(t, f, id, tv2.EV_MIGRATED, fmt.tprintf(`{{"from_status":"in_review","state":"in_review","published":true,"attempt_no":%d}}`, first))
	for r in 2 ..= revision {
		summary_event(t, f, id, tv2.EV_REQUIREMENTS_CHANGED, fmt.tprintf(`{{"revision":%d}}`, r))
	}
	if withdrawn {
		summary_event(t, f, id, tv2.EV_SUBMITTED, fmt.tprintf(`{{"attempt_no":%d,"requirements_revision":%d,"head":"old000"}}`, first, revision))
		summary_event(t, f, id, tv2.EV_SUBMISSION_WITHDRAWN, fmt.tprintf(`{{"attempt_no":%d,"reason":"replan"}}`, first))
		summary_event(t, f, id, tv2.EV_LEASE_GRANTED, fmt.tprintf(`{{"kind":"work","lease_id":"lease_%s"}}`, id))
	}
	summary_submit(t, f, id, attempt, revision, head)
}

@(private = "file")
summary_submit :: proc(t: ^testing.T, f: ^wire_fixture, id: string, attempt, revision: int, head: string) {
	payload := fmt.tprintf(`{{"attempt_no":%d,"requirements_revision":%d,"head":"%s"}}`, attempt, revision, head)
	if head == "" do payload = fmt.tprintf(`{{"attempt_no":%d}}`, attempt)
	summary_event(t, f, id, tv2.EV_SUBMITTED, payload)
}

@(private = "file")
summary_event :: proc(t: ^testing.T, f: ^wire_fixture, id, kind, payload: string) {
	_, ok, err := iface.taskchain_append_event(&f.tc_repo, domain.Task_Event{
		task_id = domain.Task_ID(id), chain_id = f.chain_id, owner_user_id = f.owner,
		actor_kind = "agent", actor_id = "inst_worker", kind = kind, payload_json = payload,
	})
	testing.expect(t, ok, err.message)
}

// summary_rows reads GET /task-chains/{id}/tasks?view=summary keyed by task id.
@(private = "file")
summary_rows :: proc(t: ^testing.T, f: ^wire_fixture) -> map[string]json.Object {
	req := wire_cookie_request(f, "GET", fmt.tprintf("/api/v1/task-chains/%s/tasks", f.chain_id), "")
	req.query = "view=summary"
	res := list_tasks_handler(&f.th, req)
	xc_expect(t, res, 200)
	root, err := json.parse_string(res.body, parse_integers = true, allocator = context.temp_allocator)
	testing.expect_value(t, err, nil)
	obj, _ := root.(json.Object)
	out := make(map[string]json.Object, context.temp_allocator)
	for item in obj["data"].(json.Array) or_else nil {
		row, _ := item.(json.Object)
		out[row["task_id"].(json.String) or_else ""] = row
	}
	return out
}

// summary_review posts the verdict the UI sends from a summary row:
// useTaskActions.reviewBindingContext maps submitted_revision and
// submitted_head to requirements_revision and expected_head.
@(private = "file")
summary_review :: proc(f: ^wire_fixture, row: json.Object, verdict: string) -> Response {
	id := row["task_id"].(json.String) or_else ""
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"verdict":"%s","expected_attempt_no":%d`, verdict, row["attempt_no"].(json.Integer) or_else 0)
	if revision, has := row["submitted_revision"].(json.Integer); has do fmt.sbprintf(&b, `,"requirements_revision":%d`, revision)
	if head, has := row["submitted_head"].(json.String); has do fmt.sbprintf(&b, `,"expected_head":"%s"`, head)
	if verdict == "request_changes" do strings.write_string(&b, `,"summary":"rework the checks"`)
	strings.write_string(&b, "}")
	path := fmt.tprintf("/api/v1/task-chains/%s/tasks/%s/review", f.chain_id, id)
	return user_review_task_handler(&f.th, wire_cookie_request(f, "POST", path, strings.to_string(b)))
}

@(private = "file")
expect_summary_binding :: proc(t: ^testing.T, row: json.Object, attempt, revision: i64, head: string, loc := #caller_location) {
	testing.expect_value(t, row["state"].(json.String) or_else "", "in_review", loc = loc)
	testing.expect_value(t, row["attempt_no"].(json.Integer) or_else 0, attempt, loc = loc)
	testing.expect_value(t, row["submitted_revision"].(json.Integer) or_else 0, revision, loc = loc)
	got_head, has_head := row["submitted_head"].(json.String)
	testing.expect_value(t, has_head, head != "", loc = loc)
	testing.expect_value(t, got_head, head, loc = loc)
	_, has_requirements := row["requirements"]
	testing.expect(t, !has_requirements, "summary rows never carry a partial requirements object", loc = loc)
}

@(private = "file")
expect_review_refused :: proc(t: ^testing.T, f: ^wire_fixture, res: Response, id, message: string, loc := #caller_location) {
	testing.expectf(t, res.status == 409 && strings.contains(res.body, message), "expected 409 %q, got %d: %s", message, res.status, res.body, loc = loc)
	task, _, _ := iface.taskchain_get_task(&f.tc_repo, domain.Task_ID(id))
	testing.expect_value(t, task.state, domain.Task_State.In_Review, loc = loc)
	reviews, _ := iface.taskchain_list_reviews_by_task(&f.tc_repo, domain.Task_ID(id), f.owner)
	testing.expect_value(t, len(reviews), 0, loc = loc)
}

@(test)
test_summary_review_binding_accepts_current_submissions :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	// (e) plain revision 1, no withdrawal, no VCS head
	summary_review_task(t, f, "task_sr_plain", 1, 1, "")
	// (a) amended before submission, with a head; both verdicts
	summary_review_task(t, f, "task_sr_amended", 1, 3, "abc123")
	summary_review_task(t, f, "task_sr_amended_rc", 1, 2, "def456")
	// (b) replacement after a withdrawal, at revision 1 and amended
	summary_review_task(t, f, "task_sr_withdrawn", 2, 1, "new111", withdrawn = true)
	summary_review_task(t, f, "task_sr_withdrawn_amended", 2, 2, "new222", withdrawn = true)
	rows := summary_rows(t, f)
	cases := []struct {
		id, verdict, head: string,
		attempt, revision: i64,
		after: domain.Task_State,
	}{
		{"task_sr_plain", "approve", "", 1, 1, .Done},
		{"task_sr_amended", "approve", "abc123", 1, 3, .Done},
		{"task_sr_amended_rc", "request_changes", "def456", 1, 2, .Ready},
		{"task_sr_withdrawn", "approve", "new111", 2, 1, .Done},
		{"task_sr_withdrawn_amended", "request_changes", "new222", 2, 2, .Ready},
	}
	for tc in cases {
		row, found := rows[tc.id]
		if !testing.expectf(t, found, "%s listed", tc.id) do continue
		expect_summary_binding(t, row, tc.attempt, tc.revision, tc.head)
		res := summary_review(f, row, tc.verdict)
		if !testing.expectf(t, res.status == 200, "%s %s from summary values: %d %s", tc.id, tc.verdict, res.status, res.body) do continue
		task, _, _ := iface.taskchain_get_task(&f.tc_repo, domain.Task_ID(tc.id))
		testing.expectf(t, task.state == tc.after, "%s: state %v, want %v", tc.id, task.state, tc.after)
	}
}

@(test)
test_summary_review_binding_refuses_stale_context :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	// (c) the summary was read for attempt 1; attempt 2 was submitted since.
	summary_review_task(t, f, "task_sr_superseded", 1, 2, "old111")
	stale := summary_rows(t, f)["task_sr_superseded"]
	expect_summary_binding(t, stale, 1, 2, "old111")
	task, _, _ := iface.taskchain_get_task(&f.tc_repo, "task_sr_superseded")
	task.attempt_no = 2
	_, ok, err := iface.taskchain_save_task(&f.tc_repo, task)
	testing.expect(t, ok, err.message)
	summary_event(t, f, "task_sr_superseded", tv2.EV_LEASE_GRANTED, `{"kind":"work","lease_id":"lease_sr_superseded_2"}`)
	summary_submit(t, f, "task_sr_superseded", 2, 2, "new222")
	expect_summary_binding(t, summary_rows(t, f)["task_sr_superseded"], 2, 2, "new222")
	expect_review_refused(t, f, summary_review(f, stale, "approve"), "task_sr_superseded", "review context is stale")
	// (c) a head that is not the submitted attempt's head
	summary_review_task(t, f, "task_sr_head", 1, 2, "abc123")
	wrong_head := summary_rows(t, f)["task_sr_head"]
	wrong_head["submitted_head"] = json.String("fff999")
	expect_review_refused(t, f, summary_review(f, wrong_head, "approve"), "task_sr_head", "review context is stale")
	// (d) requirements amended after submission: the summary still shows the
	// submitted revision, and the guard sees the newer one in the full history.
	summary_review_task(t, f, "task_sr_amended_after", 1, 1, "abc123")
	summary_event(t, f, "task_sr_amended_after", tv2.EV_REQUIREMENTS_CHANGED, `{"revision":2}`)
	after := summary_rows(t, f)["task_sr_amended_after"]
	expect_summary_binding(t, after, 1, 1, "abc123")
	for verdict in ([]string{"approve", "request_changes"}) {
		expect_review_refused(t, f, summary_review(f, after, verdict), "task_sr_amended_after", "requirements changed after submission")
	}
}

@(test)
test_summary_review_binding_scope_and_statement_budget :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := chain_views_fixture(t)
	defer xc_close(c)
	f := c.wire
	// (f) only in-review rows carry the binding, even when a done task has a
	// submitted event in the batch.
	summary_event(t, f, "task_view_00", tv2.EV_SUBMITTED, `{"attempt_no":1,"requirements_revision":1,"head":"abcd1234"}`)
	rows := summary_rows(t, f)
	for id in ([]string{"task_view_00", "task_view_02"}) {
		row := rows[id]
		for field in ([]string{"submitted_revision", "submitted_head", "requirements"}) {
			_, present := row[field]
			testing.expectf(t, !present, "%s (%s) must omit %s", id, row["state"].(json.String) or_else "", field)
		}
	}
	// task_view_01 is in review on attempt 1 with no submitted event: the
	// submission defaults to revision 1 and no head.
	expect_summary_binding(t, rows["task_view_01"], 1, 1, "")
	// The SQL budget with many in-review submissions is asserted by
	// test_chain_read_view_statement_counts (dbtelemetry mode is global, so
	// a second test toggling it would race under the parallel runner).
}
