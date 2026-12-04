package card

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import auth_service "odin_test:hub/service/auth"
import jsonx "odin_test:lib/jsonx"

// Deleting a card (plan v6, section 3). It writes the card row and nothing else:
// the ticket, message, memory or placement behind it keeps waiting for the user
// on its own page. The row stays as `discarded`, because it is what stops the
// same request from being projected again.
//
// A REQUEST is what a card asks the user to decide, independent of how often its
// source row is rewritten:
//
//   ticket     the attempt, the kind of attention and, when blocked, the block
//   question   the chat message
//   memory     the proposal's revision and text
//   placement  the attempt's failing targets
//   created    the card's own revision
//
// The projector keeps a discarded card discarded while its request is unchanged,
// also after another request used the same card in between (a second question
// from the same agent): those earlier requests are kept in the row's details.
// Retention and archive cleanup keep a row that remembers one while its source
// could ask it again (remembers_deleted_request).

// How many earlier deleted requests a card remembers; the oldest is forgotten first.
DISCARDED_REQUESTS_MAX :: 32
DISCARDED_REQUESTS_FIELD :: "discarded_requests"

ERR_DELETE_OWNER_ONLY :: "only the owner may delete a card"
ERR_WITHDRAW_OWN_ONLY :: "an agent may only withdraw an action card it created"
ERR_SNOOZE_REMOVED :: "snooze was removed; delete the card instead (it returns only when something new happens)"

// discard_card deletes one of the owner's cards. An agent may only withdraw an
// action card it created (withdraw_card). The source is projected again inside the write transaction, so a request that
// is newer than the one shown is a Conflict. Deleting it twice is not an error.
discard_card :: proc(s: ^Card_Service, auth: contracts.Auth_Context, id: domain.Card_ID, decision := Card_Decision{}) -> (domain.Card, bool, domain.Domain_Error) {
	if auth.kind == .Instance_Token do return withdraw_card(s, auth, id)
	if !contracts.is_user_auth(auth) do return {}, false, domain.domain_error(.Forbidden, ERR_DELETE_OWNER_ONLY)
	seen, found, err := get_card(s, auth, id)
	if !found do return {}, false, err
	if s.attention_repo == nil do return update_card_status(s, auth, id, domain.CARD_STATUS_DISCARDED)
	card, ok, discard_err := discard_seen_card(s, auth, seen, decision)
	// The conflict rolled back the projection that found it, so project again:
	// a reload must show what the card now asks, not the same stale row. Best
	// effort; reconcile repairs a failure.
	if discard_err.code == .Conflict do _, _ = project_card_source(s, seen)
	return card, ok, discard_err
}

@(private = "file")
discard_seen_card :: proc(s: ^Card_Service, auth: contracts.Auth_Context, seen: domain.Card, decision: Card_Decision) -> (domain.Card, bool, domain.Domain_Error) {
	uow: iface.Unit_Of_Work
	open := false
	if s.uow_factory != nil {
		begun, ok, begin_err := iface.unit_of_work_begin(s.uow_factory)
		if !ok do return {}, false, begin_err
		uow, open = begun, true
	}
	defer if open do iface.unit_of_work_rollback(&uow)

	if ok, project_err := project_card_source(s, seen); !ok do return {}, false, project_err
	card, still, read_err := get_card(s, auth, seen.card_id)
	if !still do return {}, false, read_err
	if attention_request_key(card) != attention_request_key(seen) do return {}, false, newer_request()
	if stale := card_matches_shown(card, decision); stale.code != .None do return {}, false, stale
	if card.status == domain.CARD_STATUS_DISCARDED do return card, true, {}
	if card.status != domain.CARD_STATUS_PENDING do return {}, false, domain.domain_error(.Conflict, "the card is no longer open")

	expected := card.status
	card.status = domain.CARD_STATUS_DISCARDED
	if card.provider == TOPIC_CHANGE_PROVIDER { card.operations_json = "[]"; card.rationale = "" }
	card.updated_at = platform.clock_now(s.clock)
	changed, write_err := iface.attention_card_compare_and_set(s.attention_repo, card, expected, card.source_marker)
	if write_err.code != .None do return {}, false, write_err
	if !changed do return {}, false, newer_request()
	if open {
		open = false // COMMIT consumes the unit of work even on failure.
		if committed, commit_err := iface.unit_of_work_commit(&uow); !committed do return {}, false, commit_err
	}
	return notify_written(s, card, true, {})
}

