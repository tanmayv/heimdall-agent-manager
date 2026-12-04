package content

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import ownership "odin_test:hub/service/ownership"
import platform "odin_test:hub/platform"

memory_supersede_target :: proc(repo: ^iface.Content_Repository, owner: domain.User_ID, id: string) -> (domain.Memory, domain.Domain_Error) {
	m, found, err := iface.content_get_memory(repo, id)
	if !found && err.code != .Not_Found do return {}, err
	if !found || m.owner_user_id != owner || owner == "system" do return {}, domain.domain_error(.Not_Found, "replacement target not found")
	if m.status != "active" do return {}, domain.domain_error(.Conflict, "replacement target is no longer active")
	return m, {}
}

// Restore reverses archive only, not supersession: an archived superseded
// memory returns to the audit-only superseded state.
restore_memory :: proc(s: ^Content_Service, auth: contracts.Auth_Context, id: string) -> (domain.Memory, bool, domain.Domain_Error) {
	if !contracts.is_user_auth(auth) do return {}, false, domain.domain_error(.Forbidden, "only the user can restore memories")
	m, found, err := iface.content_get_memory(s.content, id)
	if !found do return {}, false, err
	if ok, e := ownership.require_owner(auth, m.owner_user_id); !ok do return {}, false, e
	if m.status != "archived" do return {}, false, domain.domain_error(.Conflict, "memory is not restorable")
	m.status = m.archived_from if m.archived_from != "" else "active"
	m.archived_from = ""
	m.updated_at = platform.clock_now(s.clock)
	return save_memory(s, m, auth, expected_status = "archived")
}

record_memory_usage :: proc(s: ^Content_Service, auth: contracts.Auth_Context, report: contracts.Memory_Usage_Report) -> domain.Domain_Error {
	if auth.kind != .Bridge_Token || auth.user_id == "" || auth.user_id == "system" do return domain.domain_error(.Forbidden, "bridge authentication is required")
	if len(report.deltas) < 1 || len(report.deltas) > contracts.MEMORY_USAGE_BATCH_MAX do return domain.domain_error(.Validation_Failed, "invalid memory usage batch size")
	for d in report.deltas {
		if !contracts.memory_usage_id_valid(d.memory_id) || d.delivered < 0 || d.delivered > 256 ||
		   d.retrieved < 0 || d.retrieved > 256 || d.cited < 0 || d.cited > 256 ||
		   d.delivered + d.retrieved + d.cited == 0 {
			return domain.domain_error(.Validation_Failed, "invalid memory usage delta")
		}
	}
	uow, ok, e := iface.unit_of_work_begin(s.uow_factory)
	if !ok do return e
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)
	repo := &uow.repos.content
	if repo.record_memory_usage == nil do return domain.domain_error(.Internal_Error, "memory usage repository unavailable")
	if err := repo.record_memory_usage(repo.ctx, domain.User_ID(auth.user_id), report.deltas, platform.clock_now(s.clock)); err.code != .None do return err
	_, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	return commit_err
}
