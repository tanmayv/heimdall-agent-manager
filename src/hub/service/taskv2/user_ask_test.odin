package taskv2

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

@(test)
test_user_ask_submission_plan_versions :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "ask_submit")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_ask_submit")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	task := publish_task(t, fx, chain, "task_ask", brief = `{"goal":"Approve the plan","acceptance":["Review the work"],"reviewers":["user"]}`)
	confirm_holder(fx, "inst_w1")
	l1, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held && l1.attempt_no == 1, "first attempt should be claimed") do return
	auth := inst_auth("inst_w1")
	_, bad, err := lease_submit(&fx.svc, auth, {lease_id = l1.lease_id, summary = "bad", user_ask_json = `{"v":1,"headline":"See inst_w1","gist":["Please approve"]}`})
	testing.expect(t, !bad && err.code == .Validation_Failed && strings.contains(err.message, "inst_w1"))
	_, bad, err = lease_submit(&fx.svc, auth, {lease_id = l1.lease_id, summary = "bad", plan = "vault:v2:fake"})
	testing.expect(t, !bad && err.code == .Validation_Failed)
	_, bad, err = lease_submit(&fx.svc, auth, {lease_id = l1.lease_id, summary = "bad", user_ask_json = fmt.tprintf(`{{"v":1,"headline":"%s","gist":["Ready"]}}`, strings.repeat("a", 91, context.temp_allocator))})
	testing.expect(t, !bad && err.code == .Validation_Failed && strings.contains(err.message, "90 characters"))
	testing.expect_value(t, count_events(fx, "task_ask", EV_SUBMITTED), 0)

	key: [32]byte
	key[0] = 1
	keyring, key_ok := vault.keyring_from_single_key("u1", {1, 2, 3, 4, 5, 6, 7, 8}, 1, key[:])
	if !testing.expect(t, key_ok) do return
	plan1, p1ok := vault.seal(transmute([]byte)string("# First draft"), &keyring, context.temp_allocator)
	plan2, p2ok := vault.seal(transmute([]byte)string("# Revised draft"), &keyring, context.temp_allocator)
	if !testing.expect(t, p1ok && p2ok) do return
	ask := `{"v":1,"headline":"Approve this plan","gist":["Please review the staged rollout."]}`
	res, submitted, serr := lease_submit(&fx.svc, auth, {lease_id = l1.lease_id, summary = "First audit summary", user_ask_json = ask, plan = plan1})
	if !testing.expectf(t, submitted && res.outcome == "in_review", "submit first draft: %s", serr.message) do return
	f, found := get_facet(&fx.svc, task, 1, FACET_USER_ASK)
	testing.expect(t, found && f.v == 1 && strings.contains(f.body_json, "Approve this plan"))
	_, review_ok, rerr := user_review(&fx.svc, user_auth(), task.task_id, {verdict = "request_changes", summary = "Revise the rollout"})
	if !testing.expectf(t, review_ok, "request changes: %s", rerr.message) do return
	confirm_holder(fx, "inst_w1")
	l2, held2 := lease_of(fx, "inst_w1")
	if !testing.expect(t, held2 && l2.attempt_no == 2, "rework has a new attempt") do return

	// No user_ask from an older client is valid even with a user review gate.
	res, submitted, serr = lease_submit(&fx.svc, auth, {lease_id = l2.lease_id, summary = "Revised audit summary", plan = plan2})
	if !testing.expectf(t, submitted && res.outcome == "in_review", "resubmit revised draft: %s", serr.message) do return
	_, found = get_facet(&fx.svc, task, 2, FACET_USER_ASK)
	testing.expect(t, !found, "missing ask does not inherit an earlier attempt's ask")
	for token, i in ([?]string{plan1, plan2}) {
		raw, ok, err := task_fetch(&fx.svc, task, fmt.tprintf("facet:task_ask:%d:plan", i+1))
		if !testing.expectf(t, ok, "fetch attempt plan: %s", err.message) do continue
		body, has_body := jsonx.extract_raw_object(raw, "body", true, context.temp_allocator)
		testing.expect(t, has_body)
		testing.expect_value(t, jsonx.extract_string(body, "content", "", true, context.temp_allocator), token)
		testing.expect_value(t, jsonx.extract_int(raw, "v", 0, true), 1)
		testing.expect(t, !strings.contains(raw, "draft"), "no plaintext plan in storage")
	}
}

