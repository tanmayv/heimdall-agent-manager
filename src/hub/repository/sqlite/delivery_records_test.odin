#+private file
package sqlite

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

DR_HEAD_A :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
DR_HEAD_B :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
DR_BASE :: "1111111111111111111111111111111111111111"

DR_Fixture :: struct {
	conn: Conn,
	repos: iface.Repositories,
	factory_impl: SQLite_Unit_Of_Work_Factory,
	factory: iface.Unit_Of_Work_Factory,
	dr: iface.Delivery_Records_Repository,
}

dr_fixture :: proc(t: ^testing.T, f: ^DR_Fixture) -> bool {
	opened: bool
	f.conn, opened, _ = open(":memory:")
	if !testing.expect(t, opened) do return false
	migrated, err := run_migrations(&f.conn, stop_before = "366_delivery_records.sql")
	if !testing.expect(t, migrated, err.message) do return false
	// A project with a repo URL before the migration becomes a repo record.
	seeded := exec(&f.conn, `
	  INSERT INTO projects(project_id,owner_user_id,name,slug,repo_url,vcs_kind,default_path,created_at,updated_at)
	  VALUES('proj_a','alice','A','heimdall','https://github.com/tanmayv/heimdall-agent-manager','git','/repo','',''),
	        ('proj_b','alice','B','heimdall-docs','https://github.com/tanmayv/heimdall-agent-manager','git','/docs','',''),
	        ('proj_c','alice','C','scratch','','','/tmp','',''),
	        ('proj_z','bob','Z','z','https://github.com/bob/z','git','/z','','');
	`)
	if !testing.expect(t, seeded) do return false
	migrated, err = run_migrations(&f.conn)
	if !testing.expect(t, migrated, err.message) do return false
	f.repos.delivery_records = new_delivery_records_repository(&f.conn)
	f.dr = f.repos.delivery_records
	f.factory = new_unit_of_work_factory(&f.factory_impl, &f.conn, &f.repos)
	return testing.expect(t, exec(&f.conn, `
	  INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at)
	  VALUES('chain_a','alice','A','',''),('chain_z','bob','Z','','');
	  INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at)
	  VALUES('task_1','chain_a','alice','One','2026-01-01',''),('task_2','chain_a','alice','Two','2026-01-02',''),
	        ('task_z','chain_z','bob','Private','2026-01-01','');
	`))
}

dr_scalar :: proc(f: ^DR_Fixture, sql: cstring) -> i64 {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(f.conn.db, sql, -1, &stmt, nil) != SQLITE_OK do return -1
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return -1
	return sqlite3_column_int64(stmt, 0)
}

dr_submit :: proc(t: ^testing.T, f: ^DR_Fixture, facts: domain.Delivery_Submit_Facts) {
	u, ok, err := iface.unit_of_work_begin(&f.factory)
	if !testing.expect(t, ok, err.message) do return
	err = u.repos.delivery_records.record_submit(u.repos.delivery_records.ctx, facts)
	if !testing.expect(t, err.code == .None, err.message) {
		iface.unit_of_work_rollback(&u)
		return
	}
	_, err = iface.unit_of_work_commit(&u)
	testing.expect(t, err.code == .None, err.message)
}

dr_facts :: proc(task := "task_1", head := DR_HEAD_A) -> domain.Delivery_Submit_Facts {
	return {owner="alice", task=task, bridge="bridge_a", attempt=1, head=head, base=DR_BASE, branch="refs/heads/heimdall/task_1",
		worktree_path="/repo/.heimdall/worktrees/task_1", commits_n=2, files_n=3, adds=40, dels=5, at=1000}
}

@(test)
test_dr_migration_seeds_repos_from_projects :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	// Two projects with one URL share a repo; a project without a URL has none.
	repos, err := f.dr.list_repos(f.dr.ctx, "alice", "")
	testing.expect(t, err.code == .None, err.message)
	if !testing.expect_value(t, len(repos), 1) do return
	testing.expect_value(t, repos[0].remote_url_norm, "https://github.com/tanmayv/heimdall-agent-manager")
	testing.expect_value(t, len(repos[0].project_ids), 2)
	by_project, _ := f.dr.list_repos(f.dr.ctx, "alice", "proj_c")
	testing.expect_value(t, len(by_project), 0)
	bob, _ := f.dr.list_repos(f.dr.ctx, "bob", "")
	testing.expect_value(t, len(bob), 1)
}

@(test)
test_dr_create_repo_is_idempotent_per_url_and_owner_scoped :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	first, err := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="infra", vcs="git", remote_url_norm="ssh://github.com/tanmayv/infra", created_at=5}, "proj_c")
	if !testing.expect(t, err.code == .None, err.message) do return
	again, err2 := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="other name", vcs="git", remote_url_norm="ssh://github.com/tanmayv/infra", created_at=6}, "")
	testing.expect(t, err2.code == .None, err2.message)
	testing.expect_value(t, again.repo_id, first.repo_id)
	testing.expect_value(t, again.name, "infra")
	// Local-only repos have no URL and never collide.
	l1, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="scratch", vcs="git", created_at=7}, "")
	l2, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="scratch", vcs="git", created_at=8}, "")
	testing.expect(t, l1.repo_id != "" && l1.repo_id != l2.repo_id)
	// Another owner's project is not found.
	_, other_owner := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="x", vcs="git", created_at=9}, "proj_z")
	testing.expect_value(t, other_owner.code, domain.Error_Code.Not_Found)
	link := f.dr.link_project(f.dr.ctx, "bob", first.repo_id, "proj_z", 10)
	testing.expect_value(t, link.code, domain.Error_Code.Not_Found)
}

@(test)
test_dr_submit_writes_row_only_for_tasks_with_a_repo :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	dr_submit(t, &f, dr_facts())
	testing.expect_value(t, dr_scalar(&f, "SELECT count(*) FROM task_delivery"), i64(0))

	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main", created_at=1}, "")
	_, err := f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	testing.expect(t, err.code == .None, err.message)
	dr_submit(t, &f, dr_facts())
	row, found, rerr := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect(t, rerr.code == .None && found, rerr.message)
	testing.expect_value(t, row.state, "not_pushed")
	testing.expect_value(t, row.dest_ref, "main")
	testing.expect_value(t, row.branch, "heimdall/task_1")
	testing.expect_value(t, row.commits_n, i64(2))
	testing.expect_value(t, row.adds, i64(40))
	testing.expect_value(t, row.worktree, "ready")
	testing.expect_value(t, row.source, "submit")

	// Bob cannot read Alice's task.
	_, _, ferr := f.dr.task_delivery(f.dr.ctx, "bob", "task_1")
	testing.expect_value(t, ferr.code, domain.Error_Code.Not_Found)
}

