package card

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import content "odin_test:hub/service/content"
import taskv2 "odin_test:hub/service/taskv2"

project_linked_question :: proc(s: ^Card_Service, task: domain.Task, source: string, card: ^domain.Card, uow: ^iface.Unit_Of_Work) -> (bool, domain.Domain_Error) {
	context.allocator = context.temp_allocator
	if s.content == nil do return false, domain.domain_error(.Internal_Error, "linked question chat is not configured")
	msg, found, err := iface.content_get_message(s.content.content, source)
	if !found do return err.code == .Not_Found, err if err.code != .Not_Found else domain.Domain_Error{}
	if msg.owner_user_id != task.owner_user_id do return false, domain.domain_error(.Internal_Error, "invalid question owner")
	// Retire a previously projected standalone card as part of the very same
	// snapshot that first publishes the task-backed card.
	if ok, err := project_message_card_locked(s, task.owner_user_id, msg.sender_agent_instance_id, uow); !ok do return false, err
	if !content.message_is_latest_visible(s.content, msg) do return true, {}
	refs := struct {
		task_id, chain_id, conversation_id, message_id, agent_instance_id, block_id: string,
	}{
		string(task.task_id), string(task.chain_id), msg.conversation_id, msg.message_id, msg.sender_agent_instance_id,
		attention_block_id(task.blocked_on_json),
	}
	raw, marshal_err := json.marshal(refs, allocator = context.temp_allocator)
	if marshal_err != nil do return false, domain.domain_error(.Internal_Error, "failed to encode question reference")
	card.action_refs_json = string(raw)
	card.source_marker = strings.concatenate({"question|", source, "|", card.source_marker}, context.temp_allocator)
	return true, {}
}

attach_chat_question :: proc(s: ^Card_Service, owner: domain.User_ID, item: ^Attention_Item) -> bool {
	context.allocator = context.temp_allocator
	if item.card.kind != domain.CARD_KIND_MESSAGE && item.card.provider != domain.CARD_PROVIDER_TASK_VALIDATION do return false
	id := attention_json_field(item.card.action_refs_json, "message_id")
	if id == "" || s.content == nil do return false
	msg, found, _ := iface.content_get_message(s.content.content, id)
	if !found || msg.owner_user_id != owner do return false
	item.type = "answer"
	item.ask = contracts.user_ask_fallback("Answer the agent", msg.body)
	if domain.is_vault_armored(msg.body) {
		item.sealed_title = msg.body
		item.ask.gist = []string{"The agent is waiting for your reply."}
	}
	item.ask.links = []contracts.User_Ask_Link{{label = "Chat", ref = fmt.tprintf("chat:%s", msg.conversation_id)}}
	if item.card.kind == domain.CARD_KIND_TASK {
		item.ask.links = []contracts.User_Ask_Link{
			{label = "Chat", ref = fmt.tprintf("chat:%s", msg.conversation_id)},
			{label = "Ticket", ref = fmt.tprintf("task:%s", attention_json_field(item.card.action_refs_json, "task_id"))},
		}
	}
	if msg.message_type == "multi_question" {
		w, ok := content.attention_question_group(msg)
		if ok {
			item.question_group = new(contracts.Multi_Question_Group, context.temp_allocator)
			item.question_group^ = w
		}
	} else {
		labels := content.flat_question_labels(msg.metadata_json)
		item.ask.options = chat_question_options(labels, item.ask)
		options := make([dynamic]contracts.Chat_Question_Option, 0, len(labels), context.temp_allocator)
		for label, i in labels {
			if label != "" do append(&options, contracts.Chat_Question_Option{fmt.tprintf("%d", i), label})
		}
		item.question_options = options[:]
	}
	return true
}

chat_question_options :: proc(labels: []string, ask: contracts.User_Ask) -> []contracts.User_Ask_Option {
	opts := make([dynamic]contracts.User_Ask_Option, 0, min(len(labels), contracts.USER_ASK_OPTIONS_MAX), context.temp_allocator)
	for label, i in labels {
		if len(opts) >= contracts.USER_ASK_OPTIONS_MAX do break
		text := attention_display_line(label, "")
		if text == "" do continue
		opt := contracts.User_Ask_Option{id = fmt.tprintf("%d", i), label = text}
		if contracts.user_ask_validate({v = 1, headline = ask.headline, gist = ask.gist, options = {opt}}) == "" do append(&opts, opt)
	}
	return opts[:]
}

answer_chat_card :: proc(s: ^Card_Service, auth: contracts.Auth_Context, card: domain.Card, decision: Card_Decision) -> (domain.Card, bool, domain.Domain_Error) {
	if !contracts.is_user_auth(auth) do return {}, false, domain.domain_error(.Forbidden, "only the user may answer a chat question")
	source := attention_json_field(card.action_refs_json, "message_id")
	if decision.expected_message_id == "" || source != decision.expected_message_id {
		return {}, false, domain.domain_error(.Question_Stale, "The question changed. Reload the card before answering.")
	}
	if card.status == domain.CARD_STATUS_DISCARDED || card.status == domain.CARD_STATUS_REJECTED {
		return {}, false, domain.domain_error(.Question_Stale, "This question was dismissed.")
	}
	if s.content == nil do return {}, false, domain.domain_error(.Internal_Error, "chat is not configured")
	cid := attention_json_field(card.action_refs_json, "conversation_id")
	msg: domain.Chat_Message
	inserted: bool
	err: domain.Domain_Error
	if decision.question_answer_json != "" {
		if decision.option_id != "" || decision.note != "" {
			return {}, false, domain.domain_error(.Question_Invalid, "submit only the grouped answer")
		}
		submission, why := contracts.multi_question_parse_submission(decision.question_answer_json)
		if why != "" do return {}, false, domain.domain_error(.Question_Invalid, why)
		msg, inserted, err = content.answer_questions(s.content, auth, cid, source, submission)
	} else {
		msg, inserted, err = content.answer_flat_question(s.content, auth, cid, source, decision.option_id, decision.note)
	}
	if err.code != .None do return {}, false, err
	if inserted do content.notify_message_created(s.message_created, msg)
	return mark_card_accepted(s, card)
}
