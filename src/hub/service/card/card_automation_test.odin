package card

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import platform "odin_test:hub/platform"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import project "odin_test:hub/service/project"
import agent "odin_test:hub/service/agent"

// F3: accepting an automation delivery alert (card_automation.odin).

Alert_Launches :: struct {sends: int, fail: bool}

alert_launch_sink :: proc(launches: ^Alert_Launches) -> project.Bridge_Command_Sink {
	return project.Bridge_Command_Sink{ctx = launches, send_runtime_command = proc(ctx: rawptr, cmd: project.Runtime_Command) -> (bool, domain.Domain_Error) {
		l := (^Alert_Launches)(ctx)
		l.sends += 1
		if l.fail do return false, domain.domain_error(.Internal_Error, "bridge launch refused")
		return true, {}
	}}
}

ALERT_CARD :: domain.Card_ID("crd_automation_act_nightly_inst_auto")
ALERT_START_OPS :: `[{"op":"agent.start","label":"Start agent","args":{"instance_id":"inst_auto"}}]`

// Wires a real agent service with launch admission (as the Start agent task
// card test does) and seeds instance inst_auto in runtime_status.
alert_harness :: proc(t: ^testing.T, h: ^Projector_Harness, name, runtime_status: string, last_seen_at: string, launches: ^Alert_Launches, registry: ^project.Bridge_Runtime_Registry, svc: ^agent.Agent_Service, impls: ^struct {bridge: sqlite.Bridge_Repo_SQLite, project: sqlite.Project_Repo_SQLite, provider: sqlite.Provider_Repo_SQLite, bridges: iface.Bridge_Repository, projects: iface.Project_Repository, providers: iface.Provider_Repository}) {
	ph_open(t, h, name)
	impls.bridges = sqlite.new_bridge_repository(&impls.bridge, &h.conn)
	impls.projects = sqlite.new_project_repository(&impls.project, &h.conn)
	impls.providers = sqlite.new_provider_repository(&impls.provider, &h.conn)
	svc^ = agent.new_agent_service_with_runtime(&h.agents, &impls.bridges, &impls.projects, &h.content, &h.tasks, alert_launch_sink(launches), registry, &h.clock, &h.ids)
	svc.providers = &impls.providers
	h.svc.agents = svc
	_, _, _ = iface.agent_save(&h.agents, {agent_id = "agt_auto", owner_user_id = PH_OWNER, name = "Night bot", slug = "night-bot", template_id = domain.TEMPLATE_EMPTY_ID, state = .Active})
	_, _, _ = project.bridge_runtime_registry_accept_live(registry, "br_auto", false, "", string(PH_OWNER))
	_, _ = iface.bridge_provider_status_upsert(&impls.providers, {bridge_id = "br_auto", provider = "claude", state = "present"})
	_, _ = iface.bridge_provider_setting_upsert(&impls.providers, {bridge_id = "br_auto", provider = "claude", enabled = true})
	_, _, _ = iface.bridge_save_bridge(&impls.bridges, domain.Bridge{bridge_id = "br_auto", owner_user_id = PH_OWNER, status = .Online})
	_, _, _ = iface.agent_save_instance(&h.agents, domain.Agent_Instance{agent_instance_id = "inst_auto", agent_id = "agt_auto", owner_user_id = PH_OWNER, display_name = "Night bot #1", bridge_id = "br_auto", provider = "claude", model = "claude-opus-5-5", runtime_status = runtime_status, last_seen_at = last_seen_at, stopped_by = "user" if last_seen_at == "" else ""})
}

