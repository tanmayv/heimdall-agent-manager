package card

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import retention "odin_test:hub/service/retention"
import taskv2 "odin_test:hub/service/taskv2"

// Retention of settled cards (plan A5), against a real migrated database and the
// real projector, with the worker's clock fixed.

RT_NOW    :: "2026-11-30T00:00:00Z" // 7-day cutoff: 2026-11-23T00:00:00Z
RT_OLD    :: "2026-11-01T00:00:00Z"
RT_RECENT :: "2026-11-25T00:00:00Z"

Rt :: struct {
	h: Projector_Harness,
	clock: platform.Clock,
	w: retention.Worker,
}

rt_open :: proc(t: ^testing.T, r: ^Rt, name: string, mode := retention.Mode.Delete) {
	ph_open(t, &r.h, name)
	r.clock = platform.Clock{now = proc(ctx: platform.Clock_Context) -> string { return RT_NOW }}
	r.h.svc.clock = &r.clock
	r.h.content_svc.clock = &r.clock
	r.w = retention.Worker{uow_factory = &r.h.factory, clock = &r.clock, sleep = proc(d: time.Duration) {}, check_budget = time.Minute}
	retention.register(&r.w, card_retention_policy(&r.h.svc))
	retention.set_mode(&r.w.policies[0], mode)
}

rt_close :: proc(r: ^Rt) {
	retention.destroy(&r.w)
	ph_close(&r.h)
}

rt_run :: proc(r: ^Rt) -> retention.Run_Stats {
	return retention.run_policy(&r.w, &r.w.policies[0])
}

rt_set :: proc(t: ^testing.T, r: ^Rt, id: domain.Card_ID, status, updated_at: string) {
	ok, err := iface.card_update_status(&r.h.cards, id, status, updated_at)
	testing.expectf(t, ok, "set %s %s: %s", string(id), status, err.message)
}

rt_card :: proc(t: ^testing.T, r: ^Rt, id, provider, status, updated_at: string) {
	_, ok, err := iface.card_create(&r.h.cards, domain.Card{card_id = domain.Card_ID(id), owner_user_id = PH_OWNER, title = "t", provider = provider, status = status, created_at = RT_OLD, updated_at = updated_at})
	testing.expectf(t, ok, "create %s: %s", id, err.message)
}

rt_has :: proc(r: ^Rt, id: domain.Card_ID) -> bool {
	_, ok, _ := iface.card_get(&r.h.cards, id)
	return ok
}

// rt_task_card projects a blocked task's card, settles it, and moves the task on.
rt_task_card :: proc(t: ^testing.T, r: ^Rt, id, status: string, after: Ph_Status, settled_at := RT_OLD) -> domain.Card_ID {
	ph_save_task(t, &r.h, ph_task(id, .In_Validation, "2026-10-01T02:00:00Z"))
	cid := attention_task_card_id(domain.Task_ID(id))
	rt_set(t, r, cid, status, RT_OLD)
	ph_save_task(t, &r.h, ph_task(id, after, "2026-10-01T03:00:00Z"))
	rt_set(t, r, cid, status, settled_at)
	return cid
}

