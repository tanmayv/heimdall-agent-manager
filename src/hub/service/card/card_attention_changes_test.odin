package card

import "core:fmt"
import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent_service "odin_test:hub/service/agent"
import events "odin_test:hub/service/events"
import taskv2 "odin_test:hub/service/taskv2"

// As wired in app/wiring.odin; the long delay keeps flushes out of the tests.
@(private = "file")
ac_wire_versions :: proc(h: ^Projector_Harness, d: ^events.Attention_Debouncer) {
	events.init_attention_debouncer(d, nil, time.Hour)
	h.svc.card_changed = {
		ctx = d,
		changed = proc(ctx: rawptr, owner, kind, card_id: string) {
			events.attention_debouncer_note((^events.Attention_Debouncer)(ctx), owner, kind, card_id)
		},
		version = proc(ctx: rawptr, owner: string) -> (string, u64) {
			return events.attention_debouncer_version((^events.Attention_Debouncer)(ctx), owner)
		},
	}
}

@(test)
test_attention_changes_returns_only_named_cards_per_scope :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	h: Projector_Harness
	ph_open(t, &h, "att_changes", in_memory = true)
	defer ph_close(&h)
	d: events.Attention_Debouncer
	ac_wire_versions(&h, &d)
	ph_seed_attention(t, &h)
	elsewhere := ph_task("task_elsewhere", .In_Validation, ph_ago(time.Hour))
	elsewhere.chain_id = "chain_other"
	_, _, _ = iface.taskchain_save_chain(&h.tasks, {chain_id = elsewhere.chain_id, owner_user_id = PH_OWNER, title = "Another chain", status = .Active})
	ph_save_task(t, &h, elsewhere)

	ids := []string{"crd_task_task_2h", "crd_task_task_30h", "crd_task_task_elsewhere", "crd_task_task_other", "crd_task_gone"}
	scopes := []Attention_Scope{{"24h", "", ""}, {"all", string(PH_CHAIN), ""}}
	r, err := list_attention_changes(&h.svc, ph_auth(), ids, scopes)
	if !testing.expect(t, err.code == .None && len(r.views) == 2, err.message) do return

	// Out of range, another owner's and unknown cards are in no 24h view.
	testing.expect_value(t, fmt.tprint(r.views[0].card_ids), `["crd_task_task_2h", "crd_task_task_elsewhere"]`)
	testing.expect_value(t, fmt.tprint(r.views[1].card_ids), `["crd_task_task_30h", "crd_task_task_2h"]`)
	testing.expect_value(t, len(r.items), 3) // each card once, however many views hold it
	for item in r.items do testing.expect(t, item.ask.headline != "", "named cards carry their display")

	// Counts are the whole scope's, exactly the list's.
	for scope, i in scopes {
		full, full_err := list_attention(&h.svc, ph_auth(), scope.since, "", true, {chain_id = scope.chain_id, light = true})
		testing.expect_value(t, full_err.code, domain.Error_Code.None)
		testing.expect_value(t, r.views[i].counts, full.counts)
		testing.expect_value(t, full.version, r.version)
		for item in full.items do for changed in r.items do if item.card.card_id == changed.card.card_id {
			testing.expect_value(t, changed.order, item.order) // it sorts where the list puts it
		}
	}
	epoch, version := events.attention_debouncer_version(&d, string(PH_OWNER))
	testing.expect(t, version > 0 && r.epoch == epoch && r.version == version, "the read names the version it covers")

	// A card that left is in no view, and the counts follow.
	before := r.views[0].counts.task
	ph_save_task(t, &h, ph_task("task_2h", .Completed, ph_ago(0)))
	left, _ := list_attention_changes(&h.svc, ph_auth(), {"crd_task_task_2h"}, scopes)
	testing.expect(t, len(left.items) == 0 && len(left.views[0].card_ids) == 0 && len(left.views[1].card_ids) == 0, "a settled card is in no view")
	testing.expect_value(t, left.views[0].counts.task, before - 1)
	testing.expect(t, left.version > r.version, "the change took a later version")

	// Counts only.
	none, none_err := list_attention_changes(&h.svc, ph_auth(), nil, scopes[:1])
	testing.expect(t, none_err.code == .None && len(none.items) == 0 && none.views[0].counts == left.views[0].counts, "no ids reads counts")
	// Another owner sees nothing of these cards.
	stranger, _ := list_attention_changes(&h.svc, ph_auth("usr_stranger"), ids, scopes[:1])
	testing.expect(t, len(stranger.items) == 0 && stranger.views[0].counts == {}, "owner isolation")

	many := make([]string, events.ATTENTION_EVENT_MAX_CARDS + 1)
	for &id in many do id = "crd_x"
	for bad in ([]struct{ids: []string, scopes: []Attention_Scope}{
		{many, scopes}, {ids, nil}, {{"a,b"}, scopes}, {{""}, scopes}, {ids, {{"1y", "", ""}}},
	}) {
		_, bad_err := list_attention_changes(&h.svc, ph_auth(), bad.ids, bad.scopes)
		testing.expect_value(t, bad_err.code, domain.Error_Code.Validation_Failed)
	}
	parsed, parsed_ok := attention_parse_scopes("24h~~,all~chain_a~,all~~inst_b")
	testing.expect(t, parsed_ok && len(parsed) == 3 && parsed[1] == {"all", "chain_a", ""} && parsed[2] == {"all", "", "inst_b"}, "scope syntax")
	_, bad_scope := attention_parse_scopes("24h~")
	testing.expect(t, !bad_scope, "incomplete scope refused")
}

