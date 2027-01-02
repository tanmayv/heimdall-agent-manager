package sqlite

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"

ci_seed :: proc(t: ^testing.T, conn: ^Conn) -> bool {
	return testing.expect(t, exec(conn, `
INSERT INTO bridges(bridge_id,owner_user_id,created_at,updated_at) VALUES('brg','alice','','');
INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at) VALUES
 ('chain_a','alice','A','2026-01-01','2026-01-02'),('chain_b','alice','B','2026-01-01','2026-01-01'),
 ('chain_x','bob','X','2026-01-01','2026-01-01');
UPDATE task_chains SET coordinator_agent_instance_id='inst_coord' WHERE chain_id='chain_a';
INSERT INTO tasks(task_id,chain_id,owner_user_id,title,publish_state,state,kind,created_at,updated_at) VALUES
 ('t1','chain_a','alice','Done','published','done','task','',''),
 ('t2','chain_a','alice','Review','published','in_review','task','',''),
 ('t3','chain_a','alice','Working','published','in_progress','task','',''),
 ('t4','chain_a','alice','Ready','published','ready','task','',''),
 ('t5','chain_a','alice','Draft','draft','backlog','task','',''),
 ('t6','chain_b','alice','Done','published','done','task','',''),
 ('tx','chain_x','bob','Bob','published','ready','task','','');
UPDATE tasks SET blocked_on_json='{"kind":"human","reason":"blocked"}' WHERE task_id='t3';
INSERT INTO agent_instances(agent_instance_id,owner_user_id,agent_id,bridge_id,display_name,runtime_status,current_task_id,created_at,updated_at) VALUES
 ('inst_coord','alice','agt_c','brg','Coordinator','running','','now','2026-01-03'),
 ('inst_w1','alice','agt_w','brg','Worker one','busy','t3','now','2026-01-04'),
 ('inst_w2','alice','agt_w','brg','Worker two','stopped','','now','2026-01-02'),
 ('inst_bob','bob','agt_b','brg','Bob','running','','now','now');
INSERT INTO task_chain_members(chain_id,agent_instance_id,agent_id,owner_user_id,role,created_at) VALUES
 ('chain_a','inst_w1','agt_w','alice','worker','now');
INSERT INTO chat_conversations(conversation_id,owner_user_id,agent_id,agent_instance_id,chain_id,title,unread_count,created_at,updated_at) VALUES
 ('chat_c','alice','agt_c','inst_coord','chain_a','c',3,'now','now'),
 ('chat_w1','alice','agt_w','inst_w1','chain_a','w1',0,'now','now'),
 ('chat_w2','alice','agt_w','inst_w2','chain_a','w2',2,'now','now'),
 ('chat_bob','bob','agt_b','inst_bob','chain_x','b',5,'now','now');
INSERT INTO cards(card_id,owner_user_id,project_id,title,provider,kind,status,action_refs_json,created_at,updated_at) VALUES
 ('crd_1','alice','','Review','agent','attention','pending','{"chain_id":"chain_a","task_id":"t2"}','now','now'),
 ('crd_2','alice','','Old','agent','attention','resolved','{"chain_id":"chain_a","task_id":"t1"}','now','now'),
 ('crd_x','bob','','Bob','agent','attention','pending','{"chain_id":"chain_a"}','now','now');
INSERT INTO task_delivery(task_id,owner_user_id,chain_id,repo_id,state,updated_at) VALUES
 ('t1','alice','chain_a','repo_1','landed',1),('t3','alice','chain_a','repo_1','not_pushed',1),
 ('t2','alice','chain_a','repo_1','pushed',1),('t6','alice','chain_b','repo_1','no_changes',1);
INSERT INTO artifacts(artifact_id,owner_user_id,kind,name,content_type,size_bytes,chain_id,deleted_at,created_at,updated_at) VALUES
 ('art_1','alice','file','One','text/plain',1,'chain_a',NULL,'now','now'),
 ('art_2','alice','file','Two','text/plain',1,'chain_a','','now','now'),
 ('art_3','alice','file','Deleted','text/plain',1,'chain_a','now','now','now'),
 ('art_x','bob','file','Bob','text/plain',1,'chain_a',NULL,'now','now');
INSERT INTO chain_prs(pr_id,owner_user_id,chain_id,number,url,created_at,updated_at) VALUES
 ('pr_1','alice','chain_a',7,'https://example.test/7',1,1);
`), "seed chain indicators")
}