alert_seed_card :: proc(t: ^testing.T, h: ^Projector_Harness, id: domain.Card_ID, ops: string) {
	card := domain.Card{
		card_id = id, owner_user_id = PH_OWNER, title = "Automation \"Nightly\" failed for Night bot #1", rationale = "The target agent did not pick up the prompt",
		scope = domain.CARD_SCOPE_AGENT, provider = domain.CARD_PROVIDER_AUTOMATION_DELIVERY, kind = domain.CARD_KIND_AUTOMATION, confidence = 1,
		source_refs_json = "[]", operations_json = ops, guard_json = "{}", details_json = "{}", status = domain.CARD_STATUS_PENDING,
		action_refs_json = `{"action_id":"act_nightly","agent_instance_id":"inst_auto"}`, source_marker = "episode:1",
		attention_since = "2026-10-01T00:00:00Z", created_at = "2026-10-01T00:00:00Z", updated_at = "2026-10-01T00:00:00Z",
	}
	inserted, err := iface.attention_card_insert_if_absent(&h.attention, card)
	testing.expectf(t, inserted && err.code == .None, "seed alert card: %s", err.message)
}

ALERT_USER :: contracts.Auth_Context{kind = .Session, user_id = string(PH_OWNER)}

@(test)
test_automation_alert_start_agent_accept :: proc(t: ^testing.T) {
	h: Projector_Harness
	launches: Alert_Launches
	registry: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&registry)
	svc: agent.Agent_Service
	impls: struct {bridge: sqlite.Bridge_Repo_SQLite, project: sqlite.Project_Repo_SQLite, provider: sqlite.Provider_Repo_SQLite, bridges: iface.Bridge_Repository, projects: iface.Project_Repository, providers: iface.Provider_Repository}
	alert_harness(t, &h, "att_automation_start", "stopped", "", &launches, &registry, &svc, &impls)
	defer ph_close(&h)
	alert_seed_card(t, &h, ALERT_CARD, ALERT_START_OPS)

	// Only the user acts on it, not another agent of the owner.
	_, _, _ = iface.agent_save_instance(&h.agents, domain.Agent_Instance{agent_instance_id = "inst_other", agent_id = "agt_auto", owner_user_id = PH_OWNER, display_name = "Helper", bridge_id = "br_auto", provider = "claude", runtime_status = "running"})
	_, accepted, err := accept_card(&h.svc, contracts.Auth_Context{kind = .Instance_Token, user_id = string(PH_OWNER), agent_instance_id = "inst_other"}, ALERT_CARD)
	testing.expectf(t, !accepted && err.code == .Forbidden, "an agent cannot start the target: %v %s", err.code, err.message)
	testing.expect_value(t, launches.sends, 0)

	// The card is source-backed: its action cannot be edited.
	_, updated, uerr := update_card(&h.svc, ALERT_USER, ALERT_CARD, Card_Update_Input{operations_json = `[]`, has_operations = true})
	testing.expect(t, !updated && uerr.code == .Conflict, "operations of an alert are not editable")
	_, updated, uerr = update_card(&h.svc, ALERT_USER, ALERT_CARD, Card_Update_Input{provider = "curator_llm", has_provider = true})
	testing.expect(t, !updated && uerr.code == .Conflict, "provider of an alert is not editable")

	// A stopped target is started, and the alert accepted.
	_, accepted, err = accept_card(&h.svc, ALERT_USER, ALERT_CARD)
	testing.expectf(t, accepted && err.code == .None, "start succeeds: %s", err.message)
	testing.expect_value(t, launches.sends, 1)
	c, _ := ph_card(t, &h, ALERT_CARD)
	testing.expect_value(t, c.status, domain.CARD_STATUS_ACCEPTED)
}

@(test)
test_automation_alert_failed_start_stays_pending :: proc(t: ^testing.T) {
	h: Projector_Harness
	launches := Alert_Launches{fail = true}
	registry: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&registry)
	svc: agent.Agent_Service
	impls: struct {bridge: sqlite.Bridge_Repo_SQLite, project: sqlite.Project_Repo_SQLite, provider: sqlite.Provider_Repo_SQLite, bridges: iface.Bridge_Repository, projects: iface.Project_Repository, providers: iface.Provider_Repository}
	alert_harness(t, &h, "att_automation_fail", "stopped", "", &launches, &registry, &svc, &impls)
	defer ph_close(&h)
	alert_seed_card(t, &h, ALERT_CARD, ALERT_START_OPS)
	_, accepted, err := accept_card(&h.svc, ALERT_USER, ALERT_CARD)
	testing.expect(t, !accepted && strings.contains(err.message, "launch refused"), "launch error surfaces")
	testing.expect_value(t, launches.sends, 1)
	c, _ := ph_card(t, &h, ALERT_CARD)
	testing.expect_value(t, c.status, domain.CARD_STATUS_PENDING)
}

