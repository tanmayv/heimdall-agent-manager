package contracts

// Independent cursor for the bridge-only recall feed. Start at zero and
// persist next_revision only after applying the whole page in order.
Recall_Feed_Path :: "/api/v1/bridge/recall/documents"
Recall_Feed_Default_Limit :: 100
Recall_Feed_Max_Limit :: 500

Recall_Feed_Page :: struct {
	next_revision: i64,
	has_more: bool,
	documents: []Recall_Feed_Document,
}

// The key is (kind, id, attempt_no). Only handoff uses attempt_no, with
// id equal to its task ID. Upserts replace the entire document. Missing
// fields are absent or not sealed, so consumers must not retain old values.
Recall_Feed_Document :: struct {
	revision: i64,
	operation: string,
	kind: string,
	id: string,
	attempt_no: int `json:"attempt_no,omitempty"`,
	task_id: string `json:"task_id,omitempty"`,
	chain_id: string `json:"chain_id,omitempty"`,
	owner_user_id: string `json:"owner_user_id,omitempty"`,
	project_id: string `json:"project_id,omitempty"`,
	project_ids: []string `json:"project_ids,omitempty"`,
	agent_id: string `json:"agent_id,omitempty"`,
	agent_ids: []string `json:"agent_ids,omitempty"`,
	state: string `json:"state,omitempty"`,
	created_at: string `json:"created_at,omitempty"`,
	updated_at: string `json:"updated_at,omitempty"`,
	title: string `json:"title,omitempty"`,
	goal: string `json:"goal,omitempty"`,
	acceptance: []string `json:"acceptance,omitempty"`,
	summary: string `json:"summary,omitempty"`,
	decisions: []string `json:"decisions,omitempty"`,
	dead_ends: []string `json:"dead_ends,omitempty"`,
	description: string `json:"description,omitempty"`,
	body: string `json:"body,omitempty"`,
}
