package agent

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"

// External agents (docs/plans/external-agents.md sections 6.1 and 6.2).

@(private = "file")
External_Test :: struct {
	xr: iface.External_Agent_Repository,
}

@(private = "file")
external_test_setup :: proc(t: ^testing.T, h: ^Start_Test, x: ^External_Test) -> bool {
	x.xr = sqlite.new_external_agent_repository(&h.db)
	h.service.externals = &x.xr
	_, ok, err := iface.taskchain_save_chain(&h.tr, domain.Task_Chain{chain_id = "chain_1", owner_user_id = "owner", title = "Cloud work",
		status = .Active, publish_state = .Published, kind = domain.CHAIN_KIND_MIXED_WORK, created_at = START_TEST_NOW, updated_at = START_TEST_NOW})
	return testing.expect(t, ok, err.message)
}

@(private = "file")
external_test_input :: proc() -> Attach_External_Input {
	return {agent_id = "agt", chain_id = "chain_1", kind = domain.EXTERNAL_KIND_CLAUDE_CLOUD, label = "Claude cloud",
		conversation_url = "https://claude.ai/code/session_01", mcp_connection_id = "mcpc_1"}
}

@(test)
test_external_attach_creates_instance_inbox_and_member :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		x: External_Test
		if !external_test_setup(t, h, &x) do return
		got, ok, err := attach_external_instance(&h.service, start_test_auth(), external_test_input())
		if !testing.expect(t, ok, err.message) do return
		testing.expect(t, domain.agent_instance_is_external(got.instance))
		testing.expect_value(t, got.instance.chain_id, "chain_1")
		testing.expect_value(t, got.instance.display_name, "Claude cloud")
		testing.expect_value(t, got.external.state, domain.EXTERNAL_STATE_ATTACHED)
		testing.expect_value(t, got.external.mcp_connection_id, "mcpc_1")

		// The inbox: the same kind of conversation any instance has.
		conv, found, cerr := iface.content_conversation_by_instance(&h.cr, "owner", got.instance.agent_instance_id)
		testing.expect(t, found, cerr.message)
		testing.expect_value(t, conv.agent_id, "agt")
		testing.expect_value(t, conv.chain_id, "chain_1")

		members, _ := iface.taskchain_list_members_by_chain(&h.tr, "chain_1", "owner")
		testing.expect_value(t, len(members), 1)
		if len(members) == 1 do testing.expect_value(t, members[0].role, "worker")

		// The link history names the connection that attached it.
		links, _ := x.xr.list_links(x.xr.ctx, "owner", got.instance.agent_instance_id)
		testing.expect_value(t, len(links), 1)
		if len(links) == 1 do testing.expect_value(t, links[0].changed_by, "mcp:mcpc_1")

		// Attaching never talks to a bridge.
		testing.expect_value(t, len(h.commands), 0)
	})
}

@(test)
test_external_attach_validates_before_writing :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		x: External_Test
		if !external_test_setup(t, h, &x) do return
		bad := external_test_input()
		bad.conversation_url = "javascript:alert(1)"
		_, ok, err := attach_external_instance(&h.service, start_test_auth(), bad)
		testing.expect(t, !ok)
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_REF_INVALID)

		bad = external_test_input()
		bad.kind = "bridge"
		_, ok, err = attach_external_instance(&h.service, start_test_auth(), bad)
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_REF_INVALID)

		// The coordinator role moves only by takeover.
		bad = external_test_input()
		bad.member_role = "coordinator"
		_, ok, err = attach_external_instance(&h.service, start_test_auth(), bad)
		testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)

		// Another owner's chain and agent are not found.
		_, ok, err = attach_external_instance(&h.service, contracts.Auth_Context{kind = .Session, user_id = "mallory"}, external_test_input())
		testing.expect(t, !ok)
		testing.expect_value(t, err.code, domain.Error_Code.Not_Found)

		// An agent's own instance token cannot attach another runtime.
		_, ok, err = attach_external_instance(&h.service, contracts.Auth_Context{kind = .Instance_Token, user_id = "owner", agent_instance_id = "inst"}, external_test_input())
		testing.expect_value(t, err.code, domain.Error_Code.Forbidden)

		// A cancelled chain takes no new agents.
		testing.expect(t, sqlite.exec(&h.db, "UPDATE task_chains SET status='cancelled' WHERE chain_id='chain_1';"))
		_, ok, err = attach_external_instance(&h.service, start_test_auth(), external_test_input())
		testing.expect_value(t, err.code, domain.Error_Code.Conflict)

		rows, _ := x.xr.list_by_chain(x.xr.ctx, "owner", "chain_1")
		testing.expect_value(t, len(rows), 0)
		testing.expect_value(t, len(h.commands), 0)
	})
}

