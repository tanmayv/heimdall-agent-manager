package card

import "base:runtime"
import "core:fmt"
import "core:strings"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import retention "odin_test:hub/service/retention"

// Immediate removal of cards whose source went away (plan A5, "Delete at once"),
// on top of the seven-day rule in card_retention.odin:
//
//   chain archived   its ticket, placement and question cards, any status, and
//                    its settled created action cards
//   memory archived  its proposal card, any status (archive is the only way a
//                    memory is deleted)
//
// Tickets, chains and messages have no delete path, so nothing else is handled.
//
// KEPT. Accepted, rejected and discarded cards of a chain go only when the
// seven-day rule's source check agrees: otherwise the row is the only record of
// a decision that a restored chain would ask again. A pending or resolved card that
// remembers earlier deleted requests is kept by the same check, as resolved, so it
// leaves the lists like a removed one. A pending created
// action card is kept until its own expiry: nothing could recreate it. A pending
// memory proposal keeps its card when its chain is archived: the memory, not the
// chain, is its source. Anything not positively recognised is kept.
//
// MODE is the cards retention policy's. Off does nothing, Dry_Run only counts,
// Delete deletes. Only Delete changes what the lists show: archiving does not
// change ticket state, so in that mode the projector also stops projecting for
// an archived chain, or the next reconcile would recreate the cards. That check
// is also the durable repair: it needs no state of its own, so a restart or a
// missed restore notification is settled by the reconcile at startup.
//
// ATOMICITY. The hook runs inside the unit of work that archives the source and
// nests a savepoint. In Delete mode any failed read or delete rolls the savepoint
// back and returns the error, so the archive rolls back too.
//
// LOCKS. The caller already owns tx_mutex, or the nested begin takes it. Removal
// takes no other lock. Restore projects, which takes projector_mutex after
// tx_mutex, the usual order.

// init_source_cleanup wires the policy mode. Call it at startup, after the cards
// policy was registered.
init_source_cleanup :: proc(s: ^Card_Service, w: ^retention.Worker) {
	if s != nil do s.retention = w
}

card_source_hook :: proc(s: ^Card_Service) -> iface.Card_Source_Hook {
	return {ctx = rawptr(s), gone = card_source_gone_proc, restored = card_source_restored_proc}
}

cards_mode :: proc(s: ^Card_Service) -> retention.Mode {
	if s == nil do return .Off
	return retention.mode_of(s.retention, CARD_RETENTION_POLICY)
}

@(private = "file")
Source_Cleanup :: struct {
	doomed: [dynamic]iface.Settled_Card,
	retire: [dynamic]iface.Settled_Card, // pending, but remembers deleted requests
	kept:   int,
}

card_source_gone_proc :: proc(ctx: rawptr, owner: domain.User_ID, kind: iface.Card_Source_Kind, id: string) -> domain.Domain_Error {
	s := (^Card_Service)(ctx)
	mode := cards_mode(s)
	if mode == .Off do return {}
	err := remove_source_cards(s, owner, kind, id, mode)
	if err.code == .None || mode == .Delete do return err
	// A dry run must not change what archiving does.
	fmt.eprintfln("ham-hub WARN cards dry run could not count a removed source: kind=%v code=%v", kind, err.code)
	return {}
}

