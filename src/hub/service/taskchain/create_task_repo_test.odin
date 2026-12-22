package taskchain

import "core:testing"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"
import iface "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"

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

// ---- C12.4: the first task of a new chain gets the project's primary repo --------------

@(private = "file")
Default_Repo_Fixture :: struct {
	records: iface.Delivery_Records_Repository,
	pimpl:   sqlite.Project_Repo_SQLite,
	projects: iface.Project_Repository,
	as:      agent.Agent_Service,
}

// dr_setup: a project with repos, linked to the chain through its coordinator.
@(private = "file")
dr_setup :: proc(t: ^testing.T, f: ^Brief_Contract_Fixture, d: ^Default_Repo_Fixture, with_repos: bool) -> (primary: domain.Repo) {
	d.records = sqlite.new_delivery_records_repository(&f.conn)
	f.svc.delivery_records = &d.records
	d.projects = sqlite.new_project_repository(&d.pimpl, &f.conn)
	d.as = agent.Agent_Service{projects = &d.projects, delivery_repos = &d.records}
	f.svc.agent_service = &d.as
	now := "2026-12-22T00:00:00Z"
	_, saved, serr := iface.project_save(&d.projects, domain.Project{project_id = "proj_app", owner_user_id = "owner", name = "app", slug = "app", state = .Active, created_at = now, updated_at = now})
	testing.expect(t, saved, serr.message)
	if with_repos {
		older, _ := d.records.create_repo(d.records.ctx, {owner_user_id = "owner", name = "app", vcs = "git", remote_url_norm = "https://github.com/acme/app", default_branch = "trunk", created_at = 1}, "proj_app")
		_, _ = d.records.create_repo(d.records.ctx, {owner_user_id = "owner", name = "docs", vcs = "git", remote_url_norm = "https://github.com/acme/docs", default_branch = "main", created_at = 2}, "proj_app")
		primary = older
	}
	_, iok, ierr := iface.agent_save_instance(&f.agents, domain.Agent_Instance{agent_instance_id = "inst_coord", owner_user_id = "owner", agent_id = "agt_worker", project_id = "proj_app", display_name = "c", created_at = now, updated_at = now})
	testing.expect(t, iok, ierr.message)
	f.chain.coordinator_agent_instance_id = "inst_coord"
	_, _, _ = iface.taskchain_save_chain(&f.repo, f.chain)
	return
}

@(test)
test_c124_first_task_of_a_new_chain_gets_the_primary_repo_and_its_default_branch :: proc(t: ^testing.T) {
	f: Brief_Contract_Fixture
	if !brief_contract_open(t, &f, "c124_first") do return
	defer brief_contract_close(&f)
	d: Default_Repo_Fixture
	primary := dr_setup(t, &f, &d, true)
	task, ok, err := create_task(&f.svc, f.owner, Create_Task_Input{chain_id = f.chain.chain_id, title = "first", brief_json = FULL_BRIEF})
	if !testing.expectf(t, ok, "create: %s", err.message) do return
	info, found, _ := d.records.task_repo(d.records.ctx, "owner", string(task.task_id))
	testing.expectf(t, found && info.repo_id == primary.repo_id && info.dest == "trunk", "got %v %s %s", found, info.repo_id, info.dest)
	// A second task inherits through the trigger, as before.
	second, ok2, _ := create_task(&f.svc, f.owner, Create_Task_Input{chain_id = f.chain.chain_id, title = "second", brief_json = FULL_BRIEF})
	if !testing.expect(t, ok2) do return
	info2, found2, _ := d.records.task_repo(d.records.ctx, "owner", string(second.task_id))
	testing.expect(t, found2 && info2.repo_id == primary.repo_id && info2.dest == "trunk", "inherited")
}

@(test)
test_c124_explicit_repo_wins_and_a_project_without_repos_leaves_it_empty :: proc(t: ^testing.T) {
	f: Brief_Contract_Fixture
	if !brief_contract_open(t, &f, "c124_explicit") do return
	defer brief_contract_close(&f)
	d: Default_Repo_Fixture
	_ = dr_setup(t, &f, &d, true)
	other, _ := d.records.create_repo(d.records.ctx, {owner_user_id = "owner", name = "other", vcs = "git", remote_url_norm = "https://github.com/acme/other", default_branch = "dev", created_at = 3}, "")
	task, ok, _ := create_task(&f.svc, f.owner, Create_Task_Input{chain_id = f.chain.chain_id, title = "explicit", brief_json = FULL_BRIEF, repo_id = other.repo_id})
	if !testing.expect(t, ok) do return
	info, _, _ := d.records.task_repo(d.records.ctx, "owner", string(task.task_id))
	testing.expect_value(t, info.repo_id, other.repo_id)

	g: Brief_Contract_Fixture
	if !brief_contract_open(t, &g, "c124_norepos") do return
	defer brief_contract_close(&g)
	e: Default_Repo_Fixture
	_ = dr_setup(t, &g, &e, false)
	bare, bok, _ := create_task(&g.svc, g.owner, Create_Task_Input{chain_id = g.chain.chain_id, title = "bare", brief_json = FULL_BRIEF})
	if !testing.expect(t, bok) do return
	_, has, _ := e.records.task_repo(e.records.ctx, "owner", string(bare.task_id))
	testing.expect(t, !has, "a project without repos leaves the task without one")
}
