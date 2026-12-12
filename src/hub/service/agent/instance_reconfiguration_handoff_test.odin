package agent

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import project_service "odin_test:hub/service/project"

// Make-before-break reconfiguration: a live PTY source on a Bridge that can
// drain it is not stopped first. The destination launches at once on the same
// Bridge, the source keeps running beside it for its handoff note, and the old
// launch token may write that note (and nothing else) until the deadline.
// A Bridge without run_drain_v1 keeps the stop-then-launch order.

@(private = "file")
Handoff_Sink :: struct {
	commands: [dynamic]project_service.Runtime_Command,
}

@(private = "file")
handoff_send :: proc(ctx: rawptr, command: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
	sink := (^Handoff_Sink)(ctx)
	append(&sink.commands, project_service.Runtime_Command{bridge_id = strings.clone(command.bridge_id), command_id = strings.clone(command.command_id), body_json = strings.clone(command.body_json)})
	return true, {}
}

@(private = "file")
Handoff_Harness :: struct {
	path:          string,
	conn:          sqlite.Conn,
	agent_impl:    sqlite.Agent_Repo_SQLite,
	bridge_impl:   sqlite.Bridge_Repo_SQLite,
	project_impl:  sqlite.Project_Repo_SQLite,
	content_impl:  sqlite.Content_Repo_SQLite,
	provider_impl: sqlite.Provider_Repo_SQLite,
	agents:        iface.Agent_Repository,
	bridges:       iface.Bridge_Repository,
	projects:      iface.Project_Repository,
	content:       iface.Content_Repository,
	providers:     iface.Provider_Repository,
	registry:      project_service.Bridge_Runtime_Registry,
	sink:          Handoff_Sink,
	clock:         platform.Clock,
	ids:           platform.ID_Generator,
	service:       Agent_Service,
}

@(private = "file") HANDOFF_OWNER :: "user_handoff"
@(private = "file") HANDOFF_AGENT :: "agt_handoff"
@(private = "file") HANDOFF_INSTANCE :: "inst_handoff"
@(private = "file") HANDOFF_BRIDGE :: "brg_handoff"
@(private = "file") HANDOFF_PROJECT :: domain.Project_ID("proj_handoff")
@(private = "file") HANDOFF_PROVIDER :: "codex"
@(private = "file") HANDOFF_MODEL :: "gpt-6.1-sol"

