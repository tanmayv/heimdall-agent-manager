package card

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent_service "odin_test:hub/service/agent"
import content_service "odin_test:hub/service/content"
import retention "odin_test:hub/service/retention"
import taskv2 "odin_test:hub/service/taskv2"

// Deleting a card (plan v6, section 3), on a real migrated database with the
// services wired as in the app.

CD_PLACEMENT :: `{"schema_version":1,"failures":[{"phase":"review","agent_id":"agt_a","role":"named","bridge_id":"br_off","source":"fleet","reason":"bridge_offline","message":"offline reviewer","configuration":"config_a","fingerprint":"%s"}]}`

cd_open :: proc(t: ^testing.T, r: ^Rt, name: string) {
	cs_open(t, r, name, retention.Mode.Delete)
	pm_seed_memory_fixtures(t, &r.h)
}

cd_review :: proc(t: ^testing.T, r: ^Rt, id: string, attempt := 1, updated_at := "2026-10-01T02:00:00Z") -> domain.Card_ID {
	task := ph_task(id, .In_Progress, updated_at)
	task.state = .In_Review
	task.requires_user_approval = true
	task.attempt_no = attempt
	ph_save_task(t, &r.h, task)
	return attention_task_card_id(task.task_id)
}

cd_place :: proc(t: ^testing.T, r: ^Rt, id, fingerprint: string) -> domain.Card_ID {
	task := ph_task(id, .In_Progress, "2026-10-01T02:00:00Z")
	task.state = .Ready
	ph_save_task(t, &r.h, task)
	cd_place_again(t, r, task, fingerprint)
	return attention_placement_card_id(task)
}

cd_place_again :: proc(t: ^testing.T, r: ^Rt, task: domain.Task, fingerprint: string) {
	body, _ := strings.replace_all(CD_PLACEMENT, "%s", fingerprint, context.temp_allocator)
	_, saved := taskv2.save_facet_verbatim(&r.h.engine, task, task.attempt_no, taskv2.FACET_PLACEMENT, body, taskv2.FACET_WRITER_HUB)
	testing.expect(t, saved.code == .None, saved.message)
	_, _ = project_task_card(&r.h.svc, PH_OWNER, task.task_id)
}

// cd_sources is everything a delete must not touch.
CD_SOURCE_TABLES :: []string{"tasks", "task_events", "task_reviews", "task_leases", "chat_messages", "chat_conversations", "memories"}

cd_changes :: proc(t: ^testing.T, r: ^Rt) {
	for table in CD_SOURCE_TABLES {
		for op in ([]string{"INSERT", "UPDATE", "DELETE"}) {
			sql := fmt.tprintf("CREATE TEMP TRIGGER cd_%s_%s BEFORE %s ON main.%s BEGIN SELECT RAISE(ABORT, 'a delete touched its source'); END;", table, op, op, table)
			testing.expectf(t, sqlite.exec(&r.h.conn, sql), "guard %s on %s", op, table)
		}
	}
}

cd_status :: proc(t: ^testing.T, r: ^Rt, id: domain.Card_ID, want: string, why: string, loc := #caller_location) {
	c, found := ph_card(t, &r.h, id)
	testing.expectf(t, found && c.status == want, "%s: %s is %q, want %q", why, id, c.status, want, loc = loc)
}

