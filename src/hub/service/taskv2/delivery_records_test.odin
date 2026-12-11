package taskv2

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import project "odin_test:hub/service/project"
import jsonx "odin_test:lib/jsonx"

@(test)
test_delivery_submit_facts_parse_the_bridge_facet :: proc(t: ^testing.T) {
	head :: "2222222222222222222222222222222222222222"
	base :: "1111111111111111111111111111111111111111"
	facts, ok := delivery_submit_facts(`{"kind":"git","head":"`+head+`","dirty":false,"workdir":"/w","clone_path":"/c","branch":"work","pushed":true,
		"submitted_commits":{"state":"complete","base_sha":"`+base+`","commits":["`+head+`","3333333333333333333333333333333333333333"]},
		"files":[{"path":"a","status":"committed","add":10,"del":2},{"path":"a","status":"modified","add":1,"del":0},{"path":"b","status":"added","add":5,"del":0}]}`)
	if !testing.expect(t, ok) do return
	testing.expect_value(t, facts.worktree_path, "/c")
	testing.expect_value(t, facts.base, base)
	testing.expect_value(t, facts.commits_n, i64(2))
	testing.expect_value(t, facts.files_n, i64(2))
	testing.expect_value(t, facts.adds, i64(16))
	testing.expect(t, facts.pushed && facts.pushed_known)
	// An incomplete commit list is not counted; a non-Git head is not a fact.
	partial, _ := delivery_submit_facts(`{"head":"`+head+`","submitted_commits":{"state":"limit","base_sha":"`+base+`","commits":[]}}`)
	testing.expect_value(t, partial.commits_n, i64(0))
	testing.expect(t, !partial.pushed_known)
	_, bad := delivery_submit_facts(`{"head":"abc"}`)
	testing.expect(t, !bad)
}

@(test)
test_delivery_row_is_written_by_an_accepted_submit :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "dr_submit")
	defer lease_fixture_close(fx, log)
	if !ok do return
	records := sqlite.new_delivery_records_repository(&fx.conn)
	fx.svc.delivery_records = &records
	chain := seed_live_chain(t, fx, "chain_dr")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_dr", "agt_w", "br_1", "idle")
	_ = publish_task(t, fx, chain, "task_dr", brief = `{"goal":"g","assignee":"agt_w"}`)
	confirm_holder(fx, "inst_dr")
	repo, rerr := records.create_repo(records.ctx, {owner_user_id = "u1", name = "app", vcs = "git", default_branch = "main", created_at = 1}, "")
	if !testing.expect(t, rerr.code == .None, rerr.message) do return
	if !testing.expect(t, dr_attach_repo(fx, "task_dr", repo.repo_id)) do return
	head :: "2222222222222222222222222222222222222222"
	_, sok, err := lease_submit(&fx.svc, inst_auth("inst_dr"), {
		summary = "done", vcs_json = `{"head":"` + head + `","workdir":"/w","branch":"heimdall/task_dr","dirty":false,"pushed":true,
		"submitted_commits":{"state":"complete","base_sha":"1111111111111111111111111111111111111111","commits":["` + head + `"]},
		"files":[{"path":"x","status":"committed","add":3,"del":1}]}`,
	})
	if !testing.expect(t, sok, err.message) do return
	row, found, derr := records.task_delivery(records.ctx, "u1", "task_dr")
	if !testing.expect(t, derr.code == .None && found, derr.message) do return
	testing.expect_value(t, row.state, "pushed")
	testing.expect_value(t, row.head_sha, head)
	testing.expect_value(t, row.dest_ref, "main")
	testing.expect_value(t, row.bridge_id, "br_1")
	testing.expect_value(t, row.commits_n, i64(1))
	testing.expect_value(t, row.files_n, i64(1))
}

@(private = "file")
dr_merged_reply :: proc(raw: rawptr, command: project.Runtime_Command, timeout_ms: int) -> (string, bool, domain.Domain_Error) {
	sent := (^string)(raw)
	sent^ = strings.clone(command.body_json)
	return strings.clone(`{"ok":true,"head":"4444444444444444444444444444444444444444","mode":"merge"}`), true, {}
}