// withdraw_card: an agent takes back an open action card it created. action_refs
// is written by the hub from the creator's token (created_approval_refs).
@(private = "file")
withdraw_card :: proc(s: ^Card_Service, auth: contracts.Auth_Context, id: domain.Card_ID) -> (domain.Card, bool, domain.Domain_Error) {
	card, found, err := get_card(s, auth, id)
	if !found do return {}, false, err
	creator := attention_json_field(card.action_refs_json, "agent_instance_id")
	created := is_created_action_card({card_id = card.card_id, provider = card.provider, kind = card.kind})
	if !created || creator == "" || creator != auth.agent_instance_id {
		return {}, false, domain.domain_error(.Forbidden, ERR_WITHDRAW_OWN_ONLY)
	}
	return card_assignment_mutate(s, auth, card, {}, proc(s: ^Card_Service, auth: contracts.Auth_Context, c: domain.Card, _: Card_Decision) -> (domain.Card, bool, domain.Domain_Error) {
		now, still, read_err := get_card(s, auth, c.card_id)
		if !still do return {}, false, read_err
		if now.status == domain.CARD_STATUS_DISCARDED do return now, true, {}
		if now.status != domain.CARD_STATUS_PENDING do return {}, false, domain.domain_error(.Conflict, "the card is no longer open")
		return update_card_status(s, auth, c.card_id, domain.CARD_STATUS_DISCARDED)
	})
}

@(private)
newer_request :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Conflict, "the card shows a newer request; reload the card")
}

// project_card_source brings a source-backed card up to date. Created cards have
// no source.
@(private = "file")
project_card_source :: proc(s: ^Card_Service, card: domain.Card) -> (bool, domain.Domain_Error) {
	id := string(card.card_id)
	owner := card.owner_user_id
	switch {
	case card.provider == domain.CARD_PROVIDER_TASK_VALIDATION && strings.has_prefix(id, ATTENTION_TASK_CARD_PREFIX):
		return project_task_card(s, owner, domain.Task_ID(id[len(ATTENTION_TASK_CARD_PREFIX):]))
	case card.provider == CARD_PROVIDER_TASK_PLACEMENT:
		if task_id := placement_task_id_from_card(card.card_id); task_id != "" do return project_task_card(s, owner, task_id)
	case card.provider == domain.CARD_PROVIDER_MESSAGE_OPTIONS && strings.has_prefix(id, ATTENTION_MESSAGE_CARD_PREFIX):
		return project_message_card(s, owner, id[len(ATTENTION_MESSAGE_CARD_PREFIX):])
	case card.provider == domain.CARD_PROVIDER_MEMORY_PROPOSAL && strings.has_prefix(id, ATTENTION_MEMORY_CARD_PREFIX):
		return project_memory_card(s, owner, id[len(ATTENTION_MEMORY_CARD_PREFIX):])
	}
	return true, {}
}

// card_matches_shown compares what the client had on screen, as far as it said.
@(private = "file")
card_matches_shown :: proc(card: domain.Card, shown: Card_Decision) -> domain.Domain_Error {
	if stale := card_decision_context(card, shown); stale.code != .None do return stale
	if card.provider == CARD_PROVIDER_TASK_PLACEMENT && shown.has_expected_attempt {
		attempt, present := jsonx.extract_int_found(card.guard_json, "expected_attempt", true)
		if !present || int(attempt) != shown.expected_attempt_no do return newer_request()
	}
	if shown.expected_message_id != "" && shown.expected_message_id != attention_json_field(card.action_refs_json, "message_id") do return newer_request()
	if shown.expected_request != "" && shown.expected_request != attention_request_key(card) do return newer_request()
	return {}
}

