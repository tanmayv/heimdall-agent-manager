#+private file
package sqlite

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import vault "odin_test:lib/vault"

recall_fixture_envelope :: proc(plain: string) -> string {
	key: [32]byte
	key[0] = 7
	kr, _ := vault.keyring_from_single_key("recall-test", {1,2,3,4,5,6,7,8}, 1, key[:])
	defer vault.keyring_wipe(&kr)
	sealed, _ := vault.seal(transmute([]byte)plain, &kr, context.temp_allocator)
	return sealed
}

@(test)
test_recall_feed_revisions_tombstones_and_owner_isolation :: proc(t: ^testing.T) {
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	impl: Taskchain_Repo_SQLite
	repo := new_taskchain_repository(&impl, &conn)
	owner := domain.User_ID("recall_a")
	token := recall_fixture_envelope("first")
	replacement := recall_fixture_envelope("replacement")
	other := recall_fixture_envelope("other owner")
	if !testing.expect(t, token != "" && replacement != "" && other != "") do return

	for query in ([]string{
		fmt.tprintf(`INSERT INTO tasks(task_id, chain_id, owner_user_id, title, created_at, updated_at) VALUES('task_a','chain_a','recall_a','%s','1','1');`, token),
		fmt.tprintf(`INSERT INTO tasks(task_id, chain_id, owner_user_id, title, created_at, updated_at) VALUES('task_b','chain_b','recall_b','%s','1','1');`, other),
		fmt.tprintf(`INSERT INTO task_attempt_facets(task_id, attempt_no, chain_id, owner_user_id, kind, body_json, writer, written_at) VALUES('task_a',1,'chain_a','recall_a','handoff','{{"summary":"%s"}}','agent','1'),('task_a',2,'chain_a','recall_a','handoff','{{"summary":"%s"}}','agent','2'),('task_a',1,'chain_a','recall_a','vcs','{{}}','agent','2');`, token, replacement),
		fmt.tprintf(`INSERT INTO task_comments(comment_id,task_id,chain_id,owner_user_id,body,created_at,updated_at) VALUES('comment_a','task_a','chain_a','recall_a','%s','1','1');`, token),
		fmt.tprintf(`INSERT INTO memories(memory_id,owner_user_id,status,title,body,created_at,updated_at) VALUES('memory_a','recall_a','active','%s','%s','1','1');`, token, token),
	}) {
		if !testing.expect(t, exec(&conn, query), "writes must succeed with feed triggers active") do return
	}

	first, err := iface.taskchain_recall_feed_page(&repo, owner, 0, 2)
	if !testing.expect(t, err.code == .None && len(first.documents) == 2 && first.has_more) do return
	testing.expect_value(t, first.documents[0].kind, "task")
	testing.expect_value(t, first.documents[0].title, token)
	testing.expect_value(t, first.documents[1].kind, "handoff")
	testing.expect_value(t, first.documents[1].attempt_no, 1)
	testing.expect_value(t, first.documents[1].summary, token)
	testing.expect_value(t, first.next_revision, first.documents[1].revision)
	testing.expect(t, first.documents[1].revision > first.documents[0].revision)

	tail, tail_err := iface.taskchain_recall_feed_page(&repo, owner, first.next_revision, 3)
	if !testing.expect(t, tail_err.code == .None && len(tail.documents) == 3 && !tail.has_more) do return
	testing.expect_value(t, tail.documents[0].kind, "handoff")
	testing.expect_value(t, tail.documents[0].attempt_no, 2)
	testing.expect_value(t, tail.documents[0].summary, replacement)
	testing.expect_value(t, tail.documents[1].kind, "comment")
	testing.expect_value(t, tail.documents[1].body, token)
	testing.expect_value(t, tail.documents[2].kind, "memory")
	testing.expect_value(t, tail.documents[2].body, token)
	previous := first.next_revision
	for doc in tail.documents {
		testing.expect(t, doc.revision > previous && doc.operation == "upsert")
		previous = doc.revision
	}

	if !testing.expect(t, exec(&conn, fmt.tprintf("UPDATE tasks SET title='%s' WHERE task_id='task_a';", replacement))) do return
	for query in ([]string{
		"DELETE FROM task_attempt_facets WHERE task_id='task_a' AND attempt_no=1;",
		"DELETE FROM task_comments WHERE comment_id='comment_a';",
		"DELETE FROM memories WHERE memory_id='memory_a';",
		"DELETE FROM tasks WHERE task_id='task_a';",
		// Even a reused key must not cause an old owner's page to hydrate
		// the new owner's row.
		fmt.tprintf("INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at) VALUES('task_a','chain_b','recall_b','%s','2','2');", other),
	}) {
		if !testing.expect(t, exec(&conn, query)) do return
	}
	delta, delta_err := iface.taskchain_recall_feed_page(&repo, owner, tail.next_revision, 10)
	if !testing.expect(t, delta_err.code == .None && len(delta.documents) == 5 && !delta.has_more) do return
	for key, i in ([]string{"task_a", "task_a", "comment_a", "memory_a", "task_a"}) {
		doc := delta.documents[i]
		testing.expect_value(t, doc.id, key)
		testing.expect_value(t, doc.operation, "delete")
		testing.expect(t, doc.revision > previous && doc.title == "" && doc.body == "" && doc.summary == "")
		previous = doc.revision
	}
	testing.expect_value(t, delta.documents[1].attempt_no, 1)
	empty, empty_err := iface.taskchain_recall_feed_page(&repo, owner, delta.next_revision, 10)
	testing.expect(t, empty_err.code == .None && len(empty.documents) == 0 && empty.next_revision == delta.next_revision)

	other_page, other_err := iface.taskchain_recall_feed_page(&repo, "recall_b", 0, 10)
	if !testing.expect(t, other_err.code == .None && len(other_page.documents) == 2) do return
	for doc in other_page.documents do testing.expect_value(t, doc.title, other)
	testing.expect_value(t, other_page.documents[0].id, "task_b")
	testing.expect_value(t, other_page.documents[1].id, "task_a")
}