@(test)
test_retention_deletes_only_old_settled_cards_whose_source_is_done :: proc(t: ^testing.T) {
	r: Rt
	rt_open(t, &r, "ret_basic")
	defer rt_close(&r)
	for status in ([]string{domain.CARD_STATUS_ACCEPTED, domain.CARD_STATUS_REJECTED, domain.CARD_STATUS_DISCARDED, domain.CARD_STATUS_RESOLVED}) {
		_ = rt_task_card(t, &r, fmt.tprintf("task_%s", status), status, .Completed)
		_ = rt_task_card(t, &r, fmt.tprintf("task_open_%s", status), status, .In_Progress)
		_ = rt_task_card(t, &r, fmt.tprintf("task_recent_%s", status), status, .Completed, RT_RECENT)
	}
	// Live and unknown statuses are never touched, however old.
	rt_card(t, &r, "crd_aa01", "curator_llm", domain.CARD_STATUS_PENDING, RT_OLD)
	rt_card(t, &r, "crd_aa02", "curator_llm", domain.CARD_STATUS_PENDING, RT_OLD)
	ph_store_snoozed(t, &r.h, "crd_aa02", "2099-01-01T00:00:00Z")
	rt_card(t, &r, "crd_aa03", "curator_llm", "assigned", RT_OLD)
	rt_card(t, &r, "crd_aa04", "curator_llm", domain.CARD_STATUS_ACCEPTED, RT_OLD)

	stats := rt_run(&r)
	testing.expect(t, !stats.failed, stats.failed_stage)
	// 4 finished + 3 open-but-moved-on tasks + 1 settled action card. The card the
	// user deleted on an open task stays: the task may ask the same again.
	testing.expect_value(t, stats.deleted, 8)
	testing.expect(t, rt_has(&r, attention_task_card_id("task_open_discarded")), "deleted card of an open task kept")
	for status in ([]string{domain.CARD_STATUS_ACCEPTED, domain.CARD_STATUS_REJECTED, domain.CARD_STATUS_DISCARDED, domain.CARD_STATUS_RESOLVED}) {
		testing.expectf(t, !rt_has(&r, attention_task_card_id(domain.Task_ID(fmt.tprintf("task_%s", status)))), "%s deleted", status)
		testing.expectf(t, rt_has(&r, attention_task_card_id(domain.Task_ID(fmt.tprintf("task_recent_%s", status)))), "recent %s kept", status)
	}
	testing.expect(t, rt_has(&r, "crd_aa01") && rt_has(&r, "crd_aa02") && rt_has(&r, "crd_aa03"), "pending, snoozed and unknown status kept")
	testing.expect(t, !rt_has(&r, "crd_aa04"), "settled action card deleted")
}

@(test)
test_retention_keeps_a_decision_its_source_still_needs :: proc(t: ^testing.T) {
	r: Rt
	rt_open(t, &r, "ret_source_live")
	defer rt_close(&r)
	for status in ([]string{domain.CARD_STATUS_ACCEPTED, domain.CARD_STATUS_REJECTED, domain.CARD_STATUS_DISCARDED}) {
		id := fmt.tprintf("task_live_%s", status)
		ph_save_task(t, &r.h, ph_task(id, .In_Validation, "2026-10-01T02:00:00Z"))
		rt_set(t, &r, attention_task_card_id(domain.Task_ID(id)), status, RT_OLD)
	}
	// In review and waiting on the user: kept on the task row alone.
	review := ph_task("task_review", .In_Progress, "2026-10-01T02:00:00Z")
	review.state = .In_Review
	review.requires_user_approval = true
	ph_save_task(t, &r.h, review)
	review_id := attention_task_card_id("task_review")
	if !rt_has(&r, review_id) do rt_card(t, &r, string(review_id), domain.CARD_PROVIDER_TASK_VALIDATION, domain.CARD_STATUS_DISCARDED, RT_OLD)
	rt_set(t, &r, review_id, domain.CARD_STATUS_DISCARDED, RT_OLD)

	stats := rt_run(&r)
	testing.expect_value(t, stats.deleted, 0)
	testing.expect_value(t, retention.kept_for(stats, CARD_KEPT_SOURCE_LIVE), 4)

	// The kept rows still do their job: reconcile brings nothing back.
	rec := reconcile_attention(&r.h.svc)
	testing.expect_value(t, rec.failed, 0)
	for status in ([]string{domain.CARD_STATUS_ACCEPTED, domain.CARD_STATUS_REJECTED, domain.CARD_STATUS_DISCARDED}) {
		c, _ := ph_card(t, &r.h, attention_task_card_id(domain.Task_ID(fmt.tprintf("task_live_%s", status))))
		testing.expect_value(t, c.status, status)
	}
}

// A live task that does not qualify right now but has not changed since the
// decision could qualify again with the very same marker.
@(test)
test_retention_keeps_a_decision_whose_marker_could_return :: proc(t: ^testing.T) {
	r: Rt
	rt_open(t, &r, "ret_marker")
	defer rt_close(&r)
	cid := rt_task_card(t, &r, "task_marker", domain.CARD_STATUS_DISCARDED, .In_Progress)
	c, _ := ph_card(t, &r.h, cid)
	// Same updated_at as the decided marker, block gone.
	task := ph_task("task_marker", .In_Progress, "2026-10-01T02:00:00Z")
	testing.expect_value(t, c.source_marker, ph_marker(task.updated_at))
	_, saved, _ := iface.taskchain_save_task(&r.h.tasks, task)
	testing.expect(t, saved, "rewind the task")
	legacy_id := rt_task_card(t, &r, "task_marker_legacy", domain.CARD_STATUS_DISCARDED, .In_Progress)
	current, _ := ph_card(t, &r.h, legacy_id)
	legacy := current
	legacy.source_marker = fmt.tprintf("v2|backlog|blocked|%s|0|%s", PH_BLOCK, task.updated_at)
	upgraded, changed := next_attention_card_state(legacy, current, true, RT_NOW)
	testing.expect(t, changed && upgraded.status == domain.CARD_STATUS_DISCARDED, "a marker format upgrade must not reopen the user's decision")
	_, stored, store_err := iface.card_update(&r.h.cards, legacy)
	if !testing.expect(t, stored, store_err.message) do return
	task.task_id = "task_marker_legacy"
	_, saved, _ = iface.taskchain_save_task(&r.h.tasks, task)
	testing.expect(t, saved, "rewind the legacy task too")

	stats := rt_run(&r)
	testing.expect_value(t, stats.deleted, 0)
	testing.expect_value(t, retention.kept_for(stats, CARD_KEPT_DECISION_LIVE), 2)
}