@(test)
test_delete_changes_only_the_card_for_every_type :: proc(t: ^testing.T) {
	r: Rt
	cd_open(t, &r, "del_types")
	defer rt_close(&r)
	mem := pm_propose(t, &r.h, "Keep this memory")
	made, created, cerr := create_card(&r.h.svc, ph_auth(), {title = "Archive the memory", provider = "agent", operations_json = strings.concatenate({`[{"op":"memory.archive","args":{"memory_id":"`, mem.memory_id, `"}}]`}, context.temp_allocator)})
	testing.expect(t, created, cerr.message)
	ids := []domain.Card_ID{
		cd_review(t, &r, "task_review"),
		cs_blocked(t, &r, "task_blocked"),
		cs_question(t, &r, "question"),
		attention_memory_card_id(mem.memory_id),
		cd_place(t, &r, "task_place", "fp"),
		made.card_id,
	}
	for id in ids do cd_status(t, &r, id, domain.CARD_STATUS_PENDING, "shown first")
	before: [6]domain.Card
	for id, i in ids do before[i], _ = ph_card(t, &r.h, id)

	// Any write to a source aborts from here on.
	cd_changes(t, &r)
	for id, i in ids {
		gone, ok, err := discard_card(&r.h.svc, ph_auth(), id, {expected_request = attention_request_key(before[i])})
		testing.expectf(t, ok && gone.status == domain.CARD_STATUS_DISCARDED, "%s: %s", id, err.message)
		after, _ := ph_card(t, &r.h, id)
		same := after
		same.status, same.updated_at = before[i].status, before[i].updated_at
		testing.expectf(t, after.status == domain.CARD_STATUS_DISCARDED && !attention_card_differs(same, before[i]), "%s: only its status changed", id)
		_, twice, again := discard_card(&r.h.svc, ph_auth(), id)
		testing.expectf(t, twice || again.code == .Conflict, "deleting twice is harmless: %s", again.message)
	}
	testing.expect_value(t, cs_total(t, &r), 0)
	task, _, _ := iface.taskchain_get_task(&r.h.tasks, "task_blocked")
	testing.expect_value(t, task.blocked_on_json, PH_BLOCK)
	m, _, _ := iface.content_get_memory(&r.h.content, mem.memory_id)
	testing.expect_value(t, m.status, "pending")
}

// The ticket page reads the task row and its reviews, never the card.
@(test)
test_deleted_review_still_waits_on_its_ticket :: proc(t: ^testing.T) {
	r: Rt
	cd_open(t, &r, "del_ticket")
	defer rt_close(&r)
	id := cd_review(t, &r, "task_review")
	before, _, _ := iface.taskchain_get_task(&r.h.tasks, "task_review")
	_, ok, err := discard_card(&r.h.svc, ph_auth(), id)
	testing.expect(t, ok, err.message)
	after, _, _ := iface.taskchain_get_task(&r.h.tasks, "task_review")
	testing.expect(t, after.state == .In_Review && after.requires_user_approval && after.attempt_no == before.attempt_no && after.updated_at == before.updated_at && after.blocked_on_json == before.blocked_on_json, "the ticket is unchanged")
	kind, badge := taskv2.user_attention(&r.h.engine, after)
	testing.expect(t, kind == .Review && badge == "review", "the ticket still waits for the user")
	reviews, _ := iface.taskchain_list_reviews_by_task(&r.h.tasks, "task_review", PH_OWNER)
	testing.expect_value(t, len(reviews), 0)
	_, accepted, aerr := accept_card(&r.h.svc, ph_auth(), id)
	testing.expect(t, !accepted && aerr.code == .Conflict, "a deleted card is not an approval path")
}

