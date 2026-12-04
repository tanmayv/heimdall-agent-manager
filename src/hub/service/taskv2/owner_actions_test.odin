package taskv2

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import work_delivery "odin_test:hub/service/work_delivery"

@(test)
test_wd_owner_workflow_submission_complete_override_and_replay :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t,"wd_owner_workflow")
	defer lease_fixture_close(fx,log)
	if !ok do return
	fx.repos.work_delivery=sqlite.new_work_delivery_repository(&fx.conn)
	fx.svc.work_delivery=&fx.repos.work_delivery
	chain := seed_live_chain(t,fx,"chain_owner_workflow")
	seed_fleet(fx,chain,"agt_w")
	seed_instance(fx,chain,"inst_w1","agt_w","br_1","idle")
	task := publish_task(t,fx,chain,"task_owner_workflow",brief=`{"goal":"g","acceptance":["a"]}`)
	confirm_holder(fx,"inst_w1")
	action := work_delivery.Action_Input{action="send_for_review",request_id="submit-ticket"}
	for auth in ([]contracts.Auth_Context{inst_auth("inst_w1"),{kind=.OIDC,user_id="u1"},{kind=.Internal_User,user_id="u1"}}) {
		_, err := owner_workflow_action(&fx.svc,auth,string(task.task_id),action)
		testing.expect(t,err.code==.Forbidden)
	}
	_, foreign_err := owner_workflow_action(&fx.svc,{kind=.Session,user_id="another_owner"},string(task.task_id),action)
	testing.expect(t,foreign_err.code==.Not_Found)
	sent, send_err := owner_workflow_action(&fx.svc,user_auth(),string(task.task_id),action)
	testing.expect(t,sent.ok && send_err.code==.None,send_err.message)
	fresh, _, _ := iface.taskchain_get_task(&fx.repo,task.task_id)
	testing.expect(t,fresh.state==.In_Review)
	replay, replay_err := owner_workflow_action(&fx.svc,user_auth(),string(task.task_id),action)
	testing.expect(t,replay.ok && replay_err.code==.None,replay_err.message)
	action.action="complete"
	_, conflict := owner_workflow_action(&fx.svc,user_auth(),string(task.task_id),action)
	testing.expect(t,conflict.code==.Conflict)
	action.request_id="override-ticket"
	completed, complete_err := owner_workflow_action(&fx.svc,user_auth(),string(task.task_id),action)
	testing.expect(t,completed.ok && complete_err.code==.None,complete_err.message)
	fresh, _, _ = iface.taskchain_get_task(&fx.repo,task.task_id)
	testing.expect(t,fresh.state==.Done)
	replay, replay_err = owner_workflow_action(&fx.svc,user_auth(),string(task.task_id),action)
	testing.expect(t,replay.ok && replay_err.code==.None,replay_err.message)
	events, _ := iface.taskchain_list_events_by_task(&fx.repo,task.task_id,domain.User_ID("u1"))
	submits, overrides: int
	for ev in events {
		if ev.kind==EV_SUBMITTED && strings.contains(ev.payload_json,"submit-ticket") {
			testing.expect(t, strings.contains(ev.payload_json, `"legacy_plaintext_omitted":true`) &&
				!strings.contains(ev.payload_json, `"g"`) && !strings.contains(ev.payload_json, `"a"`))

			testing.expect_value(t,ev.actor_kind,ACTOR_USER)
			testing.expect_value(t,ev.actor_id,"u1")
			submits+=1
		}
		if ev.kind==EV_APPROVED && strings.contains(ev.payload_json,"override-ticket") {
			testing.expect_value(t,ev.actor_kind,ACTOR_USER)
			testing.expect_value(t,ev.actor_id,"u1")
			overrides+=1
		}
	}
	testing.expect_value(t,submits,1)
	testing.expect_value(t,overrides,1)
}