@(test)
test_dr_submit_state_rules :: proc(t: ^testing.T) {
	base := dr_facts()
	testing.expect_value(t, delivery_submit_state(base), "not_pushed")
	pushed := base; pushed.pushed = true
	testing.expect_value(t, delivery_submit_state(pushed), "pushed")
	dirty := pushed; dirty.dirty = true
	testing.expect_value(t, delivery_submit_state(dirty), "uncommitted")
	empty := base; empty.commits_n, empty.files_n = 0, 0
	testing.expect_value(t, delivery_submit_state(empty), "no_changes")
}

@(test)
test_dr_landed_survives_same_head_and_clears_on_new_head_or_destination :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	dr_submit(t, &f, dr_facts())
	testing.expect(t, exec(&f.conn, "UPDATE task_delivery SET state='landed', landed_sha='" + DR_HEAD_B + "', landed_via='merge', landed_at=7"))

	// The same head resubmitted keeps the verdict.
	dr_submit(t, &f, dr_facts())
	row, _, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "landed")
	testing.expect_value(t, row.landed_via, "merge")

	// A new destination clears it.
	_, err := f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "release-0.9")
	testing.expect(t, err.code == .None, err.message)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.dest_ref, "release-0.9")
	testing.expect_value(t, row.state, "pushed")
	testing.expect_value(t, row.landed_sha, "")

	// A new head clears it too.
	testing.expect(t, exec(&f.conn, "UPDATE task_delivery SET state='landed', landed_sha='x', landed_via='merge'"))
	dr_submit(t, &f, dr_facts(head = DR_HEAD_B))
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "not_pushed")
	testing.expect_value(t, row.landed_sha, "")

	// Clearing the repo removes the row.
	_, err = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", "", "")
	testing.expect(t, err.code == .None, err.message)
	_, found, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect(t, !found)
}

@(test)
test_dr_chain_delivery_counts_and_scope :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_2", repo.repo_id, "")
	dr_submit(t, &f, dr_facts())
	pushed := dr_facts(task = "task_2"); pushed.pushed = true
	dr_submit(t, &f, pushed)
	chain, err := f.dr.chain_delivery(f.dr.ctx, "alice", "chain_a")
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, len(chain.tasks), 2)
	testing.expect_value(t, len(chain.counts), 2)
	_, other_owner := f.dr.chain_delivery(f.dr.ctx, "bob", "chain_a")
	testing.expect_value(t, other_owner.code, domain.Error_Code.Not_Found)
	// A repo of another owner cannot be assigned.
	_, bad := f.dr.set_task_repo(f.dr.ctx, "bob", "task_z", repo.repo_id, "")
	testing.expect_value(t, bad.code, domain.Error_Code.Not_Found)
}

@(test)
test_dr_clone_url_backfill_and_task_repo :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repos, _ := f.dr.list_repos(f.dr.ctx, "alice", "proj_a")
	if !testing.expect_value(t, len(repos), 1) do return
	testing.expect_value(t, repos[0].clone_url, "https://github.com/tanmayv/heimdall-agent-manager")
	_, none, _ := f.dr.task_repo(f.dr.ctx, "alice", "task_1")
	testing.expect(t, !none)
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repos[0].repo_id, "")
	info, found, err := f.dr.task_repo(f.dr.ctx, "alice", "task_1")
	testing.expect(t, found && err.code == .None, err.message)
	testing.expect_value(t, info.clone_url, "https://github.com/tanmayv/heimdall-agent-manager")
	testing.expect_value(t, info.dest, "") // no default branch known yet
	_, other, _ := f.dr.task_repo(f.dr.ctx, "bob", "task_1")
	testing.expect(t, !other)
}

@(test)
test_dr_worktree_report_and_merge_outcomes :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	// A worktree report before any submit creates the row.
	chain, err := f.dr.record_worktree(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="preparing", path="/h/worktrees/app/task_1", branch="heimdall/task_1"}, 10)
	testing.expect_value(t, chain, "chain_a")
	testing.expect(t, err.code == .None, err.message)
	row, found, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	if !testing.expect(t, found) do return
	testing.expect_value(t, row.state, "working")
	testing.expect_value(t, row.worktree, "preparing")
	testing.expect_value(t, row.dest_ref, "main")
	_, err = f.dr.record_worktree(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="ready", base_sha=DR_BASE}, 11)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.worktree, "ready")
	testing.expect_value(t, row.worktree_path, "/h/worktrees/app/task_1")
	testing.expect_value(t, row.base_sha, DR_BASE)
	// Another owner's bridge cannot report on it.
	_, other := f.dr.record_worktree(f.dr.ctx, "bob", "bridge_z", {task_id="task_1", state="ready"}, 12)
	testing.expect_value(t, other.code, domain.Error_Code.Not_Found)

	dr_submit(t, &f, dr_facts())
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_1", "", "conflict", "", "conflict: app.txt", 20).code == .None)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "attention")
	testing.expect_value(t, row.note, "conflict: app.txt")
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_1", "", "merged", DR_HEAD_B, "", 30).code == .None)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "landed")
	testing.expect_value(t, row.landed_sha, DR_HEAD_B)
	testing.expect_value(t, row.worktree, "none")
	testing.expect_value(t, row.note, "")
}

@(test)
test_dr_new_task_inherits_repo_on_insert_only :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_2", repo.repo_id, "release")
	testing.expect(t, exec(&f.conn, "INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at) VALUES('task_3','chain_a','alice','Three','2026-01-03','')"))
	info, found, _ := f.dr.task_repo(f.dr.ctx, "alice", "task_3")
	testing.expect(t, found)
	testing.expect_value(t, info.dest, "release")
	// Clearing a task's repo later is not undone by anything.
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_3", "", "")
	testing.expect(t, exec(&f.conn, "UPDATE tasks SET title='Three again' WHERE task_id='task_3'"))
	_, still, _ := f.dr.task_repo(f.dr.ctx, "alice", "task_3")
	testing.expect(t, !still)
	// Bob's chain inherits nothing from Alice's.
	testing.expect(t, exec(&f.conn, "INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at) VALUES('task_z2','chain_z','bob','Z2','2026-01-04','')"))
	_, bobs, _ := f.dr.task_repo(f.dr.ctx, "bob", "task_z2")
	testing.expect(t, !bobs)
}