@(test)
test_delete_refuses_a_newer_request_than_shown :: proc(t: ^testing.T) {
	r: Rt
	cd_open(t, &r, "del_stale")
	defer rt_close(&r)
	conflict :: proc(t: ^testing.T, r: ^Rt, id: domain.Card_ID, shown: Card_Decision, why: string, loc := #caller_location) {
		_, ok, err := discard_card(&r.h.svc, ph_auth(), id, shown)
		testing.expectf(t, !ok && err.code == .Conflict, "%s: %s", why, err.message, loc = loc)
		cd_status(t, r, id, domain.CARD_STATUS_PENDING, why, loc)
	}
	key :: proc(t: ^testing.T, r: ^Rt, id: domain.Card_ID) -> Card_Decision {
		c, _ := ph_card(t, &r.h, id)
		return {expected_request = attention_request_key(c)}
	}

	review := cd_review(t, &r, "task_review")
	shown := key(t, &r, review)
	_ = cd_review(t, &r, "task_review", 2, "2026-10-01T03:00:00Z")
	conflict(t, &r, review, shown, "review: newer attempt (key)")
	conflict(t, &r, review, {has_expected_attempt = true, expected_attempt_no = 1}, "review: newer attempt")

	blocked := cs_blocked(t, &r, "task_blocked")
	shown = key(t, &r, blocked)
	asked := ph_task("task_blocked", .In_Validation, "2026-10-01T03:00:00Z")
	asked.blocked_on_json = `{"kind":"human","reason":"Which region?"}`
	ph_save_task(t, &r.h, asked)
	conflict(t, &r, blocked, shown, "block: newer (key)")
	conflict(t, &r, blocked, {expected_block = attention_block_id(PH_BLOCK)}, "block: newer")

	question := cs_question(t, &r, "question")
	shown = key(t, &r, question)
	ph_message(t, &r.h, "msg_next", "chat_question", "inst_question", "agent_to_user", "2026-10-01T04:00:00Z", `{"options":["A","B"]}`)
	conflict(t, &r, question, shown, "message: newer (key)")
	conflict(t, &r, question, {expected_message_id = "msg_question"}, "message: newer")

	mem := pm_propose(t, &r.h, "Keep this memory")
	mem_card := attention_memory_card_id(mem.memory_id)
	shown = key(t, &r, mem_card)
	edited := mem
	edited.body = "Edited in the same second"
	_, saved, merr := content_service.save_memory(&r.h.content_svc, edited, ph_auth())
	testing.expect(t, saved, merr.message)
	conflict(t, &r, mem_card, shown, "memory: edited")

	place := cd_place(t, &r, "task_place", "fp_1")
	shown = key(t, &r, place)
	task, _, _ := iface.taskchain_get_task(&r.h.tasks, "task_place")
	cd_place_again(t, &r, task, "fp_2")
	conflict(t, &r, place, shown, "placement: newer failure")
	conflict(t, &r, place, {has_expected_attempt = true, expected_attempt_no = 7}, "placement: another attempt")

	made, created, _ := create_card(&r.h.svc, ph_auth(), {title = "Approve it", provider = "agent"})
	testing.expect(t, created, "created")
	shown = key(t, &r, made.card_id)
	_, updated, _ := update_card(&r.h.svc, ph_auth(), made.card_id, {has_title = true, title = "Approve something else"})
	testing.expect(t, updated, "updated")
	conflict(t, &r, made.card_id, shown, "action card: changed")

	// The source moved on but the stored card does not know yet.
	stale := cd_review(t, &r, "task_missed")
	missed, _, _ := iface.taskchain_get_task(&r.h.tasks, "task_missed")
	missed.attempt_no, missed.updated_at = 2, "2026-10-01T05:00:00Z"
	_, wrote, _ := iface.taskchain_save_task(&r.h.tasks, missed)
	testing.expect(t, wrote, "write without notifying the projector")
	conflict(t, &r, stale, {}, "unprojected newer attempt")
	// The refusal brought the card up to date: a reload shows the new attempt,
	// which can be deleted.
	reloaded, _ := ph_card(t, &r.h, stale)
	testing.expect(t, strings.contains(reloaded.guard_json, `"expected_attempt":2`), "the card shows the newer attempt")
	_, deleted, derr := discard_card(&r.h.svc, ph_auth(), stale, {expected_request = attention_request_key(reloaded)})
	testing.expect(t, deleted, derr.message)

	ended := cd_review(t, &r, "task_ended")
	over, _, _ := iface.taskchain_get_task(&r.h.tasks, "task_ended")
	over.state = .Done
	_, _, _ = iface.taskchain_save_task(&r.h.tasks, over)
	_, gone, gerr := discard_card(&r.h.svc, ph_auth(), ended)
	testing.expect(t, !gone && gerr.code == .Conflict, gerr.message)
	cd_status(t, &r, ended, domain.CARD_STATUS_RESOLVED, "the source no longer asks")
}