// attention_request_key identifies the request a card shows. Opaque to clients,
// which may send it back as expected_request.
attention_request_key :: proc(card: domain.Card) -> string {
	b := strings.builder_make(context.temp_allocator)
	part :: proc(b: ^strings.Builder, text: string) { fmt.sbprintf(b, "%d:%s|", len(text), text) }
	part(&b, card.provider)
	switch card.provider {
	case domain.CARD_PROVIDER_TASK_VALIDATION:
		attention := jsonx.extract_string(card.guard_json, "expected_attention", "", true, context.temp_allocator)
		attempt, has_attempt := jsonx.extract_int_found(card.guard_json, "expected_attempt", true)
		if attention == "" || !has_attempt { // a card from before these guards
			part(&b, attention_current_marker(card.source_marker))
			break
		}
		part(&b, fmt.tprintf("%d", attempt))
		part(&b, attention)
		part(&b, jsonx.extract_string(card.guard_json, "expected_block", "", true, context.temp_allocator))
	case CARD_PROVIDER_TASK_PLACEMENT:
		// Not the whole marker: it also lists other tickets waiting for the
		// same agent, which come and go.
		part(&b, string(card.card_id))
		placement_request_key(&b, card.details_json, part)
	case domain.CARD_PROVIDER_MESSAGE_OPTIONS:
		part(&b, card.source_marker)
	case domain.CARD_PROVIDER_AUTOMATION_DELIVERY:
		// One request per failure episode; repeated failures do not change it.
		part(&b, card.source_marker)
	case domain.CARD_PROVIDER_MEMORY_PROPOSAL:
		part(&b, card.source_marker)
		// Two edits within one second share the marker.
		for key in ([]string{"type", "title", "description", "body"}) do part(&b, attention_json_field(card.details_json, key))
		for key in ([]string{"agent_ids", "project_ids", "bridge_ids", "template_ids"}) {
			part(&b, strings.join(attention_json_list(card.details_json, key), ",", context.temp_allocator))
		}
	case:
		part(&b, card.updated_at)
		part(&b, card.title)
		part(&b, card.rationale)
		part(&b, card.operations_json)
	}
	return auth_service.sha256_hex(strings.to_string(b))[:24]
}

@(private = "file")
placement_request_key :: proc(b: ^strings.Builder, details: string, part: proc(b: ^strings.Builder, text: string)) {
	value, err := json.parse_string(details, allocator = context.temp_allocator)
	obj, is_obj := value.(json.Object)
	targets, is_arr := obj["targets"].(json.Array)
	if err != .None || !is_obj || !is_arr {
		part(b, details)
		return
	}
	for t in targets {
		target, _ := t.(json.Object)
		failure, _ := target["failure"].(json.Object)
		for key in ([]string{"phase", "agent_id", "reason", "configuration", "fingerprint"}) {
			text, _ := failure[key].(json.String)
			part(b, string(text))
		}
	}
}

// carry_discarded decides a projected card's status from the user's deletes and
// records them in next.details_json. handled=false leaves the status to the
// other precedence rules.
carry_discarded :: proc(existing: domain.Card, next: ^domain.Card) -> (handled: bool) {
	key := attention_request_key(next^)
	earlier := attention_json_list(existing.details_json, DISCARDED_REQUESTS_FIELD)
	kept := make([dynamic]string, 0, len(earlier) + 1, context.temp_allocator)
	deleted := false
	for k in earlier {
		if k == key do deleted = true
		else do append(&kept, k)
	}
	if existing.status == domain.CARD_STATUS_DISCARDED {
		if old := attention_request_key(existing); old == key do deleted = true
		else do append(&kept, old)
	}
	if excess := len(kept) - DISCARDED_REQUESTS_MAX; excess > 0 do remove_range(&kept, 0, excess)
	if len(kept) > 0 do next.details_json = details_with_discarded(next.details_json, kept[:])
	if deleted {
		next.status = domain.CARD_STATUS_DISCARDED
		return true
	}
	if existing.status == domain.CARD_STATUS_DISCARDED {
		next.status = domain.CARD_STATUS_PENDING
		return true
	}
	return false
}

// remembers_deleted_request: the row is the record of a request the user deleted,
// the one it shows or an earlier one.
remembers_deleted_request :: proc(card: ^iface.Settled_Card) -> bool {
	return card.status == domain.CARD_STATUS_DISCARDED || card.has_discarded_requests
}

@(private = "file")
details_with_discarded :: proc(details: string, keys: []string) -> string {
	body := strings.trim_space(details)
	if !strings.has_suffix(body, "}") do return details
	head := body[:len(body) - 1]
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, head)
	if !strings.has_suffix(head, "{") do strings.write_byte(&b, ',')
	strings.write_string(&b, `"` + DISCARDED_REQUESTS_FIELD + `":`)
	write_json_string_list(&b, keys)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}
