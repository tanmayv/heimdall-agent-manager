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
	context.allocator = context.temp_allocator
	// Validate and check for a matching single-target card under the same
	// write lock as creation, so concurrent proposers cannot both insert.
	uow, opened, begin_err := iface.unit_of_work_begin(s.uow_factory)
	if !opened do return {}, begin_err
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)
	local_content := s.content^
	local_content.content = &uow.repos.content
	rows, err := content.topic_archive_targets(&local_content, auth, w)
	if err.code != .None do return {}, err
	owner := domain.User_ID(auth.user_id)
	if w.action == "archive" && len(rows) == 1 {
		pending, list_err := iface.card_list_pending(s.cards, owner, TOPIC_CHANGE_PROVIDER)
		if list_err.code != .None do return {}, list_err
		for c in pending {
			existing, decoded := decode_topic_card(c)
			if !decoded || len(existing) != 1 do continue
			prior := existing[0].write
			// Vault envelopes are randomized. Identity is the operation
			// the user would approve, not the ciphertext of its reason.
			if prior.action == w.action && prior.topic_id == rows[0].topic_id && prior.expected_revision == rows[0].revision {
				return {topic_id=rows[0].topic_id, revision=rows[0].revision, card_id=string(c.card_id)}, {}
			}
		}
	}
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
		card_id=domain.Card_ID(platform.generate_id(s.ids, "crd_")), owner_user_id=owner,
		project_id=domain.Project_ID(project), title=title, rationale=w.sealed_reason, kind=domain.CARD_KIND_APPROVAL,
		scope=domain.CARD_SCOPE_PROJECT, provider=TOPIC_CHANGE_PROVIDER, status=domain.CARD_STATUS_PENDING,
		operations_json=string(raw), created_at=now, updated_at=now, confidence=1,
	}
	if _, saved, save_err := iface.card_create(s.cards, c); !saved do return {}, save_err
	committed, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	if !committed do return {}, commit_err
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

decode_topic_card :: proc(c: domain.Card) -> ([]Topic_Card_Operation, bool) {
	ops: []Topic_Card_Operation
	if json.unmarshal_string(c.operations_json, &ops, allocator=context.temp_allocator) != nil || len(ops) == 0 do return nil, false
	if ops[0].op == "topic.batch-change" {
		if len(ops) > contracts.TOPIC_BATCH_LIMIT do return nil, false
		for op in ops do if op.op != "topic.batch-change" do return nil, false
		return ops, true
	}
	if len(ops) > contracts.TOPIC_ARCHIVE_BATCH_LIMIT do return nil, false
	action := ops[0].write.action
	for op in ops {
		if op.op != "topic.change" || op.write.action != action || (len(ops) > 1 && action != "archive") ||
		   op.write.topic_id == "" || len(op.write.topic_ids) != 0 { return nil, false }
	}
	return ops, true
}

topic_card_stale :: proc(s: ^content.Content_Service, auth: contracts.Auth_Context, ops: []Topic_Card_Operation) -> (bool, domain.Domain_Error) {
	for op in ops {
		w := op.write
		row, err := content.get_topic(s, auth, w.topic_id, include_archived=true)
		if err.code == .Not_Found do return true, {}
		if err.code != .None do return false, err
		if row.revision != w.expected_revision || row.archived != (w.action == "unarchive") do return true, {}
	}
	return false, {}
}

settled_topic_card :: proc(s: ^Card_Service, c: domain.Card, status: string) -> domain.Card {
	next := c
	next.status = status
	next.updated_at = platform.clock_now(s.clock)
	next.operations_json = "[]"
	next.rationale = ""
	return next
}

topic_card_stale_error :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Conflict, "This proposal was removed because a knowledge topic changed.")
}

// Sweep only live topic proposals before reading the deck/counts. A topic
// revision only increases, so a stale snapshot cannot become valid again.
// The status compare-and-set keeps a concurrent explicit decision intact.
retire_stale_topic_cards :: proc(s: ^Card_Service, auth: contracts.Auth_Context) -> domain.Domain_Error {
	if !topic_card_owner_auth(auth) || s.content == nil || s.attention_repo == nil || s.cards == nil do return {}
	context.allocator = context.temp_allocator
	owner := domain.User_ID(auth.user_id)
	cards, list_err := iface.card_list_stale_topic_proposals(s.cards, owner)
	if list_err.code != .None do return list_err
	for c in cards {
		ops, decoded := decode_topic_card(c)
		// Batch cards remain available to report every stale entry on approval.
		// Invalid payloads remain explicitly rejectable.
		if !decoded || ops[0].op != "topic.change" do continue
		next := settled_topic_card(s, c, domain.CARD_STATUS_RESOLVED)
		changed, write_err := iface.attention_card_compare_and_set(s.attention_repo, next, c.status, c.source_marker)
		if write_err.code != .None do return write_err
		if changed do notify_card_changed(s, owner, c.kind, c.card_id)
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
	if c.status == domain.CARD_STATUS_RESOLVED {
		if accept do return {}, false, topic_card_stale_error()
		return c, true, {} // already off the deck; do not overwrite the audit status
	}
	if c.status != domain.CARD_STATUS_PENDING do return {}, false, domain.domain_error(.Conflict, "knowledge topic proposal is no longer pending")
	stale := false
	status := domain.CARD_STATUS_ACCEPTED if accept else domain.CARD_STATUS_REJECTED
	if accept {
		ops, decoded := decode_topic_card(c)
		if !decoded do return {}, false, domain.domain_error(.Validation_Failed, "invalid knowledge topic proposal")
		if ops[0].op == "topic.batch-change" {
			writes := make([]contracts.Topic_Write, len(ops), context.temp_allocator)
			for op, i in ops do writes[i] = op.write
			_, apply_err := content.topic_batch_apply_in_uow(s.content, &uow, auth, {writes, c.rationale})
			if apply_err.code != .None do return {}, false, apply_err
		} else {
			local_content := s.content^
			local_content.content = &uow.repos.content
			guard_stale, guard_err := topic_card_stale(&local_content, auth, ops)
			if guard_err.code != .None do return {}, false, guard_err
			stale = guard_stale
			if stale {
				status = domain.CARD_STATUS_RESOLVED
			} else {
				// Preflight every target before applying any of the batch.
				for op in ops {
					apply_err: domain.Domain_Error
					if contracts.topic_archive_action(op.write.action) {
						_, apply_err = content.topic_archive_in_uow(s.content, &uow, auth, op.write)
					} else {
						_, apply_err = content.topic_apply(&local_content, auth, op.write)
					}
					if apply_err.code != .None do return {}, false, apply_err
				}
			}
		}
	}
	c = settled_topic_card(s, c, status)
	saved, written, save_err := iface.card_update(s.cards, c)
	if !written do return {}, false, save_err
	committed, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	if !committed do return {}, false, commit_err
	notify_card_changed(s, c.owner_user_id, c.kind, id)
	if stale do return {}, false, topic_card_stale_error()
	return saved, true, {}
}