@(private = "file")
remove_source_cards :: proc(s: ^Card_Service, owner: domain.User_ID, kind: iface.Card_Source_Kind, id: string, mode: retention.Mode) -> domain.Domain_Error {
	if s.uow_factory == nil || s.attention_repo == nil || s.cards == nil do return domain.domain_error(.Internal_Error, "card cleanup is not configured")
	uow, opened, begin_err := iface.unit_of_work_begin(s.uow_factory)
	if !opened do return begin_err
	finished := false
	defer if !finished do iface.unit_of_work_rollback(&uow)

	plan: Source_Cleanup
	err: domain.Domain_Error
	{
		context.allocator = context.temp_allocator
		plan.doomed = make([dynamic]iface.Settled_Card)
		plan.retire = make([dynamic]iface.Settled_Card)
		switch kind {
		case .Chain:  err = plan_chain_cleanup(s, owner, domain.Task_Chain_ID(id), &plan)
		case .Memory: err = plan_memory_cleanup(s, owner, id, &plan)
		}
	}
	if err.code != .None do return err
	if mode == .Delete {
		for card in plan.doomed {
			deleted, delete_err := iface.attention_delete_card(s.attention_repo, card)
			if delete_err.code != .None do return delete_err
			// Nothing else can write inside this transaction, so a card that
			// moved is unexpected: remove nothing rather than part of a chain.
			if !deleted do return domain.domain_error(.Conflict, "a card changed while its source was archived; try again")
			notify_projection_changed(s, &uow, owner, card.kind, card.card_id)
		}
		for card in plan.retire do if retire_err := retire_kept_card(s, card, &uow); retire_err.code != .None do return retire_err
	}
	if len(plan.doomed) > 0 || plan.kept > 0 do count_source_cleanup(&uow, mode, len(plan.doomed), plan.kept)
	finished = true // COMMIT consumes the unit of work even on failure.
	if committed, commit_err := iface.unit_of_work_commit(&uow); !committed do return commit_err
	return {}
}

@(private = "file")
plan_chain_cleanup :: proc(s: ^Card_Service, owner: domain.User_ID, chain_id: domain.Task_Chain_ID, plan: ^Source_Cleanup) -> domain.Domain_Error {
	archived, err := chain_is_archived(s, owner, chain_id)
	if err.code != .None do return err
	if !archived do return domain.domain_error(.Conflict, "the chain is not archived")
	cards, list_err := iface.attention_list_chain_cards(s.attention_repo, owner, chain_id)
	if list_err.code != .None do return list_err
	for &card in cards {
		remove, check_err := chain_card_removable(s, &card, chain_id)
		if check_err.code != .None do return check_err
		if remove {
			append(&plan.doomed, card)
		} else {
			plan.kept += 1
			if card.status == domain.CARD_STATUS_PENDING && remembers_deleted_request(&card) do append(&plan.retire, card)
		}
	}
	return {}
}

// retire_kept_card takes a kept card off the lists, as removing it would have.
// The projector brings it back on restore if its source still needs the user.
@(private = "file")
retire_kept_card :: proc(s: ^Card_Service, kept: iface.Settled_Card, uow: ^iface.Unit_Of_Work) -> domain.Domain_Error {
	card, found, err := iface.card_get(s.cards, kept.card_id)
	if !found do return err
	card.status = domain.CARD_STATUS_RESOLVED
	card.updated_at = platform.clock_now(s.clock)
	changed, write_err := iface.attention_card_compare_and_set(s.attention_repo, card, kept.status, kept.source_marker)
	if write_err.code != .None do return write_err
	if !changed do return domain.domain_error(.Conflict, "a card changed while its source was archived; try again")
	notify_projection_changed(s, uow, card.owner_user_id, card.kind, card.card_id)
	return {}
}