@(test)
test_dr_refresh_folds_what_the_machine_sees :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	// A refresh before anything else creates the row.
	chain, err := f.dr.record_refresh(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="not_pushed", head=DR_HEAD_A, base=DR_BASE,
		commits=2, files=3, adds=10, dels=1, worktree="ready", worktree_path="/w/task_1", clone_path="/h/repos/app.git", clone_kind="managed"}, 10)
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, chain, "chain_a")
	row, _, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect(t, row.state == "not_pushed" && row.commits_n == 2 && row.source == "refresh" && row.worktree == "ready" && row.bridge_id == "bridge_a")
	// Landed outside Heimdall.
	_, _ = f.dr.record_refresh(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="landed", head=DR_HEAD_A, commits=2, landed_sha=DR_HEAD_A, landed_via="patch"}, 20)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect(t, row.state == "landed" && row.landed_via == "patch" && row.landed_at == 20 && row.worktree == "none")
	// A later view of the same head never un-lands it; a landed_at stays.
	_, _ = f.dr.record_refresh(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="pushed", head=DR_HEAD_A, commits=2}, 30)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "landed")
	_, _ = f.dr.record_refresh(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="landed", head=DR_HEAD_A, commits=2, landed_sha=DR_HEAD_A, landed_via="ancestry"}, 40)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect(t, row.landed_at == 20 && row.landed_via == "patch")
	// New work (a new head) is not landed any more.
	_, _ = f.dr.record_refresh(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="not_pushed", head=DR_HEAD_B, commits=3}, 50)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect(t, row.state == "not_pushed" && row.head_sha == DR_HEAD_B && row.commits_n == 3)
	// A conflict note survives refreshes until the work lands.
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_1", "", "conflict", "", "conflict: app.txt", 60).code == .None)
	_, _ = f.dr.record_refresh(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="pushed", head=DR_HEAD_B, commits=3}, 70)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect(t, row.state == "attention" && row.note == "conflict: app.txt")
	// Unknown states and other owners are refused.
	_, bad := f.dr.record_refresh(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="attention"}, 80)
	testing.expect(t, bad.code != .None)
	_, other_owner := f.dr.record_refresh(f.dr.ctx, "bob", "bridge_z", {task_id="task_1", state="pushed"}, 80)
	testing.expect_value(t, other_owner.code, domain.Error_Code.Not_Found)
	// The clone was recorded for the machine (information only).
	machines, _ := f.dr.list_machine_repos(f.dr.ctx, "alice", repo.repo_id)
	testing.expect(t, len(machines) == 1 && machines[0].bridge_id == "bridge_a" && machines[0].path == "/h/repos/app.git" && machines[0].kind == "managed")
	none, _ := f.dr.list_machine_repos(f.dr.ctx, "bob", "")
	testing.expect_value(t, len(none), 0)
}

@(test)
test_dr_worktree_report_records_the_machine_clone :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	_, err := f.dr.record_worktree(f.dr.ctx, "alice", "bridge_b", {task_id="task_1", state="ready", path="/w", branch="heimdall/task_1", base_sha=DR_BASE, clone_path="/home/me/app", clone_kind="linked"}, 5)
	testing.expect(t, err.code == .None, err.message)
	testing.expect(t, f.dr.record_machine_repo(f.dr.ctx, "alice", "bridge_c", repo.repo_id, "/h/repos/app.git", "managed", 9).code == .None)
	machines, _ := f.dr.list_machine_repos(f.dr.ctx, "alice", repo.repo_id)
	if testing.expect_value(t, len(machines), 2) {
		testing.expect(t, machines[0].bridge_id == "bridge_c" && machines[1].kind == "linked" && machines[1].path == "/home/me/app")
	}
	// A repo the owner does not have records nothing.
	testing.expect(t, f.dr.record_machine_repo(f.dr.ctx, "bob", "bridge_z", repo.repo_id, "/x", "managed", 9).code == .None)
	theirs, _ := f.dr.list_machine_repos(f.dr.ctx, "bob", "")
	testing.expect_value(t, len(theirs), 0)
}

@(test)
test_dr_merge_of_a_no_changes_task_stays_no_changes :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	facts := dr_facts(head = DR_BASE)
	facts.commits_n, facts.files_n, facts.adds, facts.dels = 0, 0, 0, 0
	dr_submit(t, &f, facts)
	row, _, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "no_changes")
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_1", "", "merged", DR_BASE, "", 30).code == .None)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "no_changes")
	testing.expect_value(t, row.landed_sha, "")
	testing.expect_value(t, row.landed_at, i64(0))
}

@(test)
test_dr_task_in_review_keeps_its_repo_in_progress_may_move :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	a, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main", created_at=1}, "")
	b, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="other", vcs="git", default_branch="main", created_at=2}, "")
	_, err := f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", a.repo_id, "")
	testing.expect(t, err.code == .None, err.message)
	// In review: the submitted commit is of this repo, so it stays.
	testing.expect(t, exec(&f.conn, "UPDATE tasks SET state='in_review' WHERE task_id='task_1'"))
	_, moved := f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", b.repo_id, "")
	testing.expect_value(t, moved.code, domain.Error_Code.Conflict)
	_, cleared := f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", "", "")
	testing.expect_value(t, cleared.code, domain.Error_Code.Conflict)
	// The destination on the same repo may still change.
	_, dest := f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", a.repo_id, "release")
	testing.expect(t, dest.code == .None, dest.message)
	// In progress: the repo may move; the old repo's row goes.
	testing.expect(t, exec(&f.conn, "UPDATE tasks SET state='in_progress' WHERE task_id='task_1'"))
	dr_submit(t, &f, dr_facts())
	saved, moving := f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", b.repo_id, "")
	testing.expect(t, moving.code == .None, moving.message)
	testing.expect_value(t, saved.repo_id, b.repo_id)
	_, has_row, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect(t, !has_row, "the old repo's delivery row is dropped")
	testing.expect(t, exec(&f.conn, "UPDATE tasks SET state='done' WHERE task_id='task_1'"))
	_, after := f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", b.repo_id, "")
	testing.expect(t, after.code == .None, after.message)
}