@(test)
test_external_instance_refuses_every_lifecycle_command :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		x: External_Test
		if !external_test_setup(t, h, &x) do return
		got, ok, err := attach_external_instance(&h.service, start_test_auth(), external_test_input())
		if !testing.expect(t, ok, err.message) do return
		id := got.instance.agent_instance_id
		auth := start_test_auth()

		_, ok, err = start_instance(&h.service, auth, id, .User_Start)
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, ok, err = restart_instance(&h.service, auth, id, .User_Restart)
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, ok, err = stop_instance(&h.service, auth, id, {reason = STOP_USER_REQUESTED})
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, ok, err = stop_instance(&h.service, auth, id, {reason = STOP_USER_REQUESTED, force = true})
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, ok, err = stop_instance_confirmed(&h.service, auth, id, {reason = STOP_USER_REQUESTED})
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, ok, err = reconfigure_instance(&h.service, auth, id, {provider = "codex", model = "gpt-6.1-sol"})
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, ok, err = get_instance_pane(&h.service, auth, id, "", 80, 10)
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, ok, err = start_instance_confirmed(&h.service, auth, id, .User_Start)
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, ok, err = force_stop_instance(&h.service, auth, id)
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, ok, err = force_restart_instance(&h.service, auth, id)
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, ok, err = begin_instance_reconfiguration(&h.service, auth, id, {provider = "codex", model = "gpt-6.1-sol", expected_revision = 1})
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, err = cancel_turn(&h.service, auth, id, {reason = "user"})
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, err = send_pty_input(&h.service, auth, id, "hi")
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		_, err = send_pty_resize(&h.service, auth, id, 24, 80)
		testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_RUNTIME)
		testing.expect(t, instance_is_external(&h.service, id))
		testing.expect(t, !instance_is_external(&h.service, "inst"))

		// No bridge ever minted a token for it, so none verifies.
		_, _, ok, err = verify_instance_token(&h.service, strings.concatenate({"hit_", id}, context.temp_allocator))
		testing.expect(t, !ok)
		testing.expect_value(t, err.code, domain.Error_Code.Unauthenticated)

		// The row is untouched and no command left for any bridge (X2).
		row, _, _ := iface.agent_get_instance(&h.ar, id)
		testing.expect_value(t, row.runtime_status, domain.RUNTIME_STATUS_EXTERNAL)
		testing.expect_value(t, row.bridge_id, "")
		testing.expect_value(t, row.run_count, 0)
		testing.expect_value(t, len(h.commands), 0)

		// Bridge instances are unaffected by the guard.
		testing.expect_value(t, refuse_external_id(&h.service, "inst").code, domain.Error_Code.None)
	})
}