@(test)
test_repo_task_is_placed_merged_and_marked_landed :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "dr_repo_merge")
	defer lease_fixture_close(fx, log)
	if !ok do return
	records := sqlite.new_delivery_records_repository(&fx.conn)
	fx.svc.delivery_records = &records
	chain := seed_live_chain(t, fx, "chain_rm")
	seed_fleet(fx, chain, "agt_w")
	seed_fleet(fx, chain, "agt_r")
	seed_instance(fx, chain, "inst_rm", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_rm_r", "agt_r", "br_1", "idle")
	repo, _ := records.create_repo(records.ctx, {owner_user_id = "u1", name = "tanmayv/app", vcs = "git", remote_url_norm = "https://github.com/tanmayv/app", clone_url = "git@github.com:tanmayv/app.git", default_branch = "main", created_at = 1}, "")
	_ = publish_task(t, fx, chain, "task_rm", brief = `{"goal":"g","assignee":"agt_w","reviewers":["agt_r"]}`)
	// Publishing started the task (an idle worker matched): attach the repo
	// directly, as if it had been set before the start.
	if !testing.expect(t, dr_attach_repo(fx, "task_rm", repo.repo_id)) do return

	// The pack names the repo; the bridge picks the paths.
	task := get_task(fx, "task_rm")
	ch, _, _ := iface.taskchain_get_chain(&fx.repo, task.chain_id)
	pack := build_pack_json(&fx.svc, ch, task, domain.Task_Lease{lease_id = "l1", bridge_id = "br_1", attempt_no = 1, kind = domain.LEASE_KIND_WORK}, domain.Agent_Instance{bridge_id = "br_1"})
	place, _ := jsonx.extract_raw_object(pack, "placement", true, context.temp_allocator)
	placed_repo, has_repo := jsonx.extract_raw_object(place, "repo", true, context.temp_allocator)
	if !testing.expect(t, has_repo, pack) do return
	testing.expect_value(t, jsonx.extract_string(placed_repo, "branch", "", true, context.temp_allocator), "heimdall/task_rm")
	testing.expect_value(t, jsonx.extract_string(placed_repo, "dest", "", true, context.temp_allocator), "main")
	testing.expect_value(t, jsonx.extract_string(placed_repo, "clone_url", "", true, context.temp_allocator), "git@github.com:tanmayv/app.git")
	testing.expect_value(t, jsonx.extract_string(place, "workdir", "", true, context.temp_allocator), "")

	confirm_holder(fx, "inst_rm")
	head :: "2222222222222222222222222222222222222222"
	_, sok, err := lease_submit(&fx.svc, inst_auth("inst_rm"), {summary = "done", vcs_json = `{"head":"` + head + `","workdir":"/w","branch":"heimdall/task_rm","pushed":true,
		"submitted_commits":{"state":"complete","base_sha":"1111111111111111111111111111111111111111","commits":["` + head + `"]}}`})
	if !testing.expect(t, sok, err.message) do return
	confirm_holder(fx, "inst_rm_r")
	_, rok, rerr := review_post(&fx.svc, inst_auth("inst_rm_r"), {verdict = "approve"})
	if !testing.expect(t, rok, rerr.message) do return
	done := get_task(fx, "task_rm")
	if !testing.expect_value(t, done.state, domain.Task_State.Done) do return
	// No chain directory, but the repo makes a merge due.
	testing.expect_value(t, task_merge_status(&fx.svc, done).state, "pending")

	evs, _ := iface.taskchain_list_events_by_task(&fx.repo, done.task_id, done.owner_user_id)
	u, uok, _ := begin_uow(&fx.svc)
	if !testing.expect(t, uok) do return
	effect_merge_worktree(&fx.svc, &u, done, evs)
	if !testing.expect_value(t, len(u.effects.merges), 1) { _, _ = end_uow(&fx.svc, &u, false); return }
	m := u.effects.merges[0]
	testing.expect_value(t, m.repo_id, repo.repo_id)
	testing.expect_value(t, m.branch, "heimdall/task_rm")
	effect := Merge_Effect{owner = m.owner, task_id = m.task_id, bridge_id = m.bridge_id, branch = m.branch, repo_id = m.repo_id, dest = m.dest,
		remote_url = m.remote_url, clone_url = m.clone_url, attempt_no = m.attempt_no, completion_event_id = m.completion_event_id, head = m.head}
	testing.expect_value(t, m.head, head) // from the submit, not the branch
	clear(&u.effects.merges)
	_, _ = end_uow(&fx.svc, &u, true)

	sent: string
	sink := fx.svc.bridge_command_sink
	defer fx.svc.bridge_command_sink = sink
	fx.svc.bridge_command_sink = {ctx = &sent, send_runtime_command_wait = dr_merged_reply}
	run_merge(&fx.svc, effect)
	testing.expect_value(t, jsonx.extract_string(sent, "repo_id", "", true, context.temp_allocator), repo.repo_id)
	testing.expect_value(t, jsonx.extract_string(sent, "dest", "", true, context.temp_allocator), "main")
	// #24a: the bridge is told the exact commit the reviewer approved.
	testing.expect_value(t, jsonx.extract_string(sent, "head", "", true, context.temp_allocator), head)
	testing.expect_value(t, task_merge_status(&fx.svc, get_task(fx, "task_rm")).state, "merged")
	row, found, _ := records.task_delivery(records.ctx, "u1", "task_rm")
	if !testing.expect(t, found) do return
	testing.expect_value(t, row.state, "landed")
	testing.expect_value(t, row.landed_via, "merge")
	testing.expect_value(t, row.landed_sha, "4444444444444444444444444444444444444444")
}

