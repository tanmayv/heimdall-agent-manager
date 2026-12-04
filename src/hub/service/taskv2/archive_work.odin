package taskv2

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Recheck historical completions too. Older status transitions did not enforce
// mixed-work completion, and a closed chain isn't itself evidence of settled work.
archive_work_blockers :: proc(repo: ^iface.Taskchain_Repository, chain: domain.Task_Chain, tasks: []domain.Task) -> (open_work, unsettled_merge: bool, err: domain.Domain_Error) {
	scope, serr := iface.taskchain_list_work_scope_decisions(repo, chain.chain_id, chain.owner_user_id)
	if serr.code != .None do return false,false,serr
	excluded := make(map[domain.Work_Item_Ref]bool, context.temp_allocator)
	for row in scope do excluded[row.item] = row.action == "exclude"

	runs, rerr := iface.taskchain_list_workflow_runs(repo, chain.chain_id, chain.owner_user_id)
	if rerr.code != .None do return false,false,rerr
	current := make(map[domain.Workflow_Run_ID]int, context.temp_allocator)
	for run in runs {
		current[run.run_id] = run.current_execution_no
		execution, found, load_err := iface.taskchain_get_workflow_execution(repo, run.run_id, run.current_execution_no, chain.owner_user_id)
		if load_err.code != .None do return false,false,load_err
		run_excluded := excluded[{domain.WORK_ITEM_WORKFLOW_RUN,string(run.run_id)}]
		if !found || (execution.state != domain.WORKFLOW_EXECUTION_SUCCEEDED &&
			!(run_excluded && (execution.state == domain.WORKFLOW_EXECUTION_CANCELLED || execution.state == domain.WORKFLOW_EXECUTION_FAILED))) {
			open_work = true
		}
	}

	dirs: []domain.Task_Chain_Directory
	events_by_task: map[domain.Task_ID][dynamic]domain.Task_Event
	for task in tasks {
		task_excluded := excluded[{domain.WORK_ITEM_TASK,string(task.task_id)}]
		if task.workflow_run_id != "" {
			task_excluded = task_excluded || excluded[{domain.WORK_ITEM_WORKFLOW_RUN,string(task.workflow_run_id)}] ||
				(task.workflow_execution_no < current[task.workflow_run_id])
		}
		if task.state != .Done && !(task_excluded && domain.task_state_is_terminal(task.state)) do open_work = true
		if !task_has_merge_status(task) do continue
		if events_by_task == nil {
			dirs, err = iface.taskchain_list_directories_by_chain(repo, chain.chain_id, chain.owner_user_id)
			if err.code != .None do return
			events, event_err := iface.taskchain_list_task_read_events(repo, chain.chain_id, chain.owner_user_id, "")
			if event_err.code != .None do return false,false,event_err
			events_by_task = make(map[domain.Task_ID][dynamic]domain.Task_Event, context.temp_allocator)
			for event in events {
				bucket, found := events_by_task[event.task_id]
				if !found do bucket = make([dynamic]domain.Task_Event, context.temp_allocator)
				append(&bucket,event)
				events_by_task[event.task_id] = bucket
			}
		}
		events := events_by_task[task.task_id]
		merge := task_merge_status_from_rows(nil, task, events[:], dirs)
		if merge.state != "none" && merge.state != "merged" do unsettled_merge = true
	}
	return
}
