package card

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import content_service "odin_test:hub/service/content"
import retention "odin_test:hub/service/retention"
import taskchain_service "odin_test:hub/service/taskchain"
import taskv2 "odin_test:hub/service/taskv2"

// Immediate removal of cards whose source went away (plan A5), through the real
// archive verbs, on a real migrated database.

cs_open :: proc(t: ^testing.T, r: ^Rt, name: string, mode: retention.Mode) {
	rt_open(t, r, name, mode)
	cs_wire(r)
}

// cs_wire connects the services as app wiring does.
cs_wire :: proc(r: ^Rt) {
	h := &r.h
	h.repos.taskchains = h.tasks
	h.repos.cards = h.cards
	h.repos.attention = h.attention
	h.svc.uow_factory = &h.factory
	h.taskchains.uow_factory = &h.factory
	h.engine.uow_factory = &h.factory
	h.engine.attention = &h.svc.attention_notifier
	init_source_cleanup(&h.svc, &r.w)
	h.taskchains.card_source = card_source_hook(&h.svc)
	h.content_svc.card_source = card_source_hook(&h.svc)
}

cs_status :: proc(r: ^Rt, next: domain.Task_Chain_Status, chain := PH_CHAIN) -> domain.Error_Code {
	_, ok, err := taskchain_service.change_chain_status(&r.h.taskchains, ph_auth(), chain, next)
	return .None if ok else err.code
}

cs_chain_status :: proc(r: ^Rt, chain := PH_CHAIN) -> domain.Task_Chain_Status {
	c, _, _ := iface.taskchain_get_chain(&r.h.tasks, chain)
	return c.status
}

cs_chain :: proc(t: ^testing.T, r: ^Rt, id: string, owner := PH_OWNER) {
	_, ok, err := iface.taskchain_save_chain(&r.h.tasks, {chain_id = domain.Task_Chain_ID(id), owner_user_id = owner, title = "t", status = .Active, kind = domain.CHAIN_KIND_MIXED_WORK, publish_state = .Published, created_at = RT_OLD, updated_at = RT_OLD})
	testing.expectf(t, ok, "chain %s: %s", id, err.message)
}

// cs_blocked saves a ticket waiting on the user and projects its card.
cs_blocked :: proc(t: ^testing.T, r: ^Rt, id: string, chain := PH_CHAIN) -> domain.Card_ID {
	task := ph_task(id, .In_Validation, "2026-10-01T02:00:00Z")
	task.chain_id = chain
	ph_save_task(t, &r.h, task)
	// The engine folds events on restore, so the block needs its own event.
	_, seeded, seed_err := taskv2.append_event(&r.h.tasks, &r.h.clock, task, taskv2.actor_from_auth(ph_auth()), taskv2.EV_MIGRATED, strings.concatenate({`{"state":"backlog","published":true,"blocked_on":`, PH_BLOCK, "}"}, context.temp_allocator))
	testing.expect(t, seeded, seed_err.message)
	cid := attention_task_card_id(task.task_id)
	testing.expectf(t, rt_has(r, cid), "%s has a card", id)
	return cid
}

// cs_question gives an instance an open question in the chain.
cs_question :: proc(t: ^testing.T, r: ^Rt, name: string, chain := string(PH_CHAIN)) -> domain.Card_ID {
	conv := fmt.tprintf("chat_%s", name)
	inst := fmt.tprintf("inst_%s", name)
	ph_conversation(t, &r.h, conv, inst)
	testing.expect(t, sqlite.exec(&r.h.conn, fmt.tprintf("UPDATE chat_conversations SET chain_id = '%s' WHERE conversation_id = '%s';", chain, conv)), "set conversation chain")
	ph_message(t, &r.h, fmt.tprintf("msg_%s", name), conv, inst, "agent_to_user", "2026-10-01T01:00:00Z", `{"options":["Yes","No"]}`)
	cid := attention_message_card_id(inst)
	testing.expectf(t, rt_has(r, cid), "question %s has a card", name)
	return cid
}

