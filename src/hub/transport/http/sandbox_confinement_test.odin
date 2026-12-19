package http

// Sandboxed agents (M1.9): own-chain confinement on the agent-action surface and
// origin:"sandbox" provenance in storage and wire JSON. The sandbox signal is the
// hub's own launch record for the caller's CURRENT generation; host callers (no
// row, or a row for another generation) are unaffected.

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import content_service "odin_test:hub/service/content"
import taskv2 "odin_test:hub/service/taskv2"

SBX_OWN_TASK   :: "task_sbx_own"
SBX_OTHER_TASK :: "task_sbx_other"
SBX_OTHER_CHAIN :: "chain_sbx_other"

Sandbox_Fixture :: struct {
	f:            ^wire_fixture,
	content_impl: sqlite.Content_Repo_SQLite,
	content_repo: iface.Content_Repository,
	content:      content_service.Content_Service,
	engine:       taskv2.Service,
}

sandbox_fixture :: proc(t: ^testing.T, sandboxed: bool, run_count := 0) -> ^Sandbox_Fixture {
	s := new(Sandbox_Fixture)
	s.f = wire_setup(t, "sandbox_confinement")
	f := s.f
	s.content_repo = sqlite.new_content_repository(&s.content_impl, &f.conn)
	s.content = content_service.new_content_service(&s.content_repo, &f.ag_repo, &f.br_repo, nil, &f.tc_repo, &f.clock, &f.ids)
	s.engine = taskv2.new_service(&f.tc_repo, &f.ag_repo, &f.br_repo, &f.clock, &f.ids)
	f.ah.content = &s.content
	f.ah.task_engine = &s.engine
	f.th.task_engine = &s.engine
	now := "2026-09-25T10:00:00Z"

	_, _, _ = iface.taskchain_save_chain(&f.tc_repo, domain.Task_Chain{chain_id = SBX_OTHER_CHAIN, owner_user_id = f.owner, title = "Other", publish_state = .Published, status = .Active, kind = domain.CHAIN_KIND_MIXED_WORK, created_at = now, updated_at = now})
	for spec in ([][2]string{{SBX_OWN_TASK, string(f.chain_id)}, {SBX_OTHER_TASK, SBX_OTHER_CHAIN}}) {
		_, ok, err := iface.taskchain_save_task(&f.tc_repo, domain.Task{task_id = domain.Task_ID(spec[0]), chain_id = domain.Task_Chain_ID(spec[1]), owner_user_id = f.owner, title = spec[0], publish_state = .Published, state = .Ready, kind = .Task, priority = .P2, brief_json = `{"goal":"g","assignee":"agt_wire_tb2"}`, created_at = now, updated_at = now})
		testing.expectf(t, ok, "task %s saved: %s", spec[0], err.message)
	}
	_, _, _ = iface.taskchain_save_directory(&f.tc_repo, domain.Task_Chain_Directory{directory_id = "dir_sbx_own", chain_id = f.chain_id, owner_user_id = f.owner, path = "/own", created_at = now, updated_at = now})
	_, _, _ = iface.taskchain_save_directory(&f.tc_repo, domain.Task_Chain_Directory{directory_id = "dir_sbx_other", chain_id = SBX_OTHER_CHAIN, owner_user_id = f.owner, path = "/other", created_at = now, updated_at = now})

	// The caller's own conversation, a peer in its chain and an agent of another chain.
	_, _, _ = iface.content_save_conversation(&s.content_repo, {conversation_id = "chat_sbx_self", owner_user_id = f.owner, agent_id = "agt_wire_tb2", agent_instance_id = f.instance_id, title = "Self", created_at = now, updated_at = now})
	peers := [][3]string{{"inst_sbx_peer", string(f.chain_id), "chat_sbx_peer"}, {"inst_sbx_foreign", SBX_OTHER_CHAIN, "chat_sbx_foreign"}}
	for p in peers {
		_, ok, err := iface.agent_save_instance(&f.ag_repo, domain.Agent_Instance{agent_instance_id = p[0], owner_user_id = f.owner, agent_id = "agt_wire_tb2", bridge_id = f.bridge_pin, display_name = p[0], chain_id = p[1], conversation_id = p[2], runtime_status = "running", startup_status = "ready", kind = "agent", created_at = now, updated_at = now})
		testing.expectf(t, ok, "instance %s saved: %s", p[0], err.message)
		_, _, _ = iface.content_save_conversation(&s.content_repo, {conversation_id = p[2], owner_user_id = f.owner, agent_id = "agt_wire_tb2", agent_instance_id = p[0], title = p[0], created_at = now, updated_at = now})
	}
	if sandboxed {
		err := iface.agent_set_instance_launch_mode(&f.ag_repo, f.owner, f.instance_id, domain.EXECUTION_MODE_SANDBOX, run_count, now)
		testing.expectf(t, err.code == .None, "launch mode recorded: %s", err.message)
	}
	return s
}

