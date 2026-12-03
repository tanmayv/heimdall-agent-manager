package taskv2

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

@(test)
test_withdraw_coordinator_submission_preserves_history_and_requires_fresh_user_approval :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "withdraw_coord")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := coordinator_chain(t, fx, "chain_withdraw_coord")
	task := publish_coordinator_task(t, fx, chain, "task_plan", `{"goal":"Plan","acceptance":["Review the plan"],"assignee":"agt_c","reviewers":["user"],"budget":{"max_attempts":1}}`)
	auth := inst_auth("inst_coord")
	first, granted, grant_err := lease_next(&fx.svc, auth, {})
	if !testing.expect(t, granted && first.status == "granted", grant_err.message) do return

	key: [32]byte
	key[0] = 3
	keyring, key_ok := vault.keyring_from_single_key("u1", {1, 2, 3, 4, 5, 6, 7, 8}, 1, key[:])
	if !testing.expect(t, key_ok) do return
	old_plan, old_ok := vault.seal(transmute([]byte)string("# First draft"), &keyring, context.temp_allocator)
	new_plan, new_ok := vault.seal(transmute([]byte)string("# Replacement draft"), &keyring, context.temp_allocator)
	if !testing.expect(t, old_ok && new_ok) do return
	old_ask := `{"v":1,"headline":"Review the first draft","gist":["Initial proposal"]}`
	original, submitted, submit_err := lease_submit(&fx.svc, auth, {summary = "First draft", plan = old_plan, user_ask_json = old_ask, vcs_json = GREEN_VCS})
	if !testing.expect(t, submitted && original.task.state == .In_Review, submit_err.message) do return
	_, held := lease_of(fx, "inst_coord")
	testing.expect(t, !held, "a coordinator no longer has a waiting lease at withdrawal time")
	before, _ := user_attention(&fx.svc, original.task)
	testing.expect_value(t, before, User_Attention.Review)
	testing.expect_value(t, catalog_count(fx, "task.review_requested_from_user"), 1)

	_, denied, forbidden := lease_withdraw(&fx.svc, inst_auth("inst_w1"), {"task_plan", "Not my plan"})
	testing.expect(t, !denied && forbidden.code == .Forbidden, forbidden.message)
	_, blank, invalid := lease_withdraw(&fx.svc, auth, {"task_plan", "  "})
	testing.expect(t, !blank && invalid.code == .Validation_Failed, invalid.message)
	other := publish_coordinator_task(t, fx, chain, "task_other")
	busy, has_other, other_err := lease_next(&fx.svc, auth, {})
	if !testing.expect(t, has_other && busy.task.task_id == other.task_id, other_err.message) do return
	_, resumed_busy, busy_err := lease_withdraw(&fx.svc, auth, {"task_plan", "The rollout scope changed."})
	testing.expect(t, !resumed_busy && busy_err.code == .Conflict, busy_err.message)
	testing.expect_value(t, get_task(fx, "task_plan").state, domain.Task_State.In_Review)
	testing.expect_value(t, count_events(fx, "task_plan", EV_SUBMISSION_WITHDRAWN), 0)
	testing.expect_value(t, scalar_int(fx, "SELECT resolved_generation FROM event_topics WHERE topic_key='task.task_plan.review_request';"), 0)
	// Clear the unrelated claim without posting any verdict on task_plan.
	_, parked, park_err := lease_block(&fx.svc, auth, {lease_id = busy.lease.lease_id, waiting_on_json = `{"kind":"coordinator","reason":"Work stays separate"}`})
	if !testing.expect(t, parked, park_err.message) do return
	replacement, withdrawn, withdraw_err := lease_withdraw(&fx.svc, auth, {"task_plan", "  The rollout scope changed.  "})
	if !testing.expect(t, withdrawn, withdraw_err.message) do return
	testing.expect(t, replacement.task.task_id == task.task_id && replacement.task.state == .In_Progress)
	testing.expect(t, replacement.lease.lease_id != first.lease.lease_id && replacement.lease.attempt_no == 2)
	testing.expect(t, replacement.lease.phase == domain.LEASE_PHASE_ACTIVE && replacement.lease.holder_instance_id == "inst_coord")
	testing.expect(t, strings.contains(replacement.pack_json, `"why":"submission_withdrawn"`))
	testing.expect_value(t, jsonx.extract_string(last_event_payload(fx, "task_plan", EV_SUBMISSION_WITHDRAWN), "reason", "", true), "The rollout scope changed.")
	testing.expect_value(t, scalar_int(fx, "SELECT resolved_generation FROM event_topics WHERE topic_key='task.task_plan.review_request';"), 1)
	attention, _ := user_attention(&fx.svc, replacement.task)
	testing.expect_value(t, attention, User_Attention.None)
	_, stale_during_work, _ := user_review(&fx.svc, user_auth(), task.task_id, {verdict = "approve"})
	testing.expect(t, !stale_during_work)

	resubmission, resubmitted, second_err := lease_submit(&fx.svc, auth, {lease_id = replacement.lease.lease_id, summary = "Replacement draft", plan = new_plan, vcs_json = GREEN_VCS})
	if !testing.expect(t, resubmitted && resubmission.task.state == .In_Review, second_err.message) do return
	for token, i in ([?]string{old_plan, new_plan}) {
		facet, exists := get_facet(&fx.svc, task, i + 1, FACET_PLAN)
		testing.expect(t, exists && jsonx.extract_string(facet.body_json, "content", "", true) == token)
	}
	_, leaked_old_ask := get_facet(&fx.svc, task, 2, FACET_USER_ASK)
	testing.expect(t, !leaked_old_ask, "the old approval ask does not carry over")
	attempts, _ := iface.taskchain_list_attempts_by_task(&fx.repo, task.task_id, task.owner_user_id)
	for a in attempts {
		if a.attempt_no == 1 do testing.expect_value(t, a.outcome, "withdrawn")
		if a.attempt_no == 2 do testing.expect(t, !a.counts_toward_budget)
	}
	attention, _ = user_attention(&fx.svc, resubmission.task)
	testing.expect_value(t, attention, User_Attention.Review)
	testing.expect_value(t, catalog_count(fx, "task.review_requested_from_user"), 2)
	for stale in ([?]Review_Input{
		{verdict = "approve"},
		{verdict = "approve", requirements_revision = 1, expected_attempt_no = 1, expected_head = "abc"},
	}) {
		_, approved, stale_err := user_review(&fx.svc, user_auth(), task.task_id, stale)
		testing.expect(t, !approved && stale_err.code == .Conflict, stale_err.message)
	}
	verdict, approved, review_err := user_review(&fx.svc, user_auth(), task.task_id, {
		verdict = "approve", requirements_revision = 1, expected_attempt_no = 2, expected_head = "abc",
	})
	testing.expect(t, approved && verdict.task.state == .Done, review_err.message)
}

