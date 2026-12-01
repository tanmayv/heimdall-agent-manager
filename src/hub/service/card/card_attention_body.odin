package card

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import jsonx "odin_test:lib/jsonx"
import "core:time"

ERR_ASK_BODY_OWNER_ONLY :: "only the owner may read an attention card's body"

// attention_ask_body reads the Markdown body of the ask one card shows. Lists
// never carry it (only has_body). The body stays where the ask is stored, with
// the attempt or the block, and is returned only while the card, its ticket and
// the client agree on which one that is. "" when the card's ask has no body.
attention_ask_body :: proc(s: ^Card_Service, auth: contracts.Auth_Context, id: domain.Card_ID, request_key: string) -> (string, domain.Domain_Error) {
	if !contracts.is_user_auth(auth) do return "", domain.domain_error(.Forbidden, ERR_ASK_BODY_OWNER_ONLY)
	if request_key == "" do return "", domain.domain_error(.Validation_Failed, "request_key is required")
	card, found, err := get_card(s, auth, id)
	if !found do return "", err if err.code != .None else domain.domain_error(.Not_Found, "card not found")
	if card.status != domain.CARD_STATUS_PENDING || attention_request_key(card) != request_key do return "", newer_request()
	if card.provider != domain.CARD_PROVIDER_TASK_VALIDATION do return "", {}

	task, has_task, task_err := iface.taskchain_get_task(s.taskchains.repo, domain.Task_ID(attention_json_field(card.action_refs_json, "task_id")))
	if task_err.code != .None && task_err.code != .Not_Found do return "", task_err
	if !has_task || task.owner_user_id != card.owner_user_id do return "", newer_request()
	if !attention_card_is_current(s, card, task) do return "", newer_request()

	item := attention_item_for(card, time.Time{})
	attention_attach_display(s, card.owner_user_id, &item, false)
	return item.ask.body, {}
}

// The stored card still asks for what its ticket waits for: same attempt, same
// kind of attention and, when blocked, same block.
@(private = "file")
attention_card_is_current :: proc(s: ^Card_Service, card: domain.Card, task: domain.Task) -> bool {
	attempt, has_attempt := jsonx.extract_int_found(card.guard_json, "expected_attempt", true)
	if !has_attempt || int(attempt) != task.attempt_no do return false
	expected := jsonx.extract_string(card.guard_json, "expected_attention", "", true, context.temp_allocator)
	kind, _ := task_user_attention(s, task)
	#partial switch kind {
	case .Review: return expected == "review"
	case .Blocked:
		block := jsonx.extract_string(card.guard_json, "expected_block", "", true, context.temp_allocator)
		return expected == "blocked" && block != "" && block == attention_block_id(task.blocked_on_json)
	}
	return false
}
