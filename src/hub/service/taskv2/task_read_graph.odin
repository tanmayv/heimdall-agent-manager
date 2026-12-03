package taskv2

import domain "odin_test:hub/domain"

// Task_Read_Graph has all the data needed to project dependency readiness
// without per-ticket queries, including mixed-work and workflow recovery edges.
Task_Read_Graph :: struct {
	tasks: map[domain.Task_ID]domain.Task,
	parents: map[domain.Task_ID][dynamic]domain.Task_ID,
	incoming: map[domain.Work_Item_Ref][dynamic]domain.Work_Dependency,
	merges: map[domain.Task_ID]Merge_Status,
	workflow_states: map[domain.Workflow_Run_ID]string,
}

task_read_graph_ready :: proc(g: ^Task_Read_Graph, task: domain.Task) -> (bool, domain.Domain_Error) {
	parents := g.parents[task.task_id] or_else nil
	for id in parents {
		parent, found := g.tasks[id]
		if !found || !domain.task_state_unblocks_dependents(parent.state) do return false, {}
	}
	if task.kind != .Task do return true, {}
	recovery_only := task.stage_key != ""
	incoming := g.incoming[task_item_ref(task.task_id)] or_else nil
	for edge in incoming {
		if recovery_only && edge.edge_kind != domain.WORK_EDGE_RECOVERY do continue
		id := edge.prerequisite.id
		switch edge.prerequisite.kind {
		case domain.WORK_ITEM_TASK:
			parent, found := g.tasks[domain.Task_ID(id)]
			if !found || parent.kind != .Task || parent.stage_key != "" {
				return false, domain.domain_error(.Not_Found, "work item not found")
			}
			if !task_unblocks_with_merge(parent, g.merges[parent.task_id]) do return false, {}
		case domain.WORK_ITEM_WORKFLOW_RUN:
			state, found := g.workflow_states[domain.Workflow_Run_ID(id)]
			if !found do return false, domain.domain_error(.Not_Found, "workflow execution not found")
			if state != domain.WORKFLOW_EXECUTION_SUCCEEDED do return false, {}
		case:
			return false, domain.domain_error(.Validation_Failed, "work item kind must be task or workflow_run")
		}
	}
	return true, {}
}
