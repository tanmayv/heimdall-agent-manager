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

// Stores the sealed digest once per completion. Chain completion no longer
// proposes memories; proposals sent by older Bridges are not decoded at all.
recall_completion_save :: proc(s: ^Content_Service, auth: contracts.Auth_Context, input: contracts.Recall_Completion_Write) -> domain.Domain_Error {
	if !recall_completion_bridge_auth(auth) do return domain.domain_error(.Forbidden, "bridge authentication is required")
	if input.completion_id < 1 || !recall_completion_envelope(input.digest, contracts.Recall_Completion_Max_Plain_Digest) {
		return domain.domain_error(.Validation_Failed, "invalid sealed chain digest")
	}
	uow, begun, err := iface.unit_of_work_begin(s.uow_factory)
	if !begun do return err
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)
	repo := &uow.repos.taskchains
	if repo.recall_completion_insert == nil do return domain.domain_error(.Internal_Error, "completion repository is not configured")
	inserted, _, project, insert_err := repo.recall_completion_insert(repo.ctx, domain.User_ID(auth.user_id), input.completion_id, input.digest)
	if insert_err.code != .None || !inserted do return insert_err
	if project != input.project_id {
		return domain.domain_error(.Conflict, "chain project changed; refresh completion inputs")
	}
	_, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	return commit_err
}