@(test)
test_recall_feed_upsert_only_delivers_complete_envelopes :: proc(t: ^testing.T) {
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	impl: Taskchain_Repo_SQLite
	repo := new_taskchain_repository(&impl, &conn)
	token := recall_fixture_envelope("sealed fixture")
	if !testing.expect(t, token != "") do return

	for query in ([]string{
		fmt.tprintf(`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,brief_json,created_at,updated_at) VALUES('task_a','chain_a','recall_a','%s','{{"goal":"legacy goal private","acceptance":["legacy acceptance private","%s",{{"unknown":"private"}}],"other":"legacy unknown private"}}','1','1');`, token, token),
		fmt.tprintf(`INSERT INTO task_attempt_facets(task_id,attempt_no,chain_id,owner_user_id,kind,body_json,writer,written_at) VALUES('task_a',1,'chain_a','recall_a','handoff','{{"summary":"legacy summary private","decisions":["%s","legacy decision private"],"dead_ends":["legacy dead end private","%s"],"next_steps":"legacy next private"}}','agent','1');`, token, token),
	}) {
		if !testing.expect(t, exec(&conn, query)) do return
	}
	first, f_err := iface.taskchain_recall_feed_page(&repo, "recall_a", 0, 10)
	if !testing.expect(t, f_err.code == .None && len(first.documents) == 2) do return
	task, handoff := first.documents[0], first.documents[1]
	testing.expect_value(t, task.title, token)
	testing.expect_value(t, task.goal, "")
	if testing.expect(t, len(task.acceptance) == 1) do testing.expect_value(t, task.acceptance[0], token)
	testing.expect_value(t, handoff.summary, "")
	if testing.expect(t, len(handoff.decisions) == 1) do testing.expect_value(t, handoff.decisions[0], token)
	if testing.expect(t, len(handoff.dead_ends) == 1) do testing.expect_value(t, handoff.dead_ends[0], token)
	raw, json_err := json.marshal(first, {}, context.temp_allocator)
	testing.expect(t, json_err == nil && !strings.contains(string(raw), "legacy") && !strings.contains(string(raw), "AA==\""))

	// In-place sealing by a producer emits a new upsert without a feed rewrite.
	for query in ([]string{
		fmt.tprintf(`UPDATE tasks SET brief_json='{{"goal":"%s","acceptance":["%s"]}}' WHERE task_id='task_a';`, token, token),
		fmt.tprintf(`UPDATE task_attempt_facets SET body_json='{{"summary":"%s","decisions":[]}}' WHERE task_id='task_a';`, token),
	}) {
		if !testing.expect(t, exec(&conn, query)) do return
	}
	next, n_err := iface.taskchain_recall_feed_page(&repo, "recall_a", first.next_revision, 10)
	if !testing.expect(t, n_err.code == .None && len(next.documents) == 2) do return
	testing.expect_value(t, next.documents[0].goal, token)
	testing.expect_value(t, next.documents[1].summary, token)
	testing.expect_value(t, len(next.documents[1].decisions), 0)
}