sandbox_fixture_destroy :: proc(s: ^Sandbox_Fixture) {
	wire_teardown(s.f)
	free(s)
}

sbx_call :: proc(s: ^Sandbox_Fixture, handler: proc(rawptr, Request) -> Response, action, params: string) -> Response {
	body := strings.concatenate({`{"agent_instance_id":"`, s.f.instance_id, `","params":`, params, `}`}, context.temp_allocator)
	return handler(&s.f.ah, wire_agent_request(s.f, action, body))
}

sbx_task_params :: proc(task_id: string, extra := "") -> string {
	return strings.concatenate({`{"task_id":"`, task_id, `"`, extra, `}`}, context.temp_allocator)
}

sbx_refused :: proc(r: Response) -> bool {
	return r.status == 403 && strings.contains(r.body, `"code":"capability_refused"`)
}

@(test)
test_sandboxed_instance_refused_outside_own_chain :: proc(t: ^testing.T) {
	s := sandbox_fixture(t, true)
	defer sandbox_fixture_destroy(s)

	// Refused across chains.
	cases := []struct{name, action, params: string, handler: proc(rawptr, Request) -> Response}{
		{"task show", "task/show", sbx_task_params(SBX_OTHER_TASK), agent_action_task_show_handler},
		{"task fetch", "task/fetch", sbx_task_params(SBX_OTHER_TASK, `,"ref":"#1"`), agent_action_task_fetch_handler},
		{"task readiness", "task/readiness", sbx_task_params(SBX_OTHER_TASK), agent_action_task_readiness_handler},
		{"task comments", "task/comments", sbx_task_params(SBX_OTHER_TASK), agent_action_task_comments_handler},
		{"task comment", "task/comment", sbx_task_params(SBX_OTHER_TASK, `,"body":"hi"`), agent_action_task_comment_handler},
		{"task list", "task/list", `{"chain_id":"` + SBX_OTHER_CHAIN + `"}`, agent_action_task_list_handler},
		{"lease claim", "lease/claim", sbx_task_params(SBX_OTHER_TASK), agent_action_lease_claim_handler},
		{"chat to agent", "chat/send-to-agent", `{"to_instance":"inst_sbx_foreign","body":"hi"}`, agent_action_chat_send_to_agent_handler},
		// task.fetch refs naming another chain's task or directory.
		{"fetch output ref", "task/fetch", sbx_task_params(SBX_OWN_TASK, `,"ref":"output:` + SBX_OTHER_TASK + `"`), agent_action_task_fetch_handler},
		{"fetch facet ref", "task/fetch", sbx_task_params(SBX_OWN_TASK, `,"ref":"facet:` + SBX_OTHER_TASK + `:1:output"`), agent_action_task_fetch_handler},
		{"fetch dir ref", "task/fetch", sbx_task_params(SBX_OWN_TASK, `,"ref":"dir:dir_sbx_other:abc:README.md"`), agent_action_task_fetch_handler},
		{"fetch unknown dir ref", "task/fetch", sbx_task_params(SBX_OWN_TASK, `,"ref":"dir:dir_nope:abc:README.md"`), agent_action_task_fetch_handler},
		// An unknown task id answers exactly like a foreign one: no existence oracle.
		{"show unknown task", "task/show", sbx_task_params("task_sbx_does_not_exist"), agent_action_task_show_handler},
		{"readiness unknown task", "task/readiness", sbx_task_params("task_sbx_does_not_exist"), agent_action_task_readiness_handler},
		{"fetch unknown task", "task/fetch", sbx_task_params("task_sbx_does_not_exist", `,"ref":"#1"`), agent_action_task_fetch_handler},
		{"comments unknown task", "task/comments", sbx_task_params("task_sbx_does_not_exist"), agent_action_task_comments_handler},
	}
	for c in cases {
		r := sbx_call(s, c.handler, c.action, c.params)
		testing.expectf(t, sbx_refused(r), "%s: want 403 capability_refused, got %d %s", c.name, r.status, r.body)
	}
	comments, _ := iface.taskchain_list_comments_by_task(&s.f.tc_repo, SBX_OTHER_TASK, s.f.owner)
	testing.expect_value(t, len(comments), 0)
	leases, _ := iface.taskchain_list_leases_by_task(&s.f.tc_repo, SBX_OTHER_TASK)
	testing.expect_value(t, len(leases), 0)

	// Allowed in the own chain (whatever else the verb then answers, never a refusal).
	allowed := []struct{name, action, params: string, handler: proc(rawptr, Request) -> Response}{
		{"task show", "task/show", sbx_task_params(SBX_OWN_TASK), agent_action_task_show_handler},
		{"task readiness", "task/readiness", sbx_task_params(SBX_OWN_TASK), agent_action_task_readiness_handler},
		{"task comments", "task/comments", sbx_task_params(SBX_OWN_TASK), agent_action_task_comments_handler},
		{"task list", "task/list", `{}`, agent_action_task_list_handler},
		{"lease self-claim", "lease/claim", sbx_task_params(SBX_OWN_TASK), agent_action_lease_claim_handler},
		{"fetch own output", "task/fetch", sbx_task_params(SBX_OWN_TASK, `,"ref":"output:` + SBX_OWN_TASK + `"`), agent_action_task_fetch_handler},
		{"fetch own dir", "task/fetch", sbx_task_params(SBX_OWN_TASK, `,"ref":"dir:dir_sbx_own:abc:README.md"`), agent_action_task_fetch_handler},
		{"chat to peer", "chat/send-to-agent", `{"to_instance":"inst_sbx_peer","body":"hi peer"}`, agent_action_chat_send_to_agent_handler},
		{"chat to user", "chat/send-to-user", `{"body":"hi user"}`, agent_action_chat_send_to_user_handler},
	}
	for c in allowed {
		r := sbx_call(s, c.handler, c.action, c.params)
		testing.expectf(t, r.status != 403 && !strings.contains(r.body, "capability_refused"), "%s: must not be refused, got %d %s", c.name, r.status, r.body)
	}
	show := sbx_call(s, agent_action_task_show_handler, "task/show", sbx_task_params(SBX_OWN_TASK))
	testing.expectf(t, show.status == 200, "own task show: %d %s", show.status, show.body)
}

