package content

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import ownership "odin_test:hub/service/ownership"

// send_external_agent_message stores a message an external agent wrote
// (inbox.send, docs/plans/external-agents.md 6.3) in its own conversation, as
// that agent. The caller is the owner acting through an MCP connection, never
// an instance token, so this proves the other half itself: the instance is the
// owner's, external and not detached. Whether the calling connection is the
// one bound to the instance is the caller's check (it holds the grant).
send_external_agent_message :: proc(s: ^Content_Service, auth: contracts.Auth_Context, instance_id: string, input: Message_Input, message_id: string) -> (domain.Chat_Message, bool, domain.Domain_Error) {
	if auth.kind == .Instance_Token do return {}, false, domain.domain_error(.Forbidden, "an external agent writes as its owner")
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, false, err
	if s.agents == nil do return {}, false, domain.domain_error(.Internal_Error, "agents are not configured")
	inst, found, ierr := iface.agent_get_instance(s.agents, instance_id)
	if ierr.code != .None do return {}, false, ierr
	if !found || inst.owner_user_id != owner do return {}, false, domain.domain_error(.Not_Found, "external agent not found")
	if !domain.agent_instance_is_external(inst) do return {}, false, domain.domain_error(.Not_Found, "external agent not found")
	// Detach stamps stopped_at: a detached agent no longer speaks in the chain.
	if inst.stopped_at != "" do return {}, false, domain.domain_error(.Conflict, "external agent is detached")
	kind := input.message_type
	if kind != "" && kind != "text" do return {}, false, domain.domain_error(.Validation_Failed, "an external agent sends text")
	if input.reply_to_message_id != "" do return {}, false, domain.domain_error(.Validation_Failed, "reply-to is not supported for external agents")
	return save_agent_message_as(s, auth, instance_id, input, message_id)
}