@(private = "file")
ac_get_instance :: proc(ctx: rawptr, instance_id: string) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	if instance_id != "inst_live" do return {}, false, domain.domain_error(.Not_Found, "agent instance not found")
	return {agent_instance_id = "inst_live", owner_user_id = PH_OWNER, bridge_id = "brg_1", chain_id = string(PH_CHAIN), runtime_status = "running"}, true, {}
}

// Live blockers are versioned like stored cards, and only when their content changes.
@(test)
test_attention_changes_covers_live_blockers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	h: Projector_Harness
	ph_open(t, &h, "att_changes_blockers", in_memory = true)
	defer ph_close(&h)
	d: events.Attention_Debouncer
	ac_wire_versions(&h, &d)
	repo := iface.Agent_Repository{get_instance = ac_get_instance}
	agents := agent_service.new_agent_service(&repo, nil, &h.clock, &h.ids)
	agents.blockers.attention = &d
	h.svc.agents = &agents

	BLOCKER :: `{"blocker_id":"blk_1","kind":"permission","tool_name":"Bash","summary":"Bash: ls","input":{"command":"ls"},"created_at":"2026-10-22T09:59:00Z"}`
	testing.expect(t, agent_service.apply_bridge_blockers_snapshot(&agents, "brg_1", `{"agent_instance_id":"inst_live","revision":1,"blockers":[` + BLOCKER + `]}`))
	_, first := events.attention_debouncer_version(&d, string(PH_OWNER))
	testing.expect_value(t, first, 1)
	r, err := list_attention_changes(&h.svc, ph_auth(), {"blk:blk_1"}, {{"24h", "", ""}})
	testing.expect(t, err.code == .None && len(r.items) == 1 && r.views[0].counts.agent_blocker == 1 && len(r.views[0].card_ids) == 1, "the new blocker is returned")
	if len(r.items) == 1 do testing.expect_value(t, r.items[0].type, "allow")

	// The same content under a new revision changes nothing on screen.
	testing.expect(t, agent_service.apply_bridge_blockers_snapshot(&agents, "brg_1", `{"agent_instance_id":"inst_live","revision":2,"blockers":[` + BLOCKER + `]}`))
	_, same := events.attention_debouncer_version(&d, string(PH_OWNER))
	testing.expect_value(t, same, first)

	testing.expect(t, agent_service.clear_instance_blockers(&agents, "inst_live"))
	_, cleared := events.attention_debouncer_version(&d, string(PH_OWNER))
	testing.expect_value(t, cleared, first + 1)
	gone, _ := list_attention_changes(&h.svc, ph_auth(), {"blk:blk_1"}, {{"24h", "", ""}})
	testing.expect(t, len(gone.items) == 0 && gone.views[0].counts.agent_blocker == 0, "the cleared blocker is in no view")
}