// #10: inheriting a repo on insert must not corrupt the task search index.
// The inheritance trigger updates the new row before the index's insert
// trigger runs; an index update trigger that fired for any column then
// deleted a row the index never had (SQLITE_CORRUPT on the next search).
@(test)
test_dr_inherited_repo_keeps_the_search_index_sound :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_2", repo.repo_id, "release")
	for i in 3 ..< 8 {
		testing.expect(t, exec(&f.conn, fmt.tprintf("INSERT INTO tasks(task_id,chain_id,owner_user_id,title,description,created_at,updated_at) VALUES('task_s%d','chain_a','alice','Searchable %d','body words %d','2026-01-0%d','')", i, i, i, i)))
	}
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_s3", "", "")
	testing.expect(t, exec(&f.conn, "INSERT INTO tasks_fts(tasks_fts, rank) VALUES('integrity-check', 1)"), "tasks_fts integrity-check failed")
	testing.expect(t, exec(&f.conn, "UPDATE tasks SET title='Renamed searchable' WHERE task_id='task_s4'"))
	testing.expect(t, exec(&f.conn, "INSERT INTO tasks_fts(tasks_fts, rank) VALUES('integrity-check', 1)"), "tasks_fts integrity-check failed after a rename")
	stmt, err := wd_prepare(&f.conn, "SELECT count(*) FROM tasks_fts WHERE tasks_fts MATCH 'renamed'", nil)
	if testing.expect(t, err.code == .None, err.message) {
		defer sqlite3_finalize(stmt)
		testing.expect(t, sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int64(stmt, 0) == 1)
	}
}

// #23: a machine that no longer holds the clone drops off the list.
@(test)
test_dr_machine_repo_is_forgotten :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", created_at=1}, "")
	testing.expect(t, f.dr.record_machine_repo(f.dr.ctx, "alice", "bridge_a", repo.repo_id, "/h/repos/app.git", "managed", 1).code == .None)
	testing.expect(t, f.dr.record_machine_repo(f.dr.ctx, "alice", "bridge_a", repo.repo_id, "/home/me/app", "linked", 2).code == .None)
	machines, _ := f.dr.list_machine_repos(f.dr.ctx, "alice", repo.repo_id)
	testing.expect(t, len(machines) == 1 && machines[0].kind == "linked" && machines[0].path == "/home/me/app")
	testing.expect(t, f.dr.forget_machine_repo(f.dr.ctx, "bob", "bridge_a", repo.repo_id).code == .None)
	machines, _ = f.dr.list_machine_repos(f.dr.ctx, "alice", repo.repo_id)
	testing.expect_value(t, len(machines), 1) // another owner forgets nothing
	// A linked folder is kept: a machine that cannot see it now does not
	// prove it is gone (round 3, C-3). A managed clone is forgotten.
	testing.expect(t, f.dr.forget_machine_repo(f.dr.ctx, "alice", "bridge_a", repo.repo_id).code == .None)
	machines, _ = f.dr.list_machine_repos(f.dr.ctx, "alice", repo.repo_id)
	testing.expect_value(t, len(machines), 1)
	testing.expect(t, f.dr.record_machine_repo(f.dr.ctx, "alice", "bridge_b", repo.repo_id, "/h/repos/app.git", "managed", 3).code == .None)
	testing.expect(t, f.dr.forget_machine_repo(f.dr.ctx, "alice", "bridge_b", repo.repo_id).code == .None)
	machines, _ = f.dr.list_machine_repos(f.dr.ctx, "alice", repo.repo_id)
	testing.expect_value(t, len(machines), 1)
}

@(test)
test_dr_merge_creates_a_missing_row_and_no_commit_work_is_no_changes :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_2", repo.repo_id, "")
	// R3-4: merged on bridge hello with no row yet: the row is made, landed.
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_1", "br_1", "merged", DR_HEAD_B, "", 10).code == .None)
	row, found, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	if testing.expect(t, found) {
		testing.expect_value(t, row.state, "landed")
		testing.expect_value(t, row.landed_sha, DR_HEAD_B)
		testing.expect_value(t, row.bridge_id, "br_1")
		testing.expect_value(t, row.dest_ref, "main")
	}
	// C-4: a task that never submitted work, merged with no commit: no changes.
	_, _ = f.dr.record_worktree(f.dr.ctx, "alice", "br_1", {task_id="task_2", state="failed", detail="could not fetch ui-dest from origin"}, 11)
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_2", "br_1", "merged", "", "", 12).code == .None)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_2")
	testing.expect_value(t, row.state, "no_changes")
	testing.expect_value(t, row.worktree, "none")
	testing.expect_value(t, row.note, "Done with no commits: nothing to merge.")
}

@(test)
test_dr_refresh_corrects_a_migrated_landing :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	dr_submit(t, &f, dr_facts())
	// R3-3: the old engine's "landed" (merged only into a local branch).
	testing.expect(t, exec(&f.conn, "UPDATE task_delivery SET state='landed', landed_via='ancestry', landed_at=5, source='migrated', head_sha='" + DR_HEAD_A + "'"))
	_, err := f.dr.record_refresh(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="not_pushed", head=DR_HEAD_A, commits=1, files=1}, 20)
	testing.expect(t, err.code == .None, err.message)
	row, _, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "not_pushed")
	testing.expect_value(t, row.landed_via, "")
	testing.expect_value(t, row.landed_at, i64(0))
	testing.expect_value(t, row.source, "refresh")
	// Once corrected, a landed row stays landed for the same head as before.
	_, _ = f.dr.record_refresh(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="landed", head=DR_HEAD_A, landed_sha=DR_HEAD_A, landed_via="ancestry"}, 30)
	_, _ = f.dr.record_refresh(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="pushed", head=DR_HEAD_A}, 40)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "landed")
}

@(test)
test_dr_merge_without_a_commit_does_not_land :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	dr_submit(t, &f, dr_facts())
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_1", "", "failed", "", "merge failed: push to origin failed", 20).code == .None)
	// A retry that finds no task branch reports "merged" with no head.
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_1", "", "merged", "", "", 30).code == .None)
	row, _, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "attention")
	testing.expect_value(t, row.landed_sha, "")
	testing.expect_value(t, row.landed_at, i64(0))
	testing.expect_value(t, row.note, "merge reported no commit: nothing was merged")
}

