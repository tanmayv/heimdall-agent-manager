#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent "odin_test:hub/service/agent"
import mcp "odin_test:hub/service/mcp"
import tc "odin_test:hub/service/taskchain"
import tv2 "odin_test:hub/service/taskv2"
import http "odin_test:hub/transport/http"

// MCP work.start / work.finish against a real database, with a grant holding
// mcp:claims (docs/plans/mcp-work-recording.md section 4). An agent Ninjy did
// not launch opens and closes its own record; nothing is launched for it.
@(test)
test_mcp_work_start_and_finish :: proc(t: ^testing.T) {
	mcp_task_test_fixture(t, #load("../../../tests/fixtures/mcp_external_v2.json", string), true, work = true)
}

// N5: the recovery_managed refusal says what really frees the task. Cancelling
// the recovery task parks it on the user (recovery_cancelled), it does not lift
// the block, so the text must not claim that it does.
@(test)
test_mcp_recovery_managed_text_matches_behaviour :: proc(t: ^testing.T) {
	text := mcp_conflict(`{"code":"recovery_managed"}`)
	testing.expect_value(t, text, MCP_RECOVERY_MANAGED_TEXT)
	testing.expect(t, strings.has_prefix(text, "conflict: recovery_managed: "), "the code comes first")
	testing.expect(t, !strings.contains(text, "finish or cancel"), "cancelling is not offered as a way out")
	testing.expect(t, strings.contains(text, "finishing that task lifts the block"))
	testing.expect(t, strings.contains(text, "Cancelling it does not") && strings.contains(text, "tasks.control action answer"), "names what a cancel leads to and who answers")
}

@(private = "file")
Work_Test :: struct {
	t:       ^testing.T,
	g:       ^App_Graph,
	h:       ^http.MCP_Control_Handlers,
	headers: []contracts.HTTP_Header,
	view:    mcp.Access_View,
}

@(private = "file")
work_call :: proc(w: ^Work_Test, tool: string, args: json.Object, loc := #caller_location) -> json.Object {
	return mcp_task_test_output(w.t, mcp_task_test_call(w.h, w.headers, tool, args), loc)
}
@(private = "file")
work_refusal :: proc(w: ^Work_Test, tool: string, args: json.Object) -> string {
	return mcp_apps_test_error(w.t, mcp_task_test_call(w.h, w.headers, tool, args))
}
@(private = "file")
work_text :: proc(obj: json.Object, key: string) -> string {text, _ := obj[key].(json.String);return string(text)}
@(private = "file")
work_start_args :: proc(request_id: string) -> json.Object {
	return json.Object{"request_id" = json.String(request_id), "kind" = json.String("mcp_client"), "label" = json.String("Private session label"),
		"conversation_url" = json.String("https://chatgpt.com/c/private"), "title" = json.String("Private work title"), "goal" = json.String("Private work goal")}
}
@(private = "file")
work_finish_args :: proc(request_id, task_id, outcome, agent_instance_id: string) -> json.Object {
	args := json.Object{"request_id" = json.String(request_id), "task_id" = json.String(task_id), "outcome" = json.String(outcome),
		"summary" = json.String("Private work summary"), "links" = json.Array{json.String("https://github.com/acme/app/pull/12")}}
	// "" leaves the session out, as a caller that names none.
	if agent_instance_id != "" do args["agent_instance_id"] = json.String(agent_instance_id)
	return args
}
@(private = "file")
work_task :: proc(w: ^Work_Test, task_id: string) -> domain.Task {
	task, found, _ := iface.taskchain_get_task(&w.g.repos.taskchains, domain.Task_ID(task_id))
	testing.expect(w.t, found, "task stored")
	return task
}
@(private = "file")
work_chain :: proc(w: ^Work_Test, chain_id: string) -> domain.Task_Chain {
	chain, found, _ := iface.taskchain_get_chain(&w.g.repos.taskchains, domain.Task_Chain_ID(chain_id))
	testing.expect(w.t, found, "chain stored")
	return chain
}
// Every instance in the chain runs outside Ninjy: nothing was launched.
@(private = "file")
work_only_external :: proc(w: ^Work_Test, chain_id: string, count: int, loc := #caller_location) {
	members, _ := iface.taskchain_list_members_by_chain(&w.g.repos.taskchains, domain.Task_Chain_ID(chain_id), domain.User_ID(w.view.owner))
	testing.expect_value(w.t, len(members), count, loc)
	for m in members {
		inst, found, _ := iface.agent_get_instance(&w.g.repos.agents, m.agent_instance_id)
		testing.expect(w.t, found && domain.agent_instance_is_external(inst), "only external instances", loc = loc)
	}
}
@(private = "file")
work_submitted :: proc(w: ^Work_Test, task_id: string) -> string {
	events, _ := iface.taskchain_list_events_by_task(&w.g.repos.taskchains, domain.Task_ID(task_id), domain.User_ID(w.view.owner))
	for e in events do if e.kind == tv2.EV_SUBMITTED do return e.payload_json
	return ""
}

mcp_work_test :: proc(t: ^testing.T, g: ^App_Graph, h: ^http.MCP_Control_Handlers, headers: []contracts.HTTP_Header, view: mcp.Access_View) {
	g.repos.external_agents = sqlite.new_external_agent_repository(&g.db)
	g.agents.externals = &g.repos.external_agents
	h.work = mcp_work_write
	h.work_pending = mcp_work_pending
	w := Work_Test{t, g, h, headers, view}
	owner := domain.User_ID(view.owner)

	listed := http.mcp_control_handler(h, {method = "POST", path = "/api/v1/mcp", headers = headers, body = strings.clone(`{"jsonrpc":"2.0","id":71,"method":"tools/list"}`, context.temp_allocator)})
	testing.expect(t, strings.contains(listed.body, `"work.start"`) && strings.contains(listed.body, `"work.finish"`), "both tools are listed")

	// Arguments are checked before anything is sealed.
	for field in ([]string{"title", "goal", "label", "conversation_url", "kind"}) {
		args := work_start_args("bad");delete_key(&args, field)
		refused := mcp_task_test_call(h, headers, "work.start", args)
		testing.expectf(t, strings.contains(refused.body, strings.concatenate({field, " is required"}, context.temp_allocator)), "%s: %s", field, refused.body)
	}
	mixed := work_start_args("bad");mixed["task_id"] = json.String("task_x")
	testing.expect(t, strings.contains(mcp_task_test_call(h, headers, "work.start", mixed).body, "is not accepted"), "an existing task keeps its title and goal")
	bad_link := work_finish_args("bad", "task_x", "done", "inst_x");bad_link["links"] = json.Array{json.String("javascript:alert(1)")}
	testing.expect(t, strings.contains(mcp_task_test_call(h, headers, "work.finish", bad_link).body, "links is invalid"))
	testing.expect(t, strings.contains(mcp_task_test_call(h, headers, "work.finish", work_finish_args("bad", "task_x", "approved", "inst_x")).body, "outcome is invalid"))

	// A new record: live chain, claimed task, one external instance, an external-runner fleet row.
	response := mcp_task_test_call(h, headers, "work.start", work_start_args("start_1"))
	testing.expectf(t, !strings.contains(response.body, "Private"), "no plaintext is echoed: %s", response.body)
	first := mcp_task_test_output(t, response);if first == nil do return
	task_id := work_text(first, "task_id");chain_id := work_text(first, "chain_id")
	testing.expect_value(t, work_text(first, "task_state"), "in_progress")
	task := work_task(&w, task_id);chain := work_chain(&w, chain_id)
	testing.expect(t, domain.is_vault_armored(task.title) && domain.is_vault_armored(chain.title), "titles are stored sealed")
	testing.expect(t, !strings.contains(task.brief_json, "Private") && !task.requires_user_approval)
	testing.expect_value(t, chain.coordinator_agent_instance_id, "")
	work_only_external(&w, chain_id, 1)
	fleets, _ := iface.taskchain_list_fleets_by_chain(&g.repos.taskchains, chain.chain_id, owner)
	testing.expect(t, len(fleets) == 1 && domain.fleet_is_external(fleets[0]) && !fleets[0].paused, "its agent is external-only in the record chain")
	agent_row, _, _ := iface.agent_get(&g.repos.agents, work_text(first, "agent_id"))
	testing.expect_value(t, agent_row.slug, WORK_AGENT_SLUG)

	// Replay, and a reused id with other arguments.
	replay := work_call(&w, "work.start", work_start_args("start_1"))
	testing.expect_value(t, work_text(replay, "task_id"), task_id)
	other := work_start_args("start_1");other["title"] = json.String("Another title")
	testing.expect(t, strings.contains(work_refusal(&w, "work.start", other), "idempotency_conflict"))

	// While it holds the task, a comment is the external agent's.
	comment := work_call(&w, "tasks.comment", json.Object{"chain_id" = json.String(chain_id), "task_id" = json.String(task_id), "request_id" = json.String("note_1"), "body" = json.String("Halfway")})
	testing.expect_value(t, work_text(comment, "author_kind"), "external_agent")
	testing.expect_value(t, work_text(comment, "author_agent_instance_id"), work_text(first, "agent_instance_id"))
	events, _ := iface.taskchain_list_events_by_task(&g.repos.taskchains, task.task_id, owner)
	testing.expect(t, events[len(events) - 1].kind == tv2.EV_COMMENT && events[len(events) - 1].actor_id == work_text(first, "agent_instance_id"), "the comment counts as the holder's activity")

	// N3: one connection serves many conversations, so a finish that names no
	// session is refused before anything is sealed, and the session keeps its task.
	unnamed := mcp_task_test_call(h, headers, "work.finish", work_finish_args("finish_unnamed", task_id, "done", ""))
	testing.expectf(t, strings.contains(unnamed.body, "invalid_arguments: agent_instance_id is required"), "names the session it needs: %s", unnamed.body)
	testing.expect_value(t, work_task(&w, task_id).state, domain.Task_State.In_Progress)
	_, _, still_held := mcp_work_holder(g, view, task.task_id);testing.expect(t, still_held, "the unnamed finish closed nothing")

	// Done: through the gate, labelled as reported, claim and attachment ended,
	// and the record's own chain completed with the same report.
	first_session := work_text(first, "agent_instance_id")
	done := work_call(&w, "work.finish", work_finish_args("finish_1", task_id, "done", first_session));if done == nil do return
	testing.expect_value(t, work_text(done, "task_state"), "done")
	testing.expect_value(t, work_text(done, "chain_status"), "completed")
	testing.expect_value(t, work_text(done, "reported_by"), tv2.SUBMIT_REPORTED_EXTERNAL)
	testing.expect(t, strings.contains(work_submitted(&w, task_id), `"reported_by":"external_agent"`), "the submit names who reported it")
	side, _, _ := g.repos.external_agents.get(g.repos.external_agents.ctx, view.owner, work_text(first, "agent_instance_id"))
	testing.expect_value(t, side.state, domain.EXTERNAL_STATE_DETACHED)
	leases, _ := iface.taskchain_list_leases_by_task(&g.repos.taskchains, task.task_id)
	testing.expect_value(t, len(leases), 0)
	replay = work_call(&w, "work.finish", work_finish_args("finish_1", task_id, "done", first_session))
	testing.expect_value(t, work_text(replay, "task_state"), "done")
	testing.expect(t, strings.contains(work_refusal(&w, "work.finish", work_finish_args("finish_2", task_id, "done", first_session)), "work_not_held: this task is closed"))
	finished_record, _ := replay["new_record"].(json.Boolean);testing.expect(t, bool(finished_record), "work.finish names the record it closed")
	finished_revision, _ := replay["requirements_revision"].(json.Integer);testing.expect(t, finished_revision >= 1, "work.finish returns the revision it finished against")

	// The next record reuses the same durable agent. With user_review the user
	// decides; nothing is launched while the task waits.
	reviewed := work_start_args("start_2");reviewed["user_review"] = json.Boolean(true)
	second := work_call(&w, "work.start", reviewed);if second == nil do return
	testing.expect_value(t, work_text(second, "agent_id"), work_text(first, "agent_id"))
	done = work_call(&w, "work.finish", work_finish_args("finish_3", work_text(second, "task_id"), "done", work_text(second, "agent_instance_id")))
	testing.expect_value(t, work_text(done, "task_state"), "in_review")
	testing.expect_value(t, work_text(done, "chain_status"), "active")
	// Changes requested: ready again, still nothing launched, and the outside
	// agent can take it back.
	_, posted, rerr := tv2.user_review(&g.task_engine, {user_id = view.owner, kind = .Session}, domain.Task_ID(work_text(second, "task_id")), {verdict = "request_changes", summary = "vault:v2:changes"})
	testing.expectf(t, posted, "review: %v", rerr)
	testing.expect_value(t, work_task(&w, work_text(second, "task_id")).state, domain.Task_State.Ready)
	work_only_external(&w, work_text(second, "chain_id"), 1)
	again := json.Object{"request_id" = json.String("start_3"), "kind" = json.String("mcp_client"), "label" = json.String("Day two"), "conversation_url" = json.String("https://chatgpt.com/c/two"), "task_id" = json.String(work_text(second, "task_id"))}
	resumed := work_call(&w, "work.start", again)
	testing.expect_value(t, work_text(resumed, "task_state"), "in_progress")

	// Failed: the record closes as cancelled with the report as its reason.
	failed := work_call(&w, "work.finish", work_finish_args("finish_4", work_text(second, "task_id"), "failed", work_text(resumed, "agent_instance_id")))
	testing.expect_value(t, work_text(failed, "task_state"), "cancelled")
	testing.expect_value(t, work_text(failed, "chain_status"), "cancelled")
	// What the descriptions tell the next provider: the closed record cannot be
	// started again, and its report stays readable for the record that continues it.
	again["request_id"] = json.String("start_closed")
	testing.expect(t, strings.contains(work_refusal(&w, "work.start", again), "task_terminal"))
	closed := work_call(&w, "tasks.get", json.Object{"chain_id" = json.String(work_text(second, "chain_id")), "task_id" = json.String(work_text(second, "task_id")), "include_comments" = json.Boolean(true)})
	closed_rows, _ := closed["tasks"].(json.Array)
	if testing.expect_value(t, len(closed_rows), 1) {
		closed_row, _ := closed_rows[0].(json.Object)
		testing.expect(t, strings.contains(work_text(closed_row, "latest_attempt_summary"), "Private work summary"), "the report is readable")
	}

	mcp_work_existing_task_test(&w)
	mcp_work_edges_test(&w)
	mcp_work_pending_test(&w)
	mcp_work_takeover_test(&w)
	mcp_work_move_provider_test(&w)
	mcp_work_revoked_connection_test(&w)
	mcp_work_own_chain_test(&w)
	mcp_task_runner_test(&w)
}

// Moving a record to another provider: its MCP connection is another grant.
// An open record moves only with take_over, a handed-off one like any other
// unclaimed work; the earlier session can no longer finish it.
@(private = "file")
mcp_work_move_provider_test :: proc(w: ^Work_Test) {
	t := w.t;g := w.g
	owner := domain.User_ID(w.view.owner)
	started := work_call(w, "work.start", work_start_args("move_1"));if started == nil do return
	task_id := work_text(started, "task_id");chain_id := work_text(started, "chain_id");first := work_text(started, "agent_instance_id")
	// The same session, as if another provider's connection had opened it.
	testing.expect(t, sqlite.exec(&g.db, strings.concatenate({"UPDATE agent_instance_external SET mcp_connection_id='grant_other' WHERE agent_instance_id='", first, "'"}, context.temp_allocator)))

	take := json.Object{"request_id" = json.String("move_2"), "kind" = json.String("mcp_client"), "label" = json.String("Codex"), "conversation_url" = json.String("https://chatgpt.com/codex/x"), "task_id" = json.String(task_id)}
	refused := work_refusal(w, "work.start", take)
	testing.expectf(t, strings.contains(refused, "task_in_progress") && strings.contains(refused, "take_over"), "the refusal names the way: %s", refused)
	_, _, still := mcp_work_holder(g, {owner = w.view.owner, grant = "grant_other"}, domain.Task_ID(task_id))
	testing.expect(t, still, "a refused start leaves the holder alone")
	take["take_over"] = json.Boolean(true);take["agent_instance_id"] = json.String(first)
	testing.expect(t, strings.contains(mcp_task_test_call(w.h, w.headers, "work.start", take).body, "agent_instance_id is not accepted"))
	delete_key(&take, "agent_instance_id")
	taken := work_call(w, "work.start", take);if taken == nil do return
	testing.expect_value(t, work_text(taken, "taken_over_agent_instance_id"), first)
	testing.expect_value(t, work_text(taken, "task_state"), "in_progress")
	testing.expect_value(t, work_text(taken, "chain_id"), chain_id)
	testing.expect(t, work_text(taken, "agent_instance_id") != first)
	replayed := work_call(w, "work.start", take)
	testing.expect_value(t, work_text(replayed, "agent_instance_id"), work_text(taken, "agent_instance_id"))
	old, _, _ := g.repos.external_agents.get(g.repos.external_agents.ctx, w.view.owner, first)
	testing.expect_value(t, old.state, domain.EXTERNAL_STATE_DETACHED)
	testing.expect_value(t, old.detached_reason, domain.EXTERNAL_DETACH_TAKEOVER)
	leases, _ := iface.taskchain_list_leases_by_task(&g.repos.taskchains, domain.Task_ID(task_id))
	testing.expect(t, len(leases) == 1 && leases[0].holder_instance_id == work_text(taken, "agent_instance_id"), "one claim, the new session's")
	_, _, stale := mcp_work_holder(g, {owner = w.view.owner, grant = "grant_other"}, domain.Task_ID(task_id))
	testing.expect(t, !stale, "the earlier connection cannot finish it")
	work_only_external(w, chain_id, 2)

	// Handed off: still open, offered to any external agent, and closed by
	// whoever finishes it.
	handed := work_call(w, "work.finish", work_finish_args("move_3", task_id, "handoff", work_text(taken, "agent_instance_id")));if handed == nil do return
	testing.expect_value(t, work_text(handed, "task_state"), "ready")
	testing.expect_value(t, work_text(handed, "chain_status"), "active")
	rows := pending_row(pending_records(w, json.Object{"chain_id" = json.String(chain_id)}), work_task(w, task_id))
	if testing.expect_value(t, len(rows), 1) do testing.expect_value(t, work_text(rows[0], "status"), "unclaimed")
	detail := pending_detail_now(w, work_chain(w, chain_id), work_task(w, task_id))
	testing.expect(t, strings.contains(work_text(detail, "latest_attempt_summary"), "Private work summary"), "the next agent reads the hand-off report")
	delete_key(&take, "take_over");take["request_id"] = json.String("move_4")
	next := work_call(w, "work.start", take);if next == nil do return
	done := work_call(w, "work.finish", work_finish_args("move_5", task_id, "done", work_text(next, "agent_instance_id")))
	testing.expect_value(t, work_text(done, "task_state"), "done")
	testing.expect_value(t, work_text(done, "chain_status"), "completed")

	// A Bridge agent's active claim is never taken over.
	task := work_user_task(w);now := mcp_task_test_now(nil)
	_, iok, _ := iface.agent_save_instance(&g.repos.agents, {agent_instance_id = "inst_move_bridge", owner_user_id = owner, agent_id = "agt_placement", bridge_id = "brg_placement_a", display_name = "inst_move_bridge", provider = "codex", chain_id = string(task.chain_id), runtime_status = "running", activity_status = "working", run_count = 1, created_at = now, updated_at = now, last_seen_at = now})
	_, lok, _ := iface.taskchain_save_lease(&g.repos.taskchains, {phase = domain.LEASE_PHASE_ACTIVE, lease_id = "lease_move", task_id = task.task_id, chain_id = task.chain_id, owner_user_id = owner, attempt_no = 1, holder_instance_id = "inst_move_bridge", kind = "work", bridge_id = "brg_placement_a", granted_at = now, confirmed_at = now})
	held := work_task(w, string(task.task_id));held.state = .In_Progress
	_, sok, _ := iface.taskchain_save_task(&g.repos.taskchains, held)
	if !testing.expect(t, iok && lok && sok) do return
	bridge_take := work_take_args("move_6", task);bridge_take["take_over"] = json.Boolean(true)
	testing.expect(t, strings.contains(work_refusal(w, "work.start", bridge_take), "task_in_progress"))
	_, kept, _ := iface.taskchain_get_lease_by_holder(&g.repos.taskchains, "inst_move_bridge")
	testing.expect(t, kept, "the Bridge agent keeps its claim")
}

// An existing task of the user's: taken only while nobody works on it, given
// back on stop, and never left waiting for a merge no bridge can do.
@(private = "file")
mcp_work_existing_task_test :: proc(w: ^Work_Test) {
	t := w.t;g := w.g;now := mcp_task_test_now(nil);owner := domain.User_ID(w.view.owner)
	principal := mcp.control_auth(w.view.owner)
	chain, ok, _ := tc.create_chain(&g.taskchains, principal, {title = "vault:v2:existing"});if !testing.expect(t, ok) do return
	_ = iface.taskchain_ensure_fleet(&g.repos.taskchains, {task_chain_id = chain.chain_id, agent_id = "agt_placement", capacity = 1, paused = true, created_at = now, updated_at = now})
	brief := `{"goal":"vault:v2:goal","acceptance":["vault:v2:item"],"assignee":"agt_placement"}`
	task, tok, terr := tc.create_task(&g.taskchains, principal, {chain_id = chain.chain_id, title = "vault:v2:one", brief_json = brief})
	other, ook, _ := tc.create_task(&g.taskchains, principal, {chain_id = chain.chain_id, title = "vault:v2:two", brief_json = brief})
	if !testing.expectf(t, tok && ook, "tasks: %v", terr) do return
	args := json.Object{"request_id" = json.String("existing_1"), "kind" = json.String("claude_cloud"), "label" = json.String("Cloud session"), "conversation_url" = json.String("https://claude.ai/code/session_x"), "task_id" = json.String(string(task.task_id))}
	testing.expect(t, strings.contains(work_refusal(w, "work.start", args), "task_draft"))
	_, pok, perr := tc.publish_chain(&g.taskchains, principal, chain.chain_id);testing.expectf(t, pok, "publish: %v", perr)
	_, dok, _ := iface.taskchain_save_directory(&g.repos.taskchains, {directory_id = "dir_git", chain_id = chain.chain_id, owner_user_id = owner, path = "/srv/app", bridge_id = "brg_placement_a", vcs_kind = "git", created_at = now, updated_at = now})
	testing.expect(t, dok)

	started := work_call(w, "work.start", args);if started == nil do return
	testing.expect_value(t, work_text(started, "agent_id"), "agt_placement")
	new_record, _ := started["new_record"].(json.Boolean);testing.expect(t, !bool(new_record))
	// Taken: a later run of the same connection resumes it in its session;
	// another task of this agent's chain is refused while that session is attached.
	// Another conversation on the same connection does not name the session: refused.
	args["request_id"] = json.String("existing_2")
	testing.expect(t, strings.contains(work_refusal(w, "work.start", args), "task_in_progress"))
	args["request_id"] = json.String("existing_2b");args["agent_instance_id"] = json.String("inst_not_that_session")
	testing.expect(t, strings.contains(work_refusal(w, "work.start", args), "task_in_progress"))
	args["request_id"] = json.String("existing_2c");args["agent_instance_id"] = json.String(work_text(started, "agent_instance_id"))
	resumed := work_call(w, "work.start", args);if resumed == nil do return
	changed, _ := resumed["requirements_changed"].(json.Boolean);testing.expect(t, !bool(changed), "nothing was edited")
	delete_key(&args, "agent_instance_id")
	again_flag, _ := resumed["resumed"].(json.Boolean);testing.expect(t, bool(again_flag), "the later run is told it resumes")
	testing.expect_value(t, work_text(resumed, "agent_instance_id"), work_text(started, "agent_instance_id"))
	args["request_id"] = json.String("existing_3");args["task_id"] = json.String(string(other.task_id))
	testing.expect(t, strings.contains(work_refusal(w, "work.start", args), "external_already_attached"))
	testing.expect_value(t, work_task(w, string(other.task_id)).state, domain.Task_State.Ready)

	// Finishing names the session: another one is refused.
	wrong := work_finish_args("existing_stop_wrong", string(task.task_id), "stopped", "inst_not_that_session")
	testing.expect(t, strings.contains(work_refusal(w, "work.finish", wrong), "another session of this connection holds this task"))
	// Stopped: the task is ready for its assignee again, not cancelled.
	stop := work_finish_args("existing_stop", string(task.task_id), "stopped", work_text(started, "agent_instance_id"))
	stopped := work_call(w, "work.finish", stop)
	testing.expect_value(t, work_text(stopped, "task_state"), "ready")
	testing.expect_value(t, work_text(stopped, "chain_status"), "active")
	// Done in a git chain: no worktree ran, so nothing is left to merge; the
	// user's chain stays open.
	args["request_id"] = json.String("existing_3");args["task_id"] = json.String(string(task.task_id))
	started = work_call(w, "work.start", args);if started == nil do return
	done := work_call(w, "work.finish", work_finish_args("existing_done", string(task.task_id), "done", work_text(started, "agent_instance_id")))
	testing.expect_value(t, work_text(done, "task_state"), "done")
	testing.expect_value(t, work_text(done, "chain_status"), "active")
	testing.expect_value(t, tv2.task_merge_status(&g.task_engine, work_task(w, string(task.task_id))).state, "none")
	testing.expect(t, strings.contains(work_refusal(w, "work.start", json.Object{"request_id" = json.String("nobody"), "kind" = json.String("mcp_client"), "label" = json.String("x"), "conversation_url" = json.String("https://chatgpt.com/"), "task_id" = json.String("task_nobody")}), "not_found"))
}

// A published task in a chain the user made: one task, its agent paused, no
// coordinator, which is also the shape of a record.
@(private = "file")
work_user_task :: proc(w: ^Work_Test, brief := `{"goal":"vault:v2:goal","acceptance":["vault:v2:item"],"assignee":"agt_placement"}`) -> domain.Task {
	g := w.g;now := mcp_task_test_now(nil);principal := mcp.control_auth(w.view.owner)
	chain, ok, _ := tc.create_chain(&g.taskchains, principal, {title = "vault:v2:mine"});testing.expect(w.t, ok)
	_ = iface.taskchain_ensure_fleet(&g.repos.taskchains, {task_chain_id = chain.chain_id, agent_id = "agt_placement", capacity = 1, paused = true, created_at = now, updated_at = now})
	task, tok, terr := tc.create_task(&g.taskchains, principal, {chain_id = chain.chain_id, title = "vault:v2:only", brief_json = brief});testing.expectf(w.t, tok, "task: %v", terr)
	_, pok, perr := tc.publish_chain(&g.taskchains, principal, chain.chain_id);testing.expectf(w.t, pok, "publish: %v", perr)
	return task
}
@(private = "file")
work_edit :: proc(w: ^Work_Test, task: domain.Task, goal: string) {
	brief := strings.concatenate({`{"goal":"vault:v2:`, goal, `"}`}, context.temp_allocator)
	_, ok, err := tc.update_task(&w.g.taskchains, mcp.control_auth(w.view.owner), task.task_id, {brief_json = brief})
	testing.expectf(w.t, ok, "edit: %v", err)
}
@(private = "file")
work_take_args :: proc(request_id: string, task: domain.Task) -> json.Object {
	return json.Object{"request_id" = json.String(request_id), "kind" = json.String("mcp_client"), "label" = json.String("Session"), "conversation_url" = json.String("https://chatgpt.com/c/edge"), "task_id" = json.String(string(task.task_id))}
}

@(private = "file")
mcp_work_edges_test :: proc(w: ^Work_Test) {
	t := w.t;g := w.g;principal := mcp.control_auth(w.view.owner)

	// Edited before the start: the start covers the edit. Edited while held:
	// done is refused until the caller names the revision it read.
	task := work_user_task(w)
	work_edit(w, task, "before")
	started := work_call(w, "work.start", work_take_args("edge_1", task));if started == nil do return
	revision, _ := started["requirements_revision"].(json.Integer);testing.expect_value(t, i64(revision), 2)
	work_edit(w, task, "during")
	finish := work_finish_args("edge_1_done", string(task.task_id), "done", work_text(started, "agent_instance_id"))
	refused := work_refusal(w, "work.finish", finish)
	testing.expectf(t, strings.contains(refused, "requirements_changed") && strings.contains(refused, "requirements_revision 3"), "names the revision: %s", refused)
	finish["requirements_revision"] = json.Integer(2)
	testing.expect(t, strings.contains(work_refusal(w, "work.finish", finish), "requirements_changed"), "an old revision is refused")
	testing.expect_value(t, work_task(w, string(task.task_id)).state, domain.Task_State.In_Progress)
	// Detaching now would strand the claim.
	ext, _, held := mcp_work_holder(g, w.view, task.task_id);testing.expect(t, held)
	_, detached, derr := agent.detach_external_instance(&g.agents, principal, ext.agent_instance_id, ext.revision, domain.EXTERNAL_DETACH_USER)
	testing.expect(t, !detached && derr.details_json == domain.EXTERNAL_ERR_HOLDS_TASK, "detach waits for the claim")
	finish["requirements_revision"] = json.Integer(3)
	done := work_call(w, "work.finish", finish)
	testing.expect_value(t, work_text(done, "task_state"), "done")
	// The chain only looks like a record: it is the user's and stays open.
	testing.expect_value(t, work_text(done, "chain_status"), "active")

	task = work_user_task(w)
	started = work_call(w, "work.start", work_take_args("edge_2", task));if started == nil do return
	stopped := work_call(w, "work.finish", work_finish_args("edge_2_stop", string(task.task_id), "failed", work_text(started, "agent_instance_id")))
	testing.expect_value(t, work_text(stopped, "task_state"), "ready")
	testing.expect_value(t, work_text(stopped, "chain_status"), "active")

	// Cancelled under the session, then reopened: the same connection starts again.
	started = work_call(w, "work.start", work_take_args("edge_3", task));if started == nil do return
	_, cancelled, cerr := tc.cancel_task(&g.taskchains, principal, task.task_id, "not now");testing.expectf(t, cancelled, "cancel: %v", cerr)
	testing.expect(t, strings.contains(work_refusal(w, "work.finish", work_finish_args("edge_3_done", string(task.task_id), "done", work_text(started, "agent_instance_id"))), "work_not_held"))
	_, reopened, oerr := tv2.task_reopen(&g.task_engine, work_task(w, string(task.task_id)), {kind = "user", id = w.view.owner});testing.expectf(t, reopened, "reopen: %v", oerr)
	again := work_call(w, "work.start", work_take_args("edge_4", task));if again == nil do return
	testing.expect(t, work_text(again, "agent_instance_id") != work_text(started, "agent_instance_id"))
	old, _, _ := g.repos.external_agents.get(g.repos.external_agents.ctx, w.view.owner, work_text(started, "agent_instance_id"))
	testing.expect_value(t, old.state, domain.EXTERNAL_STATE_DETACHED)
	_ = work_call(w, "work.finish", work_finish_args("edge_4_stop", string(task.task_id), "stopped", work_text(again, "agent_instance_id")))

	// The owner sends it for review and asks for changes: no claim is left that
	// nobody can use, and an edit while held writes no notices for it.
	task = work_user_task(w, `{"goal":"vault:v2:goal","acceptance":["vault:v2:item"],"assignee":"agt_placement","reviewers":["user"]}`)
	started = work_call(w, "work.start", work_take_args("edge_send", task));if started == nil do return
	g.repos.chain_lists = sqlite.new_chain_lists_repository(&g.db);g.task_engine.chain_lists = &g.repos.chain_lists
	work_edit(w, task, "noticed")
	events, _ := iface.taskchain_list_events_by_task(&g.repos.taskchains, task.task_id, domain.User_ID(w.view.owner))
	for e in events do testing.expect(t, e.kind != tv2.EV_REQUIREMENTS_NOTICE_ATTEMPTED, "no notice for an external holder")
	sent, serr := tv2.owner_workflow_action(&g.task_engine, {user_id = w.view.owner, kind = .Session}, string(task.task_id), {request_id = "send_1", action = "send_for_review"});testing.expectf(t, sent.ok, "send: %v", serr)
	leases, _ := iface.taskchain_list_leases_by_task(&g.repos.taskchains, task.task_id)
	testing.expect_value(t, len(leases), 0)
	testing.expect_value(t, work_task(w, string(task.task_id)).state, domain.Task_State.In_Review)
	_, _, rerr := tv2.user_review(&g.task_engine, {user_id = w.view.owner, kind = .Session}, task.task_id, {verdict = "request_changes", summary = "vault:v2:changes", requirements_revision = 2, expected_attempt_no = work_task(w, string(task.task_id)).attempt_no})
	testing.expectf(t, work_task(w, string(task.task_id)).state == .Ready, "changes requested: %v", rerr)
	started = work_call(w, "work.start", work_take_args("edge_send_again", task));if started == nil do return
	testing.expect_value(t, work_text(started, "task_state"), "in_progress")
	// An agent that joined with a seat pulls its rework, so it keeps the claim.
	seat := domain.Agent_Instance_Seat{seat_id = "seat_work", agent_instance_id = work_text(started, "agent_instance_id"), owner_user_id = w.view.owner, join_code_hash = strings.repeat("a", 64, context.temp_allocator), join_expires_at = "2999-01-01T00:00:00Z", created_by = w.view.owner, created_at = mcp_task_test_now(nil)}
	xa := &g.repos.external_agents
	testing.expect_value(t, xa.seat_issue(xa.ctx, seat).code, domain.Error_Code.None)
	testing.expect_value(t, xa.seat_activate(xa.ctx, seat.seat_id, seat.join_code_hash, strings.repeat("b", 64, context.temp_allocator), mcp_task_test_now(nil)).code, domain.Error_Code.None)
	sent, serr = tv2.owner_workflow_action(&g.task_engine, {user_id = w.view.owner, kind = .Session}, string(task.task_id), {request_id = "send_2", action = "send_for_review"});testing.expectf(t, sent.ok, "send: %v", serr)
	leases, _ = iface.taskchain_list_leases_by_task(&g.repos.taskchains, task.task_id)
	testing.expect(t, len(leases) == 1 && leases[0].phase == domain.LEASE_PHASE_WAITING && leases[0].holder_instance_id == seat.agent_instance_id, "the seat's claim waits")

	// A bridge agent worked on it first; the outside agent finished it, so there
	// is no branch to wait for.
	task = work_user_task(w);now := mcp_task_test_now(nil)
	_, dok, _ := iface.taskchain_save_directory(&g.repos.taskchains, {directory_id = "dir_mixed", chain_id = task.chain_id, owner_user_id = domain.User_ID(w.view.owner), path = "/srv/app", bridge_id = "brg_placement_a", vcs_kind = "git", created_at = now, updated_at = now});testing.expect(t, dok)
	_, eok, _ := tv2.append_event(&g.repos.taskchains, &g.clock, work_task(w, string(task.task_id)), {kind = tv2.ACTOR_HUB}, tv2.EV_LEASE_GRANTED, `{"kind":"work","lease_id":"lse_old","instance_id":"inst_old","bridge_id":"brg_placement_a"}`);testing.expect(t, eok)
	started = work_call(w, "work.start", work_take_args("edge_5", task));if started == nil do return
	done = work_call(w, "work.finish", work_finish_args("edge_5_done", string(task.task_id), "done", work_text(started, "agent_instance_id")))
	testing.expect_value(t, work_text(done, "task_state"), "done")
	testing.expect_value(t, tv2.task_merge_status(&g.task_engine, work_task(w, string(task.task_id))).state, "none")

	// A structured result cannot come through work.finish: refused up front.
	task = work_user_task(w, `{"goal":"vault:v2:goal","acceptance":["vault:v2:item"],"assignee":"agt_placement","output":{"schema":"inline","required_fields":["x"]}}`)
	testing.expect(t, strings.contains(work_refusal(w, "work.start", work_take_args("edge_6", task)), "output_contract"))
}

@(private = "file")
pending_records :: proc(w: ^Work_Test, args: json.Object, loc := #caller_location) -> []json.Object {
	out := work_call(w, "work.pending", args, loc);if out == nil do return nil
	testing.expect_value(w.t, work_text(out, "records_kind"), "pending_work", loc)
	rows, _ := out["records"].(json.Array)
	records := make([]json.Object, len(rows), context.temp_allocator)
	for row, i in rows do records[i], _ = row.(json.Object)
	return records
}

@(private = "file")
pending_row :: proc(rows: []json.Object, task: domain.Task) -> []json.Object {
	for row, i in rows do if work_text(row, "task_id") == string(task.task_id) do return rows[i:i + 1]
	return nil
}

// work.pending (docs/plans/external-agents.md 12.7 R3): the work waiting for an
// external agent, with the session that holds or last held it, opened for the
// caller; a bridge agent's work is never listed and nothing is claimed.
@(private = "file")
mcp_work_pending_test :: proc(w: ^Work_Test) {
	t := w.t;g := w.g;now := mcp_task_test_now(nil);principal := mcp.control_auth(w.view.owner)
	_, aok, _ := iface.agent_save(&g.repos.agents, {agent_id = "agt_bridge_only", owner_user_id = domain.User_ID(w.view.owner), name = "Bridge only", slug = "bridge-only", template_id = domain.TEMPLATE_EMPTY_ID, state = .Active, created_at = now, updated_at = now})
	testing.expect(t, aok)
	chain, ok, _ := tc.create_chain(&g.taskchains, principal, {title = "Pending chain"});if !testing.expect(t, ok) do return
	_ = iface.taskchain_ensure_fleet(&g.repos.taskchains, {task_chain_id = chain.chain_id, agent_id = "agt_placement", capacity = 1, runner = domain.FLEET_RUNNER_EXTERNAL, created_at = now, updated_at = now})
	_ = iface.taskchain_ensure_fleet(&g.repos.taskchains, {task_chain_id = chain.chain_id, agent_id = "agt_bridge_only", capacity = 1, paused = true, created_at = now, updated_at = now})
	task, tok, terr := tc.create_task(&g.taskchains, principal, {chain_id = chain.chain_id, title = "Pending one", brief_json = `{"goal":"g","acceptance":["a"],"assignee":"agt_placement"}`, requires_user_approval = true, has_requires_user_approval = true})
	second, sok, _ := tc.create_task(&g.taskchains, principal, {chain_id = chain.chain_id, title = "Pending two", brief_json = `{"goal":"g","acceptance":["a"],"assignee":"agt_placement"}`})
	_, bok, _ := tc.create_task(&g.taskchains, principal, {chain_id = chain.chain_id, title = "Bridge one", brief_json = `{"goal":"g","acceptance":["a"],"assignee":"agt_bridge_only"}`})
	if !testing.expectf(t, tok && sok && bok, "tasks: %v", terr) do return
	only := json.Object{"chain_id" = json.String(string(chain.chain_id))}
	testing.expect_value(t, len(pending_records(w, only)), 0) // a draft chain has no work yet
	_, pok, perr := tc.publish_chain(&g.taskchains, principal, chain.chain_id);testing.expectf(t, pok, "publish: %v", perr)

	// Unclaimed: no session holds it; the bridge agent's task is not listed.
	rows := pending_records(w, only);if !testing.expect_value(t, len(rows), 2) do return
	other := pending_row(rows, second);if !testing.expect_value(t, len(other), 1) do return
	testing.expect_value(t, work_text(other[0], "status"), "unclaimed")
	rows = pending_row(rows, task);if !testing.expect_value(t, len(rows), 1) do return
	testing.expect_value(t, work_text(rows[0], "status"), "unclaimed")
	testing.expect_value(t, work_text(rows[0], "title"), "Pending one")
	testing.expect_value(t, work_text(rows[0], "chain_title"), "Pending chain")
	testing.expect_value(t, work_text(rows[0], "assignee_agent_id"), "agt_placement")
	testing.expect_value(t, work_text(rows[0], "holder_agent_instance_id"), "")
	testing.expect_value(t, len(pending_records(w, json.Object{"chain_id" = json.String(string(chain.chain_id)), "unclaimed_only" = json.Boolean(true)})), 2)
	testing.expect_value(t, len(pending_records(w, json.Object{"agent_id" = json.String("agt_bridge_only")})), 0)
	testing.expect_value(t, work_task(w, string(task.task_id)).state, domain.Task_State.Ready) // nothing was claimed

	// Claimed: the session's label and link are opened for the caller.
	take := work_take_args("pending_take", task);take["label"] = json.String("Pending session");take["conversation_url"] = json.String("https://claude.ai/code/session_pending")
	started := work_call(w, "work.start", take);if started == nil do return
	instance_id := work_text(started, "agent_instance_id")
	rows = pending_row(pending_records(w, only), task);if !testing.expect_value(t, len(rows), 1) do return
	testing.expect_value(t, work_text(rows[0], "status"), "yours") // held by this connection's session
	testing.expect_value(t, work_text(rows[0], "holder_agent_instance_id"), instance_id)
	testing.expect_value(t, work_text(rows[0], "holder_label"), "Pending session")
	testing.expect_value(t, work_text(rows[0], "holder_conversation_url"), "https://claude.ai/code/session_pending")
	testing.expect(t, work_text(rows[0], "holder_last_seen_at") != "", "the holder's last call is shown")
	// N6: two runs can overlap on one connection, so the row and the resume say
	// when that session last called in, and its own calls refresh it.
	set_seen :: proc(w: ^Work_Test, instance_id, at: string) {
		testing.expect(w.t, sqlite.exec(&w.g.db, strings.concatenate({"UPDATE agent_instance_external SET last_seen_at='", at, "' WHERE agent_instance_id='", instance_id, "'"}, context.temp_allocator)))
	}
	OLD_SEEN :: "2000-01-01T00:00:00Z"
	set_seen(w, instance_id, OLD_SEEN)
	rows = pending_row(pending_records(w, only), task);if !testing.expect_value(t, len(rows), 1) do return
	testing.expect_value(t, work_text(rows[0], "holder_last_seen_at"), OLD_SEEN)
	resume := take;resume["request_id"] = json.String("pending_resume");resume["agent_instance_id"] = json.String(instance_id)
	resumed_run := work_call(w, "work.start", resume);if resumed_run == nil do return
	resumed_flag, _ := resumed_run["resumed"].(json.Boolean);testing.expect(t, bool(resumed_flag))
	testing.expect_value(t, work_text(resumed_run, "session_last_seen_at"), OLD_SEEN)
	rows = pending_row(pending_records(w, only), task);if !testing.expect_value(t, len(rows), 1) do return
	testing.expect(t, work_text(rows[0], "holder_last_seen_at") != OLD_SEEN, "the resume counts as the session's activity")
	set_seen(w, instance_id, OLD_SEEN)
	_ = work_call(w, "tasks.comment", json.Object{"chain_id" = json.String(string(chain.chain_id)), "task_id" = json.String(string(task.task_id)), "request_id" = json.String("pending_note"), "body" = json.String("Still on it")})
	rows = pending_row(pending_records(w, only), task);if !testing.expect_value(t, len(rows), 1) do return
	testing.expect(t, work_text(rows[0], "holder_last_seen_at") != OLD_SEEN, "a milestone comment counts as the session's activity")
	_, started_has_seen := started["session_last_seen_at"];testing.expect(t, !started_has_seen, "a fresh start has no earlier session")
	testing.expect_value(t, len(pending_records(w, json.Object{"agent_instance_id" = json.String(instance_id)})), 2) // the claimed task and the one queued behind it
	testing.expect_value(t, len(pending_records(w, json.Object{"agent_instance_id" = json.String("inst_someone_else")})), 0)
	// Nothing to do answers a short empty list, without decrypting anything.
	// One session per agent and chain: the other task waits for it, naming it.
	// unclaimed_only keeps this connection's own unfinished work for a later run.
	testing.expect_value(t, len(pending_records(w, json.Object{"chain_id" = json.String(string(chain.chain_id)), "unclaimed_only" = json.Boolean(true)})), 1)
	queued := pending_row(pending_records(w, only), second);if !testing.expect_value(t, len(queued), 1) do return
	testing.expect_value(t, work_text(queued[0], "status"), "queued")
	testing.expect_value(t, work_text(queued[0], "holder_agent_instance_id"), instance_id)
	testing.expect_value(t, work_text(queued[0], "holder_label"), "Pending session")
	empty := mcp_task_test_call(w.h, w.headers, "work.pending", json.Object{"agent_instance_id" = json.String("inst_someone_else"), "unclaimed_only" = json.Boolean(true)})
	testing.expectf(t, strings.contains(empty.body, `records_kind\":\"pending_work\",\"records\":[]`), "empty answer: %s", empty.body)

	// In review, then changes requested: back to the session that did it.
	done := work_call(w, "work.finish", work_finish_args("pending_done", string(task.task_id), "done", instance_id))
	testing.expect_value(t, work_text(done, "task_state"), "in_review")
	rows = pending_row(pending_records(w, only), task);if !testing.expect_value(t, len(rows), 1) do return
	testing.expect_value(t, work_text(rows[0], "status"), "in_review")
	testing.expect_value(t, work_text(rows[0], "holder_agent_instance_id"), instance_id) // the session that submitted it
	testing.expect_value(t, len(pending_records(w, json.Object{"chain_id" = json.String(string(chain.chain_id)), "unclaimed_only" = json.Boolean(true)})), 1) // only the other task
	_, posted, rerr := tv2.user_review(&g.task_engine, {user_id = w.view.owner, kind = .Session}, task.task_id, {verdict = "request_changes", summary = "Add the missing tests", findings_json = `[{"message":"cover the empty list"}]`})
	testing.expectf(t, posted, "review: %v", rerr)
	rows = pending_row(pending_records(w, only), task);if !testing.expect_value(t, len(rows), 1) do return
	// work.finish detached the session that did it, so the rework is anyone's (R8).
	testing.expect_value(t, work_text(rows[0], "status"), "unclaimed")
	rework, _ := rows[0]["rework"].(json.Boolean);testing.expect(t, bool(rework), "it is marked as rework")
	// N4: a recovery that resolved in between (the third request for changes)
	// leaves the review's changes open: still rework.
	recovering := work_task(w, string(task.task_id))
	_, rok1, _ := tv2.append_event(&g.repos.taskchains, &g.clock, recovering, {kind = tv2.ACTOR_HUB}, tv2.EV_RECOVERY_OPENED, `{"recovery_task_id":"task_recovery_x","cause":"oscillation"}`)
	_, rok2, _ := tv2.append_event(&g.repos.taskchains, &g.clock, recovering, {kind = tv2.ACTOR_HUB}, tv2.EV_RECOVERY_RESOLVED, `{}`)
	testing.expect(t, rok1 && rok2)
	rows = pending_row(pending_records(w, only), task);if !testing.expect_value(t, len(rows), 1) do return
	testing.expect_value(t, work_text(rows[0], "status"), "unclaimed")
	rework, _ = rows[0]["rework"].(json.Boolean);testing.expect(t, bool(rework), "still rework after the recovery")
	// The same fetch that shows the brief says what the review asked for (R5).
	detail := work_call(w, "tasks.get", json.Object{"chain_id" = json.String(string(chain.chain_id)), "task_id" = json.String(string(task.task_id))})
	if items, _ := detail["tasks"].(json.Array); testing.expect_value(t, len(items), 1) {
		got, _ := items[0].(json.Object)
		testing.expect_value(t, work_text(got, "changes_requested_summary"), "Add the missing tests")
		testing.expect_value(t, work_text(got, "changes_requested_by"), "user")
		attempt, _ := got["changes_requested_attempt_no"].(json.Integer);testing.expect_value(t, i64(attempt), 1)
		findings, _ := got["changes_requested_findings"].(json.Array);testing.expect_value(t, len(findings), 1)
	}
	testing.expect_value(t, work_text(rows[0], "holder_agent_instance_id"), instance_id)
	testing.expect_value(t, work_text(rows[0], "holder_label"), "Pending session")
	testing.expect_value(t, len(pending_records(w, json.Object{"agent_instance_id" = json.String(instance_id), "unclaimed_only" = json.Boolean(true)})), 1)
	// Once the rework is submitted, the old request no longer shows.
	again := work_take_args("pending_rework", task);again["label"] = json.String("Pending session")
	rework_session := work_call(w, "work.start", again);if rework_session == nil do return
	// Claimed rework still shows what the last session submitted.
	if claimed_rework := pending_detail_now(w, chain, task); testing.expect(t, claimed_rework != nil) {
		prev, _ := claimed_rework["previous_attempt_no"].(json.Integer);testing.expect_value(t, i64(prev), 1)
		testing.expect(t, work_text(claimed_rework, "previous_attempt_summary") != "", "the earlier report is returned")
		_, latest := claimed_rework["latest_attempt_summary"];testing.expect(t, !latest, "the new attempt has no report yet")
	}
	resubmitted := work_call(w, "work.finish", work_finish_args("pending_rework_done", string(task.task_id), "done", work_text(rework_session, "agent_instance_id")))
	testing.expect_value(t, work_text(resubmitted, "task_state"), "in_review")
	detail = work_call(w, "tasks.get", json.Object{"chain_id" = json.String(string(chain.chain_id)), "task_id" = json.String(string(task.task_id))})
	if items, _ := detail["tasks"].(json.Array); testing.expect_value(t, len(items), 1) {
		got, _ := items[0].(json.Object)
		for key in ([]string{"changes_requested_summary", "changes_requested_by", "changes_requested_attempt_no"}) {
			_, stale := got[key];testing.expectf(t, !stale, "a resubmitted task shows no old %s", key)
		}
	}
	// A review posted while the task is held waits for the release; only then
	// is the rework open and the request shown.
	held, hok, herr := tv2.task_hold(&g.task_engine, work_task(w, string(task.task_id)), tv2.actor_from_auth(principal), "checking")
	testing.expectf(t, hok, "hold: %v", herr);_ = held
	_, posted, rerr = tv2.user_review(&g.task_engine, {user_id = w.view.owner, kind = .Session}, task.task_id, {verdict = "request_changes", summary = "While held"})
	testing.expectf(t, posted, "held review: %v", rerr)
	pending_detail :: proc(w: ^Work_Test, chain: domain.Task_Chain, task: domain.Task) -> json.Object {
		detail := work_call(w, "tasks.get", json.Object{"chain_id" = json.String(string(chain.chain_id)), "task_id" = json.String(string(task.task_id))})
		items, _ := detail["tasks"].(json.Array);if len(items) != 1 do return nil
		got, _ := items[0].(json.Object);return got
	}
	early_row := pending_detail(w, chain, task);if !testing.expect(t, early_row != nil) do return
	_, early := early_row["changes_requested_summary"];testing.expect(t, !early, "nothing shows before the gate acts")
	_, rok, relerr := tv2.task_release(&g.task_engine, work_task(w, string(task.task_id)), tv2.actor_from_auth(principal))
	testing.expectf(t, rok, "release: %v", relerr)
	shown := pending_detail(w, chain, task);if !testing.expect(t, shown != nil) do return
	testing.expect_value(t, work_text(shown, "changes_requested_summary"), "While held")
	testing.expect_value(t, work_text(shown, "changes_requested_by"), "user")
	shown_attempt, _ := shown["changes_requested_attempt_no"].(json.Integer);testing.expect_value(t, i64(shown_attempt), 2)

	// Paging: two pages of one, in a stable order.
	page := json.Object{"chain_id" = json.String(string(chain.chain_id)), "limit" = json.Integer(1)}
	first := work_call(w, "work.pending", page);if first == nil do return
	testing.expect_value(t, work_text(first, "next_cursor"), "1")
	page["cursor"] = json.String("1")
	last := work_call(w, "work.pending", page);if last == nil do return
	testing.expect_value(t, work_text(last, "next_cursor"), "")
	a, _ := first["records"].(json.Array);b, _ := last["records"].(json.Array)
	if testing.expect(t, len(a) == 1 && len(b) == 1) {
		ra, _ := a[0].(json.Object);rb, _ := b[0].(json.Object)
		testing.expect(t, work_text(ra, "task_id") != work_text(rb, "task_id"), "each page names another task")
	}
	page["cursor"] = json.String("9")
	testing.expect(t, strings.contains(work_refusal(w, "work.pending", page), "cursor is invalid"))
	testing.expect(t, strings.contains(mcp_task_test_call(w.h, w.headers, "work.pending", json.Object{"limit" = json.Integer(500)}).body, "limit is invalid"))
	testing.expect(t, strings.contains(mcp_task_test_call(w.h, w.headers, "work.pending", json.Object{"status" = json.String("x")}).body, "is not accepted"))
	testing.expect(t, strings.contains(work_refusal(w, "work.pending", json.Object{"chain_id" = json.String("chain_nobody")}), "not_found"))
}

// work.start on rework a Bridge instance still holds (the row switched to
// external agents, 12.7 R1): the claim is revoked with a fenced stop and the
// session is told to retry; nothing is granted or left attached until the
// Bridge confirms the stop, and then work.start takes the work.
@(private = "file")
mcp_work_takeover_test :: proc(w: ^Work_Test) {
	t := w.t;g := w.g;now := mcp_task_test_now(nil);owner := domain.User_ID(w.view.owner)
	task := work_user_task(w)
	_, iok, _ := iface.agent_save_instance(&g.repos.agents, {agent_instance_id = "inst_takeover", owner_user_id = owner, agent_id = "agt_placement", bridge_id = "brg_placement_a", display_name = "inst_takeover", provider = "codex", chain_id = string(task.chain_id), runtime_status = "running", activity_status = "idle", run_count = 1, created_at = now, updated_at = now, last_seen_at = now})
	if !testing.expect(t, iok) do return
	_, lok, lerr := iface.taskchain_save_lease(&g.repos.taskchains, {phase = domain.LEASE_PHASE_WAITING, lease_id = "lease_takeover", task_id = task.task_id, chain_id = task.chain_id, owner_user_id = owner, attempt_no = 1, holder_instance_id = "inst_takeover", kind = "work", bridge_id = "brg_placement_a", granted_at = now, confirmed_at = now})
	if !testing.expectf(t, lok, "lease: %v", lerr) do return
	testing.expect(t, sqlite.exec(&g.db, strings.concatenate({"UPDATE task_chain_fleets SET runner='external', paused=0 WHERE task_chain_id='", string(task.chain_id), "'"}, context.temp_allocator)))

	refused := work_refusal(w, "work.start", work_take_args("takeover_1", task))
	testing.expectf(t, strings.contains(refused, "takeover_pending"), "the session is told to retry: %s", refused)
	_, held, _ := iface.taskchain_get_lease_by_holder(&g.repos.taskchains, "inst_takeover")
	testing.expect(t, !held, "the Bridge holder's claim is revoked")
	current := work_task(w, string(task.task_id))
	testing.expect(t, tv2.ownership_cleanup_pending(&g.task_engine, current), "a fenced stop is pending")
	rows, _ := g.agents.externals.list_by_chain(g.agents.externals.ctx, w.view.owner, string(task.chain_id))
	for row in rows do testing.expect(t, row.state != domain.EXTERNAL_STATE_ATTACHED, "the session is not left attached")
	testing.expect(t, strings.contains(work_refusal(w, "work.start", work_take_args("takeover_2", task)), "takeover_pending"), "a retry before the stop is told it still waits")
	// N4: work.pending says the same while the stop waits (also while the bridge
	// is offline), and unclaimed_only does not offer it to a scheduled run.
	// Plain titles: the test device opens no placeholder envelopes.
	testing.expect(t, sqlite.exec(&g.db, strings.concatenate({"UPDATE tasks SET title='Takeover task' WHERE task_id='", string(task.task_id), "'"}, context.temp_allocator)))
	testing.expect(t, sqlite.exec(&g.db, strings.concatenate({"UPDATE task_chains SET title='Takeover chain' WHERE chain_id='", string(task.chain_id), "'"}, context.temp_allocator)))
	in_chain := json.Object{"chain_id" = json.String(string(task.chain_id))}
	waiting := pending_row(pending_records(w, in_chain), task)
	if testing.expect_value(t, len(waiting), 1) {
		testing.expect_value(t, work_text(waiting[0], "status"), "takeover_pending")
		testing.expect_value(t, work_text(waiting[0], "holder_agent_instance_id"), "")
	}
	only_free := json.Object{"chain_id" = json.String(string(task.chain_id)), "unclaimed_only" = json.Boolean(true)}
	testing.expect_value(t, len(pending_row(pending_records(w, only_free), task)), 0)

	for stop in tv2.ownership_pending_stops(&g.task_engine, current) {
		result := strings.concatenate({`{"type":"command_result","command_id":"`, stop.command_id, `","ok":true,"payload":{"status":"succeeded","result":{"runtime_status":"stopped","agent_instance_id":"`, stop.instance_id, `","expected_run_count":1}}}`}, context.temp_allocator)
		_, _ = tv2.confirm_ownership_stop_result(&g.task_engine, stop.bridge_id, stop.command_id, result)
	}
	testing.expect(t, !tv2.ownership_cleanup_pending(&g.task_engine, work_task(w, string(task.task_id))), "the stop is confirmed")
	freed := pending_row(pending_records(w, only_free), task)
	if testing.expect_value(t, len(freed), 1) do testing.expect_value(t, work_text(freed[0], "status"), "unclaimed")
	started := work_call(w, "work.start", work_take_args("takeover_3", task))
	if started == nil do return
	testing.expect_value(t, work_task(w, string(task.task_id)).state, domain.Task_State.In_Progress)
	_ = work_call(w, "work.finish", work_finish_args("takeover_done", string(task.task_id), "stopped", work_text(started, "agent_instance_id")))
}

// A revoked connection's sessions (plan F3): their claims are released as a
// user stop and they are detached as connection_revoked, so a new session of
// the same agent can take the task. Runs last: it detaches every session of
// this test's connection.
@(private = "file")
mcp_work_revoked_connection_test :: proc(w: ^Work_Test) {
	t := w.t;g := w.g
	task := work_user_task(w)
	started := work_call(w, "work.start", work_take_args("revoked_1", task))
	if started == nil do return
	instance_id := work_text(started, "agent_instance_id")
	_, held, _ := iface.taskchain_get_lease_by_holder(&g.repos.taskchains, instance_id)
	testing.expect(t, held, "the session holds the task")

	mcp_connection_revoked(g, w.view.owner, "grant_someone_else")
	_, held, _ = iface.taskchain_get_lease_by_holder(&g.repos.taskchains, instance_id)
	testing.expect(t, held, "another connection's revocation leaves the session alone")

	mcp_connection_revoked(g, w.view.owner, w.view.grant)
	_, held, _ = iface.taskchain_get_lease_by_holder(&g.repos.taskchains, instance_id)
	testing.expect(t, !held, "the claim is released")
	side, found, _ := g.repos.external_agents.get(g.repos.external_agents.ctx, w.view.owner, instance_id)
	testing.expect(t, found && side.state == domain.EXTERNAL_STATE_DETACHED, "the session is detached")
	testing.expect_value(t, side.detached_reason, domain.EXTERNAL_DETACH_CONNECTION_REVOKED)
	current := work_task(w, string(task.task_id))
	testing.expect_value(t, current.state, domain.Task_State.Ready)
	rows, _ := g.repos.external_agents.list_attached_by_connection(g.repos.external_agents.ctx, w.view.owner, w.view.grant)
	testing.expect_value(t, len(rows), 0)
}

@(private = "file")
pending_detail_now :: proc(w: ^Work_Test, chain: domain.Task_Chain, task: domain.Task) -> json.Object {
	detail := work_call(w, "tasks.get", json.Object{"chain_id" = json.String(string(chain.chain_id)), "task_id" = json.String(string(task.task_id))})
	items, _ := detail["tasks"].(json.Array);if len(items) != 1 do return nil
	got, _ := items[0].(json.Object);return got
}

@(private = "file")
chain_row :: proc(w: ^Work_Test, chain_id: string) -> json.Object {
	got := work_call(w, "chains.get", json.Object{"chain_id" = json.String(chain_id)})
	row, _ := got["chain"].(json.Object)
	return row
}

// chains.create with runner external: the caller coordinates a live chain, in a
// project when it names one, and nothing is launched. Its own work and other
// external work then go into that chain.
@(private = "file")
mcp_work_own_chain_test :: proc(w: ^Work_Test) {
	t := w.t;g := w.g;owner := domain.User_ID(w.view.owner);now := mcp_task_test_now(nil)
	for p in ([]domain.Project{{project_id = "proj_own", owner_user_id = owner, state = .Active}, {project_id = "proj_old", owner_user_id = owner, state = .Archived}, {project_id = "proj_foreign", owner_user_id = "someone_else", state = .Active}}) {
		row := p;row.name = string(p.project_id);row.slug = string(p.project_id);row.created_at = now;row.updated_at = now
		_, ok, err := iface.project_save(&g.repos.projects, row);testing.expectf(t, ok, "project: %v", err)
	}
	args := work_start_args("own_1");delete_key(&args, "goal")
	args["runner"] = json.String("external");args["description"] = json.String("Private chain description")
	for bad in ([][2]string{{"proj_old", "project_archived"}, {"proj_foreign", "not_found"}, {"proj_none", "not_found"}}) {
		args["project_id"] = json.String(bad[0])
		refused := work_refusal(w, "chains.create", args)
		testing.expectf(t, strings.contains(refused, bad[1]), "%s: %s", bad[0], refused)
	}
	args["project_id"] = json.String("proj_own")
	response := mcp_task_test_call(w.h, w.headers, "chains.create", args)
	testing.expectf(t, !strings.contains(response.body, "Private"), "no plaintext is echoed: %s", response.body)
	created := mcp_task_test_output(t, response);if created == nil do return
	chain_id := work_text(created, "chain_id")
	testing.expect_value(t, work_text(created, "publish_state"), "published")
	testing.expect_value(t, work_text(created, "runner"), "external")
	chain := work_chain(w, chain_id)
	testing.expect(t, domain.is_vault_armored(chain.title) && domain.is_vault_armored(chain.description), "sealed")
	testing.expect_value(t, chain.coordinator_agent_instance_id, work_text(created, "coordinator_agent_instance_id"))
	testing.expect_value(t, work_text(chain_row(w, chain_id), "project_id"), "proj_own")
	work_only_external(w, chain_id, 1)
	testing.expect_value(t, work_text(work_call(w, "chains.create", args), "chain_id"), chain_id) // replayed
	args["title"] = json.String("Other");testing.expect(t, strings.contains(work_refusal(w, "chains.create", args), "idempotency_conflict"))

	// Its own work, as a new task of that chain; finishing it leaves the chain open.
	mine := work_start_args("own_2");mine["chain_id"] = json.String(chain_id)
	started := work_call(w, "work.start", mine);if started == nil do return
	testing.expect_value(t, work_text(started, "chain_id"), chain_id)
	is_record, _ := started["new_record"].(json.Boolean);testing.expect(t, !bool(is_record))
	done := work_call(w, "work.finish", work_finish_args("own_3", work_text(started, "task_id"), "done", work_text(started, "agent_instance_id")));if done == nil do return
	testing.expect_value(t, work_text(done, "task_state"), "done")
	testing.expect_value(t, work_text(done, "chain_status"), "active")

	// A task for an external agent waits, unlaunched, until it is started.
	task := work_call(w, "tasks.create", json.Object{"chain_id" = json.String(chain_id), "request_id" = json.String("own_4"), "title" = json.String("Private task"), "goal" = json.String("Private goal"),
		"acceptance" = json.Array{json.String("Private item")}, "runner" = json.String("external")});if task == nil do return
	testing.expect_value(t, work_text(task, "runner"), "external")
	testing.expect_value(t, work_text(task, "assignee_agent_id"), work_text(started, "agent_id"))
	testing.expect_value(t, work_text(task, "state"), "ready")
	work_only_external(w, chain_id, 2)
	take := work_take_args("own_5", work_task(w, work_text(task, "task_id")))
	taken := work_call(w, "work.start", take)
	testing.expect_value(t, work_text(taken, "task_state"), "in_progress")
	if work_call(w, "work.finish", work_finish_args("own_6", work_text(task, "task_id"), "done", work_text(taken, "agent_instance_id"))) == nil do return

	// The coordinator's own agent takes no tasks: its session holds the one seat.
	self := json.Object{"chain_id" = json.String(chain_id), "request_id" = json.String("own_7"), "title" = json.String("t"), "goal" = json.String("g"),
		"acceptance" = json.Array{json.String("a")}, "runner" = json.String("external"), "assignee_agent_id" = created["coordinator_agent_id"]}
	testing.expect(t, strings.contains(work_refusal(w, "tasks.create", self), "coordinator_agent"))

	// It closes the chain itself.
	row := chain_row(w, chain_id)
	closed := work_call(w, "chains.update", json.Object{"chain_id" = json.String(chain_id), "request_id" = json.String("own_8"), "expected_revision" = row["configuration_revision"],
		"action" = json.String("complete"), "work_revision" = row["work_revision"], "summary" = json.String("Private summary")});if closed == nil do return
	testing.expect_value(t, work_text(closed, "state"), "completed")

	// A single record can be placed under a project too, though it has no coordinator.
	record := work_start_args("own_9");record["project_id"] = json.String("proj_own")
	placed := work_call(w, "work.start", record);if placed == nil do return
	testing.expect_value(t, work_text(chain_row(w, work_text(placed, "chain_id")), "project_id"), "proj_own")
	if work_call(w, "work.finish", work_finish_args("own_10", work_text(placed, "task_id"), "done", work_text(placed, "agent_instance_id"))) == nil do return

	// A draft chain, and one that is closed, take no new work.
	mine["request_id"] = json.String("own_11")
	testing.expect(t, strings.contains(work_refusal(w, "work.start", mine), "chain_inactive"))
	mine["chain_id"] = json.String("chain_comment")
	draft := work_refusal(w, "work.start", mine);testing.expectf(t, strings.contains(draft, "chain_draft"), "%s", draft)
}

// tasks.update runner moves one task between a bridge agent and an external
// one, and never the agent's other tasks.
@(private = "file")
mcp_task_runner_test :: proc(w: ^Work_Test) {
	t := w.t;chain_id := "chain_placement"
	create := json.Object{"chain_id" = json.String(chain_id), "request_id" = json.String("run_1"), "title" = json.String("t"), "goal" = json.String("g"), "acceptance" = json.Array{json.String("a")},
		"runner" = json.String("bridge"), "assignee_agent_id" = json.String("agt_placement"), "bridge_id" = json.String("brg_placement_a")}
	made := work_call(w, "tasks.create", create);if made == nil do return
	testing.expect_value(t, work_text(made, "runner"), "bridge")
	task_id := work_text(made, "task_id")
	move :: proc(id: string, task_id: string, revision: json.Value, runner: string) -> json.Object {
		return json.Object{"chain_id" = json.String("chain_placement"), "request_id" = json.String(id), "task_id" = json.String(task_id), "expected_revision" = revision, "runner" = json.String(runner)}
	}
	// Naming an agent staffed the other way is refused; it would move its other tasks.
	wrong := move("run_2", task_id, made["revision"], "external");wrong["assignee_agent_id"] = json.String("agt_placement")
	refused := work_refusal(w, "tasks.update", wrong);testing.expectf(t, strings.contains(refused, "runner_mismatch"), "%s", refused)

	out := work_call(w, "tasks.update", move("run_3", task_id, made["revision"], "external"));if out == nil do return
	testing.expect_value(t, work_text(out, "runner"), "external")
	stored := work_task(w, task_id)
	testing.expect_value(t, stored.bridge_id, "")
	testing.expect(t, tv2.brief_assignee(stored.brief_json) != "agt_placement")
	fleets, _ := iface.taskchain_list_fleets_by_chain(&w.g.repos.taskchains, "chain_placement", domain.User_ID(w.view.owner))
	for f in fleets do if f.agent_id == "agt_placement" do testing.expect(t, !domain.fleet_is_external(f), "the bridge agent's own row is untouched")

	back := move("run_4", task_id, out["revision"], "bridge")
	refused = work_refusal(w, "tasks.update", back);testing.expectf(t, strings.contains(refused, "assignee_required"), "%s", refused)
	back["assignee_agent_id"] = json.String("agt_placement")
	refused = work_refusal(w, "tasks.update", back);testing.expectf(t, strings.contains(refused, "placement_required"), "%s", refused)
	back["bridge_id"] = json.String("brg_placement_a")
	home := work_call(w, "tasks.update", back);if home == nil do return
	testing.expect_value(t, work_text(home, "runner"), "bridge")
	testing.expect_value(t, work_text(home, "assignee_agent_id"), "agt_placement")
	testing.expect_value(t, work_task(w, task_id).bridge_id, "brg_placement_a")
}
