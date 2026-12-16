package content

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import project_service "odin_test:hub/service/project"

// Artifact comment threads & @mention routing (REQ-ART-C1..C4): atomic
// writes, coalesced post-commit wakes, durable agent_id -> instance
// resolution, owner isolation and zero sealed prose in events/wakes.

ACMT_OWNER :: "owner"
ACMT_OTHER :: "intruder"
ACMT_SEALED :: "vault:v2:SEALED-PROSE-MUST-NOT-LEAK"

Acmt_Test :: struct {
	db:           sqlite.Conn,
	content_impl: sqlite.Content_Repo_SQLite,
	agents_impl:  sqlite.Agent_Repo_SQLite,
	outbox_impl:  sqlite.Event_Outbox_Repo_SQLite,
	repos:        iface.Repositories,
	factory_impl: sqlite.SQLite_Unit_Of_Work_Factory,
	factory:      iface.Unit_Of_Work_Factory,
	clock:        platform.Clock,
	ids:          platform.ID_Generator,
	svc:          Content_Service,
	sent:         [dynamic]project_service.Runtime_Command,
	sent_in_tx:   int, // wakes sent while this thread still held the transaction
	sent_before_commit: int, // wakes sent before the comments were visible
}

@(private = "file")
acmt_sink_send :: proc(ctx: rawptr, cmd: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
	f := (^Acmt_Test)(ctx)
	// Lock order: the wake must run after COMMIT with tx_mutex released. If the
	// sender still owned the transaction, this begin would nest.
	uow, begun, _ := iface.unit_of_work_begin(&f.factory)
	if !begun || uow.nested do f.sent_in_tx += 1
	if begun {
		// The comments the wake points at are already committed and visible.
		if acmt_count(&f.db, "SELECT COUNT(*) FROM artifact_comments;") == 0 do f.sent_before_commit += 1
		iface.unit_of_work_rollback(&uow)
	}
	append(&f.sent, project_service.Runtime_Command{bridge_id = strings.clone(cmd.bridge_id), command_id = strings.clone(cmd.command_id), body_json = strings.clone(cmd.body_json)})
	return true, {}
}

@(private = "file")
acmt_count :: proc(conn: ^sqlite.Conn, query: string) -> i64 {
	stmt: sqlite.sqlite3_stmt
	if sqlite.sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != sqlite.SQLITE_OK do return -999
	defer sqlite.sqlite3_finalize(stmt)
	if sqlite.sqlite3_step(stmt) != sqlite.SQLITE_ROW do return -1
	return sqlite.sqlite3_column_int64(stmt, 0)
}

@(private = "file")
acmt_events :: proc(conn: ^sqlite.Conn) -> []string {
	stmt: sqlite.sqlite3_stmt
	out := make([dynamic]string)
	q := "SELECT envelope_json || '|' || subject FROM event_outbox ORDER BY rowid;"
	if sqlite.sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(q, context.temp_allocator), -1, &stmt, nil) != sqlite.SQLITE_OK do return nil
	defer sqlite.sqlite3_finalize(stmt)
	for sqlite.sqlite3_step(stmt) == sqlite.SQLITE_ROW do append(&out, sqlite.column_text(stmt, 0))
	return out[:]
}