@(test)
test_automation_alert_never_relaunches_a_running_agent :: proc(t: ^testing.T) {
	h: Projector_Harness
	launches: Alert_Launches
	registry: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&registry)
	svc: agent.Agent_Service
	impls: struct {bridge: sqlite.Bridge_Repo_SQLite, project: sqlite.Project_Repo_SQLite, provider: sqlite.Provider_Repo_SQLite, bridges: iface.Bridge_Repository, projects: iface.Project_Repository, providers: iface.Provider_Repository}
	// The alert was raised while the agent was stopped; it is running now.
	real := platform.real_clock()
	alert_harness(t, &h, "att_automation_live", "running", platform.clock_now(&real), &launches, &registry, &svc, &impls)
	defer ph_close(&h)
	// The bridge reports a live child process for the target.
	svc.fixture_start_fact = proc(inst: domain.Agent_Instance) -> agent.Agent_Liveness { return {state = .Alive} }
	alert_seed_card(t, &h, ALERT_CARD, ALERT_START_OPS)
	_, accepted, err := accept_card(&h.svc, ALERT_USER, ALERT_CARD)
	testing.expectf(t, !accepted && err.code == .Conflict && strings.contains(err.message, "already running"), "a stale Start agent on a running agent is refused: %s", err.message)
	testing.expect_value(t, launches.sends, 0)
	c, _ := ph_card(t, &h, ALERT_CARD)
	testing.expect_value(t, c.status, domain.CARD_STATUS_PENDING)
}

@(test)
test_automation_alert_without_start_and_forged_cards :: proc(t: ^testing.T) {
	h: Projector_Harness
	launches: Alert_Launches
	registry: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&registry)
	svc: agent.Agent_Service
	impls: struct {bridge: sqlite.Bridge_Repo_SQLite, project: sqlite.Project_Repo_SQLite, provider: sqlite.Provider_Repo_SQLite, bridges: iface.Bridge_Repository, projects: iface.Project_Repository, providers: iface.Provider_Repository}
	alert_harness(t, &h, "att_automation_ack", "stopped", "", &launches, &registry, &svc, &impls)
	defer ph_close(&h)
	// No Start agent action: accepting acknowledges the alert, starts nothing.
	alert_seed_card(t, &h, ALERT_CARD, "[]")
	_, accepted, err := accept_card(&h.svc, ALERT_USER, ALERT_CARD)
	testing.expect(t, accepted && err.code == .None, "acknowledged")
	testing.expect_value(t, launches.sends, 0)
	// A card that only claims the provider (a generated id) is not a system
	// alert: it takes the generic path, where agent.start is task-bound.
	forged := domain.Card_ID("crd_18ed0000000000aa")
	alert_seed_card(t, &h, forged, ALERT_START_OPS)
	_, accepted, err = accept_card(&h.svc, ALERT_USER, forged)
	testing.expect(t, !accepted && err.code == .Validation_Failed, "forged alert cannot start an instance")
	testing.expect_value(t, launches.sends, 0)
	testing.expect(t, !is_automation_alert_card(domain.Card{card_id = forged, provider = domain.CARD_PROVIDER_AUTOMATION_DELIVERY}))
	testing.expect(t, is_automation_alert_card(domain.Card{card_id = ALERT_CARD, provider = domain.CARD_PROVIDER_AUTOMATION_DELIVERY}))
	testing.expect(t, !is_automation_alert_card(domain.Card{card_id = ALERT_CARD, provider = "curator_llm"}))
}

