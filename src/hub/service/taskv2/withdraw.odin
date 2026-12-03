package taskv2

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

lease_withdraw :: proc(svc: ^Service, auth: contracts.Auth_Context, input: contracts.Lease_Withdraw_Input) -> (Lease_Next_Result, bool, domain.Domain_Error) {
	u, ok, err := begin_uow(svc)
	if !ok do return {}, false, err
	result, withdrawn, withdraw_err := lease_withdraw_in_uow(svc, &u, auth, input)
	_, commit_err := end_uow(svc, &u, withdrawn)
	if !withdrawn do return {}, false, withdraw_err
	return result, commit_err.code == .None, commit_err
}

@(private = "file")
lease_withdraw_in_uow :: proc(svc: ^Service, u: ^Uow, auth: contracts.Auth_Context, input: contracts.Lease_Withdraw_Input) -> (Lease_Next_Result, bool, domain.Domain_Error) {
	tid, reason := strings.trim_space(input.task_id), strings.trim_space(input.reason)
	if tid == "" || reason == "" do return {}, false, domain.domain_error(.Validation_Failed, "task_id and reason are required")
	if err := domain.validate_capped_text("reason", reason, 4096); err.code != .None do return {}, false, err
	inst, authenticated, auth_err := instance_from_auth(svc, auth)
	if !authenticated do return {}, false, auth_err
	defer domain.agent_instance_destroy(&inst)
	task, found, read_err := iface.taskchain_get_task(svc.repo, domain.Task_ID(tid))
	if read_err.code != .None && read_err.code != .Not_Found do return {}, false, read_err
	if !found || task.owner_user_id != inst.owner_user_id do return {}, false, domain.domain_error(.Not_Found, "task not found")
	if task.state != .In_Review || task.kind == .Gate do return {}, false, domain.domain_error(.Conflict, "task has no work submission awaiting review")

	events, event_err := iface.taskchain_list_events_by_task(svc.repo, task.task_id, task.owner_user_id)
	if event_err.code != .None do return {}, false, event_err
	submission := requirements_submission(events, task.attempt_no)
	if submission.event_id == 0 || submission.author_instance_id != inst.agent_instance_id {
		return {}, false, domain.domain_error(.Forbidden, "only the instance that submitted this attempt may withdraw it")
	}
	// Serialize with both agent and user verdicts. Any verdict counts, even if
	// it only satisfied one reviewer and the task is still in_review.
	reviews, review_err := iface.taskchain_list_reviews_by_task(svc.repo, task.task_id, task.owner_user_id)
	if review_err.code != .None do return {}, false, review_err
	for review in reviews {
		if review.attempt_no == task.attempt_no do return {}, false, domain.domain_error(.Conflict, "a verdict has already been posted for this submission")
	}

	chain, has_chain, chain_err := iface.taskchain_get_chain(svc.repo, task.chain_id)
	if !has_chain do return {}, false, chain_err
	claims, claim_err := iface.taskchain_list_leases_by_task(svc.repo, task.task_id)
	if claim_err.code != .None do return {}, false, claim_err
	for claim in claims {
		if claim.kind == domain.LEASE_KIND_REVIEW && !release_review_to_grace_in_uow(svc, u, claim) {
			return {}, false, domain.domain_error(.Conflict, "could not release a pending reviewer claim")
		}
	}
	attempts, attempt_err := iface.taskchain_list_attempts_by_task(svc.repo, task.task_id, task.owner_user_id)
	if attempt_err.code != .None do return {}, false, attempt_err
	for a in attempts {
		if a.attempt_no != task.attempt_no do continue
		attempt := a
		attempt.outcome = "withdrawn"
		if _, saved, save_err := iface.taskchain_save_attempt(svc.repo, attempt); !saved do return {}, false, save_err
		break
	}
	payload := json_begin()
	json_int(&payload, "attempt_no", i64(task.attempt_no))
	json_str(&payload, "reason", reason)
	actor := Actor{kind = ACTOR_AGENT, id = inst.agent_instance_id}
	ready, _, recorded, record_err := record_event(svc, u, task, actor, EV_SUBMISSION_WITHDRAWN, json_end(&payload))
	if !recorded do return {}, false, record_err
	if ready.state != .Ready do return {}, false, domain.domain_error(.Conflict, "task cannot resume work while held or blocked")

	// Grant before matching. A failed grant rolls back the withdrawal as well,
	// including the reviewer claims, old attempt outcome and review request.
	lease, fresh, granted, grant_err := grant_inline_task_for_instance(svc, u, chain, inst, task.task_id, .Lease_Next, resume_author = true)
	if !granted do return {}, false, grant_err
	if err := attention_record_withdrawal(svc, u, task, inst.agent_instance_id); err.code != .None do return {}, false, err
	if ok, err := after_chain_change(svc, u, task.chain_id, task.owner_user_id, .Lease_Released); !ok do return {}, false, err
	if err := requirements_present(svc, fresh, lease); err.code != .None do return {}, false, err
	return Lease_Next_Result{
		status = "granted", task = fresh, lease = lease,
		pack_json = build_pack_json(svc, chain, fresh, lease, inst), pack_version = pack_version_for(svc, fresh, lease),
	}, true, {}
}