// ---- changed-only recheck ----

@(private = "file")
ac_marks :: proc(h: ^Projector_Harness) -> []iface.Attention_Source_Mark {
	marks, _ := iface.attention_list_marks(&h.attention, {}, 1000)
	return marks
}

@(test)
test_recheck_repairs_missed_notifications_and_touches_nothing_else :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	h: Projector_Harness
	ph_open(t, &h, "att_marks", in_memory = true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	pm_seed_memory_fixtures(t, &h)

	// Ordinary writes notify, project and leave no mark.
	for i in 0 ..< 20 do ph_save_task(t, &h, ph_task(fmt.tprintf("task_known_%02d", i), .In_Validation, "2026-10-01T02:00:00Z"))
	ph_conversation(t, &h, "chat_k", "inst_k")
	ph_message(t, &h, "msg_k", "chat_k", "inst_k", "agent_to_user", "2026-10-01T02:00:00Z", `{"options":["A"]}`)
	soon := pm_propose(t, &h, "soon", expires_at = platform.format_rfc3339_utc(time.time_add(time.now(), time.Hour)))
	testing.expect_value(t, len(ac_marks(&h)), 0)
	idle := reconcile_attention_changed(&h.svc)
	testing.expect(t, idle.projected == 0 && idle.failed == 0, "nothing changed: nothing is rechecked")

	// Written behind the notifier: a new ticket, a finished one, a question, a proposal.
	_, _, _ = iface.taskchain_save_task(&h.tasks, ph_task("task_missed", .In_Validation, "2026-10-01T02:00:00Z"))
	_, _, _ = iface.taskchain_save_task(&h.tasks, ph_task("task_known_00", .Completed, "2026-10-01T02:10:00Z"))
	ph_conversation(t, &h, "chat_m", "inst_m")
	_, _, _ = iface.content_save_message(&h.content, domain.Chat_Message{message_id = "msg_m", conversation_id = "chat_m", owner_user_id = PH_OWNER, direction = "agent_to_user", sender_agent_instance_id = "inst_m", body = "q", metadata_json = `{"options":["A"]}`, created_at = "2026-10-01T02:00:00Z"})
	testing.expect(t, sqlite.exec(&h.conn, fmt.tprintf(`INSERT INTO memories (memory_id, owner_user_id, agent_ids, project_ids, template_ids, bridge_ids, type, status, title, description, body, evidence, expires_at, created_at, updated_at)
  VALUES ('mem_raw', '%s', '[]', '[]', '[]', '[]', 'habit', 'pending', 'raw', '', 'raw body', '', '', '2026-10-01T02:00:00Z', '2026-10-01T02:00:00Z');`, PH_OWNER)))
	testing.expect_value(t, len(ac_marks(&h)), 4)

	stats := reconcile_attention_changed(&h.svc)
	testing.expect(t, stats.projected == 4 && stats.failed == 0, "only the four changed sources are rechecked")
	expect_status :: proc(t: ^testing.T, h: ^Projector_Harness, id: domain.Card_ID, status: string) {
		c, found := ph_card(t, h, id)
		testing.expectf(t, found && c.status == status, "%s: %s, want %s", id, c.status, status)
	}
	expect_status(t, &h, attention_task_card_id("task_missed"), domain.CARD_STATUS_PENDING)
	expect_status(t, &h, attention_task_card_id("task_known_00"), domain.CARD_STATUS_RESOLVED)
	expect_status(t, &h, attention_message_card_id("inst_m"), domain.CARD_STATUS_PENDING)
	expect_status(t, &h, attention_memory_card_id("mem_raw"), domain.CARD_STATUS_PENDING)
	testing.expect_value(t, len(ac_marks(&h)), 0)

	// A user reply, an edit and an archive that nothing announced.
	_, _, _ = iface.content_save_message(&h.content, domain.Chat_Message{message_id = "msg_reply", conversation_id = "chat_m", owner_user_id = PH_OWNER, direction = "user_to_agent", body = "A", created_at = "2026-10-01T02:01:00Z"})
	testing.expect(t, sqlite.exec(&h.conn, "UPDATE memories SET status = 'archived' WHERE memory_id = 'mem_raw';"))
	_ = reconcile_attention_changed(&h.svc)
	expect_status(t, &h, attention_message_card_id("inst_m"), domain.CARD_STATUS_RESOLVED)
	expect_status(t, &h, attention_memory_card_id("mem_raw"), domain.CARD_STATUS_RESOLVED)

	// Expiry writes nothing, so nothing marks it: the recheck reads it from the card.
	h.clock = platform.Clock{now = proc(_: rawptr) -> string { return platform.format_rfc3339_utc(time.time_add(time.now(), 2 * time.Hour)) }}
	testing.expect_value(t, len(ac_marks(&h)), 0)
	expired := reconcile_attention_changed(&h.svc)
	testing.expect_value(t, expired.projected, 1)
	expect_status(t, &h, attention_memory_card_id(soon.memory_id), domain.CARD_STATUS_RESOLVED)
}

