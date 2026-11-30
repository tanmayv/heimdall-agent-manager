package card

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import taskv2 "odin_test:hub/service/taskv2"

@(private = "file")
BLOCK_HEAD :: `{"kind":"human","reason":"Choose","since_ms":`
@(private = "file")
block_with_body :: proc(since, body: string) -> string {
	ask := contracts.user_ask_json({v = 1, headline = "Choose a rollout", gist = {"A small group first."}, body = body})
	return strings.concatenate({BLOCK_HEAD, since, `,"user_ask":`, ask, `}`}, context.temp_allocator)
}

@(private = "file")
row_for :: proc(t: ^testing.T, h: ^Projector_Harness, id: domain.Card_ID) -> (Attention_Item, bool) {
	result, err := list_attention(&h.svc, ph_auth(), "all", "", true, {light = true})
	defer delete(result.items)
	testing.expect(t, err.code == .None, err.message)
	for item in result.items do if item.card.card_id == id do return item, true
	testing.expectf(t, false, "no row for %s", id)
	return {}, false
}

@(private = "file")
OTHER_USER :: domain.User_ID("user_body_other")

@(test)
test_attention_body_is_read_for_one_block_by_its_owner :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_body_block", in_memory = true)
	defer ph_close(&h)
	body :: "**Pilot** first\n\n```mermaid\nA-->B\n```"
	task := ph_task("task_body_block", .In_Validation, ph_ago(0))
	task.blocked_on_json = block_with_body("1", body)
	ph_save_task(t, &h, task)
	id := attention_task_card_id(task.task_id)
	row, ok := row_for(t, &h, id)
	if !ok do return
	stored, _ := ph_card(t, &h, id)
	for text in ([]string{stored.details_json, stored.source_marker, stored.guard_json, stored.action_refs_json, stored.rationale}) {
		testing.expect(t, !strings.contains(text, "Pilot"), "the body is not copied into the card")
	}

	got, err := attention_ask_body(&h.svc, ph_auth(), id, row.request_key)
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, got, body)

	// Access: the owner only. An agent of the owner, another user, or nobody is refused.
	_, err = attention_ask_body(&h.svc, ph_auth(OTHER_USER), id, row.request_key)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	_, err = attention_ask_body(&h.svc, {kind = .Instance_Token, user_id = string(PH_OWNER), agent_instance_id = "inst_any"}, id, row.request_key)
	testing.expect_value(t, err.code, domain.Error_Code.Forbidden)
	_, err = attention_ask_body(&h.svc, {}, id, row.request_key)
	testing.expect_value(t, err.code, domain.Error_Code.Forbidden)
	// The read names the request on screen.
	_, err = attention_ask_body(&h.svc, ph_auth(), id, "")
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	_, err = attention_ask_body(&h.svc, ph_auth(), id, "another")
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)

	// A newer block in the same attempt, before and after the card is projected.
	task.blocked_on_json = block_with_body("2", "Second question")
	_, _, _ = iface.taskchain_save_task(&h.tasks, task)
	_, err = attention_ask_body(&h.svc, ph_auth(), id, row.request_key)
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	ph_save_task(t, &h, task)
	_, err = attention_ask_body(&h.svc, ph_auth(), id, row.request_key)
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	fresh, fresh_ok := row_for(t, &h, id)
	if !fresh_ok do return
	got, err = attention_ask_body(&h.svc, ph_auth(), id, fresh.request_key)
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, got, "Second question")

	// A deleted card shows nothing.
	_, deleted, derr := discard_card(&h.svc, ph_auth(), id)
	testing.expect(t, deleted, derr.message)
	_, err = attention_ask_body(&h.svc, ph_auth(), id, fresh.request_key)
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
}

@(test)
test_attention_body_is_read_for_the_current_attempt_only :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_body_attempt", in_memory = true)
	defer ph_close(&h)
	review := ph_task("task_body_review", .In_Progress, ph_ago(0))
	review.state = .In_Review
	review.requires_user_approval = true
	review.attempt_no = 1
	save := proc(h: ^Projector_Harness, task: domain.Task, attempt: int, body: string) {
		ask := contracts.user_ask_json({v = 1, headline = "Approve the rollout", gist = {"Ready."}, body = body})
		_, _ = taskv2.save_facet_verbatim(&h.engine, task, attempt, taskv2.FACET_USER_ASK, ask, taskv2.FACET_WRITER_AGENT)
	}
	save(&h, review, 1, "First draft")
	ph_save_task(t, &h, review)
	id := attention_task_card_id(review.task_id)
	first, ok := row_for(t, &h, id)
	if !ok do return
	got, err := attention_ask_body(&h.svc, ph_auth(), id, first.request_key)
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, got, "First draft")

	review.attempt_no = 2
	save(&h, review, 2, "")
	_, _, _ = iface.taskchain_save_task(&h.tasks, review)
	_, err = attention_ask_body(&h.svc, ph_auth(), id, first.request_key)
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	ph_save_task(t, &h, review)
	_, err = attention_ask_body(&h.svc, ph_auth(), id, first.request_key)
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	second, second_ok := row_for(t, &h, id)
	if !second_ok do return
	got, err = attention_ask_body(&h.svc, ph_auth(), id, second.request_key)
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, got, "") // an ask without a body never inherits one
}
