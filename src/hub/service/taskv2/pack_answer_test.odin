package taskv2

import "core:testing"
import domain "odin_test:hub/domain"
import jsonx "odin_test:lib/jsonx"

// E8-F4: the hub's automatic answer to an agent_not_running block must not
// replace the user's answer to the block before it in the next attempt's pack.
@(test)
test_pack_answer_survives_agent_not_running_auto_answer :: proc(t: ^testing.T) {
	fx, ok := fixture_open(t, "pack_answer_anr")
	defer fixture_close(fx)
	if !ok do return
	chain := seed_chain(t, fx, "chain_pack_answer_anr", true)
	task := seed_task(t, fx, chain, "task_pack_answer_anr")
	lease := domain.Task_Lease{lease_id = "lease_next", task_id = task.task_id, phase = domain.LEASE_PHASE_ACTIVE, attempt_no = 2}
	inst := domain.Agent_Instance{agent_instance_id = "inst_pack_answer_anr"}

	event :: proc(kind: string, payload := "{}", actor := ACTOR_AGENT) -> domain.Task_Event {
		return {kind = kind, payload_json = payload, actor_kind = actor}
	}
	granted := event(EV_LEASE_GRANTED, `{"lease_id":"lease_first","kind":"work"}`, ACTOR_HUB)
	user_block := event(EV_BLOCKED, `{"waiting_on":{"kind":"user","reason":"Pick A or B"}}`)
	user_answer := event(EV_ANSWERED, `{"note":"Use A"}`, ACTOR_USER)
	anr_block := event(EV_BLOCKED, `{"waiting_on":{"kind":"agent_not_running","agent_id":"agt_w","bridge_id":"br_1","reason":"Agent agt_w is not running"},"infrastructure":true}`, ACTOR_HUB)
	legacy_block := event(EV_BLOCKED, `{"waiting_on":{"kind":"dispatch","reason":"Dispatch failed"},"infrastructure":true}`, ACTOR_HUB)
	auto_answer := event(EV_ANSWERED, `{"auto":true,"reason":"agent_ready","agent_instance_id":"inst_w1"}`, ACTOR_HUB)
	start_agent := event(EV_ANSWERED, `{}`, ACTOR_USER)
	submitted := event(EV_SUBMITTED)
	changes := event(EV_CHANGES_REQUESTED, "{}", ACTOR_USER)
	for c in ([?]struct {
		name:        string,
		events:      []domain.Task_Event,
		question, note, by: string,
	}{
		{"user answer, then agent_ready auto-answer", {granted, user_block, user_answer, anr_block, auto_answer, granted}, "Pick A or B", "Use A", ACTOR_USER},
		{"user answer, then Start agent and a legacy dispatch block", {granted, user_block, user_answer, anr_block, start_agent, legacy_block, auto_answer, granted}, "Pick A or B", "Use A", ACTOR_USER},
		{"no user answer keeps the auto-answer", {granted, anr_block, auto_answer, granted}, "Agent agt_w is not running", "", ACTOR_HUB},
		{"a user answer before the last submit is not reused", {granted, user_block, user_answer, granted, submitted, changes, anr_block, auto_answer, granted}, "Agent agt_w is not running", "", ACTOR_HUB},
		{"a newer user answer still wins", {granted, anr_block, auto_answer, granted, user_block, user_answer, granted}, "Pick A or B", "Use A", ACTOR_USER},
	}) {
		pack := build_pack_json(&fx.svc, chain, task, lease, inst, c.events)
		answer, present := jsonx.extract_raw_object(pack, "answer", true, context.temp_allocator)
		if !testing.expectf(t, present, "%s: pack has an answer", c.name) do continue
		testing.expectf(t, jsonx.extract_string(answer, "question", "", true, context.temp_allocator) == c.question, "%s: question %s", c.name, answer)
		testing.expectf(t, jsonx.extract_string(answer, "note", "", true, context.temp_allocator) == c.note, "%s: note %s", c.name, answer)
		testing.expectf(t, jsonx.extract_string(answer, "by", "", true, context.temp_allocator) == c.by, "%s: by %s", c.name, answer)
	}
}