// Exercise initial backfill against entities that existed before the migration,
// including a restart after SQL commit but before the migration ledger write.
@(test)
test_recall_feed_migration_backfills_existing_rows_once :: proc(t: ^testing.T) {
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	for kind in ([]string{"task", "handoff", "comment", "memory"}) {
		for suffix in ([]string{"ai", "au", "ad"}) {
			if !testing.expect(t, exec(&conn, fmt.tprintf("DROP TRIGGER recall_search_%s_%s;", kind, suffix))) do return
		}
	}
	if !testing.expect(t, exec(&conn, "DROP TABLE recall_search_changes;")) do return
	for stmt in ([]string{
		`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at) VALUES('task_existing','chain_x','recall_a','legacy title','1','1');`,
		`INSERT INTO task_attempt_facets(task_id,attempt_no,chain_id,owner_user_id,kind,body_json,writer,written_at) VALUES('task_existing',2,'chain_x','recall_a','handoff','{"summary":"legacy handoff"}','agent','1');`,
		`INSERT INTO task_comments(comment_id,task_id,chain_id,owner_user_id,body,created_at,updated_at) VALUES('comment_existing','task_existing','chain_x','recall_a','legacy comment','1','1');`,
		`INSERT INTO memories(memory_id,owner_user_id,status,title,body,created_at,updated_at) VALUES('memory_existing','recall_a','active','legacy memory title','legacy memory body','1','1');`,
	}) {
		if !testing.expect(t, exec(&conn, stmt)) do return
	}
	impl: Taskchain_Repo_SQLite
	repo := new_taskchain_repository(&impl, &conn)
	for _ in 0..<2 {
		if !testing.expect(t, exec(&conn, MIGRATION_320_RECALL_SEARCH_FEED)) do return
		page, err := iface.taskchain_recall_feed_page(&repo, "recall_a", 0, 10)
		if !testing.expect(t, err.code == .None && len(page.documents) == 4) do return
		seen: map[string]bool
		seen.allocator = context.temp_allocator
		for doc in page.documents {
			seen[fmt.tprintf("%s/%s", doc.kind, doc.id)] = true
			if doc.kind == "handoff" do testing.expect_value(t, doc.attempt_no, 2)
			testing.expect(t, doc.operation == "upsert" && doc.title == "" && doc.summary == "" && doc.body == "")
		}
		for id in ([]string{"task/task_existing", "handoff/task_existing", "comment/comment_existing", "memory/memory_existing"}) do testing.expect(t, seen[id])
	}
}

@(test)
test_recall_feed_refreshes_metadata_without_resealing :: proc(t: ^testing.T) {
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	impl: Taskchain_Repo_SQLite
	repo := new_taskchain_repository(&impl, &conn)
	token := recall_fixture_envelope("sealed content")
	for sql in ([]string{
		`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at)
		  VALUES('chain_a','recall_a','legacy','1','1');`,
		`UPDATE task_chains SET work_project_id='project_old' WHERE chain_id='chain_a';`,
		fmt.tprintf(`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at)
		  VALUES('task_a','chain_a','recall_a','%s','1','1');`, token),
		fmt.tprintf(`INSERT INTO memories(memory_id,owner_user_id,status,title,body,created_at,updated_at)
		  VALUES('memory_a','recall_a','active','%s','%s','1','1');`, token, token),
	}) {
		if !testing.expect(t, exec(&conn, sql)) do return
	}
	initial, err := iface.taskchain_recall_feed_page(&repo, "recall_a", 0, 10)
	if !testing.expect(t, err.code == .None && len(initial.documents) == 2) do return
	testing.expect_value(t, initial.documents[0].project_id, "project_old")
	for sql in ([]string{
		`UPDATE task_chains SET work_project_id='project_new' WHERE chain_id='chain_a';`,
		`UPDATE tasks SET state='done', updated_at='2' WHERE task_id='task_a';`,
		`UPDATE memories SET project_ids='["one","two"]', agent_ids='["agt_1"]' WHERE memory_id='memory_a';`,
	}) {
		if !testing.expect(t, exec(&conn, sql)) do return
	}
	delta, delta_err := iface.taskchain_recall_feed_page(&repo, "recall_a", initial.next_revision, 10)
	if !testing.expect(t, delta_err.code == .None && len(delta.documents) == 3) do return
	task, memory := delta.documents[1], delta.documents[2]
	testing.expect_value(t, task.title, token)
	testing.expect_value(t, task.project_id, "project_new")
	testing.expect_value(t, task.state, "done")
	testing.expect_value(t, task.updated_at, "2")
	testing.expect_value(t, task.created_at, "1")
	testing.expect_value(t, task.owner_user_id, "recall_a")
	if testing.expect_value(t, len(memory.agent_ids), 1) do testing.expect_value(t, memory.agent_ids[0], "agt_1")
	if testing.expect_value(t, len(memory.project_ids), 2) {
		testing.expect_value(t, memory.project_ids[1], "two")
	}
}