// A project's chat waits on the user while its last message asks something, even
// once read; an ordinary chain's chat and an answered question do not.
@(test)
test_project_chat_question_needs_you :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	defer close(&conn)
	if !testing.expect(t, opened) do return
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	if !ci_seed(t, &conn) do return
	needs :: proc(conn: ^Conn, chain: string) -> int {
		found, _ := chain_indicators(conn, "alice", {chain})
		return found[chain].needs_you
	}
	ask := `INSERT INTO chat_messages(message_id,conversation_id,owner_user_id,direction,sender_agent_instance_id,body,metadata_json,created_at,read_at)
		VALUES('q','chat_c','alice','agent_to_user','inst_coord','Ship it?','{"options":["Yes","No"]}','2026-01-01','2026-01-01');`
	testing.expect(t, exec(&conn, ask))
	testing.expect_value(t, needs(&conn, "chain_a"), 1)
	testing.expect(t, exec(&conn, "INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,state,created_at,updated_at,coordinator_chain_id) VALUES('p','alice','P','p','','active','','','chain_a');"))
	testing.expect_value(t, needs(&conn, "chain_a"), 2)
	testing.expect(t, exec(&conn, "INSERT INTO chat_messages(message_id,conversation_id,owner_user_id,direction,body,created_at) VALUES('a','chat_c','alice','user_to_agent','Yes','2026-01-02');"))
	testing.expect_value(t, needs(&conn, "chain_a"), 1)
}

@(test)
test_chain_indicators_count_tasks_agents_unread_and_work :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	defer close(&conn)
	if !testing.expect(t, opened) do return
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	if !ci_seed(t, &conn) do return
	repo := new_chain_lists_repository(&conn)
	rows, ierr := repo.indicators(repo.ctx, "alice", {"chain_b", "chain_a", "chain_x", "chain_none"})
	if !testing.expect(t, ierr.code == .None, ierr.message) do return
	// Order follows the request; foreign and unknown chains are absent.
	if !testing.expect_value(t, len(rows), 2) do return
	testing.expect_value(t, rows[0].chain_id, "chain_b")
	a := rows[1]
	testing.expect_value(t, a.chain_id, "chain_a")
	testing.expect_value(t, a.tasks, domain.Chain_Task_Tally{total = 4, done = 1, in_review = 1, ready = 1, blocked = 1})
	testing.expect_value(t, a.needs_you, 1)
	testing.expect_value(t, a.agents_running, 2)
	testing.expect_value(t, a.agents_stopped, 1)
	testing.expect_value(t, a.unread, 3)
	testing.expect_value(t, a.unread_other, 2)
	testing.expect_value(t, a.to_land, 2)
	testing.expect_value(t, a.artifacts, 2)
	testing.expect_value(t, a.prs, 1)
	testing.expect_value(t, a.last_activity_at, "2026-01-02")
	b := rows[0]
	testing.expect_value(t, b.tasks, domain.Chain_Task_Tally{total = 1, done = 1})
	testing.expect_value(t, b.to_land + b.unread + b.agents_running + b.needs_you + b.artifacts + b.prs, 0)

	none, _ := repo.indicators(repo.ctx, "bob", {"chain_a"})
	testing.expect_value(t, len(none), 0)
}

@(test)
test_chain_sidebar_agents_order_and_owner_scope :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	defer close(&conn)
	if !testing.expect(t, opened) do return
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	if !ci_seed(t, &conn) do return
	repo := new_chain_lists_repository(&conn)
	agents, aerr := repo.sidebar_agents(repo.ctx, "alice", "chain_a")
	if !testing.expect(t, aerr.code == .None, aerr.message) do return
	if !testing.expect_value(t, len(agents), 3) do return
	// Coordinator first, then running, then the stopped one.
	testing.expect(t, agents[0].agent_instance_id == "inst_coord" && agents[0].coordinator && agents[0].unread == 3)
	testing.expect(t, agents[1].agent_instance_id == "inst_w1" && agents[1].running && agents[1].role == "worker")
	testing.expect_value(t, agents[1].current_task_title, "Working")
	testing.expect_value(t, agents[1].conversation_id, "chat_w1")
	testing.expect(t, agents[2].agent_instance_id == "inst_w2" && !agents[2].running && agents[2].unread == 2)
	_, someone_else := repo.sidebar_agents(repo.ctx, "bob", "chain_a")
	testing.expect_value(t, someone_else.code, domain.Error_Code.Not_Found)
}

@(test)
test_chain_groups_carry_indicators_and_coordinator :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	defer close(&conn)
	if !testing.expect(t, opened) do return
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	if !ci_seed(t, &conn) do return
	repo := new_chain_lists_repository(&conn)
	groups, gerr := repo.groups(repo.ctx, "alice", {mode = .none}, 5)
	if !testing.expect(t, gerr.code == .None, gerr.message) do return
	if !testing.expect_value(t, len(groups), 1) do return
	found := false
	for item in groups[0].group.items do if item.chain_id == "chain_a" {
		found = true
		testing.expect_value(t, item.coordinator_agent_instance_id, "inst_coord")
		testing.expect_value(t, item.indicators.chain_id, "chain_a")
		testing.expect_value(t, item.indicators.unread, 3)
		testing.expect_value(t, item.indicators.to_land, 2)
	}
	testing.expect(t, found, "chain_a listed")
}

