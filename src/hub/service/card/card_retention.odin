package card

import "core:strings"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import retention "odin_test:hub/service/retention"
import taskv2 "odin_test:hub/service/taskv2"

// Retention policy for settled attention cards (plan A5). The retention worker
// owns the loop, the transaction and the age rule; this file only answers which
// settled cards exist and whether one may go.
//
// A settled row is also the memory that the user already decided. Deleting it
// while its source can still produce the same card would bring the card back, so
// a row goes only when:
//   - its source no longer qualifies (same rule the projector uses), and
//   - for the user's own decision (accepted/rejected/discarded), the source can
//     never produce the card with the SAME marker again. A NEW marker is a new
//     ask, which reactivates the card whether the row exists or not.
// A system-resolved row carries no decision: the projector revives it or inserts
// a new one with the same result. The exception is a row that remembers deleted
// requests (card_discard.odin): whatever its status, it stays while its ticket is
// not finished, its placement attempt is current, or its agent has an open question.
//
// Everything not positively recognised is kept, and every failed read is an
// error, which makes the worker roll the batch back.
//
// LOCKS. Runs inside the worker's unit of work, so tx_mutex is held. Projection
// begins its own unit of work before projector_mutex, and every card and source
// write takes the same gate, so none can interleave with check and delete. This
// file takes no other lock, which keeps tx_mutex -> projector_mutex intact.

CARD_RETENTION_POLICY :: "cards"
CARD_RETENTION_DAYS   :: 7

// Kept reasons (metric labels).
CARD_KEPT_NOT_SETTLED     :: "not_settled"
CARD_KEPT_UNKNOWN_TYPE    :: "unknown_type"
CARD_KEPT_OWNER_MISMATCH  :: "owner_mismatch"
CARD_KEPT_SOURCE_LIVE     :: "source_live"
CARD_KEPT_DECISION_LIVE   :: "decision_still_needed"

card_retention_policy :: proc(s: ^Card_Service) -> retention.Policy {
	return retention.Policy{
		name           = CARD_RETENTION_POLICY,
		retention_days = CARD_RETENTION_DAYS,
		ctx            = rawptr(s),
		list           = card_retention_list,
		may_delete     = card_retention_may_delete,
		delete_batch   = card_retention_delete,
	}
}

card_retention_list :: proc(ctx: rawptr, cutoff, after_settled_at, after_id: string, limit: int) -> ([]retention.Candidate, domain.Domain_Error) {
	s := (^Card_Service)(ctx)
	if s == nil do return nil, domain.domain_error(.Internal_Error, "card service is not configured")
	rows, err := iface.attention_list_settled_cards(s.attention_repo, cutoff, after_settled_at, after_id, limit)
	if err.code != .None do return nil, err
	out := make([]retention.Candidate, len(rows))
	for &row, i in rows do out[i] = {id = string(row.card_id), settled_at = row.updated_at, data = rawptr(&row)}
	return out, {}
}

card_retention_delete :: proc(ctx: rawptr, rows: []retention.Candidate) -> (int, domain.Domain_Error) {
	s := (^Card_Service)(ctx)
	deleted := 0
	for row in rows {
		ok, err := iface.attention_delete_settled_card(s.attention_repo, (^iface.Settled_Card)(row.data)^)
		if err.code != .None do return deleted, err
		if ok do deleted += 1
	}
	return deleted, {}
}

card_retention_may_delete :: proc(ctx: rawptr, c: retention.Candidate) -> (retention.Verdict, domain.Domain_Error) {
	s := (^Card_Service)(ctx)
	card := (^iface.Settled_Card)(c.data)
	if s == nil || card == nil do return {}, domain.domain_error(.Internal_Error, "card service is not configured")
	switch card.status {
	case domain.CARD_STATUS_ACCEPTED, domain.CARD_STATUS_REJECTED, domain.CARD_STATUS_DISCARDED, domain.CARD_STATUS_RESOLVED:
	case: return {reason = CARD_KEPT_NOT_SETTLED}, {}
	}

	// The type is what the id AND the provider agree on.
	id := string(card.card_id)
	switch {
	case card.provider == domain.CARD_PROVIDER_TASK_VALIDATION && strings.has_prefix(id, ATTENTION_TASK_CARD_PREFIX):
		return task_card_retention(s, card, domain.Task_ID(id[len(ATTENTION_TASK_CARD_PREFIX):]))
	case card.provider == CARD_PROVIDER_TASK_PLACEMENT && strings.has_prefix(id, ATTENTION_PLACEMENT_CARD_PREFIX):
		task_id := placement_task_id_from_card(card.card_id)
		if task_id == "" do return {reason = CARD_KEPT_UNKNOWN_TYPE}, {}
		return placement_card_retention(s, card, task_id)
	case card.provider == domain.CARD_PROVIDER_MESSAGE_OPTIONS && strings.has_prefix(id, ATTENTION_MESSAGE_CARD_PREFIX):
		return message_card_retention(s, card, id[len(ATTENTION_MESSAGE_CARD_PREFIX):])
	case card.provider == domain.CARD_PROVIDER_MEMORY_PROPOSAL && strings.has_prefix(id, ATTENTION_MEMORY_CARD_PREFIX):
		return memory_card_retention(s, card, id[len(ATTENTION_MEMORY_CARD_PREFIX):])
	case is_created_action_card(card^):
		// Created once under a random id by an agent or the curator. Nothing
		// projects it, so nothing can bring it back.
		return {delete_row = true}, {}
	}
	return {reason = CARD_KEPT_UNKNOWN_TYPE}, {}
}