// The port onto main's attention deck: alerts are served by the paged read,
// counted, shaped as fix cards, fenced by the page revision, and deletable.

alert_page_card :: proc(t: ^testing.T, h: ^Projector_Harness, id: domain.Card_ID, ops, since: string) {
	card := domain.Card{
		card_id = id, owner_user_id = PH_OWNER, title = "Automation \"Nightly\" failed for Night bot #1", rationale = "The target agent did not pick up the prompt",
		scope = domain.CARD_SCOPE_AGENT, provider = domain.CARD_PROVIDER_AUTOMATION_DELIVERY, kind = domain.CARD_KIND_AUTOMATION, confidence = 1,
		source_refs_json = "[]", operations_json = ops, guard_json = "{}", status = domain.CARD_STATUS_PENDING,
		details_json = `{"attention":"automation_delivery","action_id":"act_nightly","action_name":"Nightly","target_kind":"instance","target_instance_id":"inst_auto","target_name":"Night bot #1","reason":"no_answer","reason_text":"The target agent did not pick up the prompt","since":"x"}`,
		action_refs_json = `{"action_id":"act_nightly","agent_instance_id":"inst_auto"}`, source_marker = fmt.tprintf("episode:%s", since),
		attention_since = since, created_at = since, updated_at = since,
	}
	inserted, err := iface.attention_card_insert_if_absent(&h.attention, card)
	testing.expectf(t, inserted && err.code == .None, "seed alert card: %s", err.message)
}

@(test)
test_automation_alert_listed_counted_and_shown_as_fix :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_automation_page", in_memory = true)
	defer ph_close(&h)
	_, _, _ = iface.agent_save_instance(&h.agents, domain.Agent_Instance{agent_instance_id = "inst_auto", agent_id = "agt_auto", owner_user_id = PH_OWNER, display_name = "Night bot #1", runtime_status = "stopped"})
	alert_page_card(t, &h, ALERT_CARD, ALERT_START_OPS, ph_ago(2 * time.Hour))
	ph_save_task(t, &h, ph_task("task_2h", .In_Validation, ph_ago(3 * time.Hour)))

	r, err := list_attention(&h.svc, ph_auth(), "", "", true)
	if !testing.expectf(t, err.code == .None, "list: %s", err.message) do return
	testing.expect_value(t, r.counts.automation, 1)
	testing.expect_value(t, r.counts.task, 1)
	if !testing.expect_value(t, len(r.items), 2) do return
	// An alert is urgent: it sorts ahead of a younger-than-a-day ticket.
	a := r.items[0]
	testing.expect_value(t, string(a.card.card_id), string(ALERT_CARD))
	testing.expect_value(t, a.reason, ATTENTION_REASON_AUTOMATION_FAILED)
	testing.expect_value(t, a.urgency, ATTENTION_URGENCY_ERROR)
	testing.expect_value(t, a.primary_op, "agent.start")
	testing.expect_value(t, a.ctx.agent_name, "Night bot #1")

	// Its own kind filter; the counts still cover everything.
	rk, kerr := list_attention(&h.svc, ph_auth(), "", domain.CARD_KIND_AUTOMATION, true)
	testing.expect(t, kerr.code == .None && len(rk.items) == 1 && rk.counts.task == 1, "kind=automation lists only the alert")

	// The light view shapes it as something to fix, without ids.
	light, lerr := list_attention(&h.svc, ph_auth(), "", "", true, {light = true})
	if !testing.expect(t, lerr.code == .None && len(light.items) == 2, "light list") do return
	shown := light.items[0]
	testing.expect_value(t, shown.type, "fix")
	testing.expectf(t, strings.contains(shown.ask.headline, "Nightly") && strings.contains(shown.ask.headline, "Night bot"), "headline names automation and target: %s", shown.ask.headline)
	if testing.expect_value(t, len(shown.ask.gist), 3) {
		testing.expect_value(t, shown.ask.gist[0], "The target agent did not pick up the prompt")
		testing.expect(t, strings.contains(shown.ask.gist[1], "Start the agent"), "says what to do")
		testing.expect(t, strings.contains(shown.ask.gist[2], "clears"), "says it clears itself")
	}
	for line in shown.ask.gist do testing.expectf(t, !strings.contains(line, "inst_") && !strings.contains(line, "act_"), "no ids in the gist: %s", line)

	// Without Start agent, the advice changes.
	_, _ = iface.card_delete(&h.cards, ALERT_CARD)
	alert_page_card(t, &h, ALERT_CARD, "[]", ph_ago(2 * time.Hour))
	nostart, _ := list_attention(&h.svc, ph_auth(), "", domain.CARD_KIND_AUTOMATION, true, {light = true})
	if testing.expect(t, len(nostart.items) == 1 && len(nostart.items[0].ask.gist) == 3, "alert without start") {
		testing.expect_value(t, nostart.items[0].ask.gist[1], "Open the automation to check its target.")
	}
}

