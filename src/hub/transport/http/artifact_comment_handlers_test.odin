package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import content_service "odin_test:hub/service/content"
import events "odin_test:hub/service/events"
import project_service "odin_test:hub/service/project"

// REST + agent-action artifact comment threads (REQ-ART-C1..C4): create,
// list, reply, resolve/reopen, delete, review-batch coalescing, agent access
// and cross-owner isolation over the wire.

@(private = "file")
Ac_Fixture :: struct {
	f:            ^wire_fixture,
	impl:         sqlite.Content_Repo_SQLite,
	outbox_impl:  sqlite.Event_Outbox_Repo_SQLite,
	repos:        iface.Repositories,
	factory_impl: sqlite.SQLite_Unit_Of_Work_Factory,
	factory:      iface.Unit_Of_Work_Factory,
	svc:          content_service.Content_Service,
	bus:          events.User_Event_Bus,
	ch:           Content_Handlers,
	wakes:        [dynamic]string,
}

@(private = "file")
ac_sink :: proc(ctx: rawptr, cmd: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
	x := (^Ac_Fixture)(ctx)
	append(&x.wakes, strings.clone(cmd.body_json))
	return true, {}
}

@(private = "file")
ac_setup :: proc(t: ^testing.T, tag: string) -> ^Ac_Fixture {
	x := new(Ac_Fixture, context.temp_allocator)
	x.f = wire_setup(t, tag)
	x.repos.content = sqlite.new_content_repository(&x.impl, &x.f.conn)
	x.repos.agents = x.f.ag_repo
	x.repos.event_outbox = sqlite.new_event_outbox_repository(&x.outbox_impl, &x.f.conn)
	x.factory = sqlite.new_unit_of_work_factory(&x.factory_impl, &x.f.conn, &x.repos)
	x.svc = content_service.new_content_service(&x.repos.content, &x.f.ag_repo, &x.f.br_repo, nil, &x.f.tc_repo, &x.f.clock, &x.f.ids)
	x.svc.uow_factory = &x.factory
	x.svc.bridge_command_sink = {ctx = x, send_runtime_command = ac_sink}
	x.f.ah.content = &x.svc
	x.f.ah.event_bus = &x.bus
	x.ch = Content_Handlers{auth = &x.f.auth_svc, content = &x.svc, event_bus = &x.bus}
	x.wakes = make([dynamic]string)
	// A second running instance on the fixture chain to be mentioned.
	_, ok, err := iface.agent_save_instance(&x.f.ag_repo, domain.Agent_Instance{agent_instance_id = "inst_peer", owner_user_id = x.f.owner, agent_id = "agt_peer",
		bridge_id = x.f.bridge_alt, chain_id = string(x.f.chain_id), runtime_status = "running", created_at = "2026-09-25T10:00:00Z", updated_at = "2026-09-25T10:00:00Z"})
	testing.expect(t, ok, err.message)
	return x
}

@(private = "file")
ac_req :: proc(x: ^Ac_Fixture, method, path, body: string, query := "") -> Request {
	r := wire_cookie_request(x.f, method, path, body)
	r.query = query
	return r
}

@(private = "file")
ac_agent :: proc(x: ^Ac_Fixture, params: string) -> Request {
	return wire_agent_request(x.f, "artifact", strings.concatenate({`{"agent_instance_id":"inst_wire_tb2","params":`, params, "}"}))
}

Ac_Comment_Wire :: struct { comment_id, body, author_kind, author_instance_id: string, artifact_version: int, mentions: []struct { kind, id: string } }
Ac_Thread_Wire :: struct { thread_id, status, anchor_kind, batch_id, created_by_kind: string, artifact_version, resolved_in_version, comment_count: int, anchor: json.Object, comments: []Ac_Comment_Wire }
Ac_Write_Wire :: struct { data: struct { thread: Ac_Thread_Wire, threads: []Ac_Thread_Wire, batch_id: string, comment_ids: []string, wakes: int, deliveries: []struct { kind, id, delivery, target_instance_id: string } } }
Ac_List_Wire :: struct { data: struct { threads: []Ac_Thread_Wire, count, open_count: int } }

