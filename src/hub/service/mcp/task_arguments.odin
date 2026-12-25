package mcp

// Fixed field order is also the retry digest's canonical representation, so
// new keys are appended. `roles` stays only so chains.configure can refuse it
// with fleet_roles_removed (REQ-SCHED-8); `paused` is the row's pause switch;
// `max_parallel` and `review_reserve` are the chain cap (REQ-SCHED-34).
// `work_revision` and `summary` (chains.update) are omitted when empty, so the
// digests of receipts stored before they existed still match identical retries.
TASK_TOOL_KEYS :: [?]string{"chain_id","task_id","request_id","expected_revision","action","title","description","goal","reason","assignee_agent_id","bridge_id","provider","model","provider_profile","acceptance","reviewers","depends_on","roles","capacity","requires_user_approval","agent_id","priority","paused","max_parallel","review_reserve","work_revision","summary","provider_group_id","provider_group_strategy","runner"}
Task_Tool_Arguments :: struct {
	chain_id,task_id,request_id,expected_revision,action,title,description,goal,reason,assignee_agent_id,bridge_id,provider,model,provider_profile,agent_id,priority:string,
	acceptance,reviewers,depends_on,roles:[]string,
	capacity,max_parallel,review_reserve:int,
	requires_user_approval,paused:bool,
	present:u64,
	work_revision:Maybe(i64) `json:"work_revision,omitempty"`,
	summary:string `json:"summary,omitempty"`,
	// chains.configure (REQ-PG-5): the fleet row launches from this Provider
	// Group ("" clears it); provider/model are then not required.
	provider_group_id:string `json:"provider_group_id,omitempty"`,
	provider_group_strategy:string `json:"provider_group_strategy,omitempty"`,
	// chains.configure (12.7 R1): bridge or external. An external row is never
	// launched; sent without bridge_id it changes only the runner. On
	// tasks.create/update: who works this one task.
	runner:string `json:"runner,omitempty"`,
}
task_argument_present :: proc(args:Task_Tool_Arguments,key:string)->bool {
	for known,i in TASK_TOOL_KEYS do if known==key do return args.present & (u64(1)<<u64(i))!=0
	return false
}
