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
	coordinator_agent_instance_id: string,
	// The row's state at a glance (sidebar). Filled for every listed chain.
	indicators: Chain_Indicators,
}

// Chain_Indicators are the facts a compact chain row shows. The client derives
// the row's verdict (needs you > blocked > stalled > done > idle) from them.
Chain_Indicators :: struct {
	chain_id: string,
	tasks: Chain_Task_Tally,
	// Pending attention cards (Actions) for the chain's tasks and proposals.
	needs_you: int,
	// Instances of the chain (coordinator, members, conversation owners).
	agents_running, agents_stopped: int,
	// Unread messages in the coordinator's conversation, and in every other
	// conversation of the chain.
	unread, unread_other: int,
	// Repo-task work not yet landed: uncommitted, not pushed, pushed, attention.
	to_land: int,
	last_activity_at: string,
}

// Chain_Task_Tally counts published tasks. A blocked or held open task counts
// as blocked, not under its state.
Chain_Task_Tally :: struct {
	total, done, in_review, in_progress, ready, backlog, blocked, cancelled: int,
}

// Chain_Sidebar_Agent is one instance of a chain, for the sidebar's expanded row.
Chain_Sidebar_Agent :: struct {
	agent_instance_id, agent_id, display_name, role, runtime_status: string,
	running, coordinator: bool,
	current_task_id, current_task_title, conversation_id, last_activity_at: string,
	unread: int,
}

// CHAIN_INDICATORS_MAX caps one indicators request.
CHAIN_INDICATORS_MAX :: 200

// chain_runtime_running mirrors agent_runtime_status_live for SQL callers.
CHAIN_RUNNING_STATES :: "('launching','starting','running','idle','busy','blocked','stopping')"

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
