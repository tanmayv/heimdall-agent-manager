package content

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import vault "odin_test:lib/vault"

recall_completion_bridge_auth :: proc(auth: contracts.Auth_Context) -> bool {
	return auth.kind == .Bridge_Token && auth.user_id != "" && auth.user_id != "system" && auth.bridge_id != ""
}

recall_completion_pending :: proc(s: ^Content_Service, auth: contracts.Auth_Context, after: i64 = 0) -> ([]contracts.Recall_Completion_Source, domain.Domain_Error) {
	if !recall_completion_bridge_auth(auth) do return nil, domain.domain_error(.Forbidden, "bridge authentication is required")
	if s.taskchains == nil || s.taskchains.recall_completion_pending == nil do return nil, domain.domain_error(.Internal_Error, "completion repository is not configured")
	return s.taskchains.recall_completion_pending(s.taskchains.ctx, domain.User_ID(auth.user_id), auth.bridge_id, after)
}

recall_completion_envelope :: proc(value: string, max_plain: int) -> bool {
	if len(value) == 0 || len(value) > 2*max_plain+256 do return false
	_, _, raw, parsed := vault.envelope_parse(value, context.temp_allocator)
	if parsed != .Ok do return false
	delete(raw, context.temp_allocator)
	return true
}

// One transaction is both the idempotency point and the approval boundary.
// No retry can recreate proposals, even after a rejection or lost response.
recall_completion_save :: proc(s: ^Content_Service, auth: contracts.Auth_Context, input: contracts.Recall_Completion_Write) -> domain.Domain_Error {
	if !recall_completion_bridge_auth(auth) do return domain.domain_error(.Forbidden, "bridge authentication is required")
	if input.completion_id < 1 || input.memory_revision < 0 || len(input.proposals) > contracts.Recall_Completion_Max_Proposals ||
	   !recall_completion_envelope(input.digest, contracts.Recall_Completion_Max_Plain_Digest) {
		return domain.domain_error(.Validation_Failed, "invalid sealed chain digest")
	}
	for p in input.proposals {
		if !recall_completion_envelope(p.title, 120) || !recall_completion_envelope(p.body, 1000) ||
		   !recall_completion_envelope(p.evidence, 1024) ||
		   (p.supersedes != "" && !contracts.memory_usage_id_valid(p.supersedes)) {
			return domain.domain_error(.Validation_Failed, "invalid sealed chain memory proposal")
		}
	}
	uow, begun, err := iface.unit_of_work_begin(s.uow_factory)
	if !begun do return err
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)
	owner := domain.User_ID(auth.user_id)
	repo := &uow.repos.taskchains
	if repo.recall_completion_insert == nil do return domain.domain_error(.Internal_Error, "completion repository is not configured")
	inserted, chain, project, insert_err := repo.recall_completion_insert(repo.ctx, owner, input.completion_id, input.digest, input.memory_revision)
	if insert_err.code != .None || !inserted do return insert_err
	if project != input.project_id {
		return domain.domain_error(.Conflict, "chain project changed; refresh completion inputs")
	}
	if project != "" && project_owned(s, owner, domain.Project_ID(project)) {
		for p in input.proposals {
			target_id := p.supersedes
			if target_id != "" {
				target, target_err := memory_supersede_target(&uow.repos.content, owner, target_id)
				if target_err.code != .None || len(target.project_ids) != 1 || string(target.project_ids[0]) != project ||
				   len(target.agent_ids) + len(target.template_ids) + len(target.bridge_ids) != 0 {
					target_id = ""
				}
			}
			memory, saved, save_err := create_memory(s, auth, {
				body=p.body, title=p.title, evidence=p.evidence, type=.Fact, status="pending",
				project_ids={domain.Project_ID(project)}, proposed_in_chain_id=chain, supersedes=target_id,
			})
			if !saved do return save_err
			if link_err := repo.recall_completion_link_proposal(repo.ctx, input.completion_id, memory.memory_id); link_err.code != .None do return link_err
		}
	}
	_, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	return commit_err
}

recall_completion_memory_page :: proc(s: ^Content_Service, auth: contracts.Auth_Context, id, revision: i64, after: string) -> (contracts.Recall_Completion_Memory_Page, domain.Domain_Error) {
	if !recall_completion_bridge_auth(auth) do return {},domain.domain_error(.Forbidden,"bridge authentication is required")
	if s.taskchains==nil || s.taskchains.recall_completion_memories==nil do return {},domain.domain_error(.Internal_Error,"completion repository is not configured")
	return s.taskchains.recall_completion_memories(s.taskchains.ctx,domain.User_ID(auth.user_id),id,revision,after)
}
