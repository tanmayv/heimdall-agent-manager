package taskv2

import "core:strings"
import "core:encoding/json"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import jsonx "odin_test:lib/jsonx"

block_question_source :: proc(task: domain.Task) -> string {
	return jsonx.extract_string(task.blocked_on_json, contracts.BLOCK_QUESTION_SOURCE_KEY, "", true, context.temp_allocator)
}

block_matches_question :: proc(task: domain.Task, source: string) -> bool {
	if source == "" || domain.task_state_is_terminal(task.state) do return false
	kind := jsonx.extract_string(task.blocked_on_json, "kind", "", true, context.temp_allocator)
	return (kind == "human" || kind == "user") && block_question_source(task) == source
}

retired_linked_question :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Question_Stale, "The task no longer waits for this question.")
}

chat_question_source :: proc(msg: domain.Chat_Message) -> bool {
	if msg.direction != "agent_to_user" do return false
	if msg.message_type == "multi_question" {
		raw, present := jsonx.extract_raw_object(msg.metadata_json, "multi_question", true, context.temp_allocator)
		if !present do return false
		_, why := contracts.multi_question_parse(raw, true)
		return why == ""
	}
	options, ok := jsonx.extract_raw_array(msg.metadata_json, "options", true, context.temp_allocator)
	if !ok do return false
	values, err := json.parse_string(options, allocator = context.temp_allocator)
	if err != nil do return false
	list, _ := values.(json.Array)
	for entry in list {
		if label, is_string := entry.(json.String); is_string && strings.trim_space(string(label)) != "" do return true
	}
	return false
}

bind_block_question :: proc(svc: ^Service, u: ^Uow, task: domain.Task, inst: domain.Agent_Instance, kind, source: string) -> domain.Domain_Error {
	if kind != "user" && kind != "human" {
		return domain.domain_error(.Validation_Failed, "only a user block can link a chat question")
	}
	if !u.has_tx || svc.question_content == nil {
		return domain.domain_error(.Internal_Error, "linked questions require transactional chat storage")
	}
	repo := svc.question_content
	msg, found, err := iface.content_get_message(repo, source)
	if !found do return err
	if msg.owner_user_id != task.owner_user_id || msg.sender_agent_instance_id != inst.agent_instance_id || !chat_question_source(msg) {
		return domain.domain_error(.Not_Found, "question not found in this agent's chat")
	}
	chat, c_ok, c_err := iface.content_conversation_by_instance(repo, task.owner_user_id, inst.agent_instance_id)
	if !c_ok do return c_err
	if chat.conversation_id != msg.conversation_id {
		return domain.domain_error(.Not_Found, "question not found in this agent's chat")
	}
	latest, fresh, lerr := iface.content_latest_user_visible_message(repo, chat.conversation_id, task.owner_user_id)
	if !fresh do return lerr
	if latest.message_id != source do return retired_linked_question()
	return iface.content_bind_linked_question(repo, task.owner_user_id, source, task.task_id)
}

linked_block_question_fresh :: proc(svc: ^Service, task: domain.Task) -> (bool, domain.Domain_Error) {
	context.allocator = context.temp_allocator
	source := block_question_source(task)
	if !block_matches_question(task, source) do return false, {}
	msg, found, err := iface.content_get_message(svc.question_content, source)
	if !found {
		if err.code == .Not_Found do return false, {}
		return false, err
	}
	if msg.owner_user_id != task.owner_user_id do return false, {}
	latest, present, lookup_err := iface.content_latest_user_visible_message(svc.question_content, msg.conversation_id, msg.owner_user_id)
	if lookup_err.code == .Not_Found do return false, {}
	return present && latest.message_id == source, lookup_err
}

// linked_question_task returns the binding even after it retires so that
// a late answer cannot be delivered as an ordinary, unlinked chat answer.
linked_question_task :: proc(svc: ^Service, source: domain.Chat_Message) -> (domain.Task_ID, bool, domain.Domain_Error) {
	context.allocator = context.temp_allocator
	id, err := iface.content_linked_question_task(svc.question_content, source.owner_user_id, source.message_id)
	if id == "" || err.code != .None do return id, false, err
	task, found, get_err := iface.taskchain_get_task(svc.repo, id)
	if get_err.code == .Not_Found do return id, false, {}
	return id, found && task.owner_user_id == source.owner_user_id && block_matches_question(task, source.message_id), get_err
}

// Called after inserting the sealed answer and before committing the caller's
// transaction. A failed/stale task mutation rolls back both writes.
settle_linked_question :: proc(svc: ^Service, auth: contracts.Auth_Context, task_id: domain.Task_ID, source, answer: domain.Chat_Message) -> domain.Domain_Error {
	if task_id == "" do return {}
	if !contracts.is_user_auth(auth) || auth.user_id != string(source.owner_user_id) ||
	   answer.owner_user_id != source.owner_user_id || answer.conversation_id != source.conversation_id ||
	   answer.message_id != contracts.chat_question_answer_id(source.message_id) || !contracts.multi_question_valid_text(answer.body, true, 65536) {
		return domain.domain_error(.Forbidden, "linked question answer must be sealed")
	}
	task, found, err := iface.taskchain_get_task(svc.repo, task_id)
	if !found do return err
	_, _, err = task_answer_impl(svc, task, actor_from_auth(auth), "", source.message_id, answer.message_id, "")
	return err
}

fetch_linked_question_answer :: proc(svc: ^Service, auth: contracts.Auth_Context, task: domain.Task) -> (string, bool, domain.Domain_Error) {
	// Keep the claim authorization and read together against a concurrent
	// claim transfer. Generic task read permission is insufficient.
	if svc.uow_factory == nil do return "", false, domain.domain_error(.Internal_Error, "linked questions are not configured")
	u, begun, err := iface.unit_of_work_begin(svc.uow_factory)
	if !begun do return "", false, err
	defer iface.unit_of_work_rollback(&u)
	inst, ok, aerr := instance_from_auth(svc, auth)
	if !ok do return "", false, aerr
	lease, held, _ := iface.taskchain_get_lease_by_holder(svc.repo, inst.agent_instance_id)
	if !held || lease.kind != domain.LEASE_KIND_WORK || lease.task_id != task.task_id || inst.owner_user_id != task.owner_user_id {
		return "", false, domain.domain_error(.Forbidden, "only the ticket's work claim holder may fetch this answer")
	}
	evs, eerr := iface.taskchain_list_events_by_task(svc.repo, task.task_id, task.owner_user_id)
	if eerr.code != .None do return "", false, eerr
	for i := len(evs) - 1; i >= 0; i -= 1 {
		if evs[i].kind != EV_ANSWERED do continue
		id := jsonx.extract_string(evs[i].payload_json, contracts.BLOCK_QUESTION_ANSWER_KEY, "", true, context.temp_allocator)
		if id == "" do break
		msg, found, merr := iface.content_get_message(svc.question_content, id)
		if !found do return "", false, merr
		if msg.owner_user_id != task.owner_user_id || msg.direction != "user_to_agent" || !contracts.multi_question_valid_text(msg.body, true, 65536) do break
		out := json_begin()
		json_str(&out, "answer_message_id", msg.message_id)
		json_str(&out, "body", msg.body)
		json_raw(&out, "metadata", msg.metadata_json)
		return json_end(&out), true, {}
	}
	return "", false, domain.domain_error(.Not_Found, "no linked question answer was found")
}

task_answer_option :: proc(svc: ^Service, task: domain.Task, actor: Actor, option_id: string) -> (domain.Task, bool, domain.Domain_Error) {
	return task_answer_impl(svc, task, actor, "", "", "", option_id)
}
