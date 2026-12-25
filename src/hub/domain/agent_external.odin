package domain

import "core:strings"

// External agents (docs/plans/external-agents.md). An external instance is an
// Agent_Instance that runs outside Heimdall (a Claude cloud session, an MCP
// client): bridge_id is '' and runtime_status is RUNTIME_STATUS_EXTERNAL for
// its whole life (invariant X1). Heimdall never launches, wakes, notifies,
// probes or stops it (X2); the agent pulls.

RUNTIME_STATUS_EXTERNAL :: "external"

EXTERNAL_KIND_CLAUDE_CLOUD :: "claude_cloud"
EXTERNAL_KIND_MCP_CLIENT   :: "mcp_client"

EXTERNAL_STATE_ATTACHED :: "attached"
EXTERNAL_STATE_DETACHED :: "detached"

EXTERNAL_DETACH_USER               :: "user"
EXTERNAL_DETACH_TAKEOVER           :: "takeover"
EXTERNAL_DETACH_CONNECTION_REVOKED :: "connection_revoked"
EXTERNAL_DETACH_CLIENT             :: "client"

EXTERNAL_LABEL_MAX_BYTES :: 200
EXTERNAL_URL_MAX_BYTES   :: 2048

// Stable error detail codes for clients (section 5.1).
EXTERNAL_ERR_RUNTIME          :: `{"code":"external_runtime"}`
EXTERNAL_ERR_REF_INVALID      :: `{"code":"external_ref_invalid"}`
EXTERNAL_ERR_ALREADY_ATTACHED :: `{"code":"external_already_attached"}`
EXTERNAL_ERR_DETACHED         :: `{"code":"external_detached"}`
EXTERNAL_ERR_HOLDS_TASK       :: `{"code":"external_holds_task"}`
EXTERNAL_ERR_REVISION         :: `{"code":"revision_conflict"}`
EXTERNAL_ERR_COORDINATOR      :: `{"code":"coordinator_present"}`

// Agent_Instance_External is the side record of an external instance.
Agent_Instance_External :: struct {
	agent_instance_id: string `json:"agent_instance_id"`,
	owner_user_id:     string `json:"-"`,
	agent_id:          string `json:"agent_id"`,
	chain_id:          string `json:"chain_id"`,
	kind:              string `json:"kind"`,
	label:             string `json:"label"`,
	conversation_url:  string `json:"conversation_url"`,
	mcp_connection_id: string `json:"-"`,
	state:             string `json:"state"`,
	detached_reason:   string `json:"detached_reason"`,
	revision:          int    `json:"revision"`,
	last_seen_at:      string `json:"last_seen_at"`,
	created_at:        string `json:"created_at"`,
	updated_at:        string `json:"updated_at"`,
	detached_at:       string `json:"detached_at"`,
}

// Agent_Instance_External_Link is one entry of an instance's link history.
Agent_Instance_External_Link :: struct {
	conversation_url: string `json:"conversation_url"`,
	label:            string `json:"label"`,
	changed_by:       string `json:"changed_by"`,
	changed_at:       string `json:"changed_at"`,
}

// agent_instance_is_external is the one predicate every path uses. Both
// halves of X1 must hold: a row that claims the status but names a bridge is
// not trusted as external (the database refuses to store one).
agent_instance_is_external :: proc(inst: Agent_Instance) -> bool {
	return inst.runtime_status == RUNTIME_STATUS_EXTERNAL && inst.bridge_id == ""
}

external_kind_valid :: proc(kind: string) -> bool {
	return kind == EXTERNAL_KIND_CLAUDE_CLOUD || kind == EXTERNAL_KIND_MCP_CLIENT
}

external_detach_reason_valid :: proc(reason: string) -> bool {
	switch reason {
	case EXTERNAL_DETACH_USER, EXTERNAL_DETACH_TAKEOVER, EXTERNAL_DETACH_CONNECTION_REVOKED, EXTERNAL_DETACH_CLIENT:
		return true
	}
	return false
}