// cs_action creates an agent's action card that belongs to PH_CHAIN.
cs_action :: proc(t: ^testing.T, r: ^Rt, id, status: string, owner := PH_OWNER, chain := string(PH_CHAIN)) {
	_, ok, err := iface.card_create(&r.h.cards, {card_id = domain.Card_ID(id), owner_user_id = owner, title = "t", provider = "agent", kind = domain.CARD_KIND_APPROVAL, status = status, action_refs_json = strings.concatenate({`{"chain_id":"`, chain, `"}`}, context.temp_allocator), created_at = RT_OLD, updated_at = RT_OLD})
	testing.expectf(t, ok, "action card %s: %s", id, err.message)
}

cs_total :: proc(t: ^testing.T, r: ^Rt) -> int {
	res, err := list_attention(&r.h.svc, ph_auth(), "all", "", true)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	return len(res.items)
}

@(test)
test_chain_archive_removes_cards_of_any_status_and_restore_brings_back_open_ones :: proc(t: ^testing.T) {
	r: Rt
	cs_open(t, &r, "cs_archive", .Delete)
	defer rt_close(&r)
	pending := cs_blocked(t, &r, "task_pending")
	snoozed := cs_blocked(t, &r, "task_snoozed")
	rt_set(t, &r, snoozed, domain.CARD_STATUS_SNOOZED, RT_OLD)
	resolved := rt_task_card(t, &r, "task_resolved", domain.CARD_STATUS_RESOLVED, .In_Progress)
	done := rt_task_card(t, &r, "task_done", domain.CARD_STATUS_ACCEPTED, .Completed)
	decided := cs_blocked(t, &r, "task_decided")
	rt_set(t, &r, decided, domain.CARD_STATUS_DISCARDED, RT_OLD)
	question := cs_question(t, &r, "q")
	answered := cs_question(t, &r, "decided_q")
	rt_set(t, &r, answered, domain.CARD_STATUS_REJECTED, RT_OLD)
	cs_action(t, &r, "crd_aa01", domain.CARD_STATUS_PENDING)
	cs_action(t, &r, "crd_aa02", domain.CARD_STATUS_PENDING)
	ph_store_snoozed(t, &r.h, "crd_aa02", "2099-01-01T00:00:00Z")
	cs_action(t, &r, "crd_aa03", domain.CARD_STATUS_ACCEPTED)
	cs_action(t, &r, "crd_aa04", "assigned") // unknown status
	pm_seed_memory_fixtures(t, &r.h)
	memory := attention_memory_card_id(pm_propose(t, &r.h, "m").memory_id)

	testing.expect_value(t, cs_status(&r, .Archived), domain.Error_Code.None)
	check_removed :: proc(t: ^testing.T, r: ^Rt, gone, kept: []domain.Card_ID) {
		for id in gone do testing.expectf(t, !rt_has(r, id), "%s removed", string(id))
		for id in kept do testing.expectf(t, rt_has(r, id), "%s kept", string(id))
	}
	gone := []domain.Card_ID{pending, snoozed, resolved, done, question, "crd_aa03"}
	kept := []domain.Card_ID{decided, answered, "crd_aa01", "crd_aa02", "crd_aa04", memory}
	check_removed(t, &r, gone, kept)

	// Neither reconcile nor a late notification brings them back while archived.
	rec := reconcile_attention(&r.h.svc)
	testing.expect_value(t, rec.failed, 0)
	ok, _ := project_task_card(&r.h.svc, PH_OWNER, "task_pending")
	testing.expect(t, ok, "late projection")
	check_removed(t, &r, gone, kept)

	testing.expect_value(t, cs_status(&r, .Active), domain.Error_Code.None)
	for id in ([]domain.Card_ID{pending, snoozed, question}) {
		c, found := ph_card(t, &r.h, id)
		testing.expectf(t, found && c.status == domain.CARD_STATUS_PENDING, "%s is back", string(id))
	}
	testing.expect(t, !rt_has(&r, resolved) && !rt_has(&r, done), "what no longer needs the user stays gone")
	// Decisions still stand: the restored chain does not ask again.
	c, _ := ph_card(t, &r.h, decided)
	testing.expect_value(t, c.status, domain.CARD_STATUS_DISCARDED)
	c, _ = ph_card(t, &r.h, answered)
	testing.expect_value(t, c.status, domain.CARD_STATUS_REJECTED)
	rec = reconcile_attention(&r.h.svc)
	testing.expect_value(t, rec.failed, 0)
	c, _ = ph_card(t, &r.h, decided)
	testing.expect_value(t, c.status, domain.CARD_STATUS_DISCARDED)
}

