package contracts

Chain_Archive_Readiness_Path :: "/api/v1/task-chains/archive-readiness"
Chain_Archive_Default_Idle_Days :: 14
Chain_Archive_Max_Idle_Days :: 36500
Chain_Archive_Report_Limit :: 50

Chain_Archive_Readiness :: struct {
	chain_id, title, status: string,
	ready, idle: bool,
	idle_days: int,
	last_activity_at, auto_archived_at: string,
	missing: []string,
}

Chain_Archive_Report :: struct {
	chains: []Chain_Archive_Readiness,
	next_after: string,
}