@(private = "file")
handoff_open :: proc(t: ^testing.T, h: ^Handoff_Harness, name: string, features: string) -> bool {
	h.path = fmt.aprintf("%s/.cache/heimdall-tests/%s.db", os.get_env("HOME", context.temp_allocator), name)
	os.remove(h.path)
	conn, opened, open_err := sqlite.open(h.path)
	if !testing.expectf(t, opened, "open db: %s", open_err.message) do return false
	h.conn = conn
	if migrated, migration_err := sqlite.run_migrations(&h.conn); !testing.expectf(t, migrated, "migrations: %s", migration_err.message) do return false
	h.agents = sqlite.new_agent_repository(&h.agent_impl, &h.conn)
	h.bridges = sqlite.new_bridge_repository(&h.bridge_impl, &h.conn)
	h.projects = sqlite.new_project_repository(&h.project_impl, &h.conn)
	h.content = sqlite.new_content_repository(&h.content_impl, &h.conn)
	h.providers = sqlite.new_provider_repository(&h.provider_impl, &h.conn)
	h.clock = platform.real_clock()
	h.ids = platform.real_id_generator()
	sink := project_service.Bridge_Command_Sink{ctx = &h.sink, send_runtime_command = handoff_send}
	h.service = new_agent_service_with_runtime(&h.agents, &h.bridges, &h.projects, &h.content, nil, sink, &h.registry, &h.clock, &h.ids)
	h.service.providers = &h.providers
	// The source process is running (as the Bridge's last report said).
	h.service.fixture_start_fact = proc(inst: domain.Agent_Instance) -> Agent_Liveness {
		if inst.launch_epoch == "launch_source" do return {state = .Alive, ready = true}
		return {state = .Exited, reason = .stop_confirmed}
	}

	now := "2026-12-12T05:00:00Z"
	_, saved, save_err := iface.bridge_save_bridge(&h.bridges, domain.Bridge{bridge_id = HANDOFF_BRIDGE, owner_user_id = HANDOFF_OWNER, label = "Laptop", machine_hostname = "laptop", machine_os = "linux", machine_arch = "amd64", capabilities_json = features, hub_url = "https://hub.example", status = .Online, bridge_token_hash = "hash", created_at = now, updated_at = now, last_seen_at = now})
	if !testing.expect(t, saved, save_err.message) do return false
	_, _, live := project_service.bridge_runtime_registry_accept_live(&h.registry, HANDOFF_BRIDGE, false, "", HANDOFF_OWNER)
	if !testing.expect(t, live, "bridge is live") do return false
	_, saved, save_err = iface.agent_save(&h.agents, domain.Agent{agent_id = HANDOFF_AGENT, owner_user_id = HANDOFF_OWNER, name = "Worker", slug = "worker", template_id = domain.TEMPLATE_EMPTY_ID, state = .Active, created_at = now, updated_at = now})
	if !testing.expect(t, saved, save_err.message) do return false
	_, saved, save_err = iface.project_save(&h.projects, domain.Project{project_id = HANDOFF_PROJECT, owner_user_id = HANDOFF_OWNER, name = "Project", slug = "project", default_path = "/workspace/project", state = .Active, created_at = now, updated_at = now})
	if !testing.expect(t, saved, save_err.message) do return false
	_, saved, save_err = iface.agent_save_instance(&h.agents, domain.Agent_Instance{agent_instance_id = HANDOFF_INSTANCE, owner_user_id = HANDOFF_OWNER, agent_id = HANDOFF_AGENT, bridge_id = HANDOFF_BRIDGE, provider = HANDOFF_PROVIDER, model = HANDOFF_MODEL, project_id = HANDOFF_PROJECT, project_path = "/workspace/project", conversation_id = "chat_handoff", runtime_status = "running", startup_status = "ready", activity_status = "idle", run_count = 2, launch_epoch = "launch_source", runtime_transport = "pty", created_at = now, updated_at = now})
	if !testing.expect(t, saved, save_err.message) do return false
	// save_instance never moves launch_epoch; seed it directly.
	if !testing.expect(t, sqlite.exec(&h.conn, "UPDATE agent_instances SET launch_epoch='launch_source', run_count=2 WHERE agent_instance_id='inst_handoff';")) do return false
	_, saved, save_err = iface.content_save_conversation(&h.content, domain.Chat_Conversation{conversation_id = "chat_handoff", owner_user_id = HANDOFF_OWNER, agent_id = HANDOFF_AGENT, agent_instance_id = HANDOFF_INSTANCE, project_id = HANDOFF_PROJECT, title = "Worker", created_at = now, updated_at = now})
	if !testing.expect(t, saved, save_err.message) do return false
	_, status_err := iface.bridge_provider_status_upsert(&h.providers, domain.Bridge_Provider_Status{bridge_id = HANDOFF_BRIDGE, provider = HANDOFF_PROVIDER, binary_path = "/usr/bin/codex", state = "present", checked_at = now})
	if !testing.expect(t, status_err.code == .None, status_err.message) do return false
	_, setting_err := iface.bridge_provider_setting_upsert(&h.providers, domain.Bridge_Provider_Setting{bridge_id = HANDOFF_BRIDGE, provider = HANDOFF_PROVIDER, enabled = true, updated_at = now})
	return testing.expect(t, setting_err.code == .None, setting_err.message)
}

@(private = "file")
handoff_close :: proc(h: ^Handoff_Harness) {
	project_service.bridge_runtime_registry_destroy(&h.registry)
	sqlite.close(&h.conn)
	os.remove(h.path)
}

