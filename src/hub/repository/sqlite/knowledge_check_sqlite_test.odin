#+private file
package sqlite

import "core:testing"
import domain "odin_test:hub/domain"

kc_exec :: proc(t: ^testing.T, conn: ^Conn, query: string) -> bool {
	return testing.expect(t, exec(conn, query), query)
}

@(test)
test_knowledge_check_queue_transitions_and_generations :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	impl: Taskchain_Repo_SQLite
	repo := new_taskchain_repository(&impl, &conn)
	owner := domain.User_ID("kc_owner")
	state :: proc(t: ^testing.T, ctx: rawptr, chain: string) -> (string, i64) {
		check, found, err := knowledge_check_get_sqlite(ctx, "kc_owner", chain)
		testing.expect(t, err.code == .None, err.message)
		if !found do return "", 0
		return check.state, check.generation
	}
	for q in ([]string{
		`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at) VALUES
		  ('kc_chain','kc_owner','c','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z'),
		  ('kc_other','kc_foreign','c','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z');`,
		`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,state,created_at,updated_at) VALUES
		  ('kc_t1','kc_chain','kc_owner','t','done','2026-12-01T00:00:00Z','2026-12-01T01:00:00Z'),
		  ('kc_t2','kc_chain','kc_owner','t','done','2026-12-01T00:00:00Z','2026-12-01T02:00:00Z'),
		  ('kc_tc','kc_chain','kc_owner','t','cancelled','2026-12-01T00:00:00Z','2026-12-01T03:00:00Z'),
		  ('kc_tx','kc_other','kc_foreign','t','done','2026-12-01T00:00:00Z','2026-12-01T01:00:00Z');`,
	}) {
		if !kc_exec(t, &conn, q) do return
	}
	// An active chain has no row, and task writes do not create one.
	s, gen := state(t, repo.ctx, "kc_chain")
	testing.expect_value(t, s, "")
	_ = gen

	complete :: `UPDATE task_chains SET status='completed',completion_summary='done',completed_at='2026-12-01T04:00:00Z' WHERE chain_id IN ('kc_chain','kc_other');`
	if !kc_exec(t, &conn, complete) do return
	s, gen = state(t, repo.ctx, "kc_chain")
	testing.expect_value(t, s, "unchecked")
	testing.expect_value(t, gen, i64(1))

	// Owner-scoped, cancelled tasks excluded, newest first.
	pending, err := repo.knowledge_check_pending(repo.ctx, owner, 0, 16)
	if !testing.expect(t, err.code == .None && len(pending) == 1, err.message) do return
	p := pending[0]
	testing.expect_value(t, p.chain_id, "kc_chain")
	testing.expect_value(t, p.generation, i64(1))
	testing.expect_value(t, len(p.task_ids), 2)
	testing.expect_value(t, p.task_ids[0], "kc_t2")
	testing.expect_value(t, p.through, "2026-12-01T02:00:00Z")
	after, _ := repo.knowledge_check_pending(repo.ctx, owner, p.queue_seq, 16)
	testing.expect_value(t, len(after), 0)

	// Bridge result: retry is idempotent, a different result for the same
	// generation conflicts, the handled step is only for needs_action.
	testing.expect_value(t, repo.knowledge_check_record(repo.ctx, owner, "kc_chain", 1, false, p.through, "[]").code, domain.Error_Code.None)
	testing.expect_value(t, repo.knowledge_check_record(repo.ctx, owner, "kc_chain", 1, false, p.through, "[]").code, domain.Error_Code.None)
	testing.expect_value(t, repo.knowledge_check_record(repo.ctx, owner, "kc_chain", 1, true, p.through, "[]").code, domain.Error_Code.Conflict)
	testing.expect_value(t, repo.knowledge_check_handle(repo.ctx, owner, "kc_chain", 1, "acted", "").code, domain.Error_Code.Conflict)
	testing.expect_value(t, repo.knowledge_check_record(repo.ctx, "kc_foreign", "kc_chain", 1, false, p.through, "[]").code, domain.Error_Code.Not_Found)
	pending, _ = repo.knowledge_check_pending(repo.ctx, owner, 0, 16)
	testing.expect_value(t, len(pending), 0)

	// Cancelled and pre-watermark task writes are ignored.
	for q in ([]string{
		`UPDATE tasks SET updated_at='2026-12-02T00:00:00Z' WHERE task_id='kc_tc';`,
		`UPDATE tasks SET updated_at='2026-12-01T01:30:00Z' WHERE task_id='kc_t1';`,
	}) {
		if !kc_exec(t, &conn, q) do return
	}
	s, gen = state(t, repo.ctx, "kc_chain")
	testing.expect_value(t, s, "no_action")
	testing.expect_value(t, gen, i64(1))

	// A later task change queues the chain again with only the changed tasks;
	// a result computed for the old generation is rejected.
	if !kc_exec(t, &conn, `UPDATE tasks SET updated_at='2026-12-03T00:00:00Z' WHERE task_id='kc_t1';`) do return
	s, gen = state(t, repo.ctx, "kc_chain")
	testing.expect_value(t, s, "unchecked")
	testing.expect_value(t, gen, i64(2))
	testing.expect_value(t, repo.knowledge_check_record(repo.ctx, owner, "kc_chain", 1, true, "2026-12-03T00:00:00Z", "[]").code, domain.Error_Code.Conflict)
	pending, _ = repo.knowledge_check_pending(repo.ctx, owner, 0, 16)
	if !testing.expect_value(t, len(pending), 1) do return
	// kc_t2 sits exactly on the watermark: same-second writes are re-listed.
	testing.expect_value(t, len(pending[0].task_ids), 2)
	testing.expect_value(t, pending[0].task_ids[0], "kc_t1")
	testing.expect_value(t, pending[0].watermark, "2026-12-01T02:00:00Z")

	// needs_action -> handled by the consuming agent.
	testing.expect_value(t, repo.knowledge_check_record(repo.ctx, owner, "kc_chain", 2, true, pending[0].through, "[]").code, domain.Error_Code.None)
	check, _, _ := repo.knowledge_check_get(repo.ctx, owner, "kc_chain")
	testing.expect(t, check.state == "needs_action" && check.checked_at != "" && !check.stale)
	testing.expect_value(t, check.watermark, "2026-12-03T00:00:00Z")
	if !kc_exec(t, &conn, `UPDATE chain_knowledge_checks SET checked_at='2026-01-01T00:00:00Z' WHERE chain_id='kc_chain';`) do return
	check, _, _ = repo.knowledge_check_get(repo.ctx, owner, "kc_chain")
	testing.expect(t, check.stale, "needs_action older than 7 days is flagged")
	testing.expect_value(t, repo.knowledge_check_handle(repo.ctx, owner, "kc_chain", 2, "ignored", "").code, domain.Error_Code.Validation_Failed)
	testing.expect_value(t, repo.knowledge_check_handle(repo.ctx, owner, "kc_chain", 1, "acted", "").code, domain.Error_Code.Conflict)
	testing.expect_value(t, repo.knowledge_check_handle(repo.ctx, owner, "kc_chain", 2, "acted", "").code, domain.Error_Code.None)
	testing.expect_value(t, repo.knowledge_check_handle(repo.ctx, owner, "kc_chain", 2, "acted", "").code, domain.Error_Code.None)
	testing.expect_value(t, repo.knowledge_check_handle(repo.ctx, owner, "kc_chain", 2, "discarded", "").code, domain.Error_Code.Conflict)
	check, _, _ = repo.knowledge_check_get(repo.ctx, owner, "kc_chain")
	testing.expect(t, check.state == "handled" && check.outcome == "acted" && check.handled_at != "" && !check.stale)

	// Reopen resets the row but an active chain is not eligible; a result for
	// it is rejected. Completing it again queues it.
	if !kc_exec(t, &conn, `UPDATE task_chains SET status='active',completed_at='' WHERE chain_id='kc_chain';`) do return
	s, gen = state(t, repo.ctx, "kc_chain")
	testing.expect_value(t, s, "unchecked")
	testing.expect_value(t, gen, i64(3))
	pending, _ = repo.knowledge_check_pending(repo.ctx, owner, 0, 16)
	testing.expect_value(t, len(pending), 0)
	testing.expect_value(t, repo.knowledge_check_record(repo.ctx, owner, "kc_chain", 3, false, "", "[]").code, domain.Error_Code.Conflict)
	if !kc_exec(t, &conn, `UPDATE task_chains SET status='completed',completion_summary='done',completed_at='2026-12-04T00:00:00Z' WHERE chain_id='kc_chain';`) do return
	s, gen = state(t, repo.ctx, "kc_chain")
	testing.expect_value(t, gen, i64(4))
	pending, _ = repo.knowledge_check_pending(repo.ctx, owner, 0, 16)
	testing.expect_value(t, len(pending), 1)

	// A new non-cancelled task in a completed chain queues it; a cancelled one does not.
	testing.expect_value(t, repo.knowledge_check_record(repo.ctx, owner, "kc_chain", 4, false, pending[0].through, "[]").code, domain.Error_Code.None)
	if !kc_exec(t, &conn, `INSERT INTO tasks(task_id,chain_id,owner_user_id,title,state,created_at,updated_at) VALUES('kc_t4','kc_chain','kc_owner','t','cancelled','2026-12-05T00:00:00Z','2026-12-05T00:00:00Z');`) do return
	s, _ = state(t, repo.ctx, "kc_chain")
	testing.expect_value(t, s, "no_action")
	if !kc_exec(t, &conn, `INSERT INTO tasks(task_id,chain_id,owner_user_id,title,state,created_at,updated_at) VALUES('kc_t3','kc_chain','kc_owner','t','ready','2026-12-05T00:00:00Z','2026-12-05T00:00:00Z');`) do return
	s, gen = state(t, repo.ctx, "kc_chain")
	testing.expect_value(t, s, "unchecked")
	testing.expect_value(t, gen, i64(5))
}

