package card

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import content "odin_test:hub/service/content"
import taskseal "odin_test:lib/taskseal"

TOPIC_CHANGE_PROVIDER :: "knowledge_topic_change"
// General agent card access is owner-wide. These cards can contain topic
// sections scoped more narrowly, so only the user may see their full payload.
topic_card_owner_auth :: proc(auth: contracts.Auth_Context) -> bool {
	return contracts.is_user_auth(auth) && auth.mcp_grant_id == ""
}

Topic_Card_Operation :: struct {
	op, label: string,
	write: contracts.Topic_Write,
	sealed_key: string,
	preview_header: string `json:"preview_header,omitempty"`,
	previous_header: string `json:"previous_header,omitempty"`,
	section_count: int,
}

propose_topic_change :: proc(s: ^Card_Service, auth: contracts.Auth_Context, w: contracts.Topic_Write, review_text: string, automation_tag := "") -> (contracts.Topic_Write_Result, domain.Domain_Error) {
	automatic := content.recall_completion_bridge_auth(auth) && contracts.topic_key_tag_valid(automation_tag)
	if auth.kind != .Instance_Token && !(auth.kind == .Internal_User && auth.mcp_grant_id != "") && !automatic {
		return {}, domain.domain_error(.Forbidden, "only agents propose knowledge topic changes")
	}
	if !automatic && automation_tag != "" do return {}, domain.domain_error(.Validation_Failed, "invalid automation tag")
	if contracts.topic_archive_action(w.action) {
		if automatic || auth.kind != .Instance_Token || review_text != "" {
			return {}, domain.domain_error(.Forbidden, "only agent instances can propose knowledge topic archiving")
		}
		return propose_topic_archive(s, auth, w)
	}
	if len(w.topic_ids) != 0 || w.sealed_reason != "" || (w.action != "replace" && w.action != "pin" && w.action != "metadata") || w.project_id != "" || w.template_id != "" || w.key_tag != "" || w.sealed_key != "" || w.freshness != "" ||
	   (w.action != "replace" && len(w.sections) != 0) || len(review_text) > contracts.TOPIC_SECTION_LIMIT || !taskseal.is_sealed(review_text) {
		return {}, domain.domain_error(.Validation_Failed, "invalid sealed knowledge topic proposal")
	}
	if e := content.topic_validate_sealed(w.header, w.sections); e.code != .None do return {}, e
	row, err := content.get_topic(s.content, auth, w.topic_id)
	if err.code != .None do return {}, err
	if row.revision != w.expected_revision do return {}, domain.domain_error(.Conflict, "knowledge topic changed; reload and try again")
	ops, enc_err := json.marshal([1]Topic_Card_Operation{{op="topic.change", label="Apply the proposed knowledge topic change", write=w, sealed_key=row.sealed_key}}, allocator = context.temp_allocator)
	if enc_err != nil do return {}, domain.domain_error(.Internal_Error, "could not encode knowledge topic proposal")
	now := platform.clock_now(s.clock)
	id: domain.Card_ID
	if automatic {
		id = domain.Card_ID(strings.concatenate({"crd_ktop_",automation_tag}, context.temp_allocator))
		if existing, found, _ := iface.card_get(s.cards, id); found {
			if existing.owner_user_id != domain.User_ID(auth.user_id) || existing.provider != TOPIC_CHANGE_PROVIDER {
				return {}, domain.domain_error(.Conflict, "topic proposal identity conflict")
			}
			return {topic_id=row.topic_id, revision=row.revision, card_id=string(id)}, {}
		}
	} else {
		id = domain.Card_ID(platform.generate_id(s.ids, "crd_"))
	}
	c := domain.Card{
		card_id=id, owner_user_id=domain.User_ID(auth.user_id), project_id=domain.Project_ID(row.project_id),
		title="Review knowledge topic change", rationale=review_text, kind=domain.CARD_KIND_APPROVAL,
		scope=domain.CARD_SCOPE_PROJECT, provider=TOPIC_CHANGE_PROVIDER, status=domain.CARD_STATUS_PENDING,
		operations_json=string(ops), created_at=now, updated_at=now, confidence=1,
	}
	if _, saved, save_err := iface.card_create(s.cards, c); !saved do return {}, save_err
	notify_card_changed(s, c.owner_user_id, c.kind, c.card_id)
	return {topic_id=row.topic_id, revision=row.revision, card_id=string(id)}, {}
}

