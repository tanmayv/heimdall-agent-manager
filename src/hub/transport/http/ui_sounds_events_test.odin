package http

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"

@(test)
test_live_chat_sounds_describe_questions_and_card_links_without_copying_metadata :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := domain.Chat_Conversation{conversation_id = "chat_a", agent_instance_id = "inst_a"}
	m := domain.Chat_Message{message_id = "msg_a", direction = "agent_to_user", message_type = "text",
		body = "Private message", metadata_json = `{"options":["private option"],"unrelated":"secret"}`}
	question := chat_message_created_event_json(c, m)
	testing.expect(t, strings.contains(question, `"created":true,"sound_kind":"request_answer"`))
	testing.expect(t, !strings.contains(question, "Private message") && !strings.contains(question, "private option") && !strings.contains(question, "secret"))

	label := mq_http_seal("A private choice")
	m.message_type = "multi_question"
	m.metadata_json = strings.concatenate({`{"multi_question":{"version":1,"questions":[{"id":"prompt","text":"`,
		mq_http_seal("A private question"), `","options":[{"id":"option","label":"`, label, `"}]}]}}`}, context.temp_allocator)
	grouped := agent_to_user_chat_event_json({agent_instance_id = "inst_a"}, m)
	defer delete(grouped)
	testing.expect(t, strings.contains(grouped, `"created":true,"sound_kind":"request_answer"`))
	testing.expect(t, !strings.contains(grouped, label), "the legacy preview envelope never adds the grouped option metadata")

	m.message_type = "text"
	m.metadata_json = `{"action_ids":["crd_a","bad id","crd_b"],"unrelated":"secret"}`
	action := chat_message_created_event_json(c, m)
	testing.expect(t, strings.contains(action, `"created":true,"card_ids":["crd_a","crd_b"]`))
	testing.expect(t, !strings.contains(action, "bad id") && !strings.contains(action, "secret"))

	m.metadata_json = `{"run_id":"run_a","action_id":"crd_not_a_card"}`
	run := chat_message_created_event_json(c, m)
	testing.expect(t, strings.contains(run, `"created":true`) && !strings.contains(run, "card_ids"))

	m.message_type = "system"
	testing.expect(t, !strings.contains(chat_message_created_event_json(c, m), `"created":true`))
	m.message_type = "text"
	m.direction = "user_to_agent"
	testing.expect(t, !strings.contains(chat_message_created_event_json(c, m), `"created":true`))
}
