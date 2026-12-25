package eventinbox

// C9 (plan task_18f434cd09cee201 rev 2, §2 9.3): the events that wake an exited agent,
// pinned in one table, including a workflow's completion and failure
// (chain.work_finished, outcome succeeded or failed), for a worker and a coordinator.

import "core:encoding/json"
import "core:testing"
import domain "odin_test:hub/domain"

@(private = "file")
ww_event :: proc(src: string) -> json.Object {
	v, err := json.parse_string(src, allocator = context.temp_allocator)
	assert(err == .None, src)
	return v.(json.Object)
}

@(test)
test_wake_worthy_table_including_work_finished_outcomes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	coordinator := domain.Event_Subscription{wake_policy = "catalog", source = "role_default", chain_id = "chain_ww"}
	worker := domain.Event_Subscription{wake_policy = "catalog", source = "role_default", chain_id = "chain_ww", task_id = "task_ww"}
	explicit := domain.Event_Subscription{wake_policy = "catalog", source = "explicit", chain_id = "chain_ww"}
	other_policy := domain.Event_Subscription{wake_policy = "none", source = "role_default", chain_id = "chain_ww"}
	Row :: struct {
		name:  string,
		event: string,
		bot:   bool,
		want:  [3]bool, // coordinator, worker, explicit
	}
	rows := []Row{
		{"review requested from user", `{"type":"task.review_requested_from_user","subject":"ev.u.chain.chain_ww.task.task_ww.x"}`, false, {true, true, true}},
		{"blocked on human", `{"type":"task.blocked_on_human"}`, false, {true, true, true}},
		{"requirements changed", `{"type":"task.requirements_changed"}`, false, {true, true, true}},
		{"merge conflict", `{"type":"task.merge_conflict"}`, false, {true, true, true}},
		{"workflow succeeded", `{"type":"chain.work_finished","data":{"outcome":"succeeded","workflow_run_id":"wr_1","execution_no":1}}`, false, {true, true, true}},
		{"workflow failed", `{"type":"chain.work_finished","data":{"outcome":"failed","workflow_run_id":"wr_1","execution_no":1}}`, false, {true, true, true}},
		{"task state change", `{"type":"task.state","data":{"state":"in_review"}}`, false, {false, false, false}},
		{"request changes verdict", `{"type":"task.review_verdict","data":{"verdict":"request_changes"}}`, false, {false, false, false}},
		{"chain completed, not a bot", `{"type":"chain.state","data":{"state":"completed"}}`, false, {false, false, false}},
		{"chain completed, bot", `{"type":"chain.state","data":{"state":"completed"}}`, true, {true, true, true}},
		{"chain failed, bot", `{"type":"chain.state","data":{"state":"failed"}}`, true, {true, true, true}},
		{"chain active, bot", `{"type":"chain.state","data":{"state":"active"}}`, true, {false, false, false}},
	}
	subs := [3]domain.Event_Subscription{coordinator, worker, explicit}
	for r in rows {
		obj := ww_event(r.event)
		for sub, i in subs {
			testing.expectf(t, notice_wake_worthy(sub, obj, r.bot) == r.want[i], "%s (subscription %d): want %v", r.name, i, r.want[i])
		}
		testing.expectf(t, !notice_wake_worthy(other_policy, obj, r.bot), "%s: a non-catalog policy never wakes", r.name)
	}
}
