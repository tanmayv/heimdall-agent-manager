package domain

// Chain list paging and grouping (sidebar), and the submitted-commit evidence
// a lease submit carries.
WORK_SUBMITTED_COMMITS_LIMIT :: 256

Work_Submitted_Commits :: struct {
	base_sha, state: string, // complete, missing_base, unavailable, limit
	commits: []string,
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

Work_Chain_Group :: struct {
	group_key, label: string,
	total: int,
	items: []Work_Chain_Item,
	next_cursor: Maybe(string),
}

Work_Chain_Item :: struct {
	chain_id, title, status, created_at, updated_at, project_id, project_name: string,
	active_agents: bool,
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