@(private = "file")
acmt_setup :: proc(t: ^testing.T, f: ^Acmt_Test) -> bool {
	opened: bool
	f.db, opened, _ = sqlite.open(":memory:")
	if !testing.expect(t, opened) do return false
	migrated, _ := sqlite.run_migrations(&f.db)
	if !testing.expect(t, migrated) do return false
	testing.expect(t, sqlite.exec(&f.db, "PRAGMA foreign_keys=OFF;"))
	f.repos.content = sqlite.new_content_repository(&f.content_impl, &f.db)
	f.repos.agents = sqlite.new_agent_repository(&f.agents_impl, &f.db)
	f.repos.event_outbox = sqlite.new_event_outbox_repository(&f.outbox_impl, &f.db)
	f.factory = sqlite.new_unit_of_work_factory(&f.factory_impl, &f.db, &f.repos)
	f.clock = platform.real_clock()
	f.ids = platform.real_id_generator()
	f.svc = {content = &f.repos.content, agents = &f.repos.agents, uow_factory = &f.factory, clock = &f.clock, ids = &f.ids,
		bridge_command_sink = {ctx = f, send_runtime_command = acmt_sink_send}}
	f.sent = make([dynamic]project_service.Runtime_Command)

	now := "2026-12-16T00:00:00Z"
	for a in ([]domain.Artifact{
		{artifact_id = "art_doc", owner_user_id = ACMT_OWNER, kind = "file", name = "doc.md", content = "v1", size_bytes = 2, chain_id = "chain_a", project_id = "proj_a", created_at = now, updated_at = now, current_version = 1, version_count = 1},
		{artifact_id = "art_proj", owner_user_id = ACMT_OWNER, kind = "file", name = "p.md", content = "p", size_bytes = 1, project_id = "proj_a", created_at = now, updated_at = now, current_version = 1, version_count = 1},
		{artifact_id = "art_foreign", owner_user_id = ACMT_OTHER, kind = "file", name = "x.md", content = "x", size_bytes = 1, created_at = now, updated_at = now, current_version = 1, version_count = 1},
	}) {
		_, saved, err := iface.content_save_artifact(&f.repos.content, a)
		if !testing.expect(t, saved, err.message) do return false
	}
	for ag in ([]domain.Agent{
		{agent_id = "agt_worker", owner_user_id = ACMT_OWNER, name = "worker", slug = "worker", created_at = now, updated_at = now},
		{agent_id = "agt_idle", owner_user_id = ACMT_OWNER, name = "idle", slug = "idle", created_at = now, updated_at = now},
		{agent_id = "agt_theirs", owner_user_id = ACMT_OTHER, name = "theirs", slug = "theirs", created_at = now, updated_at = now},
	}) {
		_, saved, err := iface.agent_save(&f.repos.agents, ag)
		if !testing.expect(t, saved, err.message) do return false
	}
	for inst in ([]domain.Agent_Instance{
		// agt_worker: one live instance on another chain (must NOT be woken) and one on the artifact's chain.
		{agent_instance_id = "inst_other_chain", owner_user_id = ACMT_OWNER, agent_id = "agt_worker", bridge_id = "brg_1", chain_id = "chain_z", project_id = "proj_z", runtime_status = "running"},
		{agent_instance_id = "inst_chain", owner_user_id = ACMT_OWNER, agent_id = "agt_worker", bridge_id = "brg_1", chain_id = "chain_a", project_id = "proj_a", runtime_status = "idle"},
		// agt_idle: its only instance on the chain is stopped.
		{agent_instance_id = "inst_stopped", owner_user_id = ACMT_OWNER, agent_id = "agt_idle", bridge_id = "brg_1", chain_id = "chain_a", runtime_status = "stopped"},
		{agent_instance_id = "inst_reviewer", owner_user_id = ACMT_OWNER, agent_id = "agt_rev", bridge_id = "brg_2", chain_id = "chain_a", runtime_status = "busy"},
		{agent_instance_id = "inst_theirs", owner_user_id = ACMT_OTHER, agent_id = "agt_theirs", bridge_id = "brg_x", chain_id = "chain_a", runtime_status = "running"},
	}) {
		row := inst
		row.created_at, row.updated_at = now, now
		_, saved, err := iface.agent_save_instance(&f.repos.agents, row)
		if !testing.expect(t, saved, err.message) do return false
	}
	return true
}

@(private = "file")
acmt_auth :: proc(owner := ACMT_OWNER) -> contracts.Auth_Context { return {kind = .Session, user_id = owner} }

@(private = "file")
acmt_mentions :: proc(pairs: ..[2]string) -> []domain.Artifact_Mention {
	out := make([]domain.Artifact_Mention, len(pairs))
	for p, i in pairs do out[i] = {kind = p[0], id = p[1]}
	return out
}

@(private = "file")
acmt_delivery :: proc(r: Artifact_Comment_Result, kind, id: string) -> Artifact_Mention_Delivery {
	for d in r.deliveries do if d.kind == kind && d.id == id do return d
	return {}
}

