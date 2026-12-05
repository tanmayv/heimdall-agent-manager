package agent

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import project_service "odin_test:hub/service/project"

// Recovery from a wedged instance: reconfigure refuses a model the destination
// profile cannot launch, and moving an instance the Bridge already confirmed
// stopped needs no second live stop.

@(private = "file")
Recovery_Sink :: struct {
	commands: [dynamic]project_service.Runtime_Command,
}

@(private = "file")
recovery_send :: proc(ctx: rawptr, command: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
	sink := (^Recovery_Sink)(ctx)
	append(&sink.commands, command)
	return true, {}
}

@(private = "file")
recovery_validate :: proc(ctx: rawptr, command: project_service.Validate_Project_Path_Command) -> (project_service.Project_Path_Validation_Result, bool, domain.Domain_Error) {
	return project_service.Project_Path_Validation_Result{command_id = command.command_id, project_id = command.project_id, path = command.path, ok = true}, true, {}
}

@(private = "file")
Recovery_Harness :: struct {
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
	sink:          Recovery_Sink,
	clock:         platform.Clock,
	ids:           platform.ID_Generator,
	service:       Agent_Service,
}

@(private = "file") RECOVERY_OWNER :: "user_reconfig_recovery"
@(private = "file") RECOVERY_AGENT :: "agt_reconfig_recovery"
@(private = "file") RECOVERY_INSTANCE :: "inst_reconfig_recovery"
@(private = "file") RECOVERY_BRIDGE :: "brg_reconfig_recovery"
@(private = "file") RECOVERY_PROVIDER :: "codex"
@(private = "file") RECOVERY_MODEL :: "gpt-6.1-sol"
@(private = "file") RECOVERY_ALIAS_TARGET :: "gpt-6.2-max"

// One live Bridge is both source and destination: a model change in place.
// Its codex profile lists 'default' (resolving to RECOVERY_ALIAS_TARGET) and
// RECOVERY_MODEL by id.
@(private = "file")
recovery_open :: proc(t: ^testing.T, h: ^Recovery_Harness, name, runtime_status, status_message, stopped_at: string) -> bool {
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
	sink := project_service.Bridge_Command_Sink{ctx = &h.sink, validate_project_path = recovery_validate, send_runtime_command = recovery_send}
	h.service = new_agent_service_with_runtime(&h.agents, &h.bridges, &h.projects, &h.content, nil, sink, &h.registry, &h.clock, &h.ids)
	h.service.providers = &h.providers

	now := "2026-12-05T10:00:00Z"
	_, saved, save_err := iface.bridge_save_bridge(&h.bridges, domain.Bridge{bridge_id = RECOVERY_BRIDGE, owner_user_id = RECOVERY_OWNER, label = "Riverwood", machine_hostname = "riverwood", machine_os = "linux", machine_arch = "amd64", capabilities_json = `{"features":["instance_reconfiguration_v1"]}`, hub_url = "https://hub.example", status = .Online, bridge_token_hash = "hash", created_at = now, updated_at = now, last_seen_at = now})
	if !testing.expect(t, saved, save_err.message) do return false
	_, _, live := project_service.bridge_runtime_registry_accept_live(&h.registry, RECOVERY_BRIDGE, false, "", RECOVERY_OWNER)
	if !testing.expect(t, live, "bridge is live") do return false
	_, saved, save_err = iface.agent_save(&h.agents, domain.Agent{agent_id = RECOVERY_AGENT, owner_user_id = RECOVERY_OWNER, name = "Reviewer", slug = "reviewer", template_id = domain.TEMPLATE_EMPTY_ID, state = .Active, created_at = now, updated_at = now})
	if !testing.expect(t, saved, save_err.message) do return false
	_, saved, save_err = iface.agent_save_instance(&h.agents, domain.Agent_Instance{agent_instance_id = RECOVERY_INSTANCE, owner_user_id = RECOVERY_OWNER, agent_id = RECOVERY_AGENT, bridge_id = RECOVERY_BRIDGE, provider = RECOVERY_PROVIDER, model = RECOVERY_MODEL, conversation_id = "chat_reconfig_recovery", runtime_status = runtime_status, startup_status = "stopped", activity_status = "idle", status_message = status_message, stopped_at = stopped_at, run_count = 3, launch_epoch = "launch_old", created_at = now, updated_at = now})
	if !testing.expect(t, saved, save_err.message) do return false
	_, saved, save_err = iface.content_save_conversation(&h.content, domain.Chat_Conversation{conversation_id = "chat_reconfig_recovery", owner_user_id = RECOVERY_OWNER, agent_id = RECOVERY_AGENT, agent_instance_id = RECOVERY_INSTANCE, title = "Reviewer", created_at = now, updated_at = now})
	if !testing.expect(t, saved, save_err.message) do return false
	_, status_err := iface.bridge_provider_status_upsert(&h.providers, domain.Bridge_Provider_Status{bridge_id = RECOVERY_BRIDGE, provider = RECOVERY_PROVIDER, binary_path = "/usr/bin/codex", state = "present", checked_at = now})
	if !testing.expect(t, status_err.code == .None, status_err.message) do return false
	_, setting_err := iface.bridge_provider_setting_upsert(&h.providers, domain.Bridge_Provider_Setting{bridge_id = RECOVERY_BRIDGE, provider = RECOVERY_PROVIDER, enabled = true, updated_at = now})
	if !testing.expect(t, setting_err.code == .None, setting_err.message) do return false
	models_err := iface.bridge_provider_models_upsert(&h.providers, domain.Bridge_Provider_Models{
		bridge_id = RECOVERY_BRIDGE, provider = RECOVERY_PROVIDER, has_snapshot = true, models_source = "discovered", models_state = "success", models_checked_at = now, models_attempted_at = now,
		models_json = `[{"model_id":"default","label":"Default","resolved_model":"gpt-6.2-max"},{"model_id":"gpt-6.1-sol","label":"Sol","resolved_model":"gpt-6.1-sol"}]`,
	})
	return testing.expect(t, models_err.code == .None, models_err.message)
}