@(test)
test_withdraw_releases_review_claims_and_refuses_after_partial_verdict :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "withdraw_reviews")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_withdraw_reviews")
	seed_fleet(fx, chain, "agt_w")
	seed_fleet(fx, chain, "agt_r")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	seed_instance(fx, chain, "inst_r1", "agt_r", "br_1", "idle")
	task := publish_task(t, fx, chain, "task_review_withdraw", brief = `{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_r","user"]}`)
	auth := inst_auth("inst_w1")
	reviewer := inst_auth("inst_r1")
	confirm_holder(fx, "inst_w1")
	_, submitted, sub_err := lease_submit(&fx.svc, auth, {summary = "Initial implementation", vcs_json = GREEN_VCS})
	if !testing.expect(t, submitted, sub_err.message) do return
	old_review, has_review := lease_of(fx, "inst_r1")
	if !testing.expect(t, has_review, "reviewer has a claim for the old attempt") do return
	waiting, has_work := lease_of(fx, "inst_w1")
	testing.expect(t, has_work && waiting.phase == domain.LEASE_PHASE_WAITING)
	// The provenance check still allows the existing owner to resume when
	// ordinary fleet matching cannot select this instance.
	removed, remove_err := iface.taskchain_delete_fleet(&fx.repo, chain.chain_id, "agt_w", "u1")
	if !testing.expect(t, removed, remove_err.message) do return

	input := contracts.Lease_Withdraw_Input{task_id = string(task.task_id), reason = "Requirements clarified"}
	res, withdrew, withdraw_err := lease_withdraw(&fx.svc, auth, input)
	if !testing.expect(t, withdrew, withdraw_err.message) do return
	_, still_reviewing := lease_of(fx, "inst_r1")
	testing.expect(t, !still_reviewing, "the old review claim is released")
	_, stale_review, stale_err := review_post(&fx.svc, reviewer, {verdict = "approve", lease_id = old_review.lease_id})
	testing.expect(t, !stale_review && stale_err.code == .Conflict, stale_err.message)
	_, resubmitted, resubmit_err := lease_submit(&fx.svc, auth, {summary = "Revised implementation", lease_id = res.lease.lease_id, vcs_json = GREEN_VCS})
	if !testing.expect(t, resubmitted, resubmit_err.message) do return
	new_review, reviewing := lease_of(fx, "inst_r1")
	if !testing.expect(t, reviewing && new_review.lease_id != old_review.lease_id, "the reviewer receives a fresh claim") do return
	_, stale_review, stale_err = review_post(&fx.svc, reviewer, {verdict = "approve", lease_id = old_review.lease_id})
	testing.expect(t, !stale_review && stale_err.code == .Conflict, stale_err.message)
	verdict, posted, verdict_err := review_post(&fx.svc, reviewer, {
		verdict = "approve", lease_id = new_review.lease_id, expected_attempt_no = 2, expected_head = "abc", requirements_revision = 1,
	})
	if !testing.expect(t, posted && verdict.task.state == .In_Review && verdict.gate == .Waiting, verdict_err.message) do return
	_, denied, conflict := lease_withdraw(&fx.svc, auth, input)
	testing.expect(t, !denied && conflict.code == .Conflict && strings.contains(conflict.message, "verdict"), conflict.message)
	testing.expect_value(t, count_events(fx, string(task.task_id), EV_SUBMISSION_WITHDRAWN), 1)
	_, approved, user_err := user_review(&fx.svc, user_auth(), task.task_id, {
		verdict = "approve", expected_attempt_no = 2, expected_head = "abc", requirements_revision = 1,
	})
	testing.expect(t, approved && get_task(fx, string(task.task_id)).state == .Done, user_err.message)
}