@(test)
test_recheck_marks_what_a_card_depends_on :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	h: Projector_Harness
	ph_open(t, &h, "att_mark_triggers", in_memory = true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	pm_seed_memory_fixtures(t, &h)
	ph_conversation(t, &h, "chat_t", "inst_t")
	task := ph_task("task_t", .In_Validation, "2026-10-01T02:00:00Z")
	task.blocked_on_json = `{"kind":"agent_not_running","reason":"Agent stopped"}`
	ph_save_task(t, &h, task)
	ph_message(t, &h, "msg_t", "chat_t", "inst_t", "agent_to_user", "2026-10-01T02:00:00Z", `{"options":["A"]}`)
	ph_save_task(t, &h, ph_task("task_done", .Completed, "2026-10-01T02:00:00Z"))
	testing.expect(t, sqlite.exec(&h.conn, fmt.tprintf(`INSERT INTO agent_instances (agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, runtime_status, kind, chain_id, created_at, updated_at) VALUES ('inst_t', '%s', 'agt_rev', 'brg_x', 'asker', 'running', 'agent', 'chain_att', '', '');
INSERT INTO bridges (bridge_id, owner_user_id, label, status, created_at, updated_at) VALUES ('brg_t', '%s', 'm', 'online', '', '');
UPDATE cards SET details_json = json_set(details_json, '$.holder_instance_id', 'inst_prop') WHERE card_id = 'crd_task_task_t';`, PH_OWNER, PH_OWNER)), "fixtures")
	testing.expect_value(t, len(ac_marks(&h)), 0)

	for c in ([]struct{what, sql, want: string}{
		{"review", "INSERT INTO task_reviews (task_id, chain_id, owner_user_id, attempt_no, role, reviewer_kind, verdict, created_at) VALUES ('task_t', 'chain_att', 'usr_attention', 1, 'r', 'user', 'approve', '');", "task:task_t"},
		{"placement", "INSERT INTO task_attempt_facets (task_id, attempt_no, chain_id, owner_user_id, kind, body_json, writer, written_at) VALUES ('task_t', 0, 'chain_att', 'usr_attention', 'placement', '{}', 'hub', '');", "task:task_t"},
		{"other facet", "INSERT INTO task_attempt_facets (task_id, attempt_no, chain_id, owner_user_id, kind, body_json, writer, written_at) VALUES ('task_t', 0, 'chain_att', 'usr_attention', 'vcs', '{}', 'hub', '');", ""},
		{"chain status", "UPDATE task_chains SET status = 'archived' WHERE chain_id = 'chain_att';", "agent_message:inst_t task:task_t"},
		{"chain title", "UPDATE task_chains SET title = 'x' WHERE chain_id = 'chain_att';", ""},
		{"machine away", "UPDATE bridges SET status = 'offline' WHERE bridge_id = 'brg_t';", "task:task_t"},
		{"machine heartbeat", "UPDATE bridges SET updated_at = 'x' WHERE bridge_id = 'brg_t';", ""},
		{"unplaced ticket", "UPDATE task_attempt_facets SET body_json = '{\"failures\":[{}]}' WHERE kind = 'placement'; UPDATE tasks SET blocked_on_json = '' WHERE task_id = 'task_t'; DELETE FROM attention_source_marks; UPDATE bridges SET status = 'online' WHERE bridge_id = 'brg_t';", "task:task_t"},
		{"agent name", "UPDATE agent_instances SET display_name = 'New name' WHERE agent_instance_id = 'inst_prop';", "task:task_t"},
		{"asking agent's name", "UPDATE agent_instances SET display_name = 'New name' WHERE agent_instance_id = 'inst_t';", "agent_message:inst_t"},
		{"unchanged ticket", "UPDATE tasks SET title = title WHERE task_id = 'task_t';", ""},
		{"agent chatter", "INSERT INTO chat_messages (message_id, conversation_id, owner_user_id, direction, body, created_at) VALUES ('m_a2a', 'chat_t', 'usr_attention', 'agent_to_agent', 'x', '');", ""},
		{"assignment", "INSERT INTO attention_assignments (owner_user_id, request_id, request_payload, card_id, source_marker, source_task_id, work_task_id, chain_id, agent_id, instance_id, agent_name, previous_assignee, previous_block, fix, status) VALUES ('usr_attention', 'r1', '', 'crd_task_task_t', '', 'task_t', 'w', 'chain_att', 'a', 'i', 'n', '', '', 0, 'assigned');", "task:task_t"},
		{"assignment returned", "UPDATE attention_assignments SET status = 'returned' WHERE request_id = 'r1';", "task:task_t"},
		{"settled memory", "INSERT INTO memories (memory_id, owner_user_id, type, status, body, created_at, updated_at) VALUES ('mem_a', 'usr_attention', 'fact', 'active', 'b', '', '');", ""},
	}) {
		testing.expectf(t, sqlite.exec(&h.conn, "DELETE FROM attention_source_marks;"), "reset")
		testing.expectf(t, sqlite.exec(&h.conn, c.sql), "%s", c.what)
		got := ""
		for m in ac_marks(&h) do got = fmt.tprintf("%s%s%s:%s", got, "" if got == "" else " ", m.kind, m.id)
		testing.expectf(t, got == c.want, "%s: marked %q, want %q", c.what, got, c.want)
	}
}

