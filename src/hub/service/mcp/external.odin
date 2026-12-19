package mcp

import "core:encoding/json"
import auth "odin_test:hub/service/auth"

// External agents (docs/plans/external-agents.md 6.3), scope mcp:claims.
// The connection that calls instances.attach_external becomes that external
// instance's connection (mcp_connection_id = the grant). label and
// conversation_url are sealed by the device or hosted keyring before the Hub
// stores them (vault.CONTROL_SEAL_EXTERNAL), as an app's name is.

External_Arguments :: struct {
	request_id, agent_id, chain_id, kind, member_role, agent_instance_id, reason: string,
	expected_revision: int,
	// fields: the plaintext label/conversation_url to seal, only those sent.
	fields: json.Object,
}

External_Command :: struct {tool, digest: string, args: External_Arguments, sealed: json.Object, replay_only: bool}
// Returns the tool result JSON, or a code ("receipt_missing" from a replay_only probe).
External_Write_Proc :: proc(ctx: rawptr, raw: string, view: Access_View, command: External_Command) -> (string, string)

external_tool :: proc(tool: string) -> bool {
	switch tool {
	case "instances.attach_external", "instances.update_external", "instances.detach_external", "instances.get_external": return true
	}
	return false
}
// instances.get_external reads only plain fields: nothing sealed is opened.
external_write :: proc(tool: string) -> bool {return external_tool(tool) && tool != "instances.get_external"}

// The result of every external write: ids, state and revision. The sealed
// label and link are not echoed; the caller already holds their plaintext.
External_Write_Result :: struct {
	agent_instance_id, agent_id, chain_id, conversation_id, kind, state, detached_reason, member_role: string,
	revision: int,
	last_seen_at, updated_at: string,
}

// external_write_digest binds every argument of one write, so a reused
// request_id with different arguments is an idempotency_conflict. Plaintext
// label and link are hashed, never stored.
external_write_digest :: proc(tool: string, a: External_Arguments) -> string {
	_, has_label := a.fields["label"]
	_, has_url := a.fields["conversation_url"]
	encoded, _ := json.marshal(struct {
		v:                                                                                 int,
		tool, request_id, agent_id, chain_id, kind, member_role, agent_instance_id, reason: string,
		expected_revision:                                                                 int,
		label, conversation_url:                                                           string,
		has_label, has_url:                                                                bool,
	}{1, tool, a.request_id, a.agent_id, a.chain_id, a.kind, a.member_role, a.agent_instance_id, a.reason, a.expected_revision,
		resource_text(a.fields, "label"), resource_text(a.fields, "conversation_url"), has_label, has_url}, allocator = context.temp_allocator)
	return auth.sha256_hex(string(encoded))
}
