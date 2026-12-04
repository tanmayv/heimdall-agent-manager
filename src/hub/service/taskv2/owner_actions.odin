package taskv2

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import work_delivery "odin_test:hub/service/work_delivery"

owner_workflow_action :: proc(svc: ^Service, auth: contracts.Auth_Context, task_id: string, input: work_delivery.Action_Input) -> (work_delivery.Action_Result, domain.Domain_Error) {
	if !contracts.is_interactive_browser_auth(auth) do return {},domain.domain_error(.Forbidden,"an interactive owner session is required")
	if svc==nil || svc.work_delivery==nil do return {},domain.domain_error(.Internal_Error,"ticket actions unavailable")
	if input.preview || input.bridge!="" || input.branch!="" || input.target!="" || input.message!="" ||
		(input.action!="send_for_review" && input.action!="complete") { return {},work_delivery.invalid("invalid workflow action") }
	key, err := work_delivery.action_key(auth.user_id,task_id,input)
	if err.code!=.None do return {},err
	u, started, start_err := begin_uow(svc)
	if !started do return {},start_err
	ended := false
	defer if !ended { _, _ = end_uow(svc,&u,false) }
	repo := svc.work_delivery
	if replay, found, replay_err := work_delivery.action_replay(repo,key); found || replay_err.code!=.None do return replay,replay_err
	task, found, task_err := iface.taskchain_get_task(svc.repo,domain.Task_ID(task_id))
	if task_err.code!=.None do return {},task_err
	if !found || string(task.owner_user_id)!=auth.user_id do return {},domain.domain_error(.Not_Found,"ticket not found")
	if (input.action=="send_for_review" && task.state!=.In_Progress) ||
		(input.action=="complete" && task.state!=.In_Review) { return {},domain.domain_error(.Conflict,"ticket is no longer in the required state") }
	key.requested_at, _ = platform.rfc3339_to_unix_ms(platform.clock_now(svc.clock))
	if reserved, reserve_err := repo.action_reserve(repo.ctx,key); reserve_err.code!=.None || !reserved {
		if reserve_err.code!=.None do return {},reserve_err
		return {},domain.domain_error(.Conflict,"ticket action already reserved")
	}
	actor := Actor{kind=ACTOR_USER,id=auth.user_id}
	payload := json_begin()
	json_str(&payload,"request_id",key.request_id)
	json_str(&payload,"owner_action",input.action)
	if input.action=="send_for_review" {
		claims, lease_err := iface.taskchain_list_leases_by_task(svc.repo,task.task_id)
		if lease_err.code!=.None do return {},lease_err
		claim: domain.Task_Lease
		for lease in claims {
			if lease.kind==domain.LEASE_KIND_WORK && lease.phase==domain.LEASE_PHASE_ACTIVE {
				if claim.lease_id!="" do return {},domain.domain_error(.Conflict,"ticket has multiple active work claims")
				claim=lease
			}
		}
		if claim.lease_id=="" do return {},domain.domain_error(.Conflict,"ticket has no active work claim")
		state, state_err := requirements_read(svc.repo,task)
		if state_err.code!=.None do return {},state_err
		json_str(&payload,"lease_id",claim.lease_id)
		json_int(&payload,"attempt_no",i64(claim.attempt_no))
		json_int(&payload,"requirements_revision",state.revision)
		json_raw(&payload,"requirements",requirements_snapshot(task.brief_json, requirements_system_brief(task)))
		if attn_err := attention_record_submission(svc,&u,claim); attn_err.code!=.None do return {},attn_err
		fresh, released, release_err := release_in_uow(svc,&u,claim,actor,EV_SUBMITTED,json_end(&payload),"submitted",submission_bridge=claim.bridge_id)
		if !released do return {},release_err
		if fresh.state==.In_Review && task_requires_user(fresh) && len(brief_reviewer_agents(fresh.brief_json,context.temp_allocator))==0 {
			if review_err := catalog_review_request(svc,fresh); review_err.code!=.None do return {},review_err
		}
	} else {
		json_int(&payload,"attempt_no",i64(task.attempt_no))
		if _, _, approved, approve_err := record_event(svc,&u,task,actor,EV_APPROVED,json_end(&payload)); !approved do return {},approve_err
	}
	if _, change_err := after_chain_change(svc,&u,task.chain_id,task.owner_user_id,.Lease_Released); change_err.code!=.None do return {},change_err
	if finish_err := repo.action_finish(repo.ctx,key,""); finish_err.code!=.None do return {},finish_err
	_, commit_err := end_uow(svc,&u,true)
	ended=true
	return {ok=commit_err.code==.None},commit_err
}