@(test)
test_new_task_inherits_the_chains_repo :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "dr_inherit")
	defer lease_fixture_close(fx, log)
	if !ok do return
	records := sqlite.new_delivery_records_repository(&fx.conn)
	chain := seed_live_chain(t, fx, "chain_inh")
	seed_fleet(fx, chain, "agt_w")
	repo, _ := records.create_repo(records.ctx, {owner_user_id = "u1", name = "app", vcs = "git", default_branch = "main", created_at = 1}, "")
	_ = publish_task(t, fx, chain, "task_first", brief = `{"goal":"g","assignee":"agt_w"}`)
	if !testing.expect(t, dr_attach_repo(fx, "task_first", repo.repo_id, "release")) do return
	_ = publish_task(t, fx, chain, "task_second", brief = `{"goal":"g","assignee":"agt_w"}`)
	info, found, _ := records.task_repo(records.ctx, "u1", "task_second")
	if !testing.expect(t, found) do return
	testing.expect_value(t, info.repo_id, repo.repo_id)
	testing.expect_value(t, info.dest, "release")
}

// dr_attach_repo gives a task its repo without the started-task guard.
@(private = "file")
dr_attach_repo :: proc(fx: ^Fixture, task, repo: string, dest := "") -> bool {
	return sqlite.exec(&fx.conn, fmt.tprintf("UPDATE tasks SET repo_id='%s', dest_ref='%s' WHERE task_id='%s';", repo, dest, task))
}

@(private = "file")
Dr_Tries :: struct { ids: [dynamic]string, fail_first: bool }

@(private = "file")
dr_fail_then_merge :: proc(raw: rawptr, command: project.Runtime_Command, timeout_ms: int) -> (string, bool, domain.Domain_Error) {
	tries := (^Dr_Tries)(raw)
	append(&tries.ids, strings.clone(command.command_id, context.temp_allocator))
	if len(tries.ids) == 1 && tries.fail_first do return strings.clone(`{"ok":false,"detail":"push to origin failed: permission denied"}`), true, {}
	return strings.clone(`{"ok":true,"head":"4444444444444444444444444444444444444444","mode":"merge"}`), true, {}
}