@(test)
test_artifact_comment_threads_rest_flow :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	x := ac_setup(t, "artifact-comments-rest")
	defer wire_teardown(x.f)

	created := create_artifact_handler(&x.ch, ac_req(x, "POST", "/api/v1/artifacts", `{"name":"plan.md","kind":"markdown","content_type":"text/markdown","content":"v1 body"}`))
	if !testing.expect_value(t, created.status, 201) do return
	art: struct { data: struct { artifact_id: string } }
	testing.expect(t, json.unmarshal_string(created.body, &art, .JSON, context.temp_allocator) == nil)
	id := art.data.artifact_id
	base := strings.concatenate({"/api/v1/artifacts/", id, "/threads"})

	// Create an anchored thread mentioning the peer: one wake after commit.
	seq := x.bus.event_seq
	resp := create_artifact_thread_handler(&x.ch, ac_req(x, "POST", base, `{"anchor":{"kind":"text","text_quote":"vault:v2:Q","line_start":1},"body":"vault:v2:BODY","mentions":[{"kind":"instance","id":"inst_peer"}]}`))
	if !testing.expectf(t, resp.status == 201, "create: %d %s", resp.status, resp.body) do return
	w: Ac_Write_Wire
	testing.expect(t, json.unmarshal_string(resp.body, &w, .JSON, context.temp_allocator) == nil)
	tid := w.data.thread.thread_id
	testing.expect(t, strings.has_prefix(tid, "ath_"))
	testing.expect_value(t, w.data.thread.anchor_kind, "text")
	testing.expect_value(t, w.data.thread.artifact_version, 1)
	testing.expect_value(t, w.data.thread.anchor["text_quote"].(json.String), "vault:v2:Q")
	testing.expect_value(t, len(w.data.thread.comments), 1)
	testing.expect_value(t, w.data.thread.comments[0].body, "vault:v2:BODY")
	testing.expect_value(t, w.data.thread.comments[0].mentions[0].id, "inst_peer")
	testing.expect_value(t, w.data.wakes, 1)
	testing.expect_value(t, w.data.deliveries[0].delivery, "wake")
	testing.expect_value(t, len(x.wakes), 1)
	testing.expect(t, !strings.contains(x.wakes[0], "vault:v2"))
	testing.expect(t, x.bus.event_seq > seq, "resource_changed(artifact_thread) is published")

	// Bad anchor and bad mention are refused.
	bad := create_artifact_thread_handler(&x.ch, ac_req(x, "POST", base, `{"anchor":{"kind":"image_bbox","bbox":{"x":2,"y":0,"w":1,"h":1}},"body":"vault:v2:B"}`))
	testing.expect_value(t, bad.status, 400)
	bad = create_artifact_thread_handler(&x.ch, ac_req(x, "POST", base, `{"body":"vault:v2:B","mentions":[{"kind":"robot","id":"x"}]}`))
	testing.expect_value(t, bad.status, 400)

	// Reply, then resolve via PATCH and reopen via the /status alias.
	tpath := strings.concatenate({base, "/", tid})
	rep := reply_artifact_thread_handler(&x.ch, ac_req(x, "POST", strings.concatenate({tpath, "/replies"}), `{"body":"vault:v2:REPLY"}`))
	if !testing.expectf(t, rep.status == 201, "reply: %d %s", rep.status, rep.body) do return
	rw: Ac_Write_Wire
	testing.expect(t, json.unmarshal_string(rep.body, &rw, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, rw.data.thread.comment_count, 2)
	reply_id := rw.data.comment_ids[0]
	res := patch_artifact_thread_handler(&x.ch, ac_req(x, "PATCH", tpath, `{"status":"resolved","resolved_in_version":1}`))
	if !testing.expectf(t, res.status == 200, "resolve: %d %s", res.status, res.body) do return
	rs: struct { data: struct { thread: Ac_Thread_Wire } }
	testing.expect(t, json.unmarshal_string(res.body, &rs, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, rs.data.thread.status, "resolved")
	testing.expect_value(t, rs.data.thread.resolved_in_version, 1)
	testing.expect_value(t, patch_artifact_thread_handler(&x.ch, ac_req(x, "PATCH", tpath, `{"status":"bogus"}`)).status, 400)

	// List with filters.
	list := list_artifact_threads_handler(&x.ch, ac_req(x, "GET", base, "", "status=open"))
	lw: Ac_List_Wire
	testing.expect(t, json.unmarshal_string(list.body, &lw, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, lw.data.count, 0)
	reopen := patch_artifact_thread_handler(&x.ch, ac_req(x, "POST", strings.concatenate({tpath, "/status"}), `{"status":"open"}`))
	testing.expect_value(t, reopen.status, 200)
	list = list_artifact_threads_handler(&x.ch, ac_req(x, "GET", base, ""))
	lw = {}
	testing.expect(t, json.unmarshal_string(list.body, &lw, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, lw.data.count, 1)
	testing.expect_value(t, lw.data.open_count, 1)

	// Review batch: three pins mention the peer -> exactly one more wake.
	batch_body := strings.concatenate({`{"threads":[`,
		`{"anchor":{"kind":"image_bbox","bbox":{"x":0,"y":0,"w":0.5,"h":0.5}},"body":"vault:v2:1","mentions":[{"kind":"instance","id":"inst_peer"}]},`,
		`{"anchor":{"kind":"video_bbox","bbox":{"x":0,"y":0,"w":0.5,"h":0.5},"timestamp_ms":42},"body":"vault:v2:2","mentions":[{"kind":"instance","id":"inst_peer"}]},`,
		`{"body":"vault:v2:3","mentions":[{"kind":"instance","id":"inst_peer"},{"kind":"user","id":"`, string(x.f.owner), `"}]}],`,
		`"replies":[{"thread_id":"`, tid, `","body":"vault:v2:4","mentions":[{"kind":"instance","id":"inst_peer"}]}]}`})
	bresp := artifact_review_batch_handler(&x.ch, ac_req(x, "POST", strings.concatenate({"/api/v1/artifacts/", id, "/review-batch"}), batch_body))
	if !testing.expectf(t, bresp.status == 201, "batch: %d %s", bresp.status, bresp.body) do return
	bw: Ac_Write_Wire
	testing.expect(t, json.unmarshal_string(bresp.body, &bw, .JSON, context.temp_allocator) == nil)
	testing.expect(t, strings.has_prefix(bw.data.batch_id, "arb_"))
	testing.expect_value(t, len(bw.data.threads), 4)
	testing.expect_value(t, len(bw.data.comment_ids), 4)
	testing.expect_value(t, bw.data.wakes, 1)
	testing.expect_value(t, len(x.wakes), 2)
	testing.expect(t, strings.contains(x.wakes[1], bw.data.batch_id))

	// Delete: the reply leaves the thread; the last comment removes it.
	d1 := delete_artifact_comment_handler(&x.ch, ac_req(x, "DELETE", strings.concatenate({tpath, "/comments/", reply_id}), ""))
	testing.expect_value(t, d1.status, 200)
	testing.expect(t, strings.contains(d1.body, `"thread_deleted":false`))
	d404 := delete_artifact_comment_handler(&x.ch, ac_req(x, "DELETE", strings.concatenate({tpath, "/comments/acmt_missing"}), ""))
	testing.expect_value(t, d404.status, 404)

	// Cross-owner: another signed-in user sees 404 everywhere.
	other := ac_req(x, "GET", base, "")
	other.headers = http_test_login(t, &x.f.auth_svc, "artifact_comment_intruder")
	testing.expect_value(t, list_artifact_threads_handler(&x.ch, other).status, 404)
	other.method, other.path, other.body = "POST", strings.concatenate({tpath, "/replies"}), `{"body":"x","mentions":[{"kind":"instance","id":"inst_peer"}]}`
	testing.expect_value(t, reply_artifact_thread_handler(&x.ch, other).status, 404)
	other.method, other.path, other.body = "PATCH", tpath, `{"status":"resolved"}`
	testing.expect_value(t, patch_artifact_thread_handler(&x.ch, other).status, 404)
	other.method, other.path, other.body = "POST", strings.concatenate({"/api/v1/artifacts/", id, "/review-batch"}), `{"threads":[{"body":"x"}]}`
	testing.expect_value(t, artifact_review_batch_handler(&x.ch, other).status, 404)
	testing.expect_value(t, len(x.wakes), 2)
}

@(test)
test_artifact_comment_threads_agent_actions :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	x := ac_setup(t, "artifact-comments-agent")
	defer wire_teardown(x.f)
	_, agent_saved, _ := iface.agent_save(&x.f.ag_repo, domain.Agent{agent_id = "agt_wire_tb2", owner_user_id = x.f.owner, name = "Worker", slug = "artifact-comment-worker"})
	testing.expect(t, agent_saved)
	created := agent_action_artifact_create_handler(&x.f.ah, wire_agent_request(x.f, "artifact/create", `{"agent_instance_id":"inst_wire_tb2","params":{"name":"report","kind":"markdown","content":"agent v1"}}`))
	if !testing.expectf(t, created.status == 201 || created.status == 200, "create artifact: %d %s", created.status, created.body) do return
	art: struct { data: struct { artifact_id: string } }
	testing.expect(t, json.unmarshal_string(created.body, &art, .JSON, context.temp_allocator) == nil)
	id := art.data.artifact_id

	c := agent_action_artifact_threads_create_handler(&x.f.ah, ac_agent(x, strings.concatenate({`{"artifact_id":"`, id, `","anchor":{"kind":"html_node","page_path":"index.html","selector":"#cta"},"body":"vault:v2:AGENT","mentions":[{"kind":"instance","id":"inst_peer"},{"kind":"instance","id":"inst_wire_tb2"}]}`})))
	if !testing.expectf(t, c.status == 201, "agent create: %d %s", c.status, c.body) do return
	w: Ac_Write_Wire
	testing.expect(t, json.unmarshal_string(c.body, &w, .JSON, context.temp_allocator) == nil)
	tid := w.data.thread.thread_id
	testing.expect_value(t, w.data.thread.created_by_kind, "agent")
	testing.expect_value(t, w.data.thread.comments[0].author_instance_id, "inst_wire_tb2")
	testing.expect_value(t, w.data.wakes, 1) // the self-mention never wakes the author
	testing.expect_value(t, len(x.wakes), 1)

	r := agent_action_artifact_threads_reply_handler(&x.f.ah, ac_agent(x, strings.concatenate({`{"artifact_id":"`, id, `","thread_id":"`, tid, `","body":"vault:v2:R"}`})))
	testing.expectf(t, r.status == 201, "agent reply: %d %s", r.status, r.body)
	l := agent_action_artifact_threads_list_handler(&x.f.ah, ac_agent(x, strings.concatenate({`{"artifact_id":"`, id, `","open_only":true}`})))
	lw: Ac_List_Wire
	testing.expect(t, json.unmarshal_string(l.body, &lw, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, lw.data.count, 1)
	if len(lw.data.threads) == 1 do testing.expect_value(t, len(lw.data.threads[0].comments), 2)

	rs := agent_action_artifact_threads_resolve_handler(&x.f.ah, ac_agent(x, strings.concatenate({`{"artifact_id":"`, id, `","thread_id":"`, tid, `"}`})))
	testing.expectf(t, rs.status == 200, "agent resolve: %d %s", rs.status, rs.body)
	testing.expect(t, strings.contains(rs.body, `"status":"resolved"`))
	l = agent_action_artifact_threads_list_handler(&x.f.ah, ac_agent(x, strings.concatenate({`{"artifact_id":"`, id, `","open_only":true}`})))
	lw = {}
	testing.expect(t, json.unmarshal_string(l.body, &lw, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, lw.data.count, 0)
	ro := agent_action_artifact_threads_resolve_handler(&x.f.ah, ac_agent(x, strings.concatenate({`{"artifact_id":"`, id, `","thread_id":"`, tid, `","reopen":true}`})))
	testing.expect(t, strings.contains(ro.body, `"status":"open"`))
	missing := agent_action_artifact_threads_list_handler(&x.f.ah, ac_agent(x, `{}`))
	testing.expect_value(t, missing.status, 400)
}

Ac_Mentions_Wire :: struct { data: struct { threads: []struct { mentioned_as, last_mentioned_at: string, mentioning_comment_ids: []string, thread: Ac_Thread_Wire }, count, open_count: int, next_cursor: string } }

// REQ-AML-1..5 over the wire: the user mentions the agent on two artifacts;
// the agent finds both threads without knowing the artifact ids, resolves one
// through the existing resolve action, and the open list shrinks.
@(test)
test_artifact_comment_threads_agent_mentions_lookup :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	x := ac_setup(t, "artifact-comments-mentions")
	defer wire_teardown(x.f)
	ids: [2]string
	for name, i in ([]string{"a.md", "b.md"}) {
		created := create_artifact_handler(&x.ch, ac_req(x, "POST", "/api/v1/artifacts", strings.concatenate({`{"name":"`, name, `","kind":"markdown","content_type":"text/markdown","content":"v1"}`})))
		if !testing.expect_value(t, created.status, 201) do return
		art: struct { data: struct { artifact_id: string } }
		testing.expect(t, json.unmarshal_string(created.body, &art, .JSON, context.temp_allocator) == nil)
		ids[i] = art.data.artifact_id
		resp := create_artifact_thread_handler(&x.ch, ac_req(x, "POST", strings.concatenate({"/api/v1/artifacts/", ids[i], "/threads"}), `{"body":"vault:v2:B","mentions":[{"kind":"instance","id":"inst_wire_tb2"}]}`))
		if !testing.expectf(t, resp.status == 201, "create: %d %s", resp.status, resp.body) do return
	}
	// A thread that mentions someone else is not mine.
	_ = create_artifact_thread_handler(&x.ch, ac_req(x, "POST", strings.concatenate({"/api/v1/artifacts/", ids[0], "/threads"}), `{"body":"vault:v2:C","mentions":[{"kind":"instance","id":"inst_peer"}]}`))

	m := agent_action_artifact_threads_mentions_handler(&x.f.ah, ac_agent(x, `{}`))
	if !testing.expectf(t, m.status == 200, "mentions: %d %s", m.status, m.body) do return
	mw: Ac_Mentions_Wire
	testing.expect(t, json.unmarshal_string(m.body, &mw, .JSON, context.temp_allocator) == nil)
	if !testing.expect_value(t, mw.data.count, 2) do return
	testing.expect_value(t, mw.data.open_count, 2)
	testing.expect_value(t, mw.data.threads[0].mentioned_as, "instance")
	testing.expect_value(t, len(mw.data.threads[0].mentioning_comment_ids), 1)
	testing.expect_value(t, len(mw.data.threads[0].thread.comments), 0)
	testing.expect_value(t, mw.data.threads[0].thread.comment_count, 1)
	testing.expect(t, !strings.contains(m.body, "vault:v2"), "no sealed bodies unless include_comments")

	with := agent_action_artifact_threads_mentions_handler(&x.f.ah, ac_agent(x, `{"include_comments":true,"limit":1}`))
	ww: Ac_Mentions_Wire
	testing.expect(t, json.unmarshal_string(with.body, &ww, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, ww.data.count, 1)
	if len(ww.data.threads) == 1 do testing.expect_value(t, ww.data.threads[0].thread.comments[0].body, "vault:v2:B")
	testing.expect(t, ww.data.next_cursor != "", "a full page carries a cursor")
	next := agent_action_artifact_threads_mentions_handler(&x.f.ah, ac_agent(x, strings.concatenate({`{"limit":1,"cursor":"`, ww.data.next_cursor, `"}`})))
	nw: Ac_Mentions_Wire
	testing.expect(t, json.unmarshal_string(next.body, &nw, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, nw.data.count, 1)
	if len(nw.data.threads) == 1 && len(ww.data.threads) == 1 do testing.expect(t, nw.data.threads[0].thread.thread_id != ww.data.threads[0].thread.thread_id)

	// Resolve one with the existing action; open drops it, any keeps it.
	first := mw.data.threads[0].thread.thread_id
	art_of_first := ids[1] // newest first: the second artifact's thread
	rs := agent_action_artifact_threads_resolve_handler(&x.f.ah, ac_agent(x, strings.concatenate({`{"artifact_id":"`, art_of_first, `","thread_id":"`, first, `"}`})))
	testing.expectf(t, rs.status == 200, "resolve: %d %s", rs.status, rs.body)
	open := agent_action_artifact_threads_mentions_handler(&x.f.ah, ac_agent(x, `{}`))
	ow: Ac_Mentions_Wire
	testing.expect(t, json.unmarshal_string(open.body, &ow, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, ow.data.count, 1)
	all := agent_action_artifact_threads_mentions_handler(&x.f.ah, ac_agent(x, `{"status":"any"}`))
	aw: Ac_Mentions_Wire
	testing.expect(t, json.unmarshal_string(all.body, &aw, .JSON, context.temp_allocator) == nil)
	testing.expect_value(t, aw.data.count, 2)
	testing.expect_value(t, aw.data.open_count, 1)

	testing.expect_value(t, agent_action_artifact_threads_mentions_handler(&x.f.ah, ac_agent(x, `{"status":"bogus"}`)).status, 400)
	testing.expect_value(t, agent_action_artifact_threads_mentions_handler(&x.f.ah, ac_agent(x, `{"cursor":"nope"}`)).status, 400)
}
