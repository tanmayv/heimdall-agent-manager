package contracts

// Bridge pull for the chain knowledge-check queue (REQ-TOPQ-2). Ids, enums and
// timestamps only: the Bridge reads task text from its own sealed index.
Knowledge_Check_Path :: "/api/v1/bridge/knowledge-checks"
Knowledge_Check_Batch :: 16
// shortcut: a chain with more changed tasks than this is checked on its newest
// Knowledge_Check_Max_Tasks; raise it if chains ever grow that large.
Knowledge_Check_Max_Tasks :: 500
Knowledge_Check_Stale_Days :: 7

Knowledge_Check_Source :: struct {
	chain_id, project_id: string,
	generation, queue_seq: i64,
	// Tasks are listed when updated at or after watermark; through is the
	// newest updated_at listed and becomes the next watermark.
	watermark, through: string,
	task_ids: []string,
}

Knowledge_Check :: struct {
	state: string `json:"state"`,
	generation: i64 `json:"generation"`,
	outcome: string `json:"outcome,omitempty"`,
	watermark: string `json:"watermark,omitempty"`,
	unchecked_at: string `json:"unchecked_at"`,
	checked_at: string `json:"checked_at,omitempty"`,
	handled_at: string `json:"handled_at,omitempty"`,
	// needs_action for longer than Knowledge_Check_Stale_Days.
	stale: bool `json:"stale,omitempty"`,
}

// Bridge -> Hub result of one check, sent through Bridge_Events_Path with
// idempotency key "<chain_id>:<generation>". Data keys (TOPQ-4b registers them):
//   project_id (id, optional), generation (int), through (id),
//   new_task_count, new_decision_count, new_dead_end_count (int),
//   and for Knowledge_Check_Event_Type only: topic_ids (id list, at most
//   Knowledge_Check_Max_Topics), topic_count, max_task_count (int) and
//   matches (id list of "<topic_id>:<task_id>", at most
//   Knowledge_Check_Max_Topic_Tasks per topic; stored on the check row, not
//   carried in the emitted event).
Knowledge_Check_Event_Type :: "chain.knowledge_check"
Knowledge_Check_Clear_Event_Type :: "chain.knowledge_check_clear"
Knowledge_Check_Max_Topics :: 3
// shortcut: the agent sees at most this many matched tasks per topic; the
// event's counts stay exact.
Knowledge_Check_Max_Topic_Tasks :: 20