// #26: a merge that finds the work already in the destination keeps the
// landing a refresh recorded, and records ancestry/patch otherwise.
@(test)
test_dr_already_landed_merge_keeps_the_landing_record :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_2", repo.repo_id, "")
	_, _ = f.dr.record_refresh(f.dr.ctx, "alice", "bridge_a", {task_id="task_1", state="landed", head=DR_HEAD_A, base=DR_BASE, commits=1, landed_sha="cherrypicked", landed_via="patch"}, 10)
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_1", "", "landed_patch", "othertip", "", 20).code == .None)
	row, _, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect(t, row.state == "landed" && row.landed_via == "patch" && row.landed_sha == "cherrypicked" && row.landed_at == 10, fmt.tprintf("%v", row))
	// Not seen landed before: the merge records how it got there.
	_, _ = f.dr.record_refresh(f.dr.ctx, "alice", "bridge_a", {task_id="task_2", state="pushed", head=DR_HEAD_B, base=DR_BASE, commits=1}, 10)
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_2", "", "landed_ancestry", DR_HEAD_B, "", 30).code == .None)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_2")
	testing.expect(t, row.state == "landed" && row.landed_via == "ancestry" && row.landed_sha == DR_HEAD_B && row.landed_at == 30, fmt.tprintf("%v", row))
}

// #28: assigning a repo reports the task's chain (for the delivery_changed event).
@(test)
test_dr_set_task_repo_names_the_chain :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", created_at=1}, "")
	saved, err := f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, saved.chain_id, "chain_a")
	cleared, _ := f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", "", "")
	testing.expect_value(t, cleared.chain_id, "chain_a")
}

// #32: the hub can log which migrations a start applied.
@(test)
test_applied_migrations_are_reported_once :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	_ = take_applied_migrations() // anything earlier on this thread
	if !dr_fixture(t, &f) do return
	applied := take_applied_migrations()
	defer { for n in applied do delete(n, runtime.heap_allocator()); delete(applied, runtime.heap_allocator()) }
	found := false
	for n in applied do if n == "369_tasks_fts_update_of_text.sql" do found = true
	testing.expectf(t, found, "a new database reports migration 366 (%d reported)", len(applied))
	again := take_applied_migrations()
	testing.expect_value(t, len(again), 0)
}

dr_two_pushed_tasks :: proc(t: ^testing.T, f: ^DR_Fixture) -> domain.Repo {
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main",
		remote_url_norm="https://github.com/acme/app", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_2", repo.repo_id, "")
	one := dr_facts(); one.pushed = true
	dr_submit(t, f, one)
	two := dr_facts(task = "task_2"); two.pushed = true; two.branch = "refs/heads/heimdall/task_2"
	dr_submit(t, f, two)
	return repo
}

@(test)
test_dr_pr_shows_in_pr_while_open_and_lands_when_merged :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo := dr_two_pushed_tasks(t, &f)

	// Added with task_1 by hand; task_2 joins because its branch is the head.
	change, err := f.dr.add_pr(f.dr.ctx, "alice", {chain_id="chain_a", url="https://github.com/acme/app/pull/142", number=142,
		repo_id=repo.repo_id, head_branch="heimdall/task_2"}, []string{"task_1"}, 50)
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, change.pr.state, "open")
	testing.expect_value(t, len(change.pr.tasks), 2)
	testing.expect_value(t, len(change.tasks), 2)

	row, _, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "pushed")
	testing.expect_value(t, row.shown_state, "in_pr")
	ref, has := row.pr.?
	testing.expect(t, has)
	testing.expect_value(t, ref.number, i64(142))
	chain, _ := f.dr.chain_delivery(f.dr.ctx, "alice", "chain_a")
	testing.expect_value(t, len(chain.counts), 1)
	testing.expect_value(t, chain.counts[0].state, "in_pr")
	testing.expect_value(t, chain.counts[0].tasks, i64(2))

	// Adding the same URL again updates it rather than adding a second PR.
	again, aerr := f.dr.add_pr(f.dr.ctx, "alice", {chain_id="chain_a", url="https://github.com/acme/app/pull/142", title="Retry"}, nil, 60)
	testing.expect(t, aerr.code == .None, aerr.message)
	testing.expect_value(t, again.pr.pr_id, change.pr.pr_id)
	testing.expect_value(t, again.pr.title, "Retry")
	testing.expect_value(t, again.pr.number, i64(142))

	// Merged lands both tasks (via pr); landed never goes back.
	merged, merr := f.dr.update_pr(f.dr.ctx, "alice", change.pr.pr_id, {state="merged", merge_sha=DR_HEAD_B}, 70)
	testing.expect(t, merr.code == .None, merr.message)
	testing.expect_value(t, merged.pr.state, "merged")
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_2")
	testing.expect_value(t, row.state, "landed")
	testing.expect_value(t, row.shown_state, "landed")
	testing.expect_value(t, row.landed_via, "pr")
	testing.expect_value(t, row.landed_sha, DR_HEAD_B)
	_, _ = f.dr.update_pr(f.dr.ctx, "alice", change.pr.pr_id, {state="open"}, 80)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_2")
	testing.expect_value(t, row.state, "landed")
}

