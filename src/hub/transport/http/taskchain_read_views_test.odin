package http

import "core:encoding/json"
import "core:fmt"
import "core:testing"
import domain "odin_test:hub/domain"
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
	detail := task_chain_detail_handler(&f.th, wire_cookie_request(f, "GET", base, ""))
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