@(test)
test_user_ask_coordinator_block_is_not_user_attention :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "ask_block")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_ask_block")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	task := publish_task(t, fx, chain, "task_ask_block", brief = `{"goal":"Unblock work","acceptance":["Get a decision"]}`)
	confirm_holder(fx, "inst_w1")
	auth := inst_auth("inst_w1")
	block := Block_Input{waiting_on_json = `{"kind":"coordinator","reason":"Choose a direction"}`}
	block.user_ask_json = `{"v":1,"headline":"Need a decision","gist":["Read c9d6c229"]}`
	_, bad, err := lease_block(&fx.svc, auth, block)
	testing.expect(t, !bad && err.code == .Validation_Failed && strings.contains(err.message, "c9d6c229"))
	// Nested option IDs are allowed and must not act as block kind/reason.
	block.user_ask_json = `{"v":1,"headline":"Need a decision","gist":["Choose a direction"],"options":[{"id":"user","label":"Ask for input"},{"id":"human","label":"Continue"},{"id":"oscillation","label":"Change direction"}]}`
	parked, blocked, berr := lease_block(&fx.svc, auth, block)
	if !testing.expectf(t, blocked, "park on coordinator: %s", berr.message) do return
	_, has_ask := jsonx.extract_raw_object(parked.blocked_on_json, "user_ask", true, context.temp_allocator)
	testing.expect(t, has_ask && parked.state == .Backlog)
	_, has_facet := get_facet(&fx.svc, task, parked.attempt_no, FACET_USER_ASK)
	testing.expect(t, !has_facet, "block stores its ask only in waiting_on")
	attention, _ := user_attention(&fx.svc, parked)
	testing.expect_value(t, attention, User_Attention.None)
	impl: sqlite.Attention_Repo_SQLite
	repo := sqlite.new_attention_repository(&impl, &fx.conn)
	ids, qerr := iface.attention_list_validation_task_ids(&repo, "u1")
	testing.expect(t, qerr.code == .None && len(ids) == 0, "candidate query skips the coordinator block")

	_, answered, aerr := task_answer(&fx.svc, parked, {kind = ACTOR_USER, id = "u1"}, "Proceed")
	if !testing.expectf(t, answered, "answer: %s", aerr.message) do return
	confirm_holder(fx, "inst_w1")
	legacy, legacy_blocked, lerr := lease_block(&fx.svc, auth, {waiting_on_json = `{"kind":"user","reason":"Legacy client needs input"}`})
	if !testing.expectf(t, legacy_blocked, "legacy user block: %s", lerr.message) do return
	attention, _ = user_attention(&fx.svc, legacy)
	testing.expect_value(t, attention, User_Attention.Blocked)
	ids, qerr = iface.attention_list_validation_task_ids(&repo, "u1")
	if !testing.expect(t, qerr.code == .None && len(ids) == 1, "legacy user block still needs attention") do return
	testing.expect_value(t, ids[0], legacy.task_id)
}

// The body is stored with the ask it belongs to: the attempt facet or the block.
@(test)
test_user_ask_body_is_validated_and_stored_with_the_ask :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	fx, log, ok := lease_fixture(t, "ask_body")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_ask_body")
	seed_fleet(fx, chain, "agt_w")
	seed_instance(fx, chain, "inst_w1", "agt_w", "br_1", "idle")
	task := publish_task(t, fx, chain, "task_ask_body", brief = `{"goal":"Approve the plan","acceptance":["Review the work"],"reviewers":["user"]}`)
	confirm_holder(fx, "inst_w1")
	auth := inst_auth("inst_w1")
	ask_json :: proc(body: string) -> string {
		return contracts.user_ask_json({v = 1, headline = "Choose a rollout", gist = {"A small group first."}, options = {{"a", "Pilot", ""}}, body = body})
	}
	one :: "```mermaid\nA-->B\n```"
	for c in ([]struct{body, why: string}{
		{strings.repeat("a", 801), "body text is 801"},
		{strings.concatenate({"```mermaid\n", strings.repeat("a", 1000), "\n```"}), "diagram is"},
		{one + "\n" + one, "more than one"},
		{"See inst_w1", "inst_w1"},
		{"vault:v2:synthetic", "sealed"},
	}) {
		_, bad, err := lease_submit(&fx.svc, auth, {summary = "bad", user_ask_json = ask_json(c.body)})
		testing.expectf(t, !bad && err.code == .Validation_Failed && strings.contains(err.message, c.why), "submit: %s", err.message)
		_, bad, err = lease_block(&fx.svc, auth, {waiting_on_json = `{"kind":"user","reason":"Choose"}`, user_ask_json = ask_json(c.body)})
		testing.expectf(t, !bad && err.code == .Validation_Failed && strings.contains(err.message, c.why), "block: %s", err.message)
	}
	testing.expect_value(t, count_events(fx, "task_ask_body", EV_SUBMITTED) + count_events(fx, "task_ask_body", EV_BLOCKED), 0)

	body :: "- \"Pilot\" {10%}: `x\\y` 🚀\n\n" + one
	parked, blocked, berr := lease_block(&fx.svc, auth, {waiting_on_json = `{"kind":"user","reason":"Choose"}`, user_ask_json = ask_json(body)})
	if !testing.expectf(t, blocked, "block with a body: %s", berr.message) do return
	raw, _ := jsonx.extract_raw_object(parked.blocked_on_json, "user_ask", true)
	ask, why := contracts.user_ask_parse(raw)
	testing.expect_value(t, why, "")
	testing.expect_value(t, ask.body, body)
	_, answered, aerr := task_answer_option(&fx.svc, parked, {kind = ACTOR_USER, id = "u1"}, "a")
	if !testing.expectf(t, answered, "answer: %s", aerr.message) do return
	confirm_holder(fx, "inst_w1")
	lease, held := lease_of(fx, "inst_w1")
	if !testing.expect(t, held) do return
	_, submitted, serr := lease_submit(&fx.svc, auth, {lease_id = lease.lease_id, summary = "Ready", user_ask_json = ask_json(body)})
	if !testing.expectf(t, submitted, "submit with a body: %s", serr.message) do return
	facet, found := get_facet(&fx.svc, task, lease.attempt_no, FACET_USER_ASK)
	testing.expect(t, found)
	ask, why = contracts.user_ask_parse(facet.body_json)
	testing.expect_value(t, why, "")
	testing.expect_value(t, ask.body, body)
}
