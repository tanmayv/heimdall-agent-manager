package card

import "core:encoding/json"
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
}

propose_topic_change :: proc(s: ^Card_Service, auth: contracts.Auth_Context, w: contracts.Topic_Write, review_text: string, automation_tag := "") -> (contracts.Topic_Write_Result, domain.Domain_Error) {
	automatic := content.recall_completion_bridge_auth(auth) && contracts.topic_key_tag_valid(automation_tag)
	if auth.kind != .Instance_Token && !(auth.kind == .Internal_User && auth.mcp_grant_id != "") && !automatic {
		return {}, domain.domain_error(.Forbidden, "only agents propose knowledge topic changes")
	}
	if !automatic && automation_tag != "" do return {}, domain.domain_error(.Validation_Failed, "invalid automation tag")
	if (w.action != "replace" && w.action != "pin" && w.action != "metadata") || w.project_id != "" || w.template_id != "" || w.key_tag != "" || w.sealed_key != "" || w.freshness != "" ||
	   (w.action != "replace" && len(w.sections) != 0) || len(review_text) > contracts.TOPIC_SECTION_LIMIT || !taskseal.is_sealed(review_text) {
		return {}, domain.domain_error(.Validation_Failed, "invalid sealed knowledge topic proposal")
	}
	if e := content.topic_validate_sealed(w.header, w.sections); e.code != .None do return {}, e
	row, err := content.get_topic(s.content, auth, w.topic_id)
	if err.code != .None do return {}, err
	if row.revision != w.expected_revision do return {}, domain.domain_error(.Conflict, "knowledge topic changed; reload and try again")
	ops, enc_err := json.marshal([1]Topic_Card_Operation{{"topic.change", "Apply the proposed knowledge topic change", w, row.sealed_key}}, allocator = context.temp_allocator)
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
		ops: []Topic_Card_Operation
		if json.unmarshal_string(c.operations_json, &ops, allocator=context.temp_allocator) != nil ||
		   len(ops) != 1 || ops[0].op != "topic.change" {
			return {}, false, domain.domain_error(.Validation_Failed, "invalid knowledge topic proposal")
		}
		if _, apply_err := content.topic_apply(s.content, auth, ops[0].write); apply_err.code != .None do return {}, false, apply_err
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
