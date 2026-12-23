package content

import "core:fmt"
import "core:os"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import platform "odin_test:hub/platform"

// An external agent pulls its inbox: a message to it is saved and waits, and
// is never reported as accepted or as a bridge failure (docs/plans/external-agents.md X5).
@(test)
test_external_agent_message_is_saved_for_pull :: proc(t: ^testing.T) {
	inst := domain.Agent_Instance{agent_instance_id = "inst_x", runtime_status = domain.RUNTIME_STATUS_EXTERNAL}
	got := message_delivery_for(inst, true, true, {})
	testing.expect_value(t, got.state, Message_Delivery_State.Pending)
	testing.expect_value(t, got.reason, contracts.MESSAGE_DELIVERY_REASON_EXTERNAL_PULL)
	got = message_delivery_for(inst, true, false, domain.Domain_Error{code = .Bridge_Offline})
	testing.expect_value(t, got.reason, contracts.MESSAGE_DELIVERY_REASON_EXTERNAL_PULL)
	// A bridge row that is merely stopped keeps its old answer.
	inst.runtime_status, inst.bridge_id = "stopped", "brg"
	got = message_delivery_for(inst, true, false, {})
	testing.expect_value(t, got.reason, contracts.MESSAGE_DELIVERY_REASON_AGENT_NOT_RUNNING)
}

// A detached external session never pulls again, so its inbox does not read
// as waiting for a pull.
@(test)
test_detached_external_agent_message_reads_not_running :: proc(t: ^testing.T) {
	inst := domain.Agent_Instance{agent_instance_id = "inst_x", runtime_status = domain.RUNTIME_STATUS_EXTERNAL, stopped_at = "2026-12-19T00:00:00Z"}
	got := message_delivery_for(inst, true, true, {})
	testing.expect_value(t, got.state, Message_Delivery_State.Pending)
	testing.expect_value(t, got.reason, contracts.MESSAGE_DELIVERY_REASON_AGENT_NOT_RUNNING)
}

// inbox.send writes as an external agent only: a bridge agent, another
// owner's agent and an instance token are refused before anything is stored.
@(test)
test_send_external_agent_message_refuses_bridge_agents :: proc(t: ^testing.T) {
	path := fmt.tprintf("%s/.cache/heimdall-tests/external_send_%d.db", os.get_env("HOME", context.temp_allocator), os.get_pid())
	os.remove(path)
	defer os.remove(path)
	conn, opened, _ := sqlite.open(path)
	if !testing.expect(t, opened, "db open") do return
	defer sqlite.close(&conn)
	migrated, _ := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, "migrations") do return
	agent_impl := sqlite.Agent_Repo_SQLite{conn = &conn}
	content_impl := sqlite.Content_Repo_SQLite{conn = &conn}
	agents := sqlite.new_agent_repository(&agent_impl, &conn)
	repo := sqlite.new_content_repository(&content_impl, &conn)
	clock := platform.real_clock();ids := platform.real_id_generator()
	svc := new_content_service(&repo, &agents, nil, nil, nil, &clock, &ids)
	_, saved, _ := iface.agent_save_instance(&agents, domain.Agent_Instance{agent_instance_id = "inst_bridge", owner_user_id = "u_ext", bridge_id = "brg_x", runtime_status = "running"})
	if !testing.expect(t, saved, "save instance") do return
	owner := contracts.Auth_Context{kind = .Internal_User, user_id = "u_ext"}
	_, ok, err := send_external_agent_message(&svc, owner, "inst_bridge", {body = "hi"}, "msg_ext_1")
	testing.expect(t, !ok && err.code == .Not_Found, "a bridge agent is not an external agent")
	other := contracts.Auth_Context{kind = .Internal_User, user_id = "u_other"}
	_, ok, err = send_external_agent_message(&svc, other, "inst_bridge", {body = "hi"}, "msg_ext_2")
	testing.expect(t, !ok && err.code == .Not_Found, "another owner")
	token := contracts.Auth_Context{kind = .Instance_Token, user_id = "u_ext", agent_instance_id = "inst_bridge"}
	_, ok, err = send_external_agent_message(&svc, token, "inst_bridge", {body = "hi"}, "msg_ext_3")
	testing.expect(t, !ok && err.code == .Forbidden, "an instance token")
	_, found, _ := iface.content_get_message(&repo, "msg_ext_1")
	testing.expect(t, !found, "nothing stored")
}