@(private = "file")
handoff_reconfigure :: proc(t: ^testing.T, h: ^Handoff_Harness, key: string) -> (domain.Instance_Reconfiguration, bool) {
	inst, _, _ := iface.agent_get_instance(&h.agents, HANDOFF_INSTANCE)
	revision := inst.configuration_revision
	domain.agent_instance_destroy(&inst)
	op, accepted, err := begin_instance_reconfiguration(&h.service, contracts.Auth_Context{kind = .Session, user_id = HANDOFF_OWNER}, HANDOFF_INSTANCE, {bridge_id = HANDOFF_BRIDGE, project_id = string(HANDOFF_PROJECT), provider = HANDOFF_PROVIDER, model = HANDOFF_MODEL, idempotency_key = key, expected_revision = revision})
	testing.expect(t, accepted, err.message)
	return op, accepted
}

@(private = "file")
handoff_has :: proc(h: ^Handoff_Harness, kind: string) -> (string, bool) {
	needle := fmt.tprintf(`"type":"%s"`, kind)
	for c in h.sink.commands do if strings.contains(c.body_json, needle) do return c.body_json, true
	return "", false
}

@(test)
test_reconfiguration_launches_destination_first_and_keeps_the_source_for_its_note :: proc(t: ^testing.T) {
	sync.mutex_lock(&hub_run_drain_test_mutex)
	defer sync.mutex_unlock(&hub_run_drain_test_mutex)
	hub_run_drain_reset()
	defer hub_run_drain_reset()
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	h: Handoff_Harness
	if !handoff_open(t, &h, "reconfiguration_handoff_drain", `{"features":["instance_reconfiguration_v1","pty_launch_supersede_v1","run_drain_v1"]}`) { handoff_close(&h); return }
	defer handoff_close(&h)

	op, accepted := handoff_reconfigure(t, &h, "handoff-1")
	if !accepted do return
	testing.expect_value(t, op.phase, domain.Instance_Reconfiguration_Phase.Launching)
	_, stopped := handoff_has(&h, "stop_agent")
	testing.expect(t, !stopped, "the source is not stopped first")
	launch, launched := handoff_has(&h, "launch_agent")
	if !testing.expect(t, launched, "the destination launches at once") do return
	testing.expect(t, strings.contains(launch, `"resume":{"reason":"reconfiguration","previous_run_count":2`), launch)
	testing.expect(t, !strings.contains(launch, "source_fenced"), "the source is kept for its note")
	run, draining := hub_run_drain_match(HANDOFF_INSTANCE, "hit_inst_handoff~launch_source", hub_run_drain_now_ms())
	testing.expect(t, draining && run == 2, "the source's token may write the note")
	inst, _, _ := iface.agent_get_instance(&h.agents, HANDOFF_INSTANCE)
	testing.expect(t, inst.launch_epoch != "launch_source", "messages now belong to the destination's launch")
	testing.expect_value(t, inst.run_count, 3)
}

@(test)
test_reconfiguration_without_drain_support_stops_the_source_first :: proc(t: ^testing.T) {
	sync.mutex_lock(&hub_run_drain_test_mutex)
	defer sync.mutex_unlock(&hub_run_drain_test_mutex)
	hub_run_drain_reset()
	defer hub_run_drain_reset()
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	h: Handoff_Harness
	if !handoff_open(t, &h, "reconfiguration_handoff_stop", `{"features":["instance_reconfiguration_v1","pty_launch_supersede_v1"]}`) { handoff_close(&h); return }
	defer handoff_close(&h)

	op, accepted := handoff_reconfigure(t, &h, "handoff-2")
	if !accepted do return
	testing.expect_value(t, op.phase, domain.Instance_Reconfiguration_Phase.Stopping)
	_, stopped := handoff_has(&h, "stop_agent")
	testing.expect(t, stopped, "an older bridge gets the stop first")
	_, launched := handoff_has(&h, "launch_agent")
	testing.expect(t, !launched, "and no launch until the stop is confirmed")
	testing.expect_value(t, hub_run_drain_count(), 0)
}