@(test)
test_deleted_card_returns_only_for_a_new_request :: proc(t: ^testing.T) {
	r: Rt
	cd_open(t, &r, "del_returns")
	defer rt_close(&r)
	mem := pm_propose(t, &r.h, "Keep this memory")
	review, blocked, question := cd_review(t, &r, "task_review"), cs_blocked(t, &r, "task_blocked"), cs_question(t, &r, "question")
	mem_card, place := attention_memory_card_id(mem.memory_id), cd_place(t, &r, "task_place", "fp_1")
	ids := []domain.Card_ID{review, blocked, question, mem_card, place}
	for id in ids {
		_, ok, err := discard_card(&r.h.svc, ph_auth(), id)
		testing.expectf(t, ok, "%s: %s", id, err.message)
	}
	// Reconcile, rewritten source rows and retention of a week-old delete.
	testing.expect_value(t, reconcile_attention(&r.h.svc).failed, 0)
	_ = cd_review(t, &r, "task_review", 1, "2026-10-09T00:00:00Z")
	ph_save_task(t, &r.h, ph_task("task_blocked", .In_Validation, "2026-10-09T00:00:00Z"))
	ph_save_task(t, &r.h, ph_task("task_place", .In_Progress, "2026-10-09T00:00:00Z"))
	for id in ids do cd_status(t, &r, id, domain.CARD_STATUS_DISCARDED, "rewritten source")
	for id in ids do rt_set(t, &r, id, domain.CARD_STATUS_DISCARDED, RT_OLD)
	_ = rt_run(&r)
	testing.expect_value(t, reconcile_attention(&r.h.svc).failed, 0)
	for id in ids do cd_status(t, &r, id, domain.CARD_STATUS_DISCARDED, "after retention")
	// Out of the user's hands for a while, then the same attempt waits again.
	held := ph_task("task_review", .In_Progress, "2026-10-10T00:00:00Z")
	held.state, held.attempt_no = .In_Progress, 1
	ph_save_task(t, &r.h, held)
	_ = cd_review(t, &r, "task_review", 1, "2026-10-11T00:00:00Z")
	cd_status(t, &r, review, domain.CARD_STATUS_DISCARDED, "same attempt again")

	// Something new brings each one back.
	_ = cd_review(t, &r, "task_review", 2, "2026-10-12T00:00:00Z")
	asked := ph_task("task_blocked", .In_Validation, "2026-10-12T00:00:00Z")
	asked.blocked_on_json = `{"kind":"human","reason":"Which region?"}`
	ph_save_task(t, &r.h, asked)
	ph_message(t, &r.h, "msg_next", "chat_question", "inst_question", "agent_to_user", "2026-10-12T00:00:00Z", `{"options":["A","B"]}`)
	edited := mem
	edited.body = "A changed proposal"
	_, saved, merr := content_service.save_memory(&r.h.content_svc, edited, ph_auth())
	testing.expect(t, saved, merr.message)
	place_task, _, _ := iface.taskchain_get_task(&r.h.tasks, "task_place")
	cd_place_again(t, &r, place_task, "fp_2")
	for id in ids do cd_status(t, &r, id, domain.CARD_STATUS_PENDING, "a new request")
}

// One card serves one agent's questions in turn. When a newer one is answered in
// another conversation, the deleted one becomes the latest again.
@(test)
test_deleted_question_stays_deleted_after_a_newer_one_is_answered :: proc(t: ^testing.T) {
	r: Rt
	cd_open(t, &r, "del_two_chats")
	defer rt_close(&r)
	card := cs_question(t, &r, "question")
	_, ok, err := discard_card(&r.h.svc, ph_auth(), card)
	testing.expect(t, ok, err.message)
	ph_conversation(t, &r.h, "chat_second", "inst_question")
	ph_message(t, &r.h, "msg_second", "chat_second", "inst_question", "agent_to_user", "2026-10-02T00:00:00Z", `{"options":["A","B"]}`)
	cd_status(t, &r, card, domain.CARD_STATUS_PENDING, "the second question shows")
	ph_message(t, &r.h, "msg_answer", "chat_second", "inst_question", "user_to_agent", "2026-10-02T01:00:00Z", "{}")
	c, _ := ph_card(t, &r.h, card)
	testing.expect_value(t, c.source_marker, "msg_question")
	testing.expect_value(t, c.status, domain.CARD_STATUS_DISCARDED)
	testing.expect_value(t, reconcile_attention(&r.h.svc).failed, 0)
	cd_status(t, &r, card, domain.CARD_STATUS_DISCARDED, "reconcile")
	ph_message(t, &r.h, "msg_third", "chat_second", "inst_question", "agent_to_user", "2026-10-03T00:00:00Z", `{"options":["A","B"]}`)
	cd_status(t, &r, card, domain.CARD_STATUS_PENDING, "a third question is new")
}