// external_url_valid accepts an absolute https URL with a host, no
// credentials, no whitespace or control characters, at most
// EXTERNAL_URL_MAX_BYTES (X6). The link is opened in the provider by the UI,
// so anything that is not plainly an https page is refused.
external_url_valid :: proc(url: string) -> bool {
	if len(url) == 0 || len(url) > EXTERNAL_URL_MAX_BYTES do return false
	if !strings.has_prefix(url, "https://") do return false
	for i in 0 ..< len(url) {
		c := url[i]
		if c <= 0x20 || c == 0x7f || c == '"' || c == '<' || c == '>' || c == '\\' || c == '`' do return false
	}
	rest := url[len("https://"):]
	host_end := len(rest)
	for i in 0 ..< len(rest) {
		if rest[i] == '/' || rest[i] == '?' || rest[i] == '#' { host_end = i; break }
	}
	authority := rest[:host_end]
	if authority == "" do return false
	if strings.contains_rune(authority, '@') do return false
	host := authority
	if colon := strings.last_index_byte(authority, ':'); colon >= 0 do host = authority[:colon]
	if host == "" || host[0] == '.' || host[len(host) - 1] == '.' do return false
	return true
}

external_label_valid :: proc(label: string) -> bool {
	trimmed := strings.trim_space(label)
	if trimmed == "" || len(label) > EXTERNAL_LABEL_MAX_BYTES do return false
	for i in 0 ..< len(label) {
		c := label[i]
		if c < 0x20 || c == 0x7f do return false
	}
	return true
}

// external_ref_validate checks what a client supplies for an external
// instance. Messages never echo the input.
external_ref_validate :: proc(kind, label, url: string) -> Domain_Error {
	if !external_kind_valid(kind) do return domain_error(.Validation_Failed, "external kind must be claude_cloud or mcp_client", EXTERNAL_ERR_REF_INVALID)
	if !external_sealed_valid(label) && !external_label_valid(label) do return domain_error(.Validation_Failed, "label must be 1 to 200 bytes of text", EXTERNAL_ERR_REF_INVALID)
	if !external_sealed_valid(url) && !external_url_valid(url) do return domain_error(.Validation_Failed, "conversation link must be an https URL of at most 2048 bytes", EXTERNAL_ERR_REF_INVALID)
	return {}
}

// EXTERNAL_SEALED_PREFIX is lib/vault's VAULT_V2_PREFIX: a label or link that
// the caller's device or hosted keyring sealed (vault.CONTROL_SEAL_EXTERNAL).
// The sealer checked the plaintext's shape first; the Hub stores the opaque
// token and readers open it like any sealed display name.
EXTERNAL_SEALED_PREFIX :: "vault:v2:"
EXTERNAL_SEALED_MAX_BYTES :: 16384

external_sealed_valid :: proc(text: string) -> bool {
	if len(text) <= len(EXTERNAL_SEALED_PREFIX) || len(text) > EXTERNAL_SEALED_MAX_BYTES do return false
	if !strings.has_prefix(text, EXTERNAL_SEALED_PREFIX) do return false
	for i in 0 ..< len(text) {
		c := text[i]
		if c <= 0x20 || c >= 0x7f do return false
	}
	return true
}

external_runtime_error :: proc() -> Domain_Error {
	return domain_error(.Conflict, "this agent runs outside Heimdall; it cannot be launched, stopped or reconfigured here", EXTERNAL_ERR_RUNTIME)
}

// Seats (docs/plans/external-agents.md section 11.2): how a Bridge-less agent
// holds an external instance. A seat is pending until its join code is
// exchanged, then active until revoked. Only digests are stored.
SEAT_STATE_PENDING :: "pending"
SEAT_STATE_ACTIVE  :: "active"
SEAT_STATE_REVOKED :: "revoked"

SEAT_REVOKE_REISSUED :: "reissued"
SEAT_REVOKE_DETACHED :: "detached"

Agent_Instance_Seat :: struct {
	seat_id:           string,
	agent_instance_id: string,
	owner_user_id:     string,
	join_code_hash:    string,
	join_expires_at:   string,
	token_hash:        string,
	state:             string,
	created_by:        string,
	created_at:        string,
	joined_at:         string,
	revoked_at:        string,
	revoked_reason:    string,
}
