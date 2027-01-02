package http

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"
import content_service "odin_test:hub/service/content"

// A project's chat pages its coordinator's messages with another project's
// coordinator among the user's own, in order and without repeats, and the
// sender's chat is the one told to refresh.
@(test)
test_project_chat_http_shows_messages_between_coordinators :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: MQ_HTTP_Fixture
	mq_http_open(t, &f, "project_chat")
	defer mq_http_base_close(f.base)
	owner := f.base.owner_user_id
	seed, _ := strings.replace_all(`
UPDATE chat_conversations SET chain_id='home_a' WHERE conversation_id='chat_mq';
UPDATE chat_conversations SET chain_id='home_b' WHERE conversation_id='chat_other';
INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,state,created_at,updated_at,coordinator_chain_id) VALUES
 ('pa','OWNER','Alpha','a','','active','','','home_a'),('pb','OWNER','Beta','b','','active','','','home_b');
INSERT INTO chat_messages(message_id,conversation_id,owner_user_id,direction,sender_agent_instance_id,body,created_at) VALUES
 ('m1','chat_mq','OWNER','user_to_agent','','one','2026-01-01'),
 ('m2','chat_other','OWNER','agent_to_agent','inst_mq','two','2026-01-02'),
 ('m3','chat_mq','OWNER','agent_to_user','inst_mq','three','2026-01-03'),
 ('m4','chat_mq','OWNER','agent_to_agent','inst_other','four','2026-01-04');`, "OWNER", owner)
	if !testing.expect(t, sqlite.exec(&f.base.conn, seed)) do return
	list :: proc(f: ^MQ_HTTP_Fixture, query: string) -> string {
		req := mq_http_req(f.base, "/api/v1/chats/chat_mq/messages", "")
		req.query = query
		return list_chat_messages_handler(&f.handlers, req).body
	}
	order :: proc(body: string, ids: ..string) -> bool {
		at := -1
		for id in ids {
			next := strings.index(body, strings.concatenate({`"message_id":"`, id, `"`}))
			if next <= at do return false
			at = next
		}
		return strings.count(body, `"message_id":"`) == len(ids)
	}
	all := list(&f, "")
	testing.expect(t, order(all, "m4", "m3", "m2", "m1"), all)
	testing.expect(t, strings.contains(all, `"peer":{"project_id":"pb","project_name":"Beta","agent_instance_id":"inst_other","sent":true}`), all)
	testing.expect(t, strings.contains(all, `"agent_instance_id":"inst_other","sent":false}`), all)
	first := list(&f, "limit=2")
	testing.expect(t, order(first, "m4", "m3") && strings.contains(first, `"has_more":true`), first)
	rest := list(&f, "limit=2&cursor=2026-01-03|m3")
	testing.expect(t, order(rest, "m2", "m1"), rest)

	sent := domain.Chat_Message{message_id = "m2", conversation_id = "chat_other", owner_user_id = domain.User_ID(owner), sender_agent_instance_id = "inst_mq", direction = "agent_to_agent"}
	own, shown := content_service.sender_project_chat(&f.svc, sent)
	testing.expect(t, shown && own.conversation_id == "chat_mq")
	testing.expect(t, sqlite.exec(&f.base.conn, "UPDATE projects SET coordinator_chain_id='' WHERE project_id='pb';"))
	_, shown = content_service.sender_project_chat(&f.svc, sent)
	testing.expect(t, !shown)
	testing.expect(t, order(list(&f, ""), "m3", "m1"))
}