// A review batch whose pins mention the same agent several times (by agent_id
// and by instance id) produces ONE wake, sent after commit with tx released.
@(test)
test_artifact_review_batch_coalesces_one_wake_per_instance :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := new(Acmt_Test)
	if !acmt_setup(t, f) do return
	defer sqlite.close(&f.db)

	batch := Artifact_Review_Batch_Input{
		threads = []Artifact_Thread_Input{
			{anchor_kind = "text", anchor_json = `{"text_quote":"vault:v2:QUOTE","prefix":"vault:v2:PRE","line_start":3,"line_end":4}`,
			 comment = {body = ACMT_SEALED, mentions = acmt_mentions({"agent", "agt_worker"})}},
			{anchor_kind = "image_bbox", anchor_json = `{"bbox":{"x":0.1,"y":0.1,"w":0.5,"h":0.25}}`,
			 comment = {body = ACMT_SEALED, mentions = acmt_mentions({"agent", "agt_worker"}, {"instance", "inst_chain"})}},
			{anchor_kind = "html_node", anchor_json = `{"page_path":"index.html","selector":"#hero","viewport_width":1280,"bbox":{"x":0,"y":0,"w":1,"h":0.2}}`,
			 comment = {body = ACMT_SEALED, mentions = acmt_mentions({"instance", "inst_chain"}, {"instance", "inst_reviewer"}, {"user", ACMT_OWNER})}},
		},
	}
	r, err := submit_artifact_review_batch(&f.svc, acmt_auth(), "art_doc", batch, artifact_author_user(acmt_auth()))
	if !testing.expectf(t, err.code == .None, "batch: %v %s", err.code, err.message) do return
	testing.expect(t, strings.has_prefix(r.batch_id, "arb_"))
	testing.expect_value(t, len(r.thread_ids), 3)
	testing.expect_value(t, len(r.comment_ids), 3)
	// agt_worker resolves to the chain's instance, not the other chain's.
	testing.expect_value(t, acmt_delivery(r, "agent", "agt_worker").target_instance_id, "inst_chain")
	testing.expect_value(t, acmt_delivery(r, "agent", "agt_worker").delivery, ARTIFACT_DELIVERY_WAKE)
	testing.expect_value(t, acmt_delivery(r, "user", ACMT_OWNER).delivery, ARTIFACT_DELIVERY_INBOX)

	// Two distinct running instances -> exactly two wakes (inst_chain coalesced from 3 mentions).
	testing.expect_value(t, r.wakes, 2)
	if !testing.expect_value(t, len(f.sent), 2) do return
	testing.expect_value(t, f.sent_in_tx, 0)
	testing.expect_value(t, f.sent_before_commit, 0)
	woken := map[string]int{}
	for cmd in f.sent {
		v, perr := json.parse_string(cmd.body_json, allocator = context.temp_allocator)
		testing.expect(t, perr == nil)
		obj := v.(json.Object)
		testing.expect_value(t, obj["type"].(json.String), "notify_artifact_mention")
		testing.expect_value(t, obj["artifact_id"].(json.String), "art_doc")
		testing.expect_value(t, obj["batch_id"].(json.String), r.batch_id)
		testing.expect_value(t, len(obj["thread_ids"].(json.Array)), 3)
		testing.expect(t, !strings.contains(cmd.body_json, "vault:v2"), "wake must carry no sealed prose")
		woken[string(obj["agent_instance_id"].(json.String))] += 1
		testing.expect_value(t, cmd.bridge_id, string(obj["bridge_id"].(json.String)))
	}
	testing.expect_value(t, woken["inst_chain"], 1)
	testing.expect_value(t, woken["inst_reviewer"], 1)
	testing.expect_value(t, woken["inst_other_chain"], 0)

	// One durable event per distinct mention target, ids only.
	evs := acmt_events(&f.db)
	testing.expect_value(t, len(evs), 4) // agent agt_worker, instance inst_chain, instance inst_reviewer, user owner
	for e in evs {
		testing.expect(t, !strings.contains(e, "vault:v2"), "event must carry no sealed prose")
		testing.expect(t, strings.contains(e, `"type":"artifact.comment_mentioned"`))
		testing.expect(t, strings.has_suffix(e, "|ev.owner.artifact.art_doc.comment_mentioned"))
		testing.expect(t, strings.contains(e, r.batch_id))
	}

	// Stored state: anchors normalized, bodies verbatim, mentions persisted.
	threads, lerr := list_artifact_threads(&f.svc, acmt_auth(), "art_doc", {})
	if !testing.expect_value(t, lerr.code, domain.Error_Code.None) do return
	testing.expect_value(t, len(threads), 3)
	testing.expect_value(t, threads[0].anchor_json, `{"text_quote":"vault:v2:QUOTE","prefix":"vault:v2:PRE","line_start":3,"line_end":4}`)
	testing.expect_value(t, threads[1].anchor_json, `{"bbox":{"x":0.100000,"y":0.100000,"w":0.500000,"h":0.250000}}`)
	testing.expect_value(t, threads[2].anchor_json, `{"page_path":"index.html","selector":"#hero","viewport_width":1280,"bbox":{"x":0,"y":0,"w":1,"h":0.200000}}`)
	testing.expect_value(t, threads[0].comments[0].body, ACMT_SEALED)
	testing.expect_value(t, threads[0].batch_id, r.batch_id)
	testing.expect_value(t, len(threads[2].comments[0].mentions), 3)
}