// Chains completed before the migration are not checked retroactively: they
// start no_action at their newest task, so only later changes queue them.
@(test)
test_knowledge_check_migration_backfills_completed_chains_as_checked :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	migrated, err := run_migrations(&conn, stop_before = "341_chain_knowledge_checks.sql")
	if !testing.expect(t, migrated, err.message) do return
	for q in ([]string{
		`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at) VALUES
		  ('kc_old','kc_owner','c','1','1'),('kc_live','kc_owner','c','1','1');`,
		`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,state,created_at,updated_at) VALUES
		  ('kc_o1','kc_old','kc_owner','t','done','1','2026-11-01T00:00:00Z');`,
		`UPDATE task_chains SET status='completed',completion_summary='done',completed_at='2026-11-02T00:00:00Z' WHERE chain_id='kc_old';`,
	}) {
		if !kc_exec(t, &conn, q) do return
	}
	migrated, err = run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	testing.expect_value(t, migration_sql("341_chain_knowledge_checks.sql", ""), migration_sql("341_chain_knowledge_checks.sql", "src/hub/repository/sqlite/migrations"))
	old, found, get_err := knowledge_check_get_sqlite(&Taskchain_Repo_SQLite{conn = &conn}, "kc_owner", "kc_old")
	if !testing.expect(t, found && get_err.code == .None) do return
	testing.expect_value(t, old.state, "no_action")
	testing.expect_value(t, old.watermark, "2026-11-01T00:00:00Z")
	_, live_found, _ := knowledge_check_get_sqlite(&Taskchain_Repo_SQLite{conn = &conn}, "kc_owner", "kc_live")
	testing.expect(t, !live_found, "active chains get a row when they complete")
}
