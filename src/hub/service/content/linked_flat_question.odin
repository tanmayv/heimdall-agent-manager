package content

import "core:fmt"
import "core:encoding/json"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import agent "odin_test:hub/service/agent"
import taskv2 "odin_test:hub/service/taskv2"

// Quick replies use positional option IDs for the existing flat string array.
// The client supplies the sealed reply body, as in the chat send path.
answer_flat_question :: proc(s: ^Content_Service, auth: contracts.Auth_Context, cid, source_id, option_id, sealed_body: string) -> (domain.Chat_Message, bool, domain.Domain_Error) {
	if !contracts.is_user_auth(auth) do return {}, false, domain.domain_error(.Forbidden, "user authentication is required to answer questions")
	if !contracts.multi_question_valid_text(sealed_body, true, 65536) do return {}, false, domain.domain_error(.Question_Invalid, "the reply must be sealed")
	if s.uow_factory == nil do return {}, false, domain.domain_error(.Internal_Error, "questions require transactional chat storage")
	u, begun, begin_err := iface.unit_of_work_begin(s.uow_factory)
	if !begun do return {}, false, begin_err
	committed := false
	defer if !committed do iface.unit_of_work_rollback(&u)
	c, found, err := get_conversation(s, auth, cid)
	if !found do return {}, false, err
	source, source_found, source_err := iface.content_get_message(s.content, source_id)
	if !source_found do return {}, false, source_err
	if source.conversation_id != cid || source.owner_user_id != c.owner_user_id do return {}, false, domain.domain_error(.Not_Found, "question not found")
	if source.message_type == "multi_question" || !taskv2.chat_question_source(source) do return {}, false, domain.domain_error(.Question_Invalid, "source is not a quick reply question")
	options := flat_question_labels(source.metadata_json)
	if option_id != "" {
		valid := false
		for option, i in options {
			if option != "" && option_id == fmt.tprintf("%d", i) do valid = true
		}
		if !valid do return {}, false, domain.domain_error(.Question_Invalid, "unknown option")
	}
	id := question_answer_id(source_id)
	if previous, exists, lookup_err := iface.content_get_message(s.content, id); exists {
		if previous.owner_user_id != c.owner_user_id || previous.conversation_id != cid do return {}, false, domain.domain_error(.Not_Found, "question answer not found")
		if previous.body != sealed_body do return {}, false, domain.domain_error(.Question_Answered, "This question has already been answered.")
		return previous, false, {}
	} else if lookup_err.code != .Not_Found do return {}, false, lookup_err
	linked_task, link_err := question_link_for_answer(s, source)
	if link_err.code != .None do return {}, false, link_err
	if s.agent_configuration_service != nil {
		if valid, e := agent.validate_instance_message_configuration(s.agent_configuration_service, c.owner_user_id, c.agent_instance_id); !valid do return {}, false, e
	} else if idle, e := agent.reconfiguration_require_idle(&agent.Agent_Service{agents = s.agents}, c.agent_instance_id); !idle do return {}, false, e
	metadata, _ := json.marshal(struct{option_id: string `json:"option_id,omitempty"`}{option_id}, allocator = context.temp_allocator)
	row := domain.Chat_Message{
		message_id = id, conversation_id = cid, owner_user_id = c.owner_user_id,
		direction = "user_to_agent", sender_agent_id = c.agent_id, sender_agent_instance_id = c.agent_instance_id,
		body = sealed_body, artifact_ids_json = "[]", message_type = "text", message_status = "complete",
		metadata_json = string(metadata), created_at = platform.clock_now(s.clock),
	}
	saved, inserted, save_err := iface.content_answer_question(s.content, source, row)
	if !inserted do return saved, false, save_err
	if linked_task != "" {
		if settle_err := taskv2.settle_linked_question(s.question_tasks, auth, linked_task, source, saved); settle_err.code != .None do return {}, false, settle_err
	}
	committed, err = iface.unit_of_work_commit(&u)
	if !committed do return {}, false, err
	deliver_question_answer(s, auth, saved)
	return saved, true, {}
}

// Preserve indexes even if a legacy payload contains a non-string entry.
flat_question_labels :: proc(metadata: string) -> []string {
	v, err := json.parse_string(metadata, allocator = context.temp_allocator)
	if err != nil do return nil
	obj, ok := v.(json.Object)
	if !ok do return nil
	arr, aok := obj["options"].(json.Array)
	if !aok do return nil
	out := make([]string, len(arr), context.temp_allocator)
	for value, i in arr {
		if word, is_string := value.(json.String); is_string do out[i] = string(word)
	}
	return out
}