// A single comment wakes once; mentions that cannot be routed are recorded
// durably without a wake: stopped instance, agent with no live instance on the
// artifact's chain/project, self-mention, and another owner's ids.
@(test)
test_artifact_comment_mention_routing_and_isolation :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := new(Acmt_Test)
	if !acmt_setup(t, f) do return
	defer sqlite.close(&f.db)

	agent_author := artifact_author_agent("agt_rev", "inst_reviewer")
	agent_auth := contracts.Auth_Context{kind = .Instance_Token, user_id = ACMT_OWNER, agent_instance_id = "inst_reviewer"}
	r, err := create_artifact_thread(&f.svc, agent_auth, "art_doc", {comment = {body = ACMT_SEALED, mentions = acmt_mentions(
		{"instance", "inst_stopped"}, {"agent", "agt_idle"}, {"instance", "inst_reviewer"},
		{"instance", "inst_theirs"}, {"agent", "agt_theirs"}, {"user", ACMT_OTHER}, {"instance", "inst_missing"})}}, agent_author)
	if !testing.expectf(t, err.code == .None, "create: %v %s", err.code, err.message) do return
	testing.expect_value(t, r.batch_id, "")
	testing.expect_value(t, r.wakes, 0)
	testing.expect_value(t, len(f.sent), 0)
	testing.expect_value(t, acmt_delivery(r, "instance", "inst_stopped").delivery, ARTIFACT_DELIVERY_INBOX)
	testing.expect_value(t, acmt_delivery(r, "agent", "agt_idle").delivery, ARTIFACT_DELIVERY_INBOX)
	testing.expect_value(t, acmt_delivery(r, "instance", "inst_reviewer").delivery, ARTIFACT_DELIVERY_SELF)
	testing.expect_value(t, acmt_delivery(r, "instance", "inst_theirs").delivery, ARTIFACT_DELIVERY_UNKNOWN)
	testing.expect_value(t, acmt_delivery(r, "instance", "inst_theirs").target_instance_id, "")
	testing.expect_value(t, acmt_delivery(r, "agent", "agt_theirs").delivery, ARTIFACT_DELIVERY_UNKNOWN)
	testing.expect_value(t, acmt_delivery(r, "user", ACMT_OTHER).delivery, ARTIFACT_DELIVERY_UNKNOWN)
	testing.expect_value(t, acmt_delivery(r, "instance", "inst_missing").delivery, ARTIFACT_DELIVERY_UNKNOWN)
	testing.expect_value(t, len(acmt_events(&f.db)), 7)

	// The thread records the agent author; a reply by the user wakes the agent once.
	th, gerr := get_artifact_thread(&f.svc, acmt_auth(), "art_doc", r.thread_ids[0])
	if !testing.expect_value(t, gerr.code, domain.Error_Code.None) do return
	testing.expect_value(t, th.created_by_kind, "agent")
	testing.expect_value(t, th.created_by_instance_id, "inst_reviewer")
	testing.expect_value(t, th.anchor_kind, "general")
	testing.expect_value(t, th.anchor_json, "{}")
	_, rerr := reply_artifact_thread(&f.svc, acmt_auth(), "art_doc", {thread_id = r.thread_ids[0], comment = {body = ACMT_SEALED, mentions = acmt_mentions({"instance", "inst_reviewer"}, {"agent", "agt_rev"})}}, artifact_author_user(acmt_auth()))
	testing.expect_value(t, rerr.code, domain.Error_Code.None)
	testing.expect_value(t, len(f.sent), 1)
	testing.expect_value(t, f.sent_in_tx, 0)

	// Project fallback: an artifact with no chain routes an agent mention to the project's instance.
	pr, perr := create_artifact_thread(&f.svc, acmt_auth(), "art_proj", {comment = {body = ACMT_SEALED, mentions = acmt_mentions({"agent", "agt_worker"})}}, artifact_author_user(acmt_auth()))
	testing.expect_value(t, perr.code, domain.Error_Code.None)
	testing.expect_value(t, acmt_delivery(pr, "agent", "agt_worker").target_instance_id, "inst_chain")
	testing.expect_value(t, len(f.sent), 2)

	// Cross-owner: the intruder cannot read, reply to, resolve or comment on the owner's artifact.
	_, xerr := list_artifact_threads(&f.svc, acmt_auth(ACMT_OTHER), "art_doc", {})
	testing.expect_value(t, xerr.code, domain.Error_Code.Not_Found)
	_, xerr = get_artifact_thread(&f.svc, acmt_auth(ACMT_OTHER), "art_doc", r.thread_ids[0])
	testing.expect_value(t, xerr.code, domain.Error_Code.Not_Found)
	_, xerr = reply_artifact_thread(&f.svc, acmt_auth(ACMT_OTHER), "art_doc", {thread_id = r.thread_ids[0], comment = {body = "x", mentions = acmt_mentions({"instance", "inst_chain"})}}, artifact_author_user(acmt_auth(ACMT_OTHER)))
	testing.expect_value(t, xerr.code, domain.Error_Code.Not_Found)
	xerr = set_artifact_thread_status(&f.svc, acmt_auth(ACMT_OTHER), "art_doc", r.thread_ids[0], "resolved", 0, artifact_author_user(acmt_auth(ACMT_OTHER)))
	testing.expect_value(t, xerr.code, domain.Error_Code.Not_Found)
	// The intruder mentioning the owner's instance on its own artifact never wakes it.
	ir, ierr := create_artifact_thread(&f.svc, acmt_auth(ACMT_OTHER), "art_foreign", {comment = {body = "x", mentions = acmt_mentions({"instance", "inst_chain"}, {"agent", "agt_worker"})}}, artifact_author_user(acmt_auth(ACMT_OTHER)))
	testing.expect_value(t, ierr.code, domain.Error_Code.None)
	testing.expect_value(t, acmt_delivery(ir, "instance", "inst_chain").delivery, ARTIFACT_DELIVERY_UNKNOWN)
	testing.expect_value(t, len(f.sent), 2)

	// Resolve records resolved_in_version and the resolving agent.
	testing.expect_value(t, set_artifact_thread_status(&f.svc, agent_auth, "art_doc", r.thread_ids[0], "resolved", 0, agent_author).code, domain.Error_Code.None)
	resolved, _ := get_artifact_thread(&f.svc, acmt_auth(), "art_doc", r.thread_ids[0])
	testing.expect_value(t, resolved.status, "resolved")
	testing.expect_value(t, resolved.resolved_in_version, 1)
	testing.expect_value(t, resolved.resolved_by, "agt_rev")
}