@(test)
test_external_link_edit_and_detach :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		x: External_Test
		if !external_test_setup(t, h, &x) do return
		got, ok, err := attach_external_instance(&h.service, start_test_auth(), external_test_input())
		if !testing.expect(t, ok, err.message) do return
		id := got.instance.agent_instance_id

		edited, eok, eerr := update_external_instance(&h.service, start_test_auth(), id, {expected_revision = 1, label = "  Claude cloud (day 2)  ", conversation_url = "https://claude.ai/code/session_02"})
		if !testing.expect(t, eok, eerr.message) do return
		testing.expect_value(t, edited.external.label, "Claude cloud (day 2)")
		testing.expect_value(t, edited.external.revision, 2)
		testing.expect_value(t, edited.instance.display_name, "Claude cloud (day 2)")
		links, _ := x.xr.list_links(x.xr.ctx, "owner", id)
		testing.expect_value(t, len(links), 2)
		if len(links) == 2 do testing.expect_value(t, links[0].changed_by, "user")

		_, eok, eerr = update_external_instance(&h.service, contracts.Auth_Context{kind = .Session, user_id = "mallory"}, id, {expected_revision = 2, label = "x", conversation_url = "https://claude.ai/x"})
		testing.expect_value(t, eerr.code, domain.Error_Code.Not_Found)
		// A bridge instance is not an external agent.
		_, eok, eerr = update_external_instance(&h.service, start_test_auth(), "inst", {expected_revision = 1, label = "x", conversation_url = "https://claude.ai/x"})
		testing.expect_value(t, eerr.code, domain.Error_Code.Not_Found)

		// A caller cannot claim the hub's own detach reasons.
		_, dok, derr := detach_external_instance(&h.service, start_test_auth(), id, 2, domain.EXTERNAL_DETACH_TAKEOVER)
		testing.expect_value(t, derr.code, domain.Error_Code.Validation_Failed)
		detached: External_Instance
		detached, dok, derr = detach_external_instance(&h.service, start_test_auth(), id, 2, domain.EXTERNAL_DETACH_USER)
		if !testing.expect(t, dok, derr.message) do return
		testing.expect_value(t, detached.external.state, domain.EXTERNAL_STATE_DETACHED)
		testing.expect(t, domain.agent_instance_is_external(detached.instance))
		_, dok, derr = detach_external_instance(&h.service, start_test_auth(), id, 3, domain.EXTERNAL_DETACH_USER)
		testing.expect_value(t, derr.details_json, domain.EXTERNAL_ERR_DETACHED)

		// A new session can attach the same agent again as a new instance.
		testing.expect(t, sqlite.exec(&h.db, "UPDATE task_chain_members SET agent_instance_id='inst_old' WHERE agent_instance_id='inst_fixed';"))
		testing.expect(t, sqlite.exec(&h.db, "UPDATE chat_conversations SET agent_instance_id='inst_old' WHERE agent_instance_id='inst_fixed';"))
		testing.expect(t, sqlite.exec(&h.db, "DELETE FROM agent_instance_external WHERE agent_instance_id='inst_fixed';"))
		testing.expect(t, sqlite.exec(&h.db, "DELETE FROM agent_instances WHERE agent_instance_id='inst_fixed';"))
		_, ok, err = attach_external_instance(&h.service, start_test_auth(), external_test_input())
		testing.expect(t, ok, err.message)
		testing.expect_value(t, len(h.commands), 0)
	})
}

@(test)
test_external_liveness_is_never_probed :: proc(t: ^testing.T) {
	// No fixture, no registry, no bridge: an external answer must not need one.
	service := Agent_Service{}
	inst := domain.Agent_Instance{agent_instance_id = "inst_x", runtime_status = domain.RUNTIME_STATUS_EXTERNAL, bridge_id = ""}
	fact := agent_liveness(&service, inst)
	testing.expect_value(t, fact.state, Agent_Liveness_State.Unknown)
	testing.expect_value(t, fact.reason, Agent_Liveness_Reason.external_runtime)
	fact = agent_liveness(&service, inst, force_probe = true)
	testing.expect_value(t, fact.reason, Agent_Liveness_Reason.external_runtime)
	// A row that names a bridge is not external, whatever its status says.
	inst.bridge_id = "brg"
	testing.expect(t, !domain.agent_instance_is_external(inst))
}
