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