@(test)
test_chain_update_verb_archives_and_restores_cards_too :: proc(t: ^testing.T) {
	r: Rt
	cs_open(t, &r, "cs_update", .Delete)
	defer rt_close(&r)
	cid := cs_blocked(t, &r, "task_u")
	_, ok, err := taskchain_service.update_chain(&r.h.taskchains, ph_auth(), PH_CHAIN, {status = "archived"})
	testing.expect(t, ok, err.message)
	testing.expect(t, !rt_has(&r, cid), "removed")
	_, ok, err = taskchain_service.update_chain(&r.h.taskchains, ph_auth(), PH_CHAIN, {status = "active"})
	testing.expect(t, ok, err.message)
	testing.expect(t, rt_has(&r, cid), "back")
}

@(test)
test_chain_archive_placement_cards :: proc(t: ^testing.T) {
	r: Rt
	cs_open(t, &r, "cs_placement", .Delete)
	defer rt_close(&r)
	body := `{"schema_version":1,"failures":[{"phase":"work","agent_id":"agt_a","bridge_id":"br","source":"fleet","reason":"bridge_offline","message":"x","configuration":"c","fingerprint":"f"}]}`
	place :: proc(t: ^testing.T, r: ^Rt, id, status, body: string) -> domain.Card_ID {
		task := ph_task(id, .In_Progress, "2026-10-01T02:00:00Z")
		task.attempt_no = 2
		_, _, _ = iface.taskchain_save_task(&r.h.tasks, task)
		_, _ = taskv2.save_facet_verbatim(&r.h.engine, task, 2, taskv2.FACET_PLACEMENT, body, taskv2.FACET_WRITER_HUB)
		cid := attention_placement_card_id(task)
		_, ok, _ := iface.card_create(&r.h.cards, {card_id = cid, owner_user_id = PH_OWNER, title = "t", provider = CARD_PROVIDER_TASK_PLACEMENT, kind = domain.CARD_KIND_TASK, status = status, action_refs_json = strings.concatenate({`{"chain_id":"`, string(PH_CHAIN), `","task_id":"`, id, `"}`}, context.temp_allocator), created_at = RT_OLD, updated_at = RT_OLD})
		testing.expect(t, ok, "placement card")
		return cid
	}
	live := place(t, &r, "task_pl", domain.CARD_STATUS_PENDING, body)
	dismissed := place(t, &r, "task_pl_2", domain.CARD_STATUS_DISCARDED, body)
	testing.expect_value(t, cs_status(&r, .Archived), domain.Error_Code.None)
	testing.expect(t, !rt_has(&r, live), "a live placement card goes")
	testing.expect(t, rt_has(&r, dismissed), "a dismissal the same attempt could ask again is kept")
}