// is_created_action_card: a generic approval card from create_card, whose id is
// "crd_" plus a generated token. Projected ids always add a "<source>_" segment,
// so a future projected type is never mistaken for one.
is_created_action_card :: proc(card: iface.Settled_Card) -> bool {
	if card.kind != domain.CARD_KIND_APPROVAL do return false
	if domain.card_kind_for_provider(card.provider) != domain.CARD_KIND_APPROVAL do return false
	id := string(card.card_id)
	if !strings.has_prefix(id, "crd_") do return false
	token := id[len("crd_"):]
	return token != "" && strings.index_byte(token, '_') < 0
}

// retention_task reads the source task of a card. found=false is a definite "no
// such task"; any other failed read is an error.
@(private = "file")
retention_task :: proc(s: ^Card_Service, task_id: domain.Task_ID) -> (domain.Task, bool, domain.Domain_Error) {
	if s.taskchains == nil || s.taskchains.repo == nil || s.taskchains.engine == nil {
		return {}, false, domain.domain_error(.Internal_Error, "task engine is not configured")
	}
	task, found, err := iface.taskchain_get_task(s.taskchains.repo, task_id)
	if !found && err.code != .Not_Found {
		if err.code == .None do err = domain.domain_error(.Internal_Error, "task lookup failed")
		return {}, false, err
	}
	return task, found, {}
}

task_card_retention :: proc(s: ^Card_Service, card: ^iface.Settled_Card, task_id: domain.Task_ID) -> (retention.Verdict, domain.Domain_Error) {
	task, found, err := retention_task(s, task_id)
	if err.code != .None do return {}, err
	if !found do return {delete_row = true}, {}
	if task.owner_user_id != card.owner_user_id do return {reason = CARD_KEPT_OWNER_MISMATCH}, {}
	if domain.task_state_is_terminal(task.state) do return {delete_row = true}, {}

	// Deliberately wider than taskv2.user_attention, which answers "no" when a
	// review or author read fails: anything in review that involves the user is
	// kept on the task row alone. user_attention is still asked, so a kind of
	// attention added there later is respected here without a change.
	if task.state == .In_Review && (task.kind == .Gate || taskv2.task_requires_user(task)) do return {reason = CARD_KEPT_SOURCE_LIVE}, {}
	if blocked, _ := taskv2.blocked_on_user(task); blocked do return {reason = CARD_KEPT_SOURCE_LIVE}, {}
	if kind, _ := task_user_attention(s, task); kind != .None do return {reason = CARD_KEPT_SOURCE_LIVE}, {}

	// A deleted request is identified by attempt, attention and block, not by
	// updated_at: a hold, for instance, moves updated_at and then gives the same
	// request back.
	if remembers_deleted_request(card) do return {reason = CARD_KEPT_DECISION_LIVE}, {}
	// build_task_card ends the marker with the task's updated_at, which only moves
	// forward: once it has moved, the decided marker cannot come back.
	if card.status != domain.CARD_STATUS_RESOLVED && strings.has_suffix(card.source_marker, task.updated_at) {
		return {reason = CARD_KEPT_DECISION_LIVE}, {}
	}
	return {delete_row = true}, {}
}

placement_card_retention :: proc(s: ^Card_Service, card: ^iface.Settled_Card, task_id: domain.Task_ID) -> (retention.Verdict, domain.Domain_Error) {
	task, found, err := retention_task(s, task_id)
	if err.code != .None do return {}, err
	if !found do return {delete_row = true}, {}
	if task.owner_user_id != card.owner_user_id do return {reason = CARD_KEPT_OWNER_MISMATCH}, {}
	// The id names one attempt, and attempts never go back.
	if domain.task_state_is_terminal(task.state) || card.card_id != attention_placement_card_id(task) do return {delete_row = true}, {}
	failures, ferr := taskv2.placement_failures(s.taskchains.engine, task)
	if ferr.code != .None do return {}, ferr
	if len(failures) > 0 do return {reason = CARD_KEPT_SOURCE_LIVE}, {}
	// The marker is the failure content, so the same failure on this attempt
	// would return with the marker the user already dismissed.
	if card.status != domain.CARD_STATUS_RESOLVED || remembers_deleted_request(card) do return {reason = CARD_KEPT_DECISION_LIVE}, {}
	return {delete_row = true}, {}
}

// Read state does not settle a question. Keep its decision while the source
// remains the latest actionable question. An answered, superseded or linked
// question never becomes actionable again, so this also covers the deleted
// questions the row remembers.
message_card_retention :: proc(s: ^Card_Service, card: ^iface.Settled_Card, agent_instance_id: string) -> (retention.Verdict, domain.Domain_Error) {
	_, found, _, err := iface.attention_latest_actionable_message(s.attention_repo, card.owner_user_id, agent_instance_id)
	if err.code != .None do return {}, err
	if found do return {reason = CARD_KEPT_SOURCE_LIVE}, {}
	return {delete_row = true}, {}
}

// A proposal leaves pending for good or expires; an edit or a new expiry changes
// the marker (updated_at, expires_at).
memory_card_retention :: proc(s: ^Card_Service, card: ^iface.Settled_Card, memory_id: string) -> (retention.Verdict, domain.Domain_Error) {
	if s.content == nil || s.content.content == nil do return {}, domain.domain_error(.Internal_Error, "content repository is not configured")
	m, found, err := iface.content_get_memory(s.content.content, memory_id)
	if !found && err.code != .Not_Found {
		if err.code == .None do err = domain.domain_error(.Internal_Error, "memory lookup failed")
		return {}, err
	}
	if !found do return {delete_row = true}, {}
	if m.owner_user_id != card.owner_user_id do return {reason = CARD_KEPT_OWNER_MISMATCH}, {}
	if memory_awaits_user(m, platform.clock_now(s.clock)) do return {reason = CARD_KEPT_SOURCE_LIVE}, {}
	return {delete_row = true}, {}
}
