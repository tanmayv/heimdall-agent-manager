package contracts

// REST view of an external agent (docs/plans/external-agents.md 6.3), for its
// owner's browser. label and conversation_url are as stored: a vault:v2:
// envelope the browser opens with its keyring, or validated plaintext.
// Mirrored in src/ui/api/externalAgent.ts.
//   GET   /api/v1/agent-instances/{id}/external
//   PATCH /api/v1/agent-instances/{id}/external          External_Agent_Link_Update
//   POST  /api/v1/agent-instances/{id}/external/detach   External_Agent_Detach
External_Agent_Wire :: struct {
	agent_instance_id: string `json:"agent_instance_id"`,
	agent_id:          string `json:"agent_id"`,
	chain_id:          string `json:"chain_id"`,
	conversation_id:   string `json:"conversation_id"`,
	kind:              string `json:"kind"`,
	state:             string `json:"state"`,
	detached_reason:   string `json:"detached_reason"`,
	label:             string `json:"label"`,
	conversation_url:  string `json:"conversation_url"`,
	revision:          int    `json:"revision"`,
	last_seen_at:      string `json:"last_seen_at"`,
	updated_at:        string `json:"updated_at"`,
	// An MCP connection attached it and is the one that pulls its inbox.
	connection_bound:  bool   `json:"connection_bound"`,
}

// Both fields are required: the link and its label change together, and the
// history records each pair.
External_Agent_Link_Update :: struct {
	expected_revision: int    `json:"expected_revision"`,
	label:             string `json:"label"`,
	conversation_url:  string `json:"conversation_url"`,
}

// A user detach; takeover and revocation are recorded by the Hub itself.
External_Agent_Detach :: struct {
	expected_revision: int `json:"expected_revision"`,
}