@(test)
test_chain_archive_dry_run_and_off_change_nothing :: proc(t: ^testing.T) {
	for mode in ([]retention.Mode{.Dry_Run, .Off}) {
		r: Rt
		cs_open(t, &r, fmt.tprintf("cs_mode_%v", mode), mode)
		defer rt_close(&r)
		cid := cs_blocked(t, &r, "task_m")
		question := cs_question(t, &r, "m")
		cs_action(t, &r, "crd_bb01", domain.CARD_STATUS_ACCEPTED)
		before := cs_total(t, &r)
		testing.expect_value(t, before, 2)
		testing.expect_value(t, cs_status(&r, .Archived), domain.Error_Code.None)
		rec := reconcile_attention(&r.h.svc)
		testing.expect_value(t, rec.failed, 0)
		testing.expect(t, rt_has(&r, cid) && rt_has(&r, question) && rt_has(&r, "crd_bb01"), "nothing deleted")
		c, _ := ph_card(t, &r.h, cid)
		testing.expect_value(t, c.status, domain.CARD_STATUS_PENDING)
		testing.expect_value(t, cs_total(t, &r), before)

		// Memory archive: the card is retired by the projector, as today.
		pm_seed_memory_fixtures(t, &r.h)
		m := pm_propose(t, &r.h, "m")
		_, ok, err := content_service.archive_memory(&r.h.content_svc, ph_auth(), m.memory_id)
		testing.expect(t, ok, err.message)
		mc, found := ph_card(t, &r.h, attention_memory_card_id(m.memory_id))
		testing.expect(t, found && mc.status == domain.CARD_STATUS_RESOLVED, "memory card resolved, not deleted")

		// A failed dry-run check must not stop the archive.
		testing.expect_value(t, cs_status(&r, .Active), domain.Error_Code.None)
		real_get := r.h.attention.list_chain_cards
		r.h.attention.list_chain_cards = cs_fail_list
		testing.expect_value(t, cs_status(&r, .Archived), domain.Error_Code.None)
		r.h.attention.list_chain_cards = real_get
	}
	// Not wired, or a policy never set: nothing is deleted by default.
	testing.expect_value(t, retention.mode_of(nil, CARD_RETENTION_POLICY), retention.Mode.Off)
	w: retention.Worker
	retention.register(&w, retention.Policy{name = CARD_RETENTION_POLICY})
	defer retention.destroy(&w)
	testing.expect_value(t, retention.mode_of(&w, CARD_RETENTION_POLICY), retention.Mode.Dry_Run)
}

cs_fail_list :: proc(ctx: rawptr, owner: domain.User_ID, chain: domain.Task_Chain_ID) -> ([]iface.Settled_Card, domain.Domain_Error) {
	return nil, domain.domain_error(.Internal_Error, "boom")
}

@(test)
test_chain_archive_leaves_other_chains_and_owners_alone :: proc(t: ^testing.T) {
	r: Rt
	cs_open(t, &r, "cs_isolation", .Delete)
	defer rt_close(&r)
	mine := cs_blocked(t, &r, "task_1")
	cs_chain(t, &r, "chain_b")
	other_task := cs_blocked(t, &r, "task_1_2", "chain_b") // id extends the archived chain's ticket id
	other_question := cs_question(t, &r, "b", "chain_b")
	standalone := cs_question(t, &r, "solo", "")
	cs_action(t, &r, "crd_cc01", domain.CARD_STATUS_ACCEPTED, chain = "chain_b")
	// Another owner's card that names this chain.
	cs_action(t, &r, "crd_cc02", domain.CARD_STATUS_ACCEPTED, owner = "usr_other")
	cs_action(t, &r, "crd_cc03", domain.CARD_STATUS_ACCEPTED, chain = "")
	// This owner's card that claims a ticket of another chain, by its id.
	rt_card(t, &r, "crd_task_missing", domain.CARD_PROVIDER_TASK_VALIDATION, domain.CARD_STATUS_PENDING, RT_OLD)

	testing.expect_value(t, cs_status(&r, .Archived), domain.Error_Code.None)
	testing.expect(t, !rt_has(&r, mine), "the archived chain's card goes")
	for id in ([]domain.Card_ID{other_task, other_question, standalone, "crd_cc01", "crd_cc02", "crd_cc03", "crd_task_missing"}) {
		testing.expectf(t, rt_has(&r, id), "%s untouched", string(id))
	}
	// The hook itself checks the owner and the status, whoever calls it.
	err := card_source_gone_proc(&r.h.svc, "usr_other", .Chain, string(PH_CHAIN))
	testing.expect(t, err.code != .None, "another owner cannot remove by this chain")
	err = card_source_gone_proc(&r.h.svc, PH_OWNER, .Chain, "chain_b")
	testing.expect(t, err.code != .None, "an active chain's cards are never removed")
	testing.expect(t, rt_has(&r, other_task) && rt_has(&r, "crd_cc02"), "still untouched")
}

@(private = "file")
cs_deletes: int
@(private = "file")
cs_real_delete: iface.Attention_Delete_Card_Proc