@(test)
test_only_the_owner_deletes_a_card :: proc(t: ^testing.T) {
	r: Rt
	cd_open(t, &r, "del_owner")
	defer rt_close(&r)
	agents: agent_service.Agent_Service
	agents.agents = &r.h.agents
	r.h.svc.agents = &agents
	agent := contracts.Auth_Context{kind = .Instance_Token, user_id = string(PH_OWNER), agent_instance_id = "inst_prop"}
	bridge := contracts.Auth_Context{kind = .Bridge_Token, user_id = string(PH_OWNER), bridge_id = "brg_x"}
	own, created, cerr := create_card(&r.h.svc, agent, {title = "Approve it", provider = "agent"})
	testing.expect(t, created, cerr.message)
	other_agent := agent
	other_agent.agent_instance_id = "inst_other"
	users, users_ok, _ := create_card(&r.h.svc, ph_auth(), {title = "The user's own", provider = "agent"})
	testing.expect(t, users_ok, "user card")
	_, took, terr := discard_card(&r.h.svc, other_agent, own.card_id)
	testing.expect(t, !took && terr.code == .Forbidden, "another agent's card")
	cd_status(t, &r, own.card_id, domain.CARD_STATUS_PENDING, "another agent's card")
	mem := pm_propose(t, &r.h, "Keep this memory")
	for id in ([]domain.Card_ID{cd_review(t, &r, "task_review"), cs_question(t, &r, "question"), attention_memory_card_id(mem.memory_id), cd_place(t, &r, "task_place", "fp"), users.card_id}) {
		for auth in ([]contracts.Auth_Context{agent, bridge, ph_auth("usr_other")}) {
			_, ok, err := discard_card(&r.h.svc, auth, id)
			testing.expectf(t, !ok && (err.code == .Forbidden || err.code == .Not_Found), "%v: %s", auth.kind, err.message)
			removed, _ := delete_card(&r.h.svc, auth, id)
			testing.expectf(t, !removed, "%v must not remove the row", auth.kind)
			for status in ([]string{domain.CARD_STATUS_DISCARDED, domain.CARD_STATUS_REJECTED, domain.CARD_STATUS_RESOLVED, "other"}) {
				_, patched, _ := update_card(&r.h.svc, auth, id, {has_status = true, status = status})
				testing.expectf(t, !patched, "%v must not set the status %s", auth.kind, status)
			}
			_, expired, _ := update_card(&r.h.svc, auth, id, {has_ttl_at = true, ttl_at = RT_OLD})
			testing.expectf(t, !expired, "%v must not expire a card", auth.kind)
		}
		cd_status(t, &r, id, domain.CARD_STATUS_PENDING, "kept")
	}
	// Its own action card it may withdraw, while it is open.
	_, withdrawn, werr := discard_card(&r.h.svc, agent, own.card_id)
	testing.expect(t, withdrawn, werr.message)
	cd_status(t, &r, own.card_id, domain.CARD_STATUS_DISCARDED, "withdrawn")
	decided, made, _ := create_card(&r.h.svc, agent, {title = "Decided", provider = "agent"})
	testing.expect(t, made, "second card")
	_, accepted, aerr := accept_card(&r.h.svc, ph_auth(), decided.card_id)
	testing.expect(t, accepted, aerr.message)
	_, late, lerr := discard_card(&r.h.svc, agent, decided.card_id)
	testing.expect(t, !late && lerr.code == .Conflict, "a decided card keeps its decision")
	// Removing the row of a projected card would bring the request back.
	_, hard := delete_card(&r.h.svc, ph_auth(), attention_memory_card_id(mem.memory_id))
	testing.expect_value(t, hard.code, domain.Error_Code.Conflict)
}

@(test)
test_delete_is_rolled_back_when_the_card_write_fails :: proc(t: ^testing.T) {
	r: Rt
	cd_open(t, &r, "del_rollback")
	defer rt_close(&r)
	id := cd_review(t, &r, "task_review")
	testing.expect(t, sqlite.exec(&r.h.conn, "CREATE TEMP TRIGGER cd_fail BEFORE UPDATE ON main.cards BEGIN SELECT RAISE(ABORT, 'disk'); END;"), "fail card writes")
	_, ok, err := discard_card(&r.h.svc, ph_auth(), id)
	testing.expect(t, !ok && err.code == .Internal_Error, err.message)
	testing.expect(t, sqlite.exec(&r.h.conn, "DROP TRIGGER cd_fail;"), "restore card writes")
	cd_status(t, &r, id, domain.CARD_STATUS_PENDING, "nothing changed")
}

// Archiving in delete mode compares the stored row: one still stored as snoozed
// must not block it.
@(test)
test_archive_removes_a_stored_snoozed_memory_card :: proc(t: ^testing.T) {
	r: Rt
	cd_open(t, &r, "del_snoozed_archive")
	defer rt_close(&r)
	mem := pm_propose(t, &r.h, "Keep this memory")
	id := attention_memory_card_id(mem.memory_id)
	ph_store_snoozed(t, &r.h, id, "2099-01-01T00:00:00Z")
	_, ok, err := content_service.archive_memory(&r.h.content_svc, ph_auth(), mem.memory_id)
	testing.expect(t, ok, err.message)
	testing.expect(t, !rt_has(&r, id), "removed with its memory")
}