// A failing item rolls back the whole batch: no threads, no events, no wakes.
@(test)
test_artifact_review_batch_is_atomic :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := new(Acmt_Test)
	if !acmt_setup(t, f) do return
	defer sqlite.close(&f.db)
	batch := Artifact_Review_Batch_Input{
		threads = []Artifact_Thread_Input{{comment = {body = ACMT_SEALED, mentions = acmt_mentions({"instance", "inst_chain"})}}},
		replies = []Artifact_Reply_Input{{thread_id = "ath_does_not_exist", comment = {body = ACMT_SEALED}}},
	}
	_, err := submit_artifact_review_batch(&f.svc, acmt_auth(), "art_doc", batch, artifact_author_user(acmt_auth()))
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	testing.expect_value(t, acmt_count(&f.db, "SELECT COUNT(*) FROM artifact_comment_threads;"), 0)
	testing.expect_value(t, acmt_count(&f.db, "SELECT COUNT(*) FROM artifact_comment_mentions;"), 0)
	testing.expect_value(t, len(acmt_events(&f.db)), 0)
	testing.expect_value(t, len(f.sent), 0)
	// Version beyond current_version is refused up front, also atomically.
	_, verr := create_artifact_thread(&f.svc, acmt_auth(), "art_doc", {artifact_version = 5, comment = {body = ACMT_SEALED}}, artifact_author_user(acmt_auth()))
	testing.expect_value(t, verr.code, domain.Error_Code.Validation_Failed)
	_, eerr := submit_artifact_review_batch(&f.svc, acmt_auth(), "art_doc", {}, artifact_author_user(acmt_auth()))
	testing.expect_value(t, eerr.code, domain.Error_Code.Validation_Failed)
}

