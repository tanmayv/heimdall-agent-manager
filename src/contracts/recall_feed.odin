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
	chain_state: string `json:"chain_state,omitempty"`,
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
	conversation_id: string `json:"conversation_id,omitempty"`,
	topic: Topic_Sealed `json:"topic,omitempty"`,
	compacted: bool `json:"compacted,omitempty"`,
	history_attempt_limit: int `json:"history_attempt_limit,omitempty"`,
	history_complete: bool `json:"history_complete,omitempty"`,
	history: []Recall_Feed_History_Source `json:"history,omitempty"`,
}

// Shared with the task fold so Bridge history uses the same review threshold.
Task_Oscillation_Rounds :: 3

// A task upsert carries owner-scoped inputs to bridge-local hiccup derivation.
// Positive event IDs and scope decision IDs name different durable sources.
// Kind and flags are structural allowlisted metadata. Prose fields carry only
// complete vault envelopes, never the original event JSON or legacy plaintext.
Recall_Feed_History_Source :: struct {
	event_id: i64 `json:"event_id,omitempty"`,
	scope_decision_id: i64 `json:"scope_decision_id,omitempty"`,
	kind: string,
	attempt_no: int `json:"attempt_no,omitempty"`,
	created_at: string `json:"created_at,omitempty"`,
	counts: bool `json:"counts,omitempty"`,
	in_review: bool `json:"in_review,omitempty"`, // recorded phase at recovery open
	block_kind: string `json:"block_kind,omitempty"`,
	reason_code: string `json:"reason_code,omitempty"`,
	text: string `json:"text,omitempty"`,
	findings: []string `json:"findings,omitempty"`,
}