propose_topic_archive :: proc(s: ^Card_Service, auth: contracts.Auth_Context, w: contracts.Topic_Write) -> (contracts.Topic_Write_Result, domain.Domain_Error) {
	rows, err := content.topic_archive_targets(s.content, auth, w)
	if err.code != .None do return {}, err
	ops := make([]Topic_Card_Operation, len(rows), context.temp_allocator)
	ids := make([]string, len(rows), context.temp_allocator)
	archive := w.action == "archive"
	label := "Archive knowledge topic" if archive else "Unarchive knowledge topic"
	title := label
	if len(rows) > 1 do title = fmt.tprintf("Archive %d knowledge topics", len(rows))
	project := rows[0].project_id
	for row, i in rows {
		ids[i] = row.topic_id
		if project != row.project_id do project = ""
		ops[i] = {
			op="topic.change", label=label,
			write={action=w.action, topic_id=row.topic_id, expected_revision=row.revision, sealed_reason=w.sealed_reason},
			sealed_key=row.sealed_key, preview_header=row.header,
		}
	}
	raw, enc_err := json.marshal(ops, allocator=context.temp_allocator)
	if enc_err != nil do return {}, domain.domain_error(.Internal_Error, "could not encode knowledge topic proposal")
	now := platform.clock_now(s.clock)
	c := domain.Card{
		card_id=domain.Card_ID(platform.generate_id(s.ids, "crd_")), owner_user_id=domain.User_ID(auth.user_id),
		project_id=domain.Project_ID(project), title=title, rationale=w.sealed_reason, kind=domain.CARD_KIND_APPROVAL,
		scope=domain.CARD_SCOPE_PROJECT, provider=TOPIC_CHANGE_PROVIDER, status=domain.CARD_STATUS_PENDING,
		operations_json=string(raw), created_at=now, updated_at=now, confidence=1,
	}
	if _, saved, save_err := iface.card_create(s.cards, c); !saved do return {}, save_err
	notify_card_changed(s, c.owner_user_id, c.kind, c.card_id)
	return {topic_id=ids[0], revision=rows[0].revision, topic_ids=ids if len(ids)>1 else nil, card_id=string(c.card_id)}, {}
}

propose_topic_batch :: proc(s: ^Card_Service, auth: contracts.Auth_Context, batch: contracts.Topic_Batch_Write) -> (contracts.Topic_Batch_Result, domain.Domain_Error) {
	if auth.kind != .Instance_Token {
		return {}, domain.domain_error(.Forbidden, "only agent instances can propose knowledge topic batches")
	}
	targets, err := content.topic_batch_targets(s.content, auth, batch)
	if err.code != .None do return {}, err
	ops := make([]Topic_Card_Operation, len(targets), context.temp_allocator)
	project := targets[0].current.project_id
	for target, i in targets {
		w := batch.writes[i]
		if target.current.project_id != project do project = ""
		ops[i] = {
			op="topic.batch-change", write=w, sealed_key=target.current.sealed_key,
			previous_header=target.current.header if w.action != "create" else "",
			section_count=target.section_count,
		}
	}
	raw, enc_err := json.marshal(ops, allocator=context.temp_allocator)
	if enc_err != nil do return {}, domain.domain_error(.Internal_Error, "could not encode knowledge topic batch")
	now := platform.clock_now(s.clock)
	c := domain.Card{
		card_id=domain.Card_ID(platform.generate_id(s.ids, "crd_")), owner_user_id=domain.User_ID(auth.user_id),
		project_id=domain.Project_ID(project), title="Review change to a knowledge topic" if len(ops) == 1 else fmt.tprintf("Review changes to %d knowledge topics", len(ops)),
		rationale=batch.sealed_reason, kind=domain.CARD_KIND_APPROVAL, scope=domain.CARD_SCOPE_PROJECT,
		provider=TOPIC_CHANGE_PROVIDER, status=domain.CARD_STATUS_PENDING,
		operations_json=string(raw), created_at=now, updated_at=now, confidence=1,
	}
	if _, saved, save_err := iface.card_create(s.cards, c); !saved do return {}, save_err
	notify_card_changed(s, c.owner_user_id, c.kind, c.card_id)
	return {card_id=string(c.card_id)}, {}
}