@(test)
test_recall_extended_feed_backfill_survives_retry_without_resetting_cursor :: proc(t: ^testing.T) {
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	impl: Taskchain_Repo_SQLite
	repo := new_taskchain_repository(&impl, &conn)
	token := recall_fixture_envelope("cannot appear as plaintext in the feed")
	for sql in ([]string{
		`INSERT INTO chat_conversations(conversation_id,owner_user_id,created_at,updated_at) VALUES('chat_old','recall_a','1','1');`,
		fmt.tprintf(`INSERT INTO chat_messages(message_id,conversation_id,owner_user_id,body,created_at)
			VALUES('msg_old','chat_old','recall_a','%s','1');`, token),
		fmt.tprintf(`INSERT INTO knowledge_topics(topic_id,owner_user_id,key_tag,sealed_key,header,sections_json)
			VALUES('ktop_old','recall_a','tag','%s','%s','["%s"]');`, token, token, token),
		fmt.tprintf(`INSERT INTO memories(memory_id,owner_user_id,status,title,body,created_at,updated_at)
			VALUES('mem_old','recall_a','active','%s','%s','1','1');`, token, token),
		`DELETE FROM recall_search_changes WHERE kind IN ('message','topic');`,
	}) {
		if !testing.expect(t, exec(&conn, sql)) do return
	}
	before, err := iface.taskchain_recall_feed_page(&repo, "recall_a", 0, 10)
	if !testing.expect(t, err.code == .None && len(before.documents) == 1) do return
	for _ in 0..<2 {
		if !testing.expect(t, exec(&conn, MIGRATION_325_RECALL_TOPICS_CHAT)) do return
	}
	tail, tail_err := iface.taskchain_recall_feed_page(&repo, "recall_a", before.next_revision, 10)
	if !testing.expect(t, tail_err.code == .None && len(tail.documents) == 2) do return
	testing.expect(t, tail.documents[0].revision > before.next_revision && tail.documents[1].revision > tail.documents[0].revision)
	testing.expect_value(t, tail.documents[0].body, token)
	testing.expect_value(t, tail.documents[0].conversation_id, "chat_old")
	testing.expect_value(t, tail.documents[1].topic.header, token)
	if testing.expect(t, len(tail.documents[1].topic.sections) == 1) do testing.expect_value(t, tail.documents[1].topic.sections[0], token)
	old_client, old_err := iface.taskchain_recall_feed_page(&repo, "recall_a", before.next_revision, 10, false)
	testing.expect(t, old_err.code == .None && len(old_client.documents) == 0 && old_client.next_revision == before.next_revision)
	if !testing.expect(t, exec(&conn, "UPDATE chat_messages SET body='legacy replacement' WHERE message_id='msg_old';")) do return
	delta, delta_err := iface.taskchain_recall_feed_page(&repo, "recall_a", tail.next_revision, 10)
	if testing.expect(t, delta_err.code == .None && len(delta.documents) == 1) {
		testing.expect_value(t, delta.documents[0].operation, "delete")
		testing.expect_value(t, delta.documents[0].body, "")
	}
}