CD_HELD :: `{"kind":"human","reason":"Which database should I use?","hold":{"kind":"hold","reason":"later"}}`

// A hold moves the ticket's updated_at and takes it out of the user's hands; the
// release gives the same request back.
@(test)
test_deleted_ticket_card_survives_a_hold_retention_and_archive :: proc(t: ^testing.T) {
	r: Rt
	cd_open(t, &r, "del_hold")
	defer rt_close(&r)
	id := cs_blocked(t, &r, "task_blocked")
	_, ok, err := discard_card(&r.h.svc, ph_auth(), id)
	testing.expect(t, ok, err.message)
	held := ph_task("task_blocked", .In_Validation, "2026-10-09T00:00:00Z")
	held.blocked_on_json = CD_HELD
	ph_save_task(t, &r.h, held)
	rt_set(t, &r, id, domain.CARD_STATUS_DISCARDED, RT_OLD)
	_ = rt_run(&r)
	cd_status(t, &r, id, domain.CARD_STATUS_DISCARDED, "held: retention keeps it")
	ph_save_task(t, &r.h, ph_task("task_blocked", .In_Validation, "2026-10-10T00:00:00Z"))
	testing.expect_value(t, reconcile_attention(&r.h.svc).failed, 0)
	cd_status(t, &r, id, domain.CARD_STATUS_DISCARDED, "released")

	held.updated_at = "2026-10-11T00:00:00Z"
	ph_save_task(t, &r.h, held)
	testing.expect_value(t, cs_status(&r, .Archived), domain.Error_Code.None)
	cd_status(t, &r, id, domain.CARD_STATUS_DISCARDED, "archived while held")
	testing.expect_value(t, cs_status(&r, .Active), domain.Error_Code.None)
	ph_save_task(t, &r.h, ph_task("task_blocked", .In_Validation, "2026-10-12T00:00:00Z"))
	testing.expect_value(t, reconcile_attention(&r.h.svc).failed, 0)
	cd_status(t, &r, id, domain.CARD_STATUS_DISCARDED, "restored and released")

	// Once the ticket is finished the row may go.
	done := ph_task("task_blocked", .Completed, "2026-10-13T00:00:00Z")
	ph_save_task(t, &r.h, done)
	rt_set(t, &r, id, domain.CARD_STATUS_DISCARDED, RT_OLD)
	_ = rt_run(&r)
	testing.expect(t, !rt_has(&r, id), "a finished ticket's row is removed")
}

// An agent that is not running keeps the ticket with the user even under a hold.
@(test)
test_deleted_agent_not_running_card_survives_a_hold :: proc(t: ^testing.T) {
	r: Rt
	cd_open(t, &r, "del_not_running")
	defer rt_close(&r)
	save :: proc(t: ^testing.T, r: ^Rt, block, at: string) {
		task := ph_task("task_down", .In_Validation, at)
		task.blocked_on_json = block
		ph_save_task(t, &r.h, task)
	}
	BLOCK :: `{"kind":"agent_not_running","reason":"The machine is offline","since_ms":1}`
	HELD :: `{"kind":"agent_not_running","reason":"The machine is offline","since_ms":1,"hold":{"kind":"hold","reason":"later","checkpoint_requested":true}}`
	id := attention_task_card_id("task_down")
	save(t, &r, BLOCK, "2026-10-01T02:00:00Z")
	cd_status(t, &r, id, domain.CARD_STATUS_PENDING, "shown first")
	before, _ := ph_card(t, &r.h, id)
	save(t, &r, HELD, "2026-10-01T03:00:00Z")
	cd_status(t, &r, id, domain.CARD_STATUS_PENDING, "still shown while held")
	during, _ := ph_card(t, &r.h, id)
	testing.expect_value(t, during.guard_json, before.guard_json)
	_, ok, err := discard_card(&r.h.svc, ph_auth(), id, {expected_request = attention_request_key(before), expected_block = attention_block_id(BLOCK)})
	testing.expect(t, ok, err.message)
	save(t, &r, BLOCK, "2026-10-01T04:00:00Z")
	cd_status(t, &r, id, domain.CARD_STATUS_DISCARDED, "released")
	save(t, &r, HELD, "2026-10-01T05:00:00Z")
	cd_status(t, &r, id, domain.CARD_STATUS_DISCARDED, "held again")
	save(t, &r, `{"kind":"agent_not_running","reason":"The machine is offline","since_ms":2}`, "2026-10-01T06:00:00Z")
	cd_status(t, &r, id, domain.CARD_STATUS_PENDING, "a new failure")
}