@(private="file")
apply_topic_card_operations :: proc(s: ^Card_Service, uow: ^iface.Unit_Of_Work, auth: contracts.Auth_Context, c: domain.Card) -> domain.Domain_Error {
	ops: []Topic_Card_Operation
	invalid := domain.domain_error(.Validation_Failed, "invalid knowledge topic proposal")
	if json.unmarshal_string(c.operations_json, &ops, allocator=context.temp_allocator) != nil || len(ops) == 0 do return invalid
	if ops[0].op == "topic.batch-change" {
		if len(ops) > contracts.TOPIC_BATCH_LIMIT do return invalid
		writes := make([]contracts.Topic_Write, len(ops), context.temp_allocator)
		for op, i in ops {
			if op.op != "topic.batch-change" do return invalid
			writes[i] = op.write
		}
		_, err := content.topic_batch_apply_in_uow(s.content, uow, auth, {writes, c.rationale})
		return err
	}
	if len(ops) > contracts.TOPIC_ARCHIVE_BATCH_LIMIT do return invalid
	action := ops[0].write.action
	for op in ops {
		if op.op != "topic.change" || op.write.action != action || (len(ops) > 1 && action != "archive") ||
		   op.write.topic_id == "" || len(op.write.topic_ids) != 0 {
			return invalid
		}
		apply_err: domain.Domain_Error
		if contracts.topic_archive_action(action) {
			_, apply_err = content.topic_archive_in_uow(s.content, uow, auth, op.write)
		} else {
			_, apply_err = content.topic_apply(s.content, auth, op.write)
		}
		if apply_err.code != .None do return apply_err
	}
	return {}
}

// Commit topic update and consume the proposal together. Neither accepted
// nor rejected cards retain a copy of the candidate topic.
decide_topic_change :: proc(s: ^Card_Service, auth: contracts.Auth_Context, id: domain.Card_ID, accept: bool) -> (domain.Card, bool, domain.Domain_Error) {
	if !topic_card_owner_auth(auth) do return {}, false, domain.domain_error(.Forbidden, "only the user can decide a knowledge topic change")
	uow, opened, err := iface.unit_of_work_begin(s.uow_factory)
	if !opened do return {}, false, err
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)
	c, ok, lookup_err := iface.card_get(s.cards, id)
	if !ok do return {}, false, lookup_err
	if c.owner_user_id != domain.User_ID(auth.user_id) || c.provider != TOPIC_CHANGE_PROVIDER {
		return {}, false, domain.domain_error(.Not_Found, "knowledge topic proposal not found")
	}
	if c.status != domain.CARD_STATUS_PENDING do return {}, false, domain.domain_error(.Conflict, "knowledge topic proposal is no longer pending")
	if accept {
		if apply_err := apply_topic_card_operations(s, &uow, auth, c); apply_err.code != .None do return {}, false, apply_err
	}
	c.status = domain.CARD_STATUS_ACCEPTED if accept else domain.CARD_STATUS_REJECTED
	c.updated_at = platform.clock_now(s.clock)
	c.operations_json = "[]"
	c.rationale = ""
	saved, written, save_err := iface.card_update(s.cards, c)
	if !written do return {}, false, save_err
	committed, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	if !committed do return {}, false, commit_err
	notify_card_changed(s, c.owner_user_id, c.kind, id)
	return saved, true, {}
}
