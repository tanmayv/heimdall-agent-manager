package content

import "core:slice"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// list_chat_transcript is what a person reads in a chat: the visible messages,
// and in a project's own chat also the messages its coordinator exchanged with
// other projects' coordinators. Newest first; one cursor pages both.
list_chat_transcript :: proc(s: ^Content_Service, auth: contracts.Auth_Context, cid: string, limit: int, cursor: string) -> ([]domain.Chat_Message, domain.Domain_Error) {
	rows, err := list_user_visible_messages(s, auth, cid, limit, cursor)
	if err.code != .None do return nil, err
	c, ok, conv_err := get_conversation(s, auth, cid)
	if !ok do return nil, conv_err
	between, between_err := iface.content_list_coordinator_messages(s.content, c, limit, cursor)
	if between_err.code != .None do return nil, between_err
	if len(between) == 0 do return rows, {}
	merged := slice.concatenate([][]domain.Chat_Message{rows, between})
	slice.sort_by(merged, proc(a, b: domain.Chat_Message) -> bool {
		if order := strings.compare(a.created_at, b.created_at); order != 0 do return order > 0
		return strings.compare(a.message_id, b.message_id) > 0
	})
	return merged[:min(len(merged), limit)] if limit > 0 else merged, {}
}

// sender_project_chat returns the sender's own chat when it also shows this
// agent-to-agent message, so its open page can refresh.
sender_project_chat :: proc(s: ^Content_Service, m: domain.Chat_Message) -> (domain.Chat_Conversation, bool) {
	owner := contracts.Auth_Context{kind = .Internal_User, user_id = string(m.owner_user_id)}
	target, found, _ := get_conversation(s, owner, m.conversation_id)
	if !found || !iface.content_is_project_chat(s.content, target) do return {}, false
	own, own_found, _ := get_conversation_by_instance(s, owner, m.sender_agent_instance_id)
	if !own_found || own.chain_id == target.chain_id || !iface.content_is_project_chat(s.content, own) do return {}, false
	return own, true
}