@(test)
test_chain_archive_failed_check_or_delete_removes_nothing :: proc(t: ^testing.T) {
	r: Rt
	cs_open(t, &r, "cs_fail", .Delete)
	defer rt_close(&r)
	first := cs_blocked(t, &r, "task_a")
	second := cs_blocked(t, &r, "task_b")
	expect_kept :: proc(t: ^testing.T, r: ^Rt, first, second: domain.Card_ID, what: string) {
		testing.expectf(t, cs_status(r, .Archived) != .None, "%s: archive refused", what)
		testing.expectf(t, cs_chain_status(r) == .Active, "%s: chain still active", what)
		testing.expectf(t, rt_has(r, first) && rt_has(r, second), "%s: every card kept", what)
	}
	att := &r.h.attention

	real_list := att.list_chain_cards
	att.list_chain_cards = cs_fail_list
	expect_kept(t, &r, first, second, "list")
	att.list_chain_cards = real_list

	// The source check of a decided card.
	question := cs_question(t, &r, "f")
	rt_set(t, &r, question, domain.CARD_STATUS_ACCEPTED, RT_OLD)
	real_msg := att.latest_actionable_message
	att.latest_actionable_message = rt_fail_message
	expect_kept(t, &r, first, second, "check")
	att.latest_actionable_message = real_msg

	// The second delete fails after the first one succeeded.
	cs_deletes = 0
	cs_real_delete = att.delete_card
	att.delete_card = proc(ctx: rawptr, card: iface.Settled_Card) -> (bool, domain.Domain_Error) {
		cs_deletes += 1
		if cs_deletes == 2 do return false, domain.domain_error(.Internal_Error, "boom")
		return cs_real_delete(ctx, card)
	}
	expect_kept(t, &r, first, second, "delete")
	testing.expect_value(t, cs_deletes, 2)

	// A row that changed under the delete.
	att.delete_card = proc(ctx: rawptr, card: iface.Settled_Card) -> (bool, domain.Domain_Error) { return false, {} }
	expect_kept(t, &r, first, second, "changed")
	att.delete_card = cs_real_delete

	// The caller's own transaction failing later also keeps the cards.
	uow, opened, _ := iface.unit_of_work_begin(&r.h.factory)
	if !testing.expect(t, opened, "begin") do return
	testing.expect_value(t, cs_status(&r, .Archived), domain.Error_Code.None)
	testing.expect(t, !rt_has(&r, first), "removed inside the open transaction")
	iface.unit_of_work_rollback(&uow)
	testing.expect(t, rt_has(&r, first) && rt_has(&r, second), "rolled back with the archive")
	testing.expect_value(t, cs_chain_status(&r), domain.Task_Chain_Status.Active)

	testing.expect_value(t, cs_status(&r, .Archived), domain.Error_Code.None)
	testing.expect(t, !rt_has(&r, first) && !rt_has(&r, second), "a retry succeeds")
}

@(test)
test_memory_archive_removes_its_card_in_the_same_transaction :: proc(t: ^testing.T) {
	r: Rt
	cs_open(t, &r, "cs_memory", .Delete)
	defer rt_close(&r)
	pm_seed_memory_fixtures(t, &r.h)
	for status in ([]string{domain.CARD_STATUS_PENDING, domain.CARD_STATUS_SNOOZED, domain.CARD_STATUS_ACCEPTED, domain.CARD_STATUS_DISCARDED, domain.CARD_STATUS_RESOLVED}) {
		m := pm_propose(t, &r.h, status)
		other := attention_memory_card_id(pm_propose(t, &r.h, "other").memory_id)
		cid := attention_memory_card_id(m.memory_id)
		rt_set(t, &r, cid, status, RT_OLD)

		// A failed delete keeps the card and the memory.
		real_delete := r.h.attention.delete_card
		r.h.attention.delete_card = proc(ctx: rawptr, card: iface.Settled_Card) -> (bool, domain.Domain_Error) {
			return false, domain.domain_error(.Internal_Error, "boom")
		}
		_, ok, _ := content_service.archive_memory(&r.h.content_svc, ph_auth(), m.memory_id)
		r.h.attention.delete_card = real_delete
		testing.expect(t, !ok && rt_has(&r, cid), "refused, card kept")
		row, _, _ := iface.content_get_memory(&r.h.content, m.memory_id)
		testing.expect_value(t, row.status, "pending")

		_, archived, err := content_service.archive_memory(&r.h.content_svc, ph_auth(), m.memory_id)
		testing.expect(t, archived, err.message)
		testing.expectf(t, !rt_has(&r, cid), "%s card removed", status)
		testing.expect(t, rt_has(&r, other), "another proposal's card is untouched")
		rec := reconcile_attention(&r.h.svc)
		testing.expect_value(t, rec.failed, 0)
		testing.expect(t, !rt_has(&r, cid), "and does not come back")
	}
}