@(private = "file")
recovery_close :: proc(h: ^Recovery_Harness) {
	project_service.bridge_runtime_registry_destroy(&h.registry)
	sqlite.close(&h.conn)
	os.remove(h.path)
}

@(private = "file")
recovery_input :: proc(key, model: string) -> Reconfigure_Operation_Input {
	return {bridge_id = RECOVERY_BRIDGE, provider = RECOVERY_PROVIDER, model = model, idempotency_key = key, expected_revision = 0}
}

@(private = "file")
recovery_commands_of :: proc(h: ^Recovery_Harness, kind: string) -> int {
	n := 0
	needle := fmt.tprintf(`"type":"%s"`, kind)
	for c in h.sink.commands do if strings.contains(c.body_json, needle) do n += 1
	return n
}

@(test)
test_reconfiguration_rejects_a_model_the_profile_does_not_list :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	h: Recovery_Harness
	if !recovery_open(t, &h, "reconfig_recovery_model", "running", "", "") { recovery_close(&h); return }
	defer recovery_close(&h)
	auth := contracts.Auth_Context{kind = .Session, user_id = RECOVERY_OWNER}

	// Only an alias resolves to it: the Bridge could never launch this id.
	_, accepted, err := begin_instance_reconfiguration(&h.service, auth, RECOVERY_INSTANCE, recovery_input("alias-only", RECOVERY_ALIAS_TARGET))
	testing.expect(t, !accepted, "a model the profile does not list is refused")
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	testing.expectf(t, strings.contains(err.message, RECOVERY_ALIAS_TARGET) && strings.contains(err.message, "not offered") && strings.contains(err.message, "'default'"), "clear error: %s", err.message)
	testing.expect_value(t, len(h.sink.commands), 0)
	_, exists, _ := iface.instance_reconfiguration_get(&h.agents, RECOVERY_OWNER, RECOVERY_INSTANCE, "alias-only")
	testing.expect(t, !exists, "nothing was committed")
	inst, found, _ := iface.agent_get_instance(&h.agents, RECOVERY_INSTANCE)
	if testing.expect(t, found) {
		testing.expect_value(t, inst.model, RECOVERY_MODEL)
		testing.expect_value(t, inst.configuration_revision, 0)
		domain.agent_instance_destroy(&inst)
	}

	// A listed id (the alias itself) is accepted and stored as given.
	op, ok, accept_err := begin_instance_reconfiguration(&h.service, auth, RECOVERY_INSTANCE, recovery_input("listed-alias", "default"))
	if !testing.expect(t, ok, accept_err.message) do return
	defer domain.instance_reconfiguration_destroy(&op)
	testing.expect_value(t, op.destination.model, "default")

	// Revalidation before launch refuses an operation stored before this check.
	stale := op
	stale.destination.model = RECOVERY_ALIAS_TARGET
	valid, live_err := reconfiguration_validate_live_destination(&h.service, stale)
	testing.expect(t, !valid && strings.contains(live_err.message, "not offered"), live_err.message)
}

@(test)
test_reconfiguration_of_a_confirmed_stopped_instance_needs_no_live_stop :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	auth := contracts.Auth_Context{kind = .Session, user_id = RECOVERY_OWNER}
	{
		// After a confirmed (force) stop the source has nothing left to stop.
		h: Recovery_Harness
		if !recovery_open(t, &h, "reconfig_recovery_stopped", "stopped", "pty_stop_confirmed", "2026-12-05T09:00:00Z") { recovery_close(&h); return }
		defer recovery_close(&h)
		op, ok, err := begin_instance_reconfiguration(&h.service, auth, RECOVERY_INSTANCE, recovery_input("after-force-stop", "default"))
		if !testing.expect(t, ok, err.message) do return
		defer domain.instance_reconfiguration_destroy(&op)
		testing.expect_value(t, op.phase, domain.Instance_Reconfiguration_Phase.Launching)
		testing.expect(t, op.source_stopped && op.destination_committed)
		testing.expect_value(t, recovery_commands_of(&h, "stop_agent"), 0)
		testing.expect_value(t, recovery_commands_of(&h, "launch_agent"), 1)
	}
	{
		// A running source is still stopped and confirmed first.
		h: Recovery_Harness
		if !recovery_open(t, &h, "reconfig_recovery_running", "running", "", "") { recovery_close(&h); return }
		defer recovery_close(&h)
		op, ok, err := begin_instance_reconfiguration(&h.service, auth, RECOVERY_INSTANCE, recovery_input("running", "default"))
		if !testing.expect(t, ok, err.message) do return
		defer domain.instance_reconfiguration_destroy(&op)
		testing.expect_value(t, op.phase, domain.Instance_Reconfiguration_Phase.Stopping)
		testing.expect_value(t, recovery_commands_of(&h, "stop_agent"), 1)
		testing.expect_value(t, recovery_commands_of(&h, "launch_agent"), 0)
	}
}