// Host-mode callers are unaffected: no launch-mode row, or a row recorded for
// an older generation (fail safe to host).
@(test)
test_host_instance_not_confined :: proc(t: ^testing.T) {
	for stale in ([]bool{false, true}) {
		s := sandbox_fixture(t, stale, run_count = 3)
		r := sbx_call(s, agent_action_task_show_handler, "task/show", sbx_task_params(SBX_OTHER_TASK))
		testing.expectf(t, r.status == 200, "host show of another chain's task (stale=%v): %d %s", stale, r.status, r.body)
		// (Commenting on another chain's task is a membership question for every
		// instance; the host comment here is on the own chain.)
		c := sbx_call(s, agent_action_task_comment_handler, "task/comment", sbx_task_params(SBX_OWN_TASK, `,"body":"host note"`))
		testing.expectf(t, c.status == 201 && strings.contains(c.body, `"origin":""`), "host comment (stale=%v): %d %s", stale, c.status, c.body)
		m := sbx_call(s, agent_action_chat_send_to_agent_handler, "chat/send-to-agent", `{"to_instance":"inst_sbx_foreign","body":"hi"}`)
		testing.expectf(t, m.status == 201 && strings.contains(m.body, `"origin":""`), "host chat across chains (stale=%v): %d %s", stale, m.status, m.body)
		f := sbx_call(s, agent_action_task_fetch_handler, "task/fetch", sbx_task_params(SBX_OWN_TASK, `,"ref":"dir:dir_sbx_other:abc:README.md"`))
		testing.expectf(t, !sbx_refused(f), "host fetch is not refused (stale=%v): %d %s", stale, f.status, f.body)
		comments, _ := iface.taskchain_list_comments_by_task(&s.f.tc_repo, SBX_OWN_TASK, s.f.owner)
		if testing.expect_value(t, len(comments), 1) do testing.expect_value(t, comments[0].content_origin, domain.CONTENT_ORIGIN_HOST)
		sandbox_fixture_destroy(s)
	}
}