// A hub restart: new connection, new services, nothing in memory.
@(test)
test_archive_removal_and_restore_survive_a_restart :: proc(t: ^testing.T) {
	r: Rt
	cs_open(t, &r, "cs_restart", .Delete)
	defer rt_close(&r)
	cid := cs_blocked(t, &r, "task_r")
	question := cs_question(t, &r, "r")
	pm_seed_memory_fixtures(t, &r.h)
	m := pm_propose(t, &r.h, "m")
	_, _, _ = content_service.archive_memory(&r.h.content_svc, ph_auth(), m.memory_id)
	testing.expect_value(t, cs_status(&r, .Archived), domain.Error_Code.None)

	restart :: proc(t: ^testing.T, r: ^Rt) {
		sqlite.close(&r.h.conn)
		conn, ok, err := sqlite.open(r.h.path)
		testing.expectf(t, ok, "reopen: %s", err.message)
		r.h.conn = conn
		rec := reconcile_attention(&r.h.svc) // runs at startup
		testing.expect_value(t, rec.failed, 0)
	}
	restart(t, &r)
	testing.expect(t, !rt_has(&r, cid) && !rt_has(&r, question) && !rt_has(&r, attention_memory_card_id(m.memory_id)), "still removed after a restart")

	// The hub stopped between the restore and its projections: reconcile repairs.
	hook := r.h.taskchains.card_source
	r.h.taskchains.card_source.restored = nil
	notifier := r.h.engine.attention
	r.h.engine.attention = nil
	testing.expect_value(t, cs_status(&r, .Active), domain.Error_Code.None)
	testing.expect(t, !rt_has(&r, cid) && !rt_has(&r, question), "restore notification lost")
	r.h.taskchains.card_source = hook
	r.h.engine.attention = notifier
	restart(t, &r)
	testing.expect(t, rt_has(&r, cid) && rt_has(&r, question), "reconcile after the restart brings both back")
}

// A chain archived before deletion was turned on is hidden, not deleted: turning
// the policy on is not a backfill of live cards.
@(test)
test_chain_archived_before_delete_mode_is_hidden_and_can_return :: proc(t: ^testing.T) {
	r: Rt
	cs_open(t, &r, "cs_flip", .Dry_Run)
	defer rt_close(&r)
	cid := cs_blocked(t, &r, "task_f")
	testing.expect_value(t, cs_status(&r, .Archived), domain.Error_Code.None)
	retention.set_mode(&r.w.policies[0], .Delete)
	rec := reconcile_attention(&r.h.svc)
	testing.expect_value(t, rec.failed, 0)
	c, found := ph_card(t, &r.h, cid)
	testing.expect(t, found && c.status == domain.CARD_STATUS_RESOLVED, "hidden")
	testing.expect_value(t, cs_status(&r, .Active), domain.Error_Code.None)
	c, _ = ph_card(t, &r.h, cid)
	testing.expect_value(t, c.status, domain.CARD_STATUS_PENDING)

	// A chain that cannot be read leaves the card as it is.
	real_get := r.h.tasks.get_chain
	r.h.tasks.get_chain = proc(ctx: rawptr, id: domain.Task_Chain_ID) -> (domain.Task_Chain, bool, domain.Domain_Error) {
		return {}, false, domain.domain_error(.Internal_Error, "boom")
	}
	ok, _ := project_task_card(&r.h.svc, PH_OWNER, "task_f")
	r.h.tasks.get_chain = real_get
	testing.expect(t, !ok, "projection reports the failure")
	c, _ = ph_card(t, &r.h, cid)
	testing.expect_value(t, c.status, domain.CARD_STATUS_PENDING)
}