// #21: a failed merge-back is retried under a new command id (the bridge keeps
// each try's reply under its id), and the retry lands.
@(test)
test_failed_repo_merge_retries_under_a_new_command_id :: proc(t: ^testing.T) {
	testing.expect_value(t, merge_command_id("task_x", 1, 42, 0), "cmd_merge_task_x_1_42")
	testing.expect_value(t, merge_command_id("task_x", 1, 42, 2), "cmd_merge_task_x_1_42_r2")
	evs := []domain.Task_Event{{event_id = 40, kind = EV_MERGE_FAILED}, {event_id = 42, kind = EV_APPROVED}, {event_id = 43, kind = EV_MERGE_FAILED}, {event_id = 44, kind = EV_MERGE_CONFLICT}}
	testing.expect_value(t, merge_failures_since(evs, 42), 1)

	fx, log, ok := lease_fixture(t, "dr_merge_retry")
	defer lease_fixture_close(fx, log)
	if !ok do return
	records := sqlite.new_delivery_records_repository(&fx.conn)
	fx.svc.delivery_records = &records
	chain := seed_live_chain(t, fx, "chain_mr")
	seed_fleet(fx, chain, "agt_w")
	seed_fleet(fx, chain, "agt_r")
	seed_instance(fx, chain, "inst_mr", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_mr_r", "agt_r", "br_1", "idle")
	repo, _ := records.create_repo(records.ctx, {owner_user_id = "u1", name = "app", vcs = "git", remote_url_norm = "file:///srv/origin.git", clone_url = "/srv/origin.git", default_branch = "main", created_at = 1}, "")
	_ = publish_task(t, fx, chain, "task_mr", brief = `{"goal":"g","assignee":"agt_w","reviewers":["agt_r"]}`)
	if !testing.expect(t, dr_attach_repo(fx, "task_mr", repo.repo_id)) do return
	confirm_holder(fx, "inst_mr")
	head :: "2222222222222222222222222222222222222222"
	_, sok, err := lease_submit(&fx.svc, inst_auth("inst_mr"), {summary = "done", vcs_json = `{"head":"` + head + `","workdir":"/w","branch":"heimdall/task_mr",
		"submitted_commits":{"state":"complete","base_sha":"1111111111111111111111111111111111111111","commits":["` + head + `"]}}`})
	if !testing.expect(t, sok, err.message) do return
	confirm_holder(fx, "inst_mr_r")
	_, rok, rerr := review_post(&fx.svc, inst_auth("inst_mr_r"), {verdict = "approve"})
	if !testing.expect(t, rok, rerr.message) do return

	tries := Dr_Tries{ids = make([dynamic]string, context.temp_allocator), fail_first = true}
	sink := fx.svc.bridge_command_sink
	defer fx.svc.bridge_command_sink = sink
	fx.svc.bridge_command_sink = {ctx = &tries, send_runtime_command_wait = dr_fail_then_merge}
	run_one := proc(t: ^testing.T, fx: ^Fixture) {
		done := get_task(fx, "task_mr")
		evs, _ := iface.taskchain_list_events_by_task(&fx.repo, done.task_id, done.owner_user_id)
		u, uok, _ := begin_uow(&fx.svc)
		if !testing.expect(t, uok) do return
		effect_merge_worktree(&fx.svc, &u, done, evs)
		if !testing.expect_value(t, len(u.effects.merges), 1) { _, _ = end_uow(&fx.svc, &u, false); return }
		m := u.effects.merges[0]
		clear(&u.effects.merges)
		_, _ = end_uow(&fx.svc, &u, true)
		run_merge(&fx.svc, m)
	}
	run_one(t, fx)
	testing.expect_value(t, task_merge_status(&fx.svc, get_task(fx, "task_mr")).state, "failed")
	row, _, _ := records.task_delivery(records.ctx, "u1", "task_mr")
	testing.expect_value(t, row.state, "attention")
	testing.expect(t, strings.contains(row.note, "permission denied"), row.note)

	run_one(t, fx) // what task recheck queues
	if testing.expect_value(t, len(tries.ids), 2) {
		testing.expect(t, tries.ids[0] != tries.ids[1], "the retry reused the failed try's command id")
		testing.expect(t, strings.has_suffix(tries.ids[1], "_r1"), tries.ids[1])
	}
	testing.expect_value(t, task_merge_status(&fx.svc, get_task(fx, "task_mr")).state, "merged")
	row, _, _ = records.task_delivery(records.ctx, "u1", "task_mr")
	testing.expect_value(t, row.state, "landed")
}

@(test)
test_work_in_an_open_pr_waits_for_the_pr_to_merge :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "dr_pr_wait")
	defer lease_fixture_close(fx, log)
	if !ok do return
	records := sqlite.new_delivery_records_repository(&fx.conn)
	fx.svc.delivery_records = &records
	chain := seed_live_chain(t, fx, "chain_pr")
	seed_fleet(fx, chain, "agt_w")
	seed_fleet(fx, chain, "agt_r")
	seed_instance(fx, chain, "inst_pr", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_pr_r", "agt_r", "br_1", "idle")
	repo, _ := records.create_repo(records.ctx, {owner_user_id = "u1", name = "app", vcs = "git", remote_url_norm = "https://github.com/acme/app", default_branch = "main", created_at = 1}, "")
	_ = publish_task(t, fx, chain, "task_pr", brief = `{"goal":"g","assignee":"agt_w","reviewers":["agt_r"]}`)
	if !testing.expect(t, dr_attach_repo(fx, "task_pr", repo.repo_id)) do return
	confirm_holder(fx, "inst_pr")
	head :: "2222222222222222222222222222222222222222"
	_, sok, err := lease_submit(&fx.svc, inst_auth("inst_pr"), {summary = "done", vcs_json = `{"head":"` + head + `","workdir":"/w","branch":"heimdall/task_pr","pushed":true,
		"submitted_commits":{"state":"complete","base_sha":"1111111111111111111111111111111111111111","commits":["` + head + `"]}}`})
	if !testing.expect(t, sok, err.message) do return
	change, perr := records.add_pr(records.ctx, "u1", {chain_id = string(chain.chain_id), url = "https://github.com/acme/app/pull/9", head_branch = "heimdall/task_pr"}, nil, 10)
	if !testing.expect(t, perr.code == .None, perr.message) do return
	testing.expect_value(t, len(change.tasks), 1)
	confirm_holder(fx, "inst_pr_r")
	_, rok, rerr := review_post(&fx.svc, inst_auth("inst_pr_r"), {verdict = "approve"})
	if !testing.expect(t, rok, rerr.message) do return

	// Approved while in an open PR: no hub merge; the merge stays pending.
	done := get_task(fx, "task_pr")
	evs, _ := iface.taskchain_list_events_by_task(&fx.repo, done.task_id, done.owner_user_id)
	u, uok, _ := begin_uow(&fx.svc)
	if !testing.expect(t, uok) do return
	effect_merge_worktree(&fx.svc, &u, done, evs)
	testing.expect_value(t, len(u.effects.merges), 0)
	_, _ = end_uow(&fx.svc, &u, false)
	testing.expect_value(t, task_merge_status(&fx.svc, done).state, "pending")

	// The PR merges: the task's merge is recorded as landed by the PR.
	merged, merr := records.update_pr(records.ctx, "u1", change.pr.pr_id, {state = "merged", merge_sha = "5555555555555555555555555555555555555555"}, 20)
	if !testing.expect(t, merr.code == .None, merr.message) do return
	testing.expect(t, delivery_prs_changed(&fx.svc, "u1", merged.tasks).code == .None)
	status := task_merge_status(&fx.svc, get_task(fx, "task_pr"))
	testing.expect_value(t, status.state, "merged")
	testing.expect_value(t, status.detail, "pr")
	row, _, _ := records.task_delivery(records.ctx, "u1", "task_pr")
	testing.expect_value(t, row.state, "landed")
	testing.expect_value(t, row.landed_via, "pr")
}

