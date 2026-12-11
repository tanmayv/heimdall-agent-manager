package contracts

// Agent recall is a Bridge-local RPC. Only returned memory IDs, never queries,
// snippets or vectors, may leave the bridge in usage receipts.
AGENT_RECALL_METHOD :: "agent.recall"
AGENT_RECALL_DEFAULT_BUDGET :: 2048
AGENT_RECALL_MAX_BUDGET :: 16384
AGENT_RECALL_MAX_LIMIT :: 50
AGENT_RECALL_MAX_QUERY_BYTES :: 4096

Agent_Recall_Request :: struct {
	query, scopes: string,
	project_ids, chain_ids, task_ids: string,
	near_project_id, near_chain_id, near_task_id: string,
	token_budget, limit: int,
	include_archived: bool `json:"include_archived,omitempty"`,
}

Agent_Recall_Provenance :: struct {
	kind, id: string,
	project_id, chain_id, task_id, updated_at: string,
	// Set for a message: the conversation that opens it.
	conversation_id: string `json:"conversation_id,omitempty"`,
}

Agent_Recall_Item :: struct {
	source: Agent_Recall_Provenance,
	title, excerpt: string,
	score: f64,
}

Agent_Recall_Bundle :: struct {
	items: []Agent_Recall_Item,
	warnings: []string,
	mode: string, // lexical | hybrid
	model_fingerprint: string,
	token_budget, estimated_tokens: int,
}