@(test)
test_retention_message_memory_and_placement_sources :: proc(t: ^testing.T) {
	r: Rt
	rt_open(t, &r, "ret_sources")
	defer rt_close(&r)
	h := &r.h

	// Message: kept while unanswered, deleted once read.
	ph_conversation(t, h, "chat_a", "inst_a")
	ph_message(t, h, "msg_a", "chat_a", "inst_a", "agent_to_user", "2026-10-01T01:00:00Z", `{"options":["Yes","No"]}`)
	msg := attention_message_card_id("inst_a")
	rt_set(t, &r, msg, domain.CARD_STATUS_DISCARDED, RT_OLD)
	// Memory: kept while the proposal is pending.
	pm_seed_memory_fixtures(t, h)
	m := pm_propose(t, h, "vault:v2:m")
	mem := attention_memory_card_id(m.memory_id)
	rt_set(t, &r, mem, domain.CARD_STATUS_DISCARDED, RT_OLD)
	// Placement: kept while the attempt's failures stand.
	task := ph_task("task_pl", .In_Progress, "2026-10-01T02:00:00Z")
	task.attempt_no = 2
	_, _, _ = iface.taskchain_save_task(&h.tasks, task)
	body := `{"schema_version":1,"failures":[{"phase":"work","agent_id":"agt_a","bridge_id":"br","source":"fleet","reason":"bridge_offline","message":"x","configuration":"c","fingerprint":"f"}]}`
	_, _ = taskv2.save_facet_verbatim(&h.engine, task, 2, taskv2.FACET_PLACEMENT, body, taskv2.FACET_WRITER_HUB)
	pl := attention_placement_card_id(task)
	rt_card(t, &r, string(pl), CARD_PROVIDER_TASK_PLACEMENT, domain.CARD_STATUS_DISCARDED, RT_OLD)
	old_pl := domain.Card_ID("crd_placement_task_pl_1")
	rt_card(t, &r, string(old_pl), CARD_PROVIDER_TASK_PLACEMENT, domain.CARD_STATUS_DISCARDED, RT_OLD)

	stats := rt_run(&r)
	testing.expect(t, !stats.failed, stats.failed_stage)
	testing.expect_value(t, stats.deleted, 1)
	testing.expect(t, !rt_has(&r, old_pl), "an older attempt's placement card goes")
	testing.expect_value(t, retention.kept_for(stats, CARD_KEPT_SOURCE_LIVE), 3)

	// Failures cleared: the dismissed card stays (the same failure could return on
	// this attempt), a system-resolved one may go.
	_, _ = taskv2.save_facet_verbatim(&h.engine, task, 2, taskv2.FACET_PLACEMENT, `{"schema_version":1,"failures":[]}`, taskv2.FACET_WRITER_HUB)
	stats = rt_run(&r)
	testing.expect_value(t, retention.kept_for(stats, CARD_KEPT_DECISION_LIVE), 1)
	rt_set(t, &r, pl, domain.CARD_STATUS_RESOLVED, RT_OLD)

	ph_message(t, h, "msg_answer_a", "chat_a", "inst_a", "user_to_agent", RT_OLD, "{}")
	testing.expect(t, sqlite.exec(&h.conn, "UPDATE memories SET status = 'active' WHERE status = 'pending';"), "approve memory")
	stats = rt_run(&r)
	testing.expect_value(t, stats.deleted, 3)
	testing.expect(t, !rt_has(&r, msg) && !rt_has(&r, mem) && !rt_has(&r, pl), "all gone once their sources are done")
	_ = reconcile_attention(&h.svc)
	testing.expect(t, !rt_has(&r, msg) && !rt_has(&r, mem) && !rt_has(&r, pl), "and none comes back")
}