// Caveat 4: a PR closed without merging is a decision; the hub does not merge
// the task's branch on its own. The task needs attention until Retry merge
// (recheck, force_closed_pr) merges it with the hub.
@(test)
test_work_in_a_pr_closed_unmerged_is_held_until_retry_merge :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "dr_pr_closed")
	defer lease_fixture_close(fx, log)
	if !ok do return
	records := sqlite.new_delivery_records_repository(&fx.conn)
	fx.svc.delivery_records = &records
	chain := seed_live_chain(t, fx, "chain_pc")
	seed_fleet(fx, chain, "agt_w")
	seed_fleet(fx, chain, "agt_r")
	seed_instance(fx, chain, "inst_pc", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_pc_r", "agt_r", "br_1", "idle")
	repo, _ := records.create_repo(records.ctx, {owner_user_id = "u1", name = "app", vcs = "git", remote_url_norm = "https://github.com/acme/app", default_branch = "main", created_at = 1}, "")
	_ = publish_task(t, fx, chain, "task_pc", brief = `{"goal":"g","assignee":"agt_w","reviewers":["agt_r"]}`)
	if !testing.expect(t, dr_attach_repo(fx, "task_pc", repo.repo_id)) do return
	confirm_holder(fx, "inst_pc")
	head :: "2222222222222222222222222222222222222222"
	_, sok, err := lease_submit(&fx.svc, inst_auth("inst_pc"), {summary = "done", vcs_json = `{"head":"` + head + `","workdir":"/w","branch":"heimdall/task_pc","pushed":true,
		"submitted_commits":{"state":"complete","base_sha":"1111111111111111111111111111111111111111","commits":["` + head + `"]}}`})
	if !testing.expect(t, sok, err.message) do return
	change, perr := records.add_pr(records.ctx, "u1", {chain_id = string(chain.chain_id), number = 9, url = "https://github.com/acme/app/pull/9", head_branch = "heimdall/task_pc"}, nil, 10)
	if !testing.expect(t, perr.code == .None, perr.message) do return
	confirm_holder(fx, "inst_pc_r")
	_, rok, rerr := review_post(&fx.svc, inst_auth("inst_pc_r"), {verdict = "approve"})
	if !testing.expect(t, rok, rerr.message) do return
	testing.expect_value(t, task_merge_status(&fx.svc, get_task(fx, "task_pc")).state, "pending")

	// The PR is closed without merging: nothing is merged, the task says why.
	closed, cerr := records.update_pr(records.ctx, "u1", change.pr.pr_id, {state = "closed"}, 20)
	if !testing.expect(t, cerr.code == .None, cerr.message) do return
	testing.expect(t, delivery_prs_changed(&fx.svc, "u1", closed.tasks).code == .None)
	done := get_task(fx, "task_pc")
	testing.expect_value(t, task_merge_status(&fx.svc, done).state, "pending")
	row, _, _ := records.task_delivery(records.ctx, "u1", "task_pc")
	testing.expect_value(t, row.state, "attention")
	testing.expect_value(t, row.source, "merge") // offers Retry merge
	testing.expect_value(t, row.shown_state, "attention")
	testing.expect(t, strings.contains(row.note, "PR #9 was closed without merging"), row.note)

	// Automatic paths (approval, bridge hello, directory added) hold it too.
	evs, _ := iface.taskchain_list_events_by_task(&fx.repo, done.task_id, done.owner_user_id)
	u, uok, _ := begin_uow(&fx.svc)
	if !testing.expect(t, uok) do return
	effect_merge_worktree(&fx.svc, &u, done, evs)
	testing.expect_value(t, len(u.effects.merges), 0)
	_, _ = end_uow(&fx.svc, &u, false)

	// Retry merge (recheck) merges it with the hub, from the reviewed head.
	u2, uok2, _ := begin_uow(&fx.svc)
	if !testing.expect(t, uok2) do return
	effect_merge_worktree(&fx.svc, &u2, done, evs, force_closed_pr = true)
	if testing.expect_value(t, len(u2.effects.merges), 1) {
		testing.expect_value(t, u2.effects.merges[0].head, head)
		testing.expect_value(t, u2.effects.merges[0].dest, "main")
	}
	clear(&u2.effects.merges)
	_, _ = end_uow(&fx.svc, &u2, false)
	testing.expect_value(t, delivery_closed_pr_note({}), "Its PR was closed without merging, so nothing was merged. Retry merge to merge it with the hub, or reopen the PR.")
}