// "With active agents" counts every live runtime state, not only 'running':
// a started coordinator mostly sits idle or busy (377).
@(test)
test_chain_active_agents_group_counts_idle_and_busy_agents :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	defer close(&conn)
	if !testing.expect(t, opened) do return
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	if !testing.expect(t, exec(&conn, `
INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at) VALUES('chain_live','alice','L','','');
INSERT INTO agent_instances(agent_instance_id,owner_user_id,agent_id,bridge_id,runtime_status,created_at,updated_at) VALUES('inst_l','alice','agt','brg','idle','now','now');
INSERT INTO task_chain_members(chain_id,agent_instance_id,agent_id,owner_user_id,role,created_at) VALUES('chain_live','inst_l','agt','alice','coordinator','now');
`)) { return }
	active :: proc(conn: ^Conn) -> string {
		stmt, _ := wd_prepare(conn, "SELECT work_active_agents FROM task_chains WHERE chain_id='chain_live'", {})
		defer sqlite3_finalize(stmt)
		if sqlite3_step(stmt) != SQLITE_ROW do return ""
		return wd_column(stmt, 0)
	}
	testing.expect_value(t, active(&conn), "1")
	testing.expect(t, exec(&conn, "UPDATE agent_instances SET runtime_status='busy' WHERE agent_instance_id='inst_l';"))
	testing.expect_value(t, active(&conn), "1")
	testing.expect(t, exec(&conn, "UPDATE agent_instances SET runtime_status='stopped' WHERE agent_instance_id='inst_l';"))
	testing.expect_value(t, active(&conn), "0")
	testing.expect(t, exec(&conn, "UPDATE agent_instances SET runtime_status='launching' WHERE agent_instance_id='inst_l';"))
	testing.expect_value(t, active(&conn), "1")
}

// A group's summary counts every chain of the group, including those past
// the listed page.
@(test)
test_chain_group_summary_counts_chains_past_the_page :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	defer close(&conn)
	if !testing.expect(t, opened) do return
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	if !ci_seed(t, &conn) do return
	repo := new_chain_lists_repository(&conn)
	for limit in ([]int{1, 5}) {
		groups, gerr := repo.groups(repo.ctx, "alice", {mode = .none}, limit)
		if !testing.expect(t, gerr.code == .None, gerr.message) do return
		if !testing.expect_value(t, len(groups), 1) do return
		testing.expect_value(t, len(groups[0].group.items), min(limit, 2))
		s, has := groups[0].group.summary.?
		if !testing.expectf(t, has, "summary at limit %d", limit) do continue
		// chain_a needs you (pending card) and has work to land; chain_b is done.
		testing.expect_value(t, s.needs_you, 1)
		testing.expect_value(t, s.blocked, 0)
		testing.expect_value(t, s.to_land, 1)
		testing.expect(t, !s.partial)
	}
}

// Counting a chain's artifacts and listing a project's newest must not read
// artifact rows they do not return: the rows hold the content.
@(test)
test_project_artifact_queries_use_their_indexes :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	defer close(&conn)
	if !testing.expect(t, opened) do return
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	plan :: proc(t: ^testing.T, conn: ^Conn, query: cstring, args: []WD_Arg) -> string {
		stmt, perr := wd_prepare(conn, query, args)
		if !testing.expect(t, perr.code == .None, perr.message) do return ""
		defer sqlite3_finalize(stmt)
		b := strings.builder_make(context.temp_allocator)
		for sqlite3_step(stmt) == SQLITE_ROW do strings.write_string(&b, wd_column(stmt, 3))
		return strings.to_string(b)
	}
	counts := plan(t, &conn, "EXPLAIN QUERY PLAN " + CI_ARTIFACTS, {"alice", `["chain_a"]`})
	testing.expectf(t, strings.contains(counts, "COVERING INDEX idx_artifacts_live_chain"), "%s", counts)
	newest := plan(t, &conn, "EXPLAIN QUERY PLAN SELECT " + ARTIFACT_SUMMARY_FIELDS + " FROM artifacts WHERE owner_user_id = ?1 AND project_id = ?2 AND (deleted_at IS NULL OR deleted_at = '') ORDER BY updated_at DESC, artifact_id DESC LIMIT 13", {"alice", "proj"})
	testing.expectf(t, strings.contains(newest, "idx_artifacts_live_project_updated") && !strings.contains(newest, "TEMP B-TREE"), "%s", newest)
}