@(test)
test_dr_pr_tasks_link_unlink_and_owner_scope :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	_ = dr_two_pushed_tasks(t, &f)
	change, err := f.dr.add_pr(f.dr.ctx, "alice", {chain_id="chain_a", url="https://github.com/acme/app/pull/7"}, nil, 50)
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, len(change.pr.tasks), 0)

	linked, lerr := f.dr.link_pr_task(f.dr.ctx, "alice", change.pr.pr_id, "task_1", 51)
	testing.expect(t, lerr.code == .None, lerr.message)
	testing.expect_value(t, len(linked.pr.tasks), 1)
	testing.expect_value(t, linked.pr.tasks[0].how, "hand")

	// A task of another chain, another owner's PR or chain: refused.
	_, other := f.dr.link_pr_task(f.dr.ctx, "alice", change.pr.pr_id, "task_z", 52)
	testing.expect_value(t, other.code, domain.Error_Code.Not_Found)
	_, someone_else := f.dr.link_pr_task(f.dr.ctx, "bob", change.pr.pr_id, "task_z", 52)
	testing.expect_value(t, someone_else.code, domain.Error_Code.Not_Found)
	_, chain_err := f.dr.add_pr(f.dr.ctx, "bob", {chain_id="chain_a", url="https://x.test/pull/1"}, nil, 52)
	testing.expect_value(t, chain_err.code, domain.Error_Code.Not_Found)

	unlinked, uerr := f.dr.unlink_pr_task(f.dr.ctx, "alice", change.pr.pr_id, "task_1")
	testing.expect(t, uerr.code == .None, uerr.message)
	testing.expect_value(t, len(unlinked.pr.tasks), 0)
	testing.expect_value(t, len(unlinked.tasks), 1) // task_1 changed
	row, _, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.shown_state, "pushed")

	prs, perr := f.dr.list_prs(f.dr.ctx, "alice", "chain_a")
	testing.expect(t, perr.code == .None, perr.message)
	testing.expect_value(t, len(prs), 1)
	removed, rerr := f.dr.remove_pr(f.dr.ctx, "alice", change.pr.pr_id)
	testing.expect(t, rerr.code == .None, rerr.message)
	testing.expect_value(t, removed.pr.pr_id, change.pr.pr_id)
	prs, _ = f.dr.list_prs(f.dr.ctx, "alice", "chain_a")
	testing.expect_value(t, len(prs), 0)
}

@(test)
test_dr_repo_update_unlink_and_remove :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", remote_url_norm="https://github.com/acme/app", created_at=1}, "proj_c")
	other, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="other", vcs="git", remote_url_norm="https://github.com/acme/other", created_at=1}, "")

	saved, err := f.dr.update_repo(f.dr.ctx, "alice", repo.repo_id, {name="app2", default_branch="trunk"}, 5)
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, saved.name, "app2")
	testing.expect_value(t, saved.default_branch, "trunk")
	testing.expect_value(t, saved.remote_url_norm, "https://github.com/acme/app")
	_, taken := f.dr.update_repo(f.dr.ctx, "alice", repo.repo_id, {url_norm="https://github.com/acme/other"}, 6)
	testing.expect_value(t, taken.code, domain.Error_Code.Conflict)
	_, someone_else := f.dr.update_repo(f.dr.ctx, "bob", repo.repo_id, {name="x"}, 6)
	testing.expect_value(t, someone_else.code, domain.Error_Code.Not_Found)

	testing.expect_value(t, f.dr.unlink_project(f.dr.ctx, "alice", repo.repo_id, "proj_c").code, domain.Error_Code.None)
	testing.expect_value(t, f.dr.unlink_project(f.dr.ctx, "alice", repo.repo_id, "proj_c").code, domain.Error_Code.Not_Found)

	// A repo a task uses cannot be deleted.
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	testing.expect_value(t, f.dr.remove_repo(f.dr.ctx, "alice", repo.repo_id).code, domain.Error_Code.Conflict)
	testing.expect_value(t, f.dr.remove_repo(f.dr.ctx, "alice", other.repo_id).code, domain.Error_Code.None)
	testing.expect_value(t, dr_scalar(&f, "SELECT count(*) FROM repos WHERE name='other'"), i64(0))
}

@(test)
test_dr_chains_delivery_counts_follow_shown_state :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	_ = dr_two_pushed_tasks(t, &f)
	_, err := f.dr.add_pr(f.dr.ctx, "alice", {chain_id="chain_a", url="https://github.com/acme/app/pull/1"}, []string{"task_1"}, 50)
	testing.expect(t, err.code == .None, err.message)
	counts, cerr := f.dr.chains_delivery_counts(f.dr.ctx, "alice", []string{"chain_a", "chain_z", "chain_missing"})
	testing.expect(t, cerr.code == .None, cerr.message)
	got := counts["chain_a"]
	testing.expect_value(t, len(got), 2)
	testing.expect_value(t, got[0].state, "in_pr")
	testing.expect_value(t, got[1].state, "pushed")
	testing.expect_value(t, len(counts["chain_z"]), 0) // Bob's chain: nothing for Alice
	none, _ := f.dr.chains_delivery_counts(f.dr.ctx, "alice", nil)
	testing.expect_value(t, len(none), 0)
}

// Caveat 2: a task still working (a PR opened during its lease) shows and
// counts as in_pr; caveat 4: a held merge needs attention and lands nothing.
@(test)
test_dr_working_row_in_an_open_pr_is_in_pr_and_held_needs_attention :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	_ = dr_two_pushed_tasks(t, &f)
	testing.expect(t, exec(&f.conn, "UPDATE task_delivery SET state='working', head_sha='' WHERE task_id='task_1'"), "working row")
	testing.expect_value(t, delivery_shown_state("working", domain.Task_PR_Ref{state = "open"}), "in_pr")
	testing.expect_value(t, delivery_shown_state("working", domain.Task_PR_Ref{state = "closed"}), "working")
	testing.expect_value(t, delivery_shown_state("working", nil), "working")
	_, err := f.dr.add_pr(f.dr.ctx, "alice", {chain_id="chain_a", url="https://github.com/acme/app/pull/3", head_sha=DR_HEAD_B}, []string{"task_1"}, 50)
	testing.expect(t, err.code == .None, err.message)
	row, _, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.shown_state, "in_pr")
	testing.expect_value(t, row.head_sha, "") // linked by hand: its head is not the PR's
	counts, _ := f.dr.chains_delivery_counts(f.dr.ctx, "alice", []string{"chain_a"})
	got := counts["chain_a"]
	testing.expect(t, len(got) == 2 && got[0].state == "in_pr" && got[0].tasks == 1, "working row counted as in_pr")

	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_2", "", "held", "", "PR #3 was closed without merging", 60).code == .None)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_2")
	testing.expect_value(t, row.state, "attention")
	testing.expect_value(t, row.source, "merge")
	testing.expect_value(t, row.landed_sha, "")
	testing.expect_value(t, row.note, "PR #3 was closed without merging")
}

