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

// ---- Seats: a Bridge-less agent joins with a one-time code -----------------
// docs/plans/external-agents.md section 11.2. The owner issues a join code for
// an attached external instance; the agent's own environment exchanges it once
// for a seat token, which ham-ctl direct mode sends as its bearer to the same
// /api/v1/agent-actions/* routes a Bridge relays. The Hub stores only SHA-256
// digests of both secrets. A new code, a detach or a takeover revokes every
// earlier seat of the instance.
//   POST /api/v1/agent-instances/{id}/external/join-code  (owner)  -> External_Seat_Join_Code
//   POST /api/v1/external-seats/join   External_Seat_Join_Request -> External_Seat_Joined
// Mirrored in src/ui/api/externalAgent.ts.

// Wire shapes: "<prefix><seat_id>.<secret>", secret = 32 random bytes, base64url.
SEAT_JOIN_CODE_PREFIX :: "hjc_"
SEAT_TOKEN_PREFIX     :: "hst_"
// A join code is short-lived; the seat token lasts until it is revoked.
SEAT_JOIN_CODE_TTL_SECONDS :: 15 * 60

External_Seat_Join_Code :: struct {
	agent_instance_id: string `json:"agent_instance_id"`,
	seat_id:           string `json:"seat_id"`,
	join_code:         string `json:"join_code"`,
	expires_at:        string `json:"expires_at"`,
}

External_Seat_Join_Request :: struct {
	join_code: string `json:"join_code"`,
}

External_Seat_Joined :: struct {
	agent_instance_id: string `json:"agent_instance_id"`,
	agent_id:          string `json:"agent_id"`,
	chain_id:          string `json:"chain_id"`,
	conversation_id:   string `json:"conversation_id"`,
	seat_id:           string `json:"seat_id"`,
	seat_token:        string `json:"seat_token"`,
}

// seat_secret_split parses "<prefix><seat_id>.<secret>". Both parts must be
// non-empty and limited to the id and base64url alphabets.
seat_secret_split :: proc(value, prefix: string) -> (seat_id: string, secret: string, ok: bool) {
	if len(value) <= len(prefix) || value[:len(prefix)] != prefix do return "", "", false
	rest := value[len(prefix):]
	dot := -1
	for i in 0 ..< len(rest) {
		if rest[i] == '.' { dot = i; break }
	}
	if dot <= 0 || dot >= len(rest) - 1 || len(rest) > 256 do return "", "", false
	seat_id = rest[:dot]
	secret = rest[dot + 1:]
	for c in transmute([]byte)seat_id {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') do return "", "", false
	}
	for c in transmute([]byte)secret {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-') do return "", "", false
	}
	return seat_id, secret, true
}
