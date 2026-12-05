package content

import "core:encoding/json"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import taskseal "odin_test:lib/taskseal"

Topic_Batch_Target :: struct {
	current: contracts.Topic_Sealed,
	section_count: int,
}

@(private="file")
topic_batch_item_error :: proc(index: int, w: contracts.Topic_Write, err: domain.Domain_Error, current_revision: i64 = 0) -> contracts.Topic_Batch_Item_Error {
	return {
		index=index, topic_id=w.topic_id if contracts.topic_id_valid(w.topic_id) else "",
		code=domain.error_code_string(err.code), message=err.message,
		expected_revision=w.expected_revision if w.expected_revision > 0 else 0, current_revision=current_revision,
	}
}

@(private="file")
topic_batch_error :: proc(code: domain.Error_Code, topics: []contracts.Topic_Batch_Item_Error) -> domain.Domain_Error {
	raw, _ := json.marshal(contracts.Topic_Batch_Error_Details{kind="knowledge_topic_batch", topics=topics}, allocator=context.temp_allocator)
	return domain.domain_error(code, "No knowledge topic changes were applied. Review the topic errors and try again.", string(raw))
}

// Collect every stale revision before writing anything. Run again inside
// the approval transaction so proposal-time reads do not authorize a write.
topic_batch_targets :: proc(s: ^Content_Service, auth: contracts.Auth_Context, batch: contracts.Topic_Batch_Write) -> ([]Topic_Batch_Target, domain.Domain_Error) {
	if len(batch.writes) == 0 || len(batch.writes) > contracts.TOPIC_BATCH_LIMIT ||
	   len(batch.sealed_reason) > contracts.TOPIC_REASON_LIMIT ||
	   (batch.sealed_reason != "" && !taskseal.is_sealed(batch.sealed_reason)) {
		return nil, domain.domain_error(.Validation_Failed, "invalid sealed knowledge topic batch")
	}
	viewer, auth_err := topic_viewer(s, auth)
	if auth_err.code != .None do return nil, auth_err
	targets := make([]Topic_Batch_Target, len(batch.writes), context.temp_allocator)
	errors := make([dynamic]contracts.Topic_Batch_Item_Error, context.temp_allocator)
	code: domain.Error_Code
	for w, i in batch.writes {
		err: domain.Domain_Error
		revision: i64
		switch w.action {
		case "create":
			target, prepare_err := topic_prepare_create(s, viewer, w)
			err = prepare_err
			if err.code == .None {
				targets[i] = {current=target, section_count=len(w.sections)}
				for prior in batch.writes[:i] {
					if prior.action == "create" && prior.key_tag == w.key_tag && prior.project_id == w.project_id && prior.template_id == w.template_id {
						err = domain.domain_error(.Validation_Failed, "duplicate scoped topic key in batch")
						break
					}
				}
			}
		case "replace", "metadata":
			if !contracts.topic_id_valid(w.topic_id) || w.expected_revision <= 0 || len(w.topic_ids) != 0 || w.sealed_reason != "" ||
			   w.project_id != "" || w.template_id != "" || w.key_tag != "" || w.sealed_key != "" || w.freshness != "" ||
			   (w.action == "metadata" && len(w.sections) != 0) {
				err = domain.domain_error(.Validation_Failed, "invalid sealed topic edit")
				break
			}
			for prior in batch.writes[:i] {
				if prior.topic_id == w.topic_id {
					err = domain.domain_error(.Validation_Failed, "duplicate topic ID in batch")
					break
				}
			}
			if err.code != .None do break
			err = topic_validate_sealed(w.header, w.sections)
			if err.code != .None do break
			row, read_err := topic_read(s.content, viewer, w.topic_id)
			err = read_err
			if err.code != .None do break
			if row.archived || row.revision != w.expected_revision {
				revision = row.revision
				err = domain.domain_error(.Conflict, "topic is archived or its revision changed")
				break
			}
			targets[i] = {current=row, section_count=len(row.sections) if w.action == "metadata" else len(w.sections)}
		case:
			err = domain.domain_error(.Validation_Failed, "topic batch entries must create, replace, or update metadata")
		}
		if err.code != .None {
			if code == .None || err.code == .Internal_Error || (err.code == .Conflict && code != .Internal_Error) do code = err.code
			append(&errors, topic_batch_item_error(i, w, err, revision))
		}
	}
	if len(errors) != 0 do return nil, topic_batch_error(code, errors[:])
	return targets, {}
}

topic_batch_apply_in_uow :: proc(s: ^Content_Service, uow: ^iface.Unit_Of_Work, auth: contracts.Auth_Context, batch: contracts.Topic_Batch_Write) -> (contracts.Topic_Batch_Result, domain.Domain_Error) {
	if !contracts.is_user_auth(auth) || auth.mcp_grant_id != "" {
		return {}, domain.domain_error(.Forbidden, "knowledge topic batches require user approval")
	}
	if uow.repos == nil do return {}, domain.domain_error(.Internal_Error, "knowledge topic batches require transactional storage")
	local := s^
	local.content = &uow.repos.content
	if _, err := topic_batch_targets(&local, auth, batch); err.code != .None do return {}, err
	results := make([]contracts.Topic_Write_Result, len(batch.writes), context.temp_allocator)
	for w, i in batch.writes {
		result: contracts.Topic_Write_Result
		err: domain.Domain_Error
		if w.action == "create" {
			result, err = create_topic(&local, auth, w)
		} else {
			result, err = topic_apply(&local, auth, w)
		}
		if err.code != .None do return {}, topic_batch_error(err.code, {topic_batch_item_error(i, w, err)})
		results[i] = result
	}
	return {results=results}, {}
}

topic_batch_apply :: proc(s: ^Content_Service, auth: contracts.Auth_Context, batch: contracts.Topic_Batch_Write) -> (contracts.Topic_Batch_Result, domain.Domain_Error) {
	uow, begun, err := iface.unit_of_work_begin(s.uow_factory)
	if !begun do return {}, err
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)
	result, apply_err := topic_batch_apply_in_uow(s, &uow, auth, batch)
	if apply_err.code != .None do return {}, apply_err
	committed, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	if !committed do return {}, commit_err
	return result, {}
}
