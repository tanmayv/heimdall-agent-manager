package domain

// Numeric values are the severity order used by SQLite's worst-bucket index.
Work_Bucket :: enum int {
	landed, no_work, unknown, not_landed, unpushed, uncommitted, needs_integration,
}

Work_Cause :: enum int {
	none, conflict, diverged, push_rejected, stale_base, wrong_base,
}

WORK_REPORT_INVENTORY_HEADER :: "X-Heimdall-Inventory-Revision"

Work_Report :: struct {
	inventory_revision: i64 `json:"-"`, // transport metadata, not a report v1 field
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
	submitted_event_id: i64 `json:"submitted_event_id,omitempty"`,
	submitted_bucket: string `json:"submitted_bucket,omitempty"`,
	submitted_dest_sha: string `json:"submitted_dest_sha,omitempty"`,
}

Work_Registration :: struct {
	directory_id, branch, base_sha, path, base_source, destination_ref: string,
	creation_id, previous_creation_id: string,
	repo: Work_Repo_Identity,
}

Work_Rollup :: struct {
	pending_tasks, needs_integration, unknown, landed: int,
}

Work_Read_Ref :: struct {
	branch, base_sha, base_source, head_sha, bucket, cause, device, bridge_id, directory_id, destination_ref, provider: string,
	clone_id: i64,
	landed_local, stale_base_possible, offline: bool,
	reported_at, origin_sha, origin_fetched_at: string,
	submitted_head_sha: string `json:"submitted_head_sha,omitempty"`,
	submitted_dest_sha: string `json:"submitted_dest_sha,omitempty"`,
}

Work_Read_Directory :: struct {
	directory_id, destination_ref: string,
	origin_sha, fetched_at: string,
	clone_id: i64,
}

Work_Chain_Overview :: struct {
	rollup: Maybe(Work_Rollup),
	directories: []Work_Read_Directory,
}

Work_Read_Task :: struct {
	task_id, title, state, bucket, created_at, workflow_run_id: string,
	refs: []Work_Read_Ref,
}

// Optional immutable evidence carried by the submit VCS facet and checkpoint.
WORK_SUBMITTED_COMMITS_LIMIT :: 256
Work_Submitted_Commits :: struct {
	base_sha, state: string, // complete, missing_base, unavailable, limit
	commits: []string,
}

Work_Read_Checkpoint :: struct {
	submitted_commits: Maybe(Work_Submitted_Commits) `json:"submitted_commits,omitempty"`,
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

// Synthetic inventory scope for explicit-path task refs (no chain directory).
WORK_PATH_SCOPE_PREFIX :: "wdpath:"

Work_Inventory_Item :: struct {
	directory_id, path, destination_ref, vcs_kind: string,
	task_id, branch, base_sha, head_sha, bucket, creation_id: string,
	manual, removed: bool,
	submitted_event_id: i64 `json:"submitted_event_id,omitempty"`,
	submitted_head_sha: string `json:"submitted_head_sha,omitempty"`,
	revision: i64, // membership revision for this key
}

Work_Inventory :: struct {
	inventory_revision: i64,
	items: []Work_Inventory_Item,
	next_cursor: string,
}

Work_Inventory_Key :: struct {
	revision, through: i64,
	directory_id, task_id, branch: string,
}

Work_Inventory_Request :: struct {
	since: i64, // -1 means a full inventory, zero is a valid delta watermark
	limit: int,
	after: Work_Inventory_Key,
}

Work_Ref_Placement :: struct { path, branch, base_sha: string }
Work_Checkpoint_Input :: struct {
	owner, task, bridge, path, branch, head, stage, release_id: string,
	at, event_id: i64,
	submitted_commits_json, submitted_base: string,
}
