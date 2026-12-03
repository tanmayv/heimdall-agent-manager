package taskv2

import "core:testing"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"
import iface "odin_test:hub/repository/iface"

@(test)
test_work_delivery_checkpoints_follow_submit_done_and_claim_release :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "wd3_checkpoints")
	defer lease_fixture_close(fx,log)
	if !ok do return
	repo := sqlite.new_work_delivery_repository(&fx.conn)
	fx.svc.work_delivery=&repo
	chain := seed_live_chain(t,fx,"chain_wd3")
	seed_fleet(fx,chain,"agt_w")
	seed_fleet(fx,chain,"agt_r")
	seed_instance(fx,chain,"inst_wd3","agt_w","br_1","idle")
	seed_instance(fx,chain,"inst_review_wd3","agt_r","br_1","idle")
	_ = publish_task(t,fx,chain,"task_wd3",brief=`{"goal":"g","assignee":"agt_w","reviewers":["agt_r"]}`)
	confirm_holder(fx,"inst_wd3")
	if !testing.expect(t,sqlite.exec(&fx.conn,`
		INSERT INTO vcs_repos(repo_id,owner_user_id,repo_key,provider) VALUES(731,'u1','https://example.org/repo','git');
		INSERT INTO vcs_clones(clone_id,repo_id,bridge_id,path) VALUES(731,731,'br_1','/manual/worktree');
		INSERT INTO task_work_refs(task_id,clone_id,branch,base_sha,head_sha,bucket,cause,flags,reported_at,manual)
		VALUES('task_wd3',731,'work','','1111111111111111111111111111111111111111',4,0,0,0,1);
	`)) {
		return
	}
	history :: proc(repo: ^iface.Work_Delivery_Repository) -> []domain.Work_Read_Checkpoint {
		value, _, _ := repo.task_delivery(repo.ctx,"u1","task_wd3",{limit=10})
		return value.checkpoints
	}
	testing.expect_value(t,len(history(&repo)),0)
	head :: "2222222222222222222222222222222222222222"
	submitted, sok, serr := lease_submit(&fx.svc,inst_auth("inst_wd3"),{
		summary="done",vcs_json=`{"head":"`+head+`","workdir":"/manual/worktree","branch":"work"}`,
	})
	if !testing.expect(t,sok,serr.message) do return
	testing.expect_value(t,submitted.outcome,"in_review")
	rows := history(&repo)
	if !testing.expect(t,len(rows)==1) do return
	testing.expect_value(t,rows[0].stage,"submit")
	testing.expect_value(t,rows[0].head_sha,head)
	confirm_holder(fx,"inst_review_wd3")
	_, rok, rerr := review_post(&fx.svc,inst_auth("inst_review_wd3"),{verdict="approve"})
	if !testing.expect(t,rok,rerr.message) do return
	rows=history(&repo)
	if !testing.expect(t,len(rows)==3) do return
	seen := make(map[string]string,context.temp_allocator)
	for row in rows do seen[row.stage]=row.head_sha
	testing.expect_value(t,seen["done"],head)
	testing.expect(t,"lease_end" in seen)
}
