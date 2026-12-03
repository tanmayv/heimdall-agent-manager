package domain

// Numeric values are the severity order used by SQLite's worst-bucket index.
Work_Bucket :: enum int {
	landed, no_work, unknown, not_landed, unpushed, uncommitted, needs_integration,
}

Work_Cause :: enum int {
	none, conflict, diverged, push_rejected, stale_base, wrong_base,
}

Work_Report :: struct {
	version: int,
	kind, directory_id, destination_ref: string,
	repo: Work_Repo_Identity,
	origin_tip: Maybe(Work_Origin_Tip),
	rows: []Work_Observation,
}

Work_Repo_Identity :: struct {
	remote_url_norm, root_sha, provider: string,
}

Work_Origin_Tip :: struct {
	sha, fetched_at: string,
}

Work_Observation :: struct {
	task_id, branch, base_sha, head_sha, dest_sha, bucket, cause: string,
	landed_local, stale_base_possible: bool,
}

Work_Registration :: struct {
	directory_id, branch, base_sha: string,
}

Work_Rollup :: struct {
	pending_tasks, needs_integration, unknown, landed: int,
}

Work_Read_Ref :: struct {
	branch, base_sha, head_sha, bucket, cause, device, bridge_id, directory_id, destination_ref, provider: string,
	clone_id: i64,
	landed_local, stale_base_possible, offline: bool,
	reported_at, origin_sha, origin_fetched_at: string,
}

Work_Read_Directory :: struct {
	directory_id, destination_ref: string,
	origin_sha, fetched_at: string,
	clone_id: i64,
}

Work_Read_Task :: struct {
	task_id, title, state, bucket, created_at, workflow_run_id: string,
	refs: []Work_Read_Ref,
}

Work_Read_Checkpoint :: struct {
	stage, device, branch, head_sha, bucket, recorded_at: string,
	clone_id: i64,
}

Work_Chain_Delivery :: struct {
	rollup: Maybe(Work_Rollup),
	directories: []Work_Read_Directory,
	items: []Work_Read_Task,
	next_cursor: string,
}

// Integration notices are internal ingest results, never fields of report v1.
Work_Integration_Event :: struct {
	task_id, head_sha, dest_sha, cause: string,
}
Work_Integration_Batch :: struct {
	chain_id: string,
	events: []Work_Integration_Event,
}
Work_Linked_Task :: struct {
	task_id, title, state: string,
}

Work_Task_Delivery :: struct {
	integrate_task: Maybe(Work_Linked_Task),
	original_task: Maybe(Work_Linked_Task),
	task: Work_Read_Task,
	checkpoints: []Work_Read_Checkpoint,
	next_cursor: string,
}

Work_Page_Request :: struct {
	limit: int,
	at, id, branch: string,
	clone_id: i64,
	total: int,
	label: string,
}

Work_Page :: struct {
	at, id, branch: string,
	clone_id: i64,
	total: int,
	label: string,
}

Work_Pending_Chain :: struct {
	chain_id, title, status, updated_at: string,
	rollup: Work_Rollup,
}

Work_Chain_Group :: struct {
	group_key, label: string,
	total: int,
	items: []Work_Chain_Item,
	next_cursor: Maybe(string),
}

Work_Chain_Item :: struct {
	chain_id, title, status, created_at, updated_at, project_id, project_name: string,
	active_agents: bool,
	rollup: Maybe(Work_Rollup),
}

Work_Group_Mode :: enum {
	none, project, pending, active_agents,
}

Work_Group_Query :: struct {
	mode: Work_Group_Mode,
	open, pending, active_agents: bool,
	projects: []string,
}

Work_Group_Row :: struct {
	group_key, label: string,
	total: int,
}

Work_Group_Result :: struct {
	group: Work_Chain_Group,
	next: Work_Page,
}
