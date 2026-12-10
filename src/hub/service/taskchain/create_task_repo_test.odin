package taskchain

import "core:testing"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"

// A task created with a repo has it (and its destination) before anything can
// start it; bad repos and destinations are refused before the task is saved.
@(test)
test_create_task_attaches_its_repo :: proc(t: ^testing.T) {
	f: Brief_Contract_Fixture
	if !brief_contract_open(t, &f, "create_repo") do return
	defer brief_contract_close(&f)
	records := sqlite.new_delivery_records_repository(&f.conn)
	f.svc.delivery_records = &records
	repo, rerr := records.create_repo(records.ctx, {owner_user_id = "owner", name = "app", vcs = "git", default_branch = "main", created_at = 1}, "")
	if !testing.expect(t, rerr.code == .None, rerr.message) do return

	task, ok, err := create_task(&f.svc, f.owner, Create_Task_Input{chain_id = f.chain.chain_id, title = "t", brief_json = FULL_BRIEF, repo_id = repo.repo_id, dest_ref = "refs/heads/release"})
	if !testing.expectf(t, ok, "create: %s", err.message) do return
	info, found, _ := records.task_repo(records.ctx, "owner", string(task.task_id))
	testing.expect(t, found && info.repo_id == repo.repo_id && info.dest == "release")

	_, bad, berr := create_task(&f.svc, f.owner, Create_Task_Input{chain_id = f.chain.chain_id, title = "t2", brief_json = FULL_BRIEF, repo_id = "repo_nope"})
	testing.expect(t, !bad)
	testing.expect_value(t, berr.code, domain.Error_Code.Not_Found)
	_, nodest, derr := create_task(&f.svc, f.owner, Create_Task_Input{chain_id = f.chain.chain_id, title = "t3", brief_json = FULL_BRIEF, dest_ref = "main"})
	testing.expect(t, !nodest && derr.code == .Validation_Failed)
	_, badref, rferr := create_task(&f.svc, f.owner, Create_Task_Input{chain_id = f.chain.chain_id, title = "t4", brief_json = FULL_BRIEF, repo_id = repo.repo_id, dest_ref = "a..b"})
	testing.expect(t, !badref && rferr.code == .Validation_Failed)
}
