package content

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import taskseal "odin_test:lib/taskseal"

// Normalize a lifecycle request before either applying it or preparing its
// revision-bound approval. IDs and scope are Hub routing metadata, not prose.
topic_archive_targets :: proc(s: ^Content_Service, auth: contracts.Auth_Context, w: contracts.Topic_Write) -> ([]contracts.Topic_Sealed, domain.Domain_Error) {
	if !contracts.topic_archive_action(w.action) || w.project_id != "" || w.template_id != "" ||
	   w.key_tag != "" || w.sealed_key != "" || w.freshness != "" || w.header != "" || len(w.sections) != 0 ||
	   len(w.sealed_reason) > contracts.TOPIC_REASON_LIMIT || (w.sealed_reason != "" && !taskseal.is_sealed(w.sealed_reason)) {
		return nil, domain.domain_error(.Validation_Failed, "invalid knowledge topic archive request")
	}
	ids := w.topic_ids
	if w.topic_id != "" {
		if len(ids) != 0 || w.expected_revision <= 0 do return nil, domain.domain_error(.Validation_Failed, "a single topic mutation requires its expected revision")
		ids = {w.topic_id}
	} else if w.expected_revision != 0 {
		return nil, domain.domain_error(.Validation_Failed, "unexpected topic revision for ID list")
	}
	archived := w.action == "archive"
	if !contracts.topic_archive_ids_valid(ids, archived) do return nil, domain.domain_error(.Validation_Failed, "invalid knowledge topic archive IDs")
	viewer, auth_err := topic_viewer(s, auth)
	if auth_err.code != .None do return nil, auth_err
	rows := make([]contracts.Topic_Sealed, len(ids), context.temp_allocator)
	for id, i in ids {
		row, err := topic_read(s.content, viewer, id)
		if err.code != .None do return nil, err
		if row.archived == archived || (w.expected_revision != 0 && row.revision != w.expected_revision) {
			return nil, domain.domain_error(.Conflict, "knowledge topic archive state or revision changed; reload and try again")
		}
		rows[i] = row
	}
	return rows, {}
}

// The caller owns the unit of work, so a batch (including card consumption)
// commits or rolls back as a whole.
topic_archive_in_uow :: proc(s: ^Content_Service, uow: ^iface.Unit_Of_Work, auth: contracts.Auth_Context, w: contracts.Topic_Write) -> (contracts.Topic_Write_Result, domain.Domain_Error) {
	if !contracts.is_user_auth(auth) || auth.mcp_grant_id != "" {
		return {}, domain.domain_error(.Forbidden, "archiving or restoring knowledge topics requires user approval")
	}
	if uow.repos == nil do return {}, domain.domain_error(.Internal_Error, "knowledge topic archive requires transactional storage")
	local := s^
	local.content = &uow.repos.content
	rows, err := topic_archive_targets(&local, auth, w)
	if err.code != .None do return {}, err
	ids := make([]string, len(rows), context.temp_allocator)
	repo := local.content
	for row, i in rows {
		write_err := repo.set_topic_archived(repo.ctx, domain.User_ID(auth.user_id), row.topic_id, row.revision, w.action == "archive", w.sealed_reason)
		if write_err.code != .None do return {}, write_err
		ids[i] = row.topic_id
	}
	return {topic_id=ids[0], revision=rows[0].revision+1, topic_ids=ids if len(ids)>1 else nil}, {}
}

topic_archive :: proc(s: ^Content_Service, auth: contracts.Auth_Context, w: contracts.Topic_Write) -> (contracts.Topic_Write_Result, domain.Domain_Error) {
	uow, begun, begin_err := iface.unit_of_work_begin(s.uow_factory)
	if !begun do return {}, begin_err
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)
	result, err := topic_archive_in_uow(s, &uow, auth, w)
	if err.code != .None do return {}, err
	committed, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	if !committed do return {}, commit_err
	return result, {}
}