@(test)
test_automation_alert_update_fences_same_second_cursor :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_automation_cursor", in_memory = true)
	defer ph_close(&h)
	since := "2026-10-02T00:00:00Z"
	h.clock = platform.Clock{now = proc(_: rawptr) -> string { return "2026-10-02T00:00:00Z" }}
	alert_page_card(t, &h, "crd_automation_act_a_inst_auto", "[]", since)
	alert_page_card(t, &h, "crd_automation_act_b_inst_auto", "[]", since)
	p1, e1 := list_attention(&h.svc, ph_auth(), "all", "", true, {light = true, limit = 1})
	if !testing.expect(t, e1.code == .None && len(p1.items) == 1 && p1.next_cursor != "", "first page cuts between alerts") do return
	seen := p1.items[0].card
	// A new failure reason in the same episode rewrites the row (the revision
	// trigger must cover kind 'automation', migration 293).
	next := seen
	next.rationale = "The bridge could not wake the target agent"
	changed, cerr := iface.attention_card_compare_and_set(&h.attention, next, seen.status, seen.source_marker)
	if !testing.expect(t, changed && cerr.code == .None, "rewrite alert") do return
	p2, e2 := list_attention(&h.svc, ph_auth(), "all", "", true, {light = true, limit = 2, cursor = p1.next_cursor})
	if !testing.expect(t, e2.code == .None, e2.message) do return
	testing.expect(t, p2.restart_required, "a changed alert requires a fresh traversal")
	testing.expect(t, len(p2.items) == 1 && p2.items[0].card.card_id != seen.card_id, "seen alert is not emitted again")
}

@(test)
test_automation_alert_delete_keeps_the_episode :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_automation_delete", in_memory = true)
	defer ph_close(&h)
	alert_page_card(t, &h, ALERT_CARD, ALERT_START_OPS, ph_ago(1 * time.Hour))
	before, _ := ph_card(t, &h, ALERT_CARD)
	key := strings.clone(attention_request_key(before), context.temp_allocator)
	// The request is the failure episode: another failure in it (new reason,
	// new time) is the same request; a new episode is a new one.
	again := before
	again.rationale, again.updated_at = "The bridge could not wake the target agent", "2030-01-01T00:00:00Z"
	testing.expect_value(t, attention_request_key(again), key)
	next := before
	next.source_marker = "episode:2030-01-01T00:00:00Z"
	testing.expect(t, attention_request_key(next) != key, "a new episode is a new request")
	_, deleted, err := discard_card(&h.svc, ph_auth(), ALERT_CARD, {expected_request = key})
	testing.expectf(t, deleted && err.code == .None, "delete: %s", err.message)
	c, _ := ph_card(t, &h, ALERT_CARD)
	// The row stays as discarded: it is what keeps the episode quiet.
	testing.expect_value(t, c.status, domain.CARD_STATUS_DISCARDED)
	r, _ := list_attention(&h.svc, ph_auth(), "all", "", true)
	testing.expect_value(t, r.counts.automation, 0)
}