@(test)
test_retention_keeps_what_it_does_not_recognise :: proc(t: ^testing.T) {
	r: Rt
	rt_open(t, &r, "ret_unknown")
	defer rt_close(&r)
	// Id and provider disagree, a future projected type, and a malformed placement id.
	rt_card(t, &r, "crd_task_x", "curator_llm", domain.CARD_STATUS_ACCEPTED, RT_OLD)
	rt_card(t, &r, "crd_question_abc", "grouped_question", domain.CARD_STATUS_ACCEPTED, RT_OLD)
	rt_card(t, &r, "crd_bb01", domain.CARD_PROVIDER_TASK_VALIDATION, domain.CARD_STATUS_ACCEPTED, RT_OLD)
	rt_card(t, &r, "crd_placement_bad", CARD_PROVIDER_TASK_PLACEMENT, domain.CARD_STATUS_ACCEPTED, RT_OLD)
	rt_card(t, &r, "crd_bb02", "curator_llm", domain.CARD_STATUS_ACCEPTED, "not-a-time")
	stats := rt_run(&r)
	testing.expect_value(t, stats.deleted, 0)
	testing.expect_value(t, retention.kept_for(stats, CARD_KEPT_UNKNOWN_TYPE), 4)
	// Another owner's task never decides about this owner's card.
	other := ph_task("task_other", .Completed, "2026-10-01T02:00:00Z")
	other.owner_user_id = "usr_other"
	_, _, _ = iface.taskchain_save_task(&r.h.tasks, other)
	rt_card(t, &r, "crd_task_task_other", domain.CARD_PROVIDER_TASK_VALIDATION, domain.CARD_STATUS_ACCEPTED, RT_OLD)
	stats = rt_run(&r)
	testing.expect_value(t, stats.deleted, 0)
	testing.expect_value(t, retention.kept_for(stats, CARD_KEPT_OWNER_MISMATCH), 1)
}

rt_fail_get_task :: proc(ctx: rawptr, id: domain.Task_ID) -> (domain.Task, bool, domain.Domain_Error) {
	return {}, false, domain.domain_error(.Internal_Error, "boom")
}

rt_fail_message :: proc(ctx: rawptr, owner: domain.User_ID, id: string) -> (domain.Chat_Message, bool, int, domain.Domain_Error) {
	return {}, false, 0, domain.domain_error(.Internal_Error, "boom")
}

@(test)
test_retention_failed_source_check_deletes_nothing :: proc(t: ^testing.T) {
	r: Rt
	rt_open(t, &r, "ret_fail_closed")
	defer rt_close(&r)
	h := &r.h
	// An approvable row sorts first, so a rollback is observable.
	rt_card(t, &r, "crd_00ok", "curator_llm", domain.CARD_STATUS_ACCEPTED, "2026-10-30T00:00:00Z")
	cid := rt_task_card(t, &r, "task_f", domain.CARD_STATUS_ACCEPTED, .Completed)

	real_get := h.tasks.get_task
	h.tasks.get_task = rt_fail_get_task
	stats := rt_run(&r)
	h.tasks.get_task = real_get
	testing.expect(t, stats.failed, "task read failure fails the run")
	testing.expect_value(t, stats.failed_stage, "check")
	testing.expect(t, rt_has(&r, "crd_00ok") && rt_has(&r, cid), "nothing in the batch was deleted")

	h.taskchains.engine = nil
	_ = rt_run(&r) // resumes after the failing row, reaches the end
	stats = rt_run(&r)
	h.taskchains.engine = &h.engine
	testing.expect(t, stats.failed, "no engine is a failed check, not 'nothing qualifies'")
	testing.expect(t, rt_has(&r, "crd_00ok") && rt_has(&r, cid), "still nothing deleted")

	rt_card(t, &r, "crd_msg_inst_z", domain.CARD_PROVIDER_MESSAGE_OPTIONS, domain.CARD_STATUS_ACCEPTED, "2026-10-29T00:00:00Z")
	real_msg := h.attention.latest_actionable_message
	h.attention.latest_actionable_message = rt_fail_message
	_ = rt_run(&r)
	stats = rt_run(&r)
	h.attention.latest_actionable_message = real_msg
	testing.expect(t, rt_has(&r, "crd_msg_inst_z"), "message read failure keeps the card")
}