@(test)
test_artifact_anchor_normalize :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Case :: struct { kind, raw, want: string, ok: bool }
	for c in ([]Case{
		{"", "", "{}", true},
		{"general", `{"kind":"general"}`, "{}", true},
		{"general", `{"text_quote":"x"}`, "", false},
		{"text", `{"line_start":2}`, `{"line_start":2}`, true},
		{"text", `{}`, "", false},
		{"text", `{"line_start":5,"line_end":2}`, "", false},
		{"text", `{"text_quote":"vault:v2:q","body":"leak"}`, "", false},
		{"image_bbox", `{"bbox":{"x":0.5,"y":0.5,"w":0.6,"h":0.1}}`, "", false},
		{"image_bbox", `{"bbox":{"x":0,"y":0,"w":0,"h":0.1}}`, "", false},
		{"image_bbox", `{}`, "", false},
		{"video_bbox", `{"bbox":{"x":0,"y":0,"w":1,"h":1}}`, "", false},
		{"video_bbox", `{"bbox":{"x":0,"y":0,"w":1,"h":1},"timestamp_ms":1500}`, `{"timestamp_ms":1500,"bbox":{"x":0,"y":0,"w":1,"h":1}}`, true},
		{"html_node", `{"page_path":"index.html"}`, "", false},
		{"html_node", `{"selector":"#a","page_path":"../etc/passwd"}`, "", false},
		{"html_node", `{"selector":"[data-k=\"v\"]","text_quote":"vault:v2:q"}`, `{"text_quote":"vault:v2:q","selector":"[data-k=\"v\"]"}`, true},
		{"html_node", `{"kind":"text","selector":"#a"}`, "", false},
		{"bogus", `{}`, "", false},
		{"text", `[1]`, "", false},
	}) {
		got, err := artifact_anchor_normalize(c.kind, c.raw)
		testing.expectf(t, (err.code == .None) == c.ok, "%s %s: err=%v %s", c.kind, c.raw, err.code, err.message)
		if c.ok do testing.expect_value(t, got, c.want)
	}
	_, merr := artifact_mentions_normalize(acmt_mentions({"bot", "x"}))
	testing.expect_value(t, merr.code, domain.Error_Code.Validation_Failed)
	_, merr = artifact_mentions_normalize(acmt_mentions({"agent", "agt x"}))
	testing.expect_value(t, merr.code, domain.Error_Code.Validation_Failed)
	dedup, _ := artifact_mentions_normalize(acmt_mentions({"agent", "agt_a"}, {"agent", "agt_a"}, {"instance", "agt_a"}))
	testing.expect_value(t, len(dedup), 2)
}