@(private = "file")
chain_card_removable :: proc(s: ^Card_Service, card: ^iface.Settled_Card, chain_id: domain.Task_Chain_ID) -> (bool, domain.Domain_Error) {
	// Type and chain, from the id and provider together. action_refs only
	// preselects: the ticket row decides which chain a ticket's card is in.
	id := string(card.card_id)
	projected := true
	switch {
	case card.provider == domain.CARD_PROVIDER_TASK_VALIDATION && strings.has_prefix(id, ATTENTION_TASK_CARD_PREFIX):
		if ok, err := ticket_in_chain(s, card, domain.Task_ID(id[len(ATTENTION_TASK_CARD_PREFIX):]), chain_id); !ok do return false, err
	case card.provider == CARD_PROVIDER_TASK_PLACEMENT && strings.has_prefix(id, ATTENTION_PLACEMENT_CARD_PREFIX):
		if ok, err := ticket_in_chain(s, card, placement_task_id_from_card(card.card_id), chain_id); !ok do return false, err
	case card.provider == domain.CARD_PROVIDER_MESSAGE_OPTIONS && strings.has_prefix(id, ATTENTION_MESSAGE_CARD_PREFIX):
	case is_created_action_card(card^):
		projected = false
	case:
		return false, {}
	}
	live := card.status == domain.CARD_STATUS_PENDING
	if (live || card.status == domain.CARD_STATUS_RESOLVED) && projected && card.has_discarded_requests {
		// Removable only if, once retired, the seven-day rule would remove it.
		retired := card^
		retired.status = domain.CARD_STATUS_RESOLVED
		verdict, err := card_retention_may_delete(rawptr(s), retention.Candidate{id = id, settled_at = card.updated_at, data = rawptr(&retired)})
		return verdict.delete_row, err
	}
	switch card.status {
	case domain.CARD_STATUS_PENDING:
		return projected, {}
	case domain.CARD_STATUS_RESOLVED:
		return true, {} // retired by the system: carries no decision
	case domain.CARD_STATUS_ACCEPTED, domain.CARD_STATUS_REJECTED, domain.CARD_STATUS_DISCARDED:
		verdict, err := card_retention_may_delete(rawptr(s), retention.Candidate{id = id, settled_at = card.updated_at, data = rawptr(card)})
		return verdict.delete_row, err
	}
	return false, {}
}

@(private = "file")
ticket_in_chain :: proc(s: ^Card_Service, card: ^iface.Settled_Card, task_id: domain.Task_ID, chain_id: domain.Task_Chain_ID) -> (bool, domain.Domain_Error) {
	if task_id == "" do return false, {}
	task, found, err := iface.taskchain_get_task(s.taskchains.repo, task_id)
	if !found {
		if err.code == .Not_Found do return false, {}
		if err.code == .None do err = domain.domain_error(.Internal_Error, "task lookup failed")
		return false, err
	}
	return task.owner_user_id == card.owner_user_id && task.chain_id == chain_id, {}
}

@(private = "file")
plan_memory_cleanup :: proc(s: ^Card_Service, owner: domain.User_ID, memory_id: string, plan: ^Source_Cleanup) -> domain.Domain_Error {
	if s.content == nil || s.content.content == nil do return domain.domain_error(.Internal_Error, "content repository is not configured")
	m, found, err := iface.content_get_memory(s.content.content, memory_id)
	if !found {
		if err.code == .None do err = domain.domain_error(.Internal_Error, "memory lookup failed")
		return err
	}
	if m.owner_user_id != owner || m.status != "archived" do return domain.domain_error(.Conflict, "the memory is not archived")
	card, exists, card_err := iface.card_get(s.cards, attention_memory_card_id(memory_id))
	if !exists {
		if card_err.code == .None || card_err.code == .Not_Found do return {}
		return card_err
	}
	if card.owner_user_id != owner || card.provider != domain.CARD_PROVIDER_MEMORY_PROPOSAL {
		plan.kept += 1
		return {}
	}
	append(&plan.doomed, iface.Settled_Card{
		card_id = card.card_id, owner_user_id = card.owner_user_id, provider = card.provider, kind = card.kind,
		status = card.status, updated_at = card.updated_at, source_marker = card.source_marker,
	})
	return {}
}

@(private = "file")
Cleanup_Count :: struct { mode: retention.Mode, rows, kept: int }