// A row that shows something else now still remembers what was deleted before.
@(test)
test_cleanup_keeps_the_memory_of_deleted_requests :: proc(t: ^testing.T) {
	r: Rt
	cd_open(t, &r, "del_memory")
	defer rt_close(&r)
	// Question: A (no chain) deleted, B (in the chain) shown on the same row.
	question := cs_question(t, &r, "question", "")
	_, ok, err := discard_card(&r.h.svc, ph_auth(), question)
	testing.expect(t, ok, err.message)
	ph_conversation(t, &r.h, "chat_second", "inst_question")
	ph_message(t, &r.h, "msg_second", "chat_second", "inst_question", "agent_to_user", "2026-10-02T00:00:00Z", `{"options":["A","B"]}`)
	// Ticket: its review deleted, a block on the same attempt shown.
	ticket := cd_review(t, &r, "task_both", 0)
	_, ok, err = discard_card(&r.h.svc, ph_auth(), ticket)
	testing.expect(t, ok, err.message)
	_ = cs_blocked(t, &r, "task_both")
	plain := cs_blocked(t, &r, "task_plain")
	for id in ([]domain.Card_ID{question, ticket, plain}) do cd_status(t, &r, id, domain.CARD_STATUS_PENDING, "shown")

	testing.expect_value(t, cs_status(&r, .Archived), domain.Error_Code.None)
	for id in ([]domain.Card_ID{question, ticket}) do cd_status(t, &r, id, domain.CARD_STATUS_RESOLVED, "kept, off the lists")
	testing.expect(t, !rt_has(&r, plain), "a row that remembers nothing goes as before")
	testing.expect_value(t, cs_total(t, &r), 0)
	for id in ([]domain.Card_ID{question, ticket}) do rt_set(t, &r, id, domain.CARD_STATUS_RESOLVED, RT_OLD)
	_ = rt_run(&r)
	for id in ([]domain.Card_ID{question, ticket}) do cd_status(t, &r, id, domain.CARD_STATUS_RESOLVED, "after retention")

	testing.expect_value(t, cs_status(&r, .Active), domain.Error_Code.None)
	for id in ([]domain.Card_ID{question, ticket, plain}) do cd_status(t, &r, id, domain.CARD_STATUS_PENDING, "restored")
	ph_message(t, &r.h, "msg_answer", "chat_second", "inst_question", "user_to_agent", "2026-10-02T01:00:00Z", "{}")
	_ = cd_review(t, &r, "task_both", 0, "2026-10-14T00:00:00Z")
	testing.expect_value(t, reconcile_attention(&r.h.svc).failed, 0)
	cd_status(t, &r, question, domain.CARD_STATUS_DISCARDED, "A is not asked again")
	cd_status(t, &r, ticket, domain.CARD_STATUS_DISCARDED, "the review is not asked again")
}

// The memory is bounded: the oldest deleted request is forgotten first.
@(test)
test_deleted_request_memory_is_bounded :: proc(t: ^testing.T) {
	card := domain.Card{provider = domain.CARD_PROVIDER_MESSAGE_OPTIONS, status = domain.CARD_STATUS_DISCARDED, source_marker = "msg_0", details_json = "{}"}
	for i in 1 ..= DISCARDED_REQUESTS_MAX + 1 {
		next := domain.Card{provider = card.provider, source_marker = fmt.tprintf("msg_%d", i), details_json = "{}"}
		testing.expect(t, carry_discarded(card, &next), "a new request")
		card = next
		card.status = domain.CARD_STATUS_DISCARDED
	}
	testing.expect_value(t, len(attention_json_list(card.details_json, DISCARDED_REQUESTS_FIELD)), DISCARDED_REQUESTS_MAX)
	oldest := domain.Card{provider = card.provider, source_marker = "msg_0", details_json = "{}"}
	_ = carry_discarded(card, &oldest)
	testing.expect_value(t, oldest.status, domain.CARD_STATUS_PENDING)
	recent := domain.Card{provider = card.provider, source_marker = "msg_2", details_json = "{}"}
	_ = carry_discarded(card, &recent)
	testing.expect_value(t, recent.status, domain.CARD_STATUS_DISCARDED)
}