@(test)
test_folder_chains_move_to_repos :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	defer close(&conn)
	if !testing.expect(t, opened) do return
	// Migrations up to 375 ran on an empty hub (372 moved nothing); seed
	// folder chains as an older hub had them, run 372's SQL again on them,
	// then 375 drops the old engine's tables.
	migrated, err := run_migrations(&conn, stop_before = "375_drop_work_delivery_engine.sql")
	if !testing.expect(t, migrated, err.message) do return
	seeded := true
	seeded = seeded && exec(&conn, `INSERT INTO bridges(bridge_id,owner_user_id,created_at,updated_at) VALUES('br_1','alice','',''),('br_2','alice','','');`)
	seeded = seeded && exec(&conn, `INSERT INTO projects(project_id,owner_user_id,name,slug,repo_url,vcs_kind,default_path,created_at,updated_at)
	  VALUES('proj_a','alice','A','a','','git','/w/app','','');`)
	seeded = seeded && exec(&conn, `INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at)
	  VALUES('chain_r','alice','Remote','',''),('chain_l','alice','Local','',''),('chain_k','alice','Kept','','');`)
	seeded = seeded && exec(&conn, `UPDATE task_chains SET work_project_id='proj_a' WHERE chain_id='chain_r';`)
	seeded = seeded && exec(&conn, `INSERT INTO task_chain_directories(directory_id,chain_id,owner_user_id,path,bridge_id,vcs_kind,destination_ref,created_at,updated_at)
	  VALUES('dir_r','chain_r','alice','/w/app/','br_1','git','refs/heads/main','',''),
	        ('dir_l','chain_l','alice','/w/scratch-repo','br_2','git','origin/dev','',''),
	        ('dir_k','chain_k','alice','/w/notes','br_1','none','','','');`)
	seeded = seeded && exec(&conn, `INSERT INTO vcs_repos(repo_id,owner_user_id,repo_key,provider) VALUES(1,'alice','ssh://github.com/acme/app','git');`)
	seeded = seeded && exec(&conn, `INSERT INTO vcs_clones(clone_id,repo_id,bridge_id,path) VALUES(10,1,'br_1','/w/app');`)
	seeded = seeded && exec(&conn, `INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at)
	  VALUES('t_r1','chain_r','alice','One','2026-01-01',''),('t_r2','chain_r','alice','Two','2026-01-02',''),
	        ('t_l1','chain_l','alice','Local','2026-01-01',''),('t_k1','chain_k','alice','Kept','2026-01-01','');`)
	seeded = seeded && exec(&conn, `INSERT INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,bridge_id)
	  VALUES('t_r1',10,'dir_r','heimdall/t_r1','','` + DR_HEAD_A + `',0,0,0,7,'br_1'),
	        ('t_r2',10,'dir_r','heimdall/t_r2','','` + DR_HEAD_B + `',6,3,0,8,'br_1'),
	        ('t_r2',10,'dir_r','heimdall/t_r2-old','','` + DR_HEAD_B + `',2,0,0,9,'br_1');`)
	if !testing.expect(t, seeded) do return
	// 372 reads owner_legacy_frozen_chains, which run_migrations provides.
	if !testing.expect(t, owner_legacy_frozen_view_create(&conn)) do return
	if !testing.expect(t, exec(&conn, MIGRATION_372_FOLDER_CHAINS_TO_REPOS)) do return
	owner_legacy_frozen_view_drop(&conn)
	migrated, err = run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	testing.expect(t, !sqlite_object_exists(&conn, "task_work_refs"), "375 dropped the old work refs")
	f := DR_Fixture{conn = conn}
	dr := new_delivery_records_repository(&conn)

	// The remote folder became the remote's repo, with a usable clone URL.
	info, found, _ := dr.task_repo(dr.ctx, "alice", "t_r1")
	if !testing.expect(t, found) do return
	testing.expect_value(t, info.remote_url, "ssh://github.com/acme/app")
	testing.expect_value(t, info.clone_url, "git@github.com:acme/app.git")
	testing.expect_value(t, info.name, "acme/app")
	testing.expect_value(t, info.dest, "main")
	repos, _ := dr.list_repos(dr.ctx, "alice", "proj_a")
	testing.expect_value(t, len(repos), 1)
	machines, _ := dr.list_machine_repos(dr.ctx, "alice", info.repo_id)
	if testing.expect_value(t, len(machines), 1) {
		testing.expect_value(t, machines[0].path, "/w/app")
		testing.expect_value(t, machines[0].kind, "linked")
	}

	// The local folder became a local-only repo named by the folder.
	local, lfound, _ := dr.task_repo(dr.ctx, "alice", "t_l1")
	if !testing.expect(t, lfound) do return
	testing.expect_value(t, local.remote_url, "")
	testing.expect_value(t, local.clone_url, "/w/scratch-repo")
	testing.expect_value(t, local.name, "scratch-repo")
	testing.expect_value(t, local.dest, "dev")

	// A folder without Git keeps its tasks without a repo.
	_, kfound, _ := dr.task_repo(dr.ctx, "alice", "t_k1")
	testing.expect(t, !kfound)

	// Old delivery rows carried over: landed, and the worst known row.
	row, rfound, _ := dr.task_delivery(dr.ctx, "alice", "t_r1")
	if testing.expect(t, rfound) {
		testing.expect_value(t, row.observed_at, i64(7000)) // seconds from the old tracker -> ms (R4-7)
		testing.expect_value(t, row.state, "landed")
		testing.expect_value(t, row.landed_via, "ancestry")
		testing.expect_value(t, row.bridge_id, "br_1")
	}
	row, rfound, _ = dr.task_delivery(dr.ctx, "alice", "t_r2")
	if testing.expect(t, rfound) {
		testing.expect_value(t, row.state, "attention")
		testing.expect_value(t, row.note, "push rejected")
		testing.expect_value(t, row.branch, "heimdall/t_r2")
	}
	_ = f
}