@(test)
test_retention_dry_run_and_off :: proc(t: ^testing.T) {
	r: Rt
	rt_open(t, &r, "ret_modes", .Dry_Run)
	defer rt_close(&r)
	cid := rt_task_card(t, &r, "task_m", domain.CARD_STATUS_ACCEPTED, .Completed)
	stats := rt_run(&r)
	testing.expect_value(t, stats.would_delete, 1)
	testing.expect_value(t, stats.deleted, 0)
	testing.expect(t, rt_has(&r, cid), "dry run keeps the row")
	retention.set_mode(&r.w.policies[0], .Off)
	stats = rt_run(&r)
	testing.expect_value(t, stats.examined, 0)
	retention.set_mode(&r.w.policies[0], .Delete)
	testing.expect_value(t, rt_run(&r).deleted, 1)
	testing.expect(t, !rt_has(&r, cid), "delete mode deletes it")
}

@(test)
test_retention_deleted_card_does_not_reappear_and_a_new_ask_does :: proc(t: ^testing.T) {
	r: Rt
	rt_open(t, &r, "ret_reappear")
	defer rt_close(&r)
	done := rt_task_card(t, &r, "task_done", domain.CARD_STATUS_REJECTED, .Completed)
	open := rt_task_card(t, &r, "task_open", domain.CARD_STATUS_REJECTED, .In_Progress)
	testing.expect_value(t, rt_run(&r).deleted, 2)
	for _ in 0 ..< 2 {
		rec := reconcile_attention(&r.h.svc)
		testing.expect_value(t, rec.failed, 0)
		_, _ = project_task_card(&r.h.svc, PH_OWNER, "task_done")
		_, _ = project_task_card(&r.h.svc, PH_OWNER, "task_open")
		testing.expect(t, !rt_has(&r, done) && !rt_has(&r, open), "deleted cards stay deleted")
	}
	// A genuinely new question still reaches the user.
	ph_save_task(t, &r.h, ph_task("task_open", .In_Validation, "2026-11-29T00:00:00Z"))
	c, found := ph_card(t, &r.h, open)
	testing.expect(t, found && c.status == domain.CARD_STATUS_PENDING, "new ask is a new card")
}

@(test)
test_settled_card_delete_is_compare_and_delete :: proc(t: ^testing.T) {
	r: Rt
	rt_open(t, &r, "ret_cad")
	defer rt_close(&r)
	rt_card(t, &r, "crd_cc01", "curator_llm", domain.CARD_STATUS_ACCEPTED, RT_OLD)
	rows, err := iface.attention_list_settled_cards(&r.h.attention, RT_NOW, "", "", 10)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	if !testing.expect_value(t, len(rows), 1) do return
	rt_set(t, &r, "crd_cc01", domain.CARD_STATUS_PENDING, RT_OLD)
	ok, _ := iface.attention_delete_settled_card(&r.h.attention, rows[0])
	testing.expect(t, !ok, "reactivated row is not deleted")
	rt_set(t, &r, "crd_cc01", domain.CARD_STATUS_ACCEPTED, RT_RECENT)
	ok, _ = iface.attention_delete_settled_card(&r.h.attention, rows[0])
	testing.expect(t, !ok, "re-settled row is not deleted")
	live := rows[0]
	live.status = domain.CARD_STATUS_PENDING
	rt_set(t, &r, "crd_cc01", domain.CARD_STATUS_PENDING, RT_OLD)
	ok, _ = iface.attention_delete_settled_card(&r.h.attention, live)
	testing.expect(t, !ok, "a pending row can never be deleted through this path")
}

// ---- concurrency ----

Rt_Race :: struct {
	r: ^Rt,
	done, reconcile_failed, projected: bool,
	errors, runs, deleted: int,
}