@(test)
test_a_failed_or_rolled_back_projection_keeps_its_mark :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	h: Projector_Harness
	ph_open(t, &h, "att_mark_rollback", in_memory = true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	_, _, _ = iface.taskchain_save_task(&h.tasks, ph_task("task_f", .In_Validation, "2026-10-01T02:00:00Z"))

	// The projection succeeds inside an outer transaction that rolls back.
	uow, opened, _ := iface.unit_of_work_begin(&h.factory)
	testing.expect(t, opened)
	ok, _ := project_task_card(&h.svc, PH_OWNER, "task_f")
	testing.expect(t, ok && len(ac_marks(&h)) == 0, "cleared inside the transaction")
	iface.unit_of_work_rollback(&uow)
	testing.expect_value(t, len(ac_marks(&h)), 1)

	// The write fails: the mark stays and the pass reports it, then retries.
	insert := h.attention.card_insert_if_absent
	h.attention.card_insert_if_absent = proc(_: rawptr, _: domain.Card) -> (bool, domain.Domain_Error) { return false, domain.domain_error(.Internal_Error, "disk") }
	stats := reconcile_attention_changed(&h.svc)
	testing.expect(t, stats.failed == 1 && len(ac_marks(&h)) == 1, "a failed projection is not forgotten")
	h.attention.card_insert_if_absent = insert
	stats = reconcile_attention_changed(&h.svc)
	testing.expect(t, stats.projected == 1 && stats.failed == 0 && len(ac_marks(&h)) == 0, "repaired on the next pass")
	_, found := ph_card(t, &h, attention_task_card_id("task_f"))
	testing.expect(t, found, "card created")
}

