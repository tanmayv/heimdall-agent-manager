package sqlite

import "core:testing"
import domain "odin_test:hub/domain"

@(test)
test_project_chat_lists_messages_between_coordinators :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	defer close(&conn)
	if !testing.expect(t, opened) do return
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	seeded := exec(&conn, `
INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,state,created_at,updated_at,coordinator_chain_id) VALUES
 ('pa','alice','Alpha','a','','active','','','home_a'),('pb','alice','Beta','b','','active','','','home_b');
INSERT INTO chat_conversations(conversation_id,owner_user_id,agent_id,agent_instance_id,chain_id,title,created_at,updated_at) VALUES
 ('chat_a','alice','agt','inst_a','home_a','A','',''),('chat_b','alice','agt','inst_b','home_b','B','',''),
 ('chat_w','alice','agt','inst_w','work','W','','');
INSERT INTO chat_messages(message_id,conversation_id,owner_user_id,direction,sender_agent_instance_id,body,created_at) VALUES
 ('m1','chat_a','alice','user_to_agent','','hi','2026-01-01'),
 ('m2','chat_b','alice','agent_to_agent','inst_a','to beta','2026-01-02'),
 ('m3','chat_a','alice','agent_to_agent','inst_b','from beta','2026-01-03'),
 ('m4','chat_a','alice','agent_to_agent','inst_w','from a worker','2026-01-04'),
 ('m5','chat_w','alice','agent_to_agent','inst_a','to a worker','2026-01-05');`)
	if !testing.expect(t, seeded) do return
	impl: Content_Repo_SQLite
	repo := new_content_repository(&impl, &conn)
	chat := domain.Chat_Conversation{conversation_id = "chat_a", owner_user_id = "alice", agent_instance_id = "inst_a", chain_id = "home_a"}
	rows, list_err := repo.list_coordinator_messages(repo.ctx, chat, 50, "")
	if !testing.expect(t, list_err.code == .None, list_err.message) do return
	if !testing.expect_value(t, len(rows), 2) do return
	testing.expect_value(t, rows[0].message_id, "m3")
	testing.expect_value(t, rows[0].peer, domain.Chat_Peer{project_id = "pb", project_name = "Beta", instance_id = "inst_b", sent = false})
	testing.expect_value(t, rows[1].message_id, "m2")
	testing.expect_value(t, rows[1].peer, domain.Chat_Peer{project_id = "pb", project_name = "Beta", instance_id = "inst_b", sent = true})
	older, _ := repo.list_coordinator_messages(repo.ctx, chat, 50, "2026-01-03|m3")
	testing.expect_value(t, len(older), 1)
	// The other side sees the same two, mirrored; a worker's chat sees none.
	other, _ := repo.list_coordinator_messages(repo.ctx, {conversation_id = "chat_b", owner_user_id = "alice", agent_instance_id = "inst_b", chain_id = "home_b"}, 50, "")
	if testing.expect_value(t, len(other), 2) do testing.expect(t, other[0].peer.sent && !other[1].peer.sent && other[0].peer.project_name == "Alpha")
	worker, _ := repo.list_coordinator_messages(repo.ctx, {conversation_id = "chat_w", owner_user_id = "alice", agent_instance_id = "inst_w", chain_id = "work"}, 50, "")
	testing.expect_value(t, len(worker), 0)
	// The plain list, which unread counts and question freshness follow, is unchanged.
	visible, _ := repo.list_user_visible_messages(repo.ctx, "chat_a", "alice", 50, "")
	testing.expect_value(t, len(visible), 1)
}