@(test)
test_dr_adopt_folder_makes_the_chain_folder_a_repo :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	// A folder with a remote reuses the repo that has it.
	known, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", remote_url_norm="ssh://github.com/acme/app", created_at=1}, "")
	repo_id, err := f.dr.adopt_folder(f.dr.ctx, "alice", "chain_a", "br_1", "/w/app/", "refs/heads/main", "ssh://github.com/acme/app", "git@github.com:acme/app.git", 5)
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, repo_id, known.repo_id)
	info, found, _ := f.dr.task_repo(f.dr.ctx, "alice", "task_1")
	testing.expect(t, found)
	testing.expect_value(t, info.dest, "main")
	machines, _ := f.dr.list_machine_repos(f.dr.ctx, "alice", known.repo_id)
	if testing.expect_value(t, len(machines), 1) do testing.expect_value(t, machines[0].path, "/w/app")

	// A folder without a known remote is a local-only repo; tasks that have a
	// repo keep it.
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_2", "", "")
	local, lerr := f.dr.adopt_folder(f.dr.ctx, "alice", "chain_a", "br_2", "/w/scratch", "", "", "", 6)
	testing.expect(t, lerr.code == .None, lerr.message)
	testing.expect(t, local != known.repo_id)
	two, _, _ := f.dr.task_repo(f.dr.ctx, "alice", "task_2")
	testing.expect_value(t, two.repo_id, local)
	testing.expect_value(t, two.clone_url, "/w/scratch")
	testing.expect_value(t, two.name, "scratch")
	one, _, _ := f.dr.task_repo(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, one.repo_id, known.repo_id)
	again, _ := f.dr.adopt_folder(f.dr.ctx, "alice", "chain_a", "br_2", "/w/scratch", "", "", "", 7)
	testing.expect_value(t, again, local)
}

@(test)
test_dr_a_folder_repo_learns_its_remote :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	folder, _ := f.dr.adopt_folder(f.dr.ctx, "alice", "chain_a", "br_1", "/w/app", "main", "", "", 5)
	// R3-1: the machine reports the folder's origin; the repo takes it.
	_, err := f.dr.record_worktree(f.dr.ctx, "alice", "br_1", {task_id="task_1", state="ready", path="/w/app/.heimdall/worktrees/task_1",
		branch="heimdall/task_1", clone_path="/w/app", clone_kind="linked", clone_origin_url="/srv/git/app.git"}, 6)
	testing.expect(t, err.code == .None, err.message)
	info, _, _ := f.dr.task_repo(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, info.repo_id, folder)
	testing.expect_value(t, info.remote_url, "file:///srv/git/app.git")
	testing.expect_value(t, info.clone_url, "/srv/git/app.git")
	// Another folder with an origin another repo already has stays separate.
	other, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="dup", vcs="git", remote_url_norm="ssh://github.com/acme/dup", created_at=1}, "")
	second, _ := f.dr.adopt_folder(f.dr.ctx, "alice", "chain_a", "br_2", "/w/dup-copy", "", "", "", 7)
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_2", second, "")
	_, _ = f.dr.record_refresh(f.dr.ctx, "alice", "br_2", {task_id="task_2", state="working", clone_path="/w/dup-copy", clone_kind="linked", clone_origin_url="git@github.com:acme/dup.git"}, 8)
	two, _, _ := f.dr.task_repo(f.dr.ctx, "alice", "task_2")
	testing.expect_value(t, two.remote_url, "")
	testing.expect(t, other.repo_id != second)
}

@(test)
test_dr_round4_refresh_guard_default_branch_and_self_remote :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	folder, _ := f.dr.adopt_folder(f.dr.ctx, "alice", "chain_a", "br_1", "/w/app", "", "", "", 5)
	dr_submit(t, &f, dr_facts())
	// R4-1: the machine sees no commit where the hub knows one: attention, not no_changes.
	_, err := f.dr.record_refresh(f.dr.ctx, "alice", "br_1", {task_id="task_1", state="no_changes"}, 10)
	testing.expect(t, err.code == .None, err.message)
	row, _, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "attention")
	testing.expect(t, strings.contains(row.note, "cannot find the task's commit aaaaaaa"), row.note)
	// R4-3: the repo learns the clone's default branch; R4-2: a folder is not its own remote.
	_, err = f.dr.record_refresh(f.dr.ctx, "alice", "br_1", {task_id="task_1", state="pushed", head=DR_HEAD_A, commits=1,
		clone_path="/w/app", clone_kind="linked", clone_origin_url="/w/app", default_branch="trunk"}, 20)
	testing.expect(t, err.code == .None, err.message)
	info, _, _ := f.dr.task_repo(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, info.repo_id, folder)
	testing.expect_value(t, info.dest, "trunk")
	testing.expect_value(t, info.remote_url, "")
}

@(test)
test_dr_round5_no_self_remote_via_a_managed_clone_and_no_work_note :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	folder, _ := f.dr.adopt_folder(f.dr.ctx, "alice", "chain_a", "br_1", "/w/folder-r2", "", "", "", 5)
	// A managed clone made from the folder reports the folder as its origin.
	_, err := f.dr.record_worktree(f.dr.ctx, "alice", "br_1", {task_id="task_1", state="ready", path="/h/worktrees/x/task_1",
		branch="heimdall/task_1", clone_path="/h/repos/" + "x.git", clone_kind="managed", clone_origin_url="/w/folder-r2"}, 6)
	testing.expect(t, err.code == .None, err.message)
	info, _, _ := f.dr.task_repo(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, info.repo_id, folder)
	testing.expect_value(t, info.remote_url, "")
	// R5-1: work submitted with no commits, merged: no changes, with the note.
	none := dr_facts(); none.commits_n, none.files_n, none.head, none.base = 0, 0, DR_BASE, DR_BASE
	dr_submit(t, &f, none)
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_1", "br_1", "merged", "", "", 7).code == .None)
	row, _, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "no_changes")
	testing.expect_value(t, row.note, "Done with no commits: nothing to merge.")
}

@(test)
test_dr_failed_merge_with_no_worktree_marks_it_missing :: proc(t: ^testing.T) {
	f: DR_Fixture
	defer close(&f.conn)
	if !dr_fixture(t, &f) do return
	repo, _ := f.dr.create_repo(f.dr.ctx, {owner_user_id="alice", name="app", vcs="git", default_branch="main", created_at=1}, "")
	_, _ = f.dr.set_task_repo(f.dr.ctx, "alice", "task_1", repo.repo_id, "")
	dr_submit(t, &f, dr_facts())
	row, _, _ := f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.worktree, "ready")
	// A failure where the worktree still exists leaves it ready.
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_1", "", "failed", "", "merge failed: push", 20).code == .None)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.worktree, "ready")
	// The machine found no worktree on the branch (R8-3).
	testing.expect(t, f.dr.record_merge(f.dr.ctx, "alice", "task_1", "", "failed", "", "merge failed: commit gone", 30, true).code == .None)
	row, _, _ = f.dr.task_delivery(f.dr.ctx, "alice", "task_1")
	testing.expect_value(t, row.state, "attention")
	testing.expect_value(t, row.worktree, "missing")
}
