package taskv2

import "core:testing"
import sqlite "odin_test:hub/repository/sqlite"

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
	_, serr := records.set_task_repo(records.ctx, "u1", "task_dr", repo.repo_id, "")
	if !testing.expect(t, serr.code == .None, serr.message) do return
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