// Counted only once the archive commits: a rolled-back one removed nothing.
@(private = "file")
count_source_cleanup :: proc(uow: ^iface.Unit_Of_Work, mode: retention.Mode, rows, kept: int) {
	e := new(Cleanup_Count, runtime.heap_allocator())
	e^ = {mode, rows, kept}
	run :: proc(ctx: rawptr) {
		e := (^Cleanup_Count)(ctx)
		retention.record_source_cleanup(CARD_RETENTION_POLICY, e.mode, e.rows, e.kept)
		free(e, runtime.heap_allocator())
	}
	discard :: proc(ctx: rawptr) {
		free(ctx, runtime.heap_allocator())
	}
	if !iface.unit_of_work_after_commit(uow, {ctx = e, run = run, discard = discard}) do discard(e)
}

// card_source_restored_proc re-projects a restored chain's tickets and questions
// in the restoring transaction. Projections are idempotent, so this is the same
// in every mode. A failure is only logged: each projection has its own savepoint
// and the periodic reconcile repairs it.
card_source_restored_proc :: proc(ctx: rawptr, owner: domain.User_ID, kind: iface.Card_Source_Kind, id: string) {
	s := (^Card_Service)(ctx)
	if s == nil || s.attention_repo == nil || s.taskchains == nil || s.taskchains.repo == nil || kind != .Chain do return
	tasks, task_err := iface.taskchain_list_tasks_by_chain(s.taskchains.repo, domain.Task_Chain_ID(id), owner)
	if task_err.code != .None do restore_failed(task_err)
	for task in tasks {
		if domain.task_state_is_terminal(task.state) do continue
		if ok, err := project_task_card(s, owner, task.task_id); !ok do restore_failed(err)
	}
	instances, inst_err := iface.attention_list_chain_instance_ids(s.attention_repo, owner, domain.Task_Chain_ID(id))
	if inst_err.code != .None do restore_failed(inst_err)
	for instance in instances {
		if ok, err := project_message_card(s, owner, instance); !ok do restore_failed(err)
	}
}

@(private = "file")
restore_failed :: proc(err: domain.Domain_Error) {
	fmt.eprintfln("ham-hub WARN restored chain card projection failed; reconcile retries it: code=%v", err.code)
}

// cards_hidden_by_archive: in Delete mode an archived chain's sources do not
// qualify for a card. A failed read is an error, which leaves the card as it is.
cards_hidden_by_archive :: proc(s: ^Card_Service, owner: domain.User_ID, chain_id: domain.Task_Chain_ID) -> (bool, domain.Domain_Error) {
	if chain_id == "" || cards_mode(s) != .Delete do return false, {}
	return chain_is_archived(s, owner, chain_id)
}

question_hidden_by_archive :: proc(s: ^Card_Service, msg: domain.Chat_Message) -> (bool, domain.Domain_Error) {
	if cards_mode(s) != .Delete do return false, {}
	if s.content == nil || s.content.content == nil do return false, domain.domain_error(.Internal_Error, "content repository is not configured")
	c, found, err := iface.content_get_conversation(s.content.content, msg.conversation_id)
	if !found {
		if err.code == .Not_Found do return false, {}
		if err.code == .None do err = domain.domain_error(.Internal_Error, "conversation lookup failed")
		return false, err
	}
	if c.owner_user_id != msg.owner_user_id do return false, {}
	return cards_hidden_by_archive(s, msg.owner_user_id, domain.Task_Chain_ID(c.chain_id))
}

@(private = "file")
chain_is_archived :: proc(s: ^Card_Service, owner: domain.User_ID, chain_id: domain.Task_Chain_ID) -> (bool, domain.Domain_Error) {
	if s.taskchains == nil || s.taskchains.repo == nil do return false, domain.domain_error(.Internal_Error, "taskchain repository is not configured")
	chain, found, err := iface.taskchain_get_chain(s.taskchains.repo, chain_id)
	if !found {
		if err.code == .Not_Found do return false, {}
		if err.code == .None do err = domain.domain_error(.Internal_Error, "chain lookup failed")
		return false, err
	}
	return chain.owner_user_id == owner && chain.status == .Archived, {}
}