// Retention holds the transaction, so a projection of the same card waits, sees
// the delete, and re-creates the card only from its source's current state.
@(test)
test_retention_batch_and_projection_serialize :: proc(t: ^testing.T) {
	r: Rt
	rt_open(t, &r, "ret_serialize")
	defer rt_close(&r)
	r.h.svc.uow_factory = &r.h.factory
	cid := rt_task_card(t, &r, "task_s", domain.CARD_STATUS_ACCEPTED, .Completed)
	race := Rt_Race{r = &r}

	// From inside the batch (after the check, before the commit), start a
	// projection and prove it cannot finish until the batch ends.
	Hook :: struct {
		real: retention.Policy,
		race: ^Rt_Race,
		worker: ^thread.Thread,
		projection_at_gate: sync.Sema,
		begin_attempted, finished_inside: bool,
	}
	hook := Hook{real = r.w.policies[0].policy, race = &race}
	observed := iface.Unit_Of_Work_Factory{ctx = &hook, begin = proc(ctx: rawptr) -> (iface.Unit_Of_Work, bool, domain.Domain_Error) {
		k := (^Hook)(ctx)
		k.begin_attempted = true
		sync.sema_post(&k.projection_at_gate)
		return iface.unit_of_work_begin(&k.race.r.h.factory)
	}}
	r.h.svc.uow_factory = &observed
	p := &r.w.policies[0].policy
	p.ctx = &hook
	p.list = proc(ctx: rawptr, cutoff, a, b: string, limit: int) -> ([]retention.Candidate, domain.Domain_Error) {
		k := (^Hook)(ctx)
		return k.real.list(k.real.ctx, cutoff, a, b, limit)
	}
	p.may_delete = proc(ctx: rawptr, c: retention.Candidate) -> (retention.Verdict, domain.Domain_Error) {
		k := (^Hook)(ctx)
		return k.real.may_delete(k.real.ctx, c)
	}
	p.delete_batch = proc(ctx: rawptr, rows: []retention.Candidate) -> (int, domain.Domain_Error) {
		k := (^Hook)(ctx)
		n, err := k.real.delete_batch(k.real.ctx, rows)
		{
			context.allocator = runtime.heap_allocator()
			k.worker = thread.create_and_start_with_data(k, proc(data: rawptr) {
				context.allocator = runtime.heap_allocator()
				observed := (^Hook)(data)
				q := observed.race
				// Also signal on exit so a projection that skips begin fails
				// the assertion instead of hanging the test.
				defer sync.sema_post(&observed.projection_at_gate)
				ok, _ := project_task_card(&q.r.h.svc, PH_OWNER, "task_s")
				sync.atomic_store(&q.projected, ok)
				sync.atomic_store(&q.done, true)
			})
		}
		sync.sema_wait(&k.projection_at_gate)
		k.finished_inside = sync.atomic_load(&k.race.done)
		// Lock order: the waiting projection does not hold projector_mutex.
		if sync.mutex_try_lock(&k.race.r.h.svc.projector_mutex) {
			sync.mutex_unlock(&k.race.r.h.svc.projector_mutex)
		} else {
			k.race.errors += 1
		}
		return n, err
	}
	stats := rt_run(&r)
	thread.join(hook.worker)
	thread.destroy(hook.worker)
	testing.expect_value(t, stats.deleted, 1)
	testing.expect(t, hook.begin_attempted && !hook.finished_inside, "projection reaches the transaction gate and waits for the batch")
	testing.expect_value(t, race.errors, 0)
	testing.expect(t, sync.atomic_load(&race.projected), "projection completes after it")
	testing.expect(t, !rt_has(&r, cid), "and does not bring the card back")
}