// More marks than one page, some of which always fail, end in one bounded pass.
@(test)
test_recheck_pages_past_sources_that_keep_failing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	h: Projector_Harness
	ph_open(t, &h, "att_mark_pages", in_memory = true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	testing.expect(t, sqlite.exec(&h.conn, `WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 450)
INSERT INTO attention_source_marks SELECT 'usr_attention', 'task', printf('task_%04d', i) FROM n;`))
	get := h.tasks.get_task
	h.tasks.get_task = proc(_: rawptr, _: domain.Task_ID) -> (domain.Task, bool, domain.Domain_Error) { return {}, false, domain.domain_error(.Internal_Error, "disk") }
	stats := reconcile_attention_changed(&h.svc)
	testing.expect(t, stats.failed == 450 && len(ac_marks(&h)) == 450, "each is tried once and kept")
	h.tasks.get_task = get
	stats = reconcile_attention_changed(&h.svc)
	testing.expect(t, stats.projected == 450 && len(ac_marks(&h)) == 0, "then all are cleared")
}

@(test)
test_live_action_cards_announce_new_requests_not_edits_dismissals_or_repairs :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	h: Projector_Harness
	ph_open(t, &h, "att_arrival", in_memory = true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	Recorder :: struct {
		kinds: [8]string,
		count, changes: int,
	}
	r: Recorder
	h.svc.card_changed = {
		ctx = &r,
		changed = proc(ctx: rawptr, owner, kind, id: string) { (^Recorder)(ctx).changes += 1 },
		arrived = proc(ctx: rawptr, owner, kind, id: string, a: events.Attention_Card_Arrival) {
			r := (^Recorder)(ctx)
			r.kinds[r.count] = a.kind
			r.count += 1
		},
	}

	_, _, _ = iface.taskchain_save_task(&h.tasks, ph_task("task_repair", .In_Validation, "2026-10-01T02:00:00Z"))
	stats := reconcile_attention_changed(&h.svc)
	testing.expect(t, stats.projected > 0, "the repair really created a card")
	testing.expect_value(t, r.count, 0)
	testing.expect(t, r.changes > 0, "repair still invalidates the attention deck")

	review := ph_task("task_review_sound", .In_Progress, "2026-10-01T02:00:00Z")
	review.state = .In_Review
	review.requires_user_approval = true
	review.attempt_no = 2
	_, _, _ = iface.taskchain_save_task(&h.tasks, review)
	_, _ = taskv2.save_facet_verbatim(&h.engine, review, 2, taskv2.FACET_HANDOFF, `{"summary":"ready"}`, taskv2.FACET_WRITER_AGENT)
	ph_save_task(t, &h, review)
	testing.expect_value(t, r.count, 1)
	testing.expect_value(t, r.kinds[0], "other")

	review.title = "Edited review title"
	review.updated_at = "2026-10-01T03:00:00Z"
	ph_save_task(t, &h, review)
	testing.expect_value(t, r.count, 1)
	_, ok, err := discard_card(&h.svc, ph_auth(), attention_task_card_id(review.task_id), {})
	testing.expect(t, ok, err.message)
	testing.expect_value(t, r.count, 1)

	ph_save_task(t, &h, ph_task("task_ask_sound", .In_Validation, "2026-10-01T02:00:00Z"))
	testing.expect_value(t, r.count, 2)
	testing.expect_value(t, r.kinds[1], "request_answer")

	card, created, create_err := create_card(&h.svc, ph_auth(), {title = "Other action"})
	testing.expect(t, created, create_err.message)
	testing.expect_value(t, r.count, 3)
	testing.expect_value(t, r.kinds[2], "other")
	removed, remove_err := delete_card(&h.svc, ph_auth(), card.card_id)
	testing.expect(t, removed, remove_err.message)
	testing.expect_value(t, r.count, 3)
}