// Content a sandboxed instance writes is stamped origin "sandbox" in storage and
// in every wire shape that carries it.
@(test)
test_sandboxed_content_origin_stored_and_on_wire :: proc(t: ^testing.T) {
	s := sandbox_fixture(t, true)
	defer sandbox_fixture_destroy(s)
	f := s.f

	c := sbx_call(s, agent_action_task_comment_handler, "task/comment", sbx_task_params(SBX_OWN_TASK, `,"body":"from the box"`))
	testing.expectf(t, c.status == 201 && strings.contains(c.body, `"origin":"sandbox"`), "comment response: %d %s", c.status, c.body)
	comments, _ := iface.taskchain_list_comments_by_task(&f.tc_repo, SBX_OWN_TASK, f.owner)
	if testing.expect_value(t, len(comments), 1) do testing.expect_value(t, comments[0].content_origin, domain.CONTENT_ORIGIN_SANDBOX)
	listed := sbx_call(s, agent_action_task_comments_handler, "task/comments", sbx_task_params(SBX_OWN_TASK))
	testing.expectf(t, strings.contains(listed.body, `"origin":"sandbox"`), "comment list: %s", listed.body)

	u := sbx_call(s, agent_action_chat_send_to_user_handler, "chat/send-to-user", `{"body":"hello from the box"}`)
	testing.expectf(t, u.status == 201 && strings.contains(u.body, `"origin":"sandbox"`), "chat to user: %d %s", u.status, u.body)
	if msg, ok, _ := iface.content_get_message(&s.content_repo, json_string(u.body, "message_id")); testing.expect(t, ok, "stored user message") {
		testing.expect_value(t, msg.content_origin, domain.CONTENT_ORIGIN_SANDBOX)
		ev := agent_to_user_chat_event_json(domain.Agent_Instance{agent_instance_id = f.instance_id}, msg)
		testing.expectf(t, strings.contains(ev, `"origin":"sandbox"`), "live chat event: %s", ev)
	}
	a := sbx_call(s, agent_action_chat_send_to_agent_handler, "chat/send-to-agent", `{"to_instance":"inst_sbx_peer","body":"hi peer"}`)
	testing.expectf(t, a.status == 201 && strings.contains(a.body, `"origin":"sandbox"`), "chat to agent: %d %s", a.status, a.body)
	if msg, ok, _ := iface.content_get_message(&s.content_repo, json_string(a.body, "message_id")); testing.expect(t, ok, "stored agent message") {
		testing.expect_value(t, msg.content_origin, domain.CONTENT_ORIGIN_SANDBOX)
	}
}

// The task event list carries each row's origin.
@(test)
test_task_events_wire_carries_origin :: proc(t: ^testing.T) {
	s := sandbox_fixture(t, false)
	defer sandbox_fixture_destroy(s)
	f := s.f
	for origin in ([]string{domain.CONTENT_ORIGIN_SANDBOX, domain.CONTENT_ORIGIN_HOST}) {
		_, ok, err := iface.taskchain_append_event(&f.tc_repo, domain.Task_Event{task_id = SBX_OWN_TASK, chain_id = f.chain_id, owner_user_id = f.owner, ts_ms = 1, actor_kind = "agent", actor_id = f.instance_id, kind = "heartbeat", payload_json = `{"note":"n"}`, content_origin = origin})
		testing.expectf(t, ok, "event appended: %s", err.message)
	}
	r := list_task_events_handler(&f.th, wire_cookie_request(f, "GET", fmt.tprintf("/api/v1/task-chains/%s/tasks/%s/events", f.chain_id, SBX_OWN_TASK), ""))
	testing.expectf(t, r.status == 200, "events: %d %s", r.status, r.body)
	testing.expectf(t, strings.contains(r.body, `"origin":"sandbox"`) && strings.contains(r.body, `"origin":""`), "both origins on the wire: %s", r.body)
}