// Retention, projections and reconciliation hammer the same cards. Whatever the
// interleaving: no run fails, every decision a live source still needs is kept
// as decided, and no finished card survives or returns.
@(test)
test_retention_races_projection_and_reconcile :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	r: Rt
	rt_open(t, &r, "ret_race")
	defer rt_close(&r)
	r.h.svc.uow_factory = &r.h.factory
	r.h.svc.card_changed = {}
	N :: 20
	for i in 0 ..< N {
		live := fmt.tprintf("task_l%d", i)
		ph_save_task(t, &r.h, ph_task(live, .In_Validation, "2026-10-01T02:00:00Z"))
		rt_set(t, &r, attention_task_card_id(domain.Task_ID(live)), domain.CARD_STATUS_DISCARDED, RT_OLD)
		_ = rt_task_card(t, &r, fmt.tprintf("task_d%d", i), domain.CARD_STATUS_ACCEPTED, .Completed)
	}
	race := Rt_Race{r = &r}
	gc := thread.create_and_start_with_data(&race, proc(data: rawptr) {
		context.allocator = runtime.heap_allocator()
		q := (^Rt_Race)(data)
		for !sync.atomic_load(&q.done) {
			s := rt_run(q.r)
			if s.failed do q.errors += 1
			q.deleted += s.deleted
			q.runs += 1
		}
	})
	rec := thread.create_and_start_with_data(&race, proc(data: rawptr) {
		context.allocator = runtime.heap_allocator()
		q := (^Rt_Race)(data)
		for _ in 0 ..< 15 {
			s := reconcile_attention(&q.r.h.svc)
			if s.failed > 0 do sync.atomic_store(&q.reconcile_failed, true)
		}
	})
	for _ in 0 ..< 10 {
		for i in 0 ..< N {
			ok, err := project_task_card(&r.h.svc, PH_OWNER, domain.Task_ID(fmt.tprintf("task_l%d", i)))
			testing.expect(t, ok, err.message)
			ok, err = project_task_card(&r.h.svc, PH_OWNER, domain.Task_ID(fmt.tprintf("task_d%d", i)))
			testing.expect(t, ok, err.message)
		}
	}
	thread.join(rec)
	thread.destroy(rec)
	sync.atomic_store(&race.done, true)
	thread.join(gc)
	thread.destroy(gc)
	testing.expect(t, race.runs > 0, "retention ran")
	testing.expect_value(t, race.errors, 0)
	testing.expect(t, !race.reconcile_failed, "no reconcile failed")
	testing.expect_value(t, race.deleted, N)
	for i in 0 ..< N {
		c, found := ph_card(t, &r.h, attention_task_card_id(domain.Task_ID(fmt.tprintf("task_l%d", i))))
		testing.expect(t, found && c.status == domain.CARD_STATUS_DISCARDED, "live decision kept")
		testing.expect(t, !rt_has(&r, attention_task_card_id(domain.Task_ID(fmt.tprintf("task_d%d", i)))), "finished card gone for good")
	}
}

@(test)
test_settled_list_uses_the_partial_index :: proc(t: ^testing.T) {
	r: Rt
	rt_open(t, &r, "ret_index")
	defer rt_close(&r)
	// INDEXED BY makes the prepare fail unless the partial index can serve the query.
	_, err := iface.attention_list_settled_cards(&r.h.attention, RT_NOW, "", "", 10)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect(t, sqlite.exec(&r.h.conn, "DROP INDEX idx_cards_settled;"), "drop index")
	_, err = iface.attention_list_settled_cards(&r.h.attention, RT_NOW, "", "", 10)
	testing.expect_value(t, err.code, domain.Error_Code.Internal_Error)
	stats := rt_run(&r)
	testing.expect(t, stats.failed && stats.failed_stage == "list", "retention stops rather than scanning")
}

// Run real SQLite batches with the production check budget. Report measured
// time for each run (including BEGIN and COMMIT), but do not assert host speed.
@(test)
test_retention_batch_pages_many_settled_cards :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	r: Rt
	rt_open(t, &r, "ret_batch_page")
	defer rt_close(&r)
	r.w.check_budget = 0 // production default
	r.w.max_batches = 1
	N :: 450
	// All seed writes commit once. The timed path still uses its own normal
	// SQLite transaction for each batch.
	{
		uow, opened, open_err := iface.unit_of_work_begin(&r.h.factory)
		if !testing.expect(t, opened, open_err.message) do return
		committed := false
		defer if !committed do iface.unit_of_work_rollback(&uow)
		for i in 0 ..< N {
			_ = rt_task_card(t, &r, fmt.tprintf("task_bulk_%03d", i), domain.CARD_STATUS_ACCEPTED, .Completed)
		}
		committed = true // Commit consumes the UoW even on error.
		ok, err := iface.unit_of_work_commit(&uow)
		if !testing.expect(t, ok, err.message) do return
	}
	total, batches := 0, 0
	for _ in 0 ..= N {
		started := time.tick_now()
		stats := rt_run(&r)
		elapsed := time.tick_since(started)
		if !testing.expect(t, !stats.failed, stats.failed_stage) do return
		if !testing.expect(t, stats.batches <= 1 && stats.examined <= 200, "each transaction examines at most 200 rows") do return
		total += stats.deleted
		batches += stats.batches
		if stats.examined > 0 do fmt.printfln("cards retention timing: %d rows in %v", stats.examined, elapsed)
		if stats.complete do break
		if !testing.expect(t, stats.deleted > 0, "each non-final batch makes progress") do return
	}
	testing.expect_value(t, total, N)
	testing.expect(t, batches >= 3, "more than 200 rows are paged")
}
