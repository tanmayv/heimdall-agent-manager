package taskv2

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"

owner_workflow_action :: proc(svc: ^Service, auth: contracts.Auth_Context, task_id: string, input: Owner_Action_Input) -> (Owner_Action_Result, domain.Domain_Error) {
	if !contracts.is_interactive_browser_auth(auth) do return {},domain.domain_error(.Forbidden,"an interactive owner session is required")
	if svc==nil || svc.chain_lists==nil do return {},domain.domain_error(.Internal_Error,"ticket actions unavailable")
	if input.preview || input.bridge!="" || input.branch!="" || input.target!="" || input.message!="" ||
		(input.action!="send_for_review" && input.action!="complete") { return {},domain.domain_error(.Validation_Failed,"invalid workflow action") }
	key, err := owner_action_key(auth.user_id,task_id,input)
	if err.code!=.None do return {},err
	u, started, start_err := begin_uow(svc)
	if !started do return {},start_err
	ended := false
	defer if !ended { _, _ = end_uow(svc,&u,false) }
	repo := svc.chain_lists
	if replay, found, replay_err := owner_action_replay(repo,key); found || replay_err.code!=.None do return replay,replay_err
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
		leaves, leaves_err := external_holder_leaves(svc,claim)
		if leaves_err.code!=.None do return {},leaves_err
		fresh, released, release_err := release_in_uow(svc,&u,claim,actor,EV_SUBMITTED,json_end(&payload),"submitted",submission_bridge=claim.bridge_id,release_claim=leaves)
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

// external_holder_leaves: the holder is an external agent that takes no rework by
// itself. One that joined with a seat pulls it through its waiting claim
// (`lease next`), so it keeps that claim as a bridge agent does.
external_holder_leaves :: proc(svc: ^Service, claim: domain.Task_Lease) -> (bool, domain.Domain_Error) {
	inst, found, err := iface.agent_get_instance(svc.agents,claim.holder_instance_id)
	if !found do return false,err
	defer domain.agent_instance_destroy(&inst)
	if !domain.agent_instance_is_external(inst) do return false,{}
	if svc.agent_service==nil || svc.agent_service.externals==nil do return false,domain.domain_error(.Internal_Error,"external agents are unavailable")
	repo := svc.agent_service.externals
	joined, seat_err := repo.seat_joined(repo.ctx,string(inst.owner_user_id),claim.holder_instance_id)
	return !joined,seat_err
}

// Owner_Action_Input is the body of POST /tasks/{id}/owner-action.
Owner_Action_Input :: struct {
	request_id, action, bridge, branch, target, message: string,
	preview: bool,
}

Owner_Action_Result :: struct {
	ok: bool,
	code, bridge, branch, target: string,
}

owner_action_text_ok :: proc(value: string, max_len: int) -> bool {
	if value=="" || len(value)>max_len do return false
	for ch in value do if ch<0x20 || ch==0x7f do return false
	return true
}

// owner_action_key fingerprints a request so a retry with the same request ID
// replays the first result and a different action under that ID is refused.
owner_action_key :: proc(owner, task: string, input: Owner_Action_Input) -> (domain.Work_Action_Receipt, domain.Domain_Error) {
	if !owner_action_text_ok(task,128) || !owner_action_text_ok(input.request_id,128) {
		return {},domain.domain_error(.Validation_Failed,"ticket and request ID are required")
	}
	data, err := json.marshal(input,allocator=context.temp_allocator)
	if err!=nil do return {},domain.domain_error(.Validation_Failed,"invalid ticket action")
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256,string(data),digest[:])
	return {task=task,owner=owner,request_id=input.request_id,action=input.action,
		fingerprint=string(hex.encode(digest[:],context.temp_allocator))},{}
}

owner_action_replay :: proc(repo: ^iface.Chain_Lists_Repository, key: domain.Work_Action_Receipt) -> (Owner_Action_Result, bool, domain.Domain_Error) {
	old, found, err := repo.action_find(repo.ctx,key)
	if err.code!=.None || !found do return {},found,err
	if old.fingerprint!=key.fingerprint do return {},true,domain.domain_error(.Conflict,"request ID already belongs to a different action")
	code, finished := old.result.?
	if !finished do return {},true,domain.domain_error(.Conflict,"ticket action result is pending or unknown; inspect the ticket before trying again")
	return {ok=code=="",code=code,branch=old.branch,target=old.target},true,{}
}