@(private = "file")
dr_must_not_send :: proc(raw: rawptr, command: project.Runtime_Command, timeout_ms: int) -> (string, bool, domain.Domain_Error) {
	(^int)(raw)^ += 1
	return strings.clone(`{"ok":true,"head":"4444444444444444444444444444444444444444","mode":"merge"}`), true, {}
}

// R5-1: work submitted with no commits merges as nothing, without asking the
// machine. R5-2: the pack names the folder the machine holds this repo in,
// not the chain's first folder on that machine.
@(test)
test_no_work_merge_and_the_repo_folder_hint :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "dr_no_work")
	defer lease_fixture_close(fx, log)
	if !ok do return
	records := sqlite.new_delivery_records_repository(&fx.conn)
	fx.svc.delivery_records = &records
	chain := seed_live_chain(t, fx, "chain_nw")
	seed_fleet(fx, chain, "agt_w")
	seed_fleet(fx, chain, "agt_r")
	seed_instance(fx, chain, "inst_nw", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_nw_r", "agt_r", "br_1", "idle")
	seed_directory(fx, chain, "dir_first", "br_1", "git")
	repo, _ := records.create_repo(records.ctx, {owner_user_id = "u1", name = "r2", vcs = "git", clone_url = "/w/folder-r2", created_at = 1}, "")
	_ = records.record_machine_repo(records.ctx, "u1", "br_1", repo.repo_id, "/w/folder-r2", "linked", 2)
	_ = publish_task(t, fx, chain, "task_nw", brief = `{"goal":"g","assignee":"agt_w","reviewers":["agt_r"]}`)
	if !testing.expect(t, dr_attach_repo(fx, "task_nw", repo.repo_id)) do return
	task := get_task(fx, "task_nw")
	ch, _, _ := iface.taskchain_get_chain(&fx.repo, task.chain_id)
	pack := build_pack_json(&fx.svc, ch, task, domain.Task_Lease{lease_id = "l1", bridge_id = "br_1", attempt_no = 1, kind = domain.LEASE_KIND_WORK}, domain.Agent_Instance{bridge_id = "br_1"})
	place, _ := jsonx.extract_raw_object(pack, "placement", true, context.temp_allocator)
	testing.expect_value(t, jsonx.extract_string(place, "directory_path", "", true, context.temp_allocator), "/w/folder-r2")

	confirm_holder(fx, "inst_nw")
	base :: "1111111111111111111111111111111111111111"
	_, sok, err := lease_submit(&fx.svc, inst_auth("inst_nw"), {summary = "nothing to do", vcs_json = `{"head":"` + base + `","workdir":"/w","branch":"heimdall/task_nw",
		"submitted_commits":{"state":"complete","base_sha":"` + base + `","commits":[]}}`})
	if !testing.expect(t, sok, err.message) do return
	confirm_holder(fx, "inst_nw_r")
	_, rok, rerr := review_post(&fx.svc, inst_auth("inst_nw_r"), {verdict = "approve"})
	if !testing.expect(t, rok, rerr.message) do return
	done := get_task(fx, "task_nw")
	evs, _ := iface.taskchain_list_events_by_task(&fx.repo, done.task_id, done.owner_user_id)
	u, uok, _ := begin_uow(&fx.svc)
	if !testing.expect(t, uok) do return
	effect_merge_worktree(&fx.svc, &u, done, evs)
	if !testing.expect_value(t, len(u.effects.merges), 1) { _, _ = end_uow(&fx.svc, &u, false); return }
	m := u.effects.merges[0]
	testing.expect_value(t, m.clone_hint, "/w/folder-r2")
	clear(&u.effects.merges)
	_, _ = end_uow(&fx.svc, &u, true)
	sent := 0
	sink := fx.svc.bridge_command_sink
	defer fx.svc.bridge_command_sink = sink
	fx.svc.bridge_command_sink = {ctx = &sent, send_runtime_command_wait = dr_must_not_send}
	run_merge(&fx.svc, m)
	testing.expect_value(t, sent, 0)
	status := task_merge_status(&fx.svc, get_task(fx, "task_nw"))
	testing.expect_value(t, status.state, "merged")
	testing.expect_value(t, status.detail, "none")
	row, _, _ := records.task_delivery(records.ctx, "u1", "task_nw")
	testing.expect_value(t, row.state, "no_changes")
	testing.expect_value(t, row.note, "Done with no commits: nothing to merge.")
	testing.expect_value(t, row.landed_sha, "")
}
