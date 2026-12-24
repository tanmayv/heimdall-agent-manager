package agent

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// The sandbox launcher only wraps PTY. ACP that is merely the catalog default
// gives way to PTY for a sandboxed instance, and still applies outside the
// sandbox and to the chain's coordinator; an explicit ACP choice stands (the
// bridge refuses it, fail closed).
sandbox_transport_scenario :: proc(t: ^testing.T, h: ^Start_Test) {
	start_test_sql(t, h, `UPDATE bridges SET capabilities_json='{"features":["acp_runtime_v1","sandbox.podman"]}'; UPDATE agent_instances SET chain_id='chain_sbx', run_count=0;`)
	_, err := iface.bridge_provider_status_upsert(&h.pr, {bridge_id = "brg", provider = "codex", binary_path = "/bin/codex", state = "present", checked_at = START_TEST_NOW, acp_adapter_json = `{"installed":true,"state":"ready","version":"0.162.0","runtime_kind":"system","checked_at":"now"}`})
	testing.expect_value(t, err.code, domain.Error_Code.None)
	chain := domain.Task_Chain{chain_id = "chain_sbx", owner_user_id = "owner", title = "Sandbox", publish_state = .Published, status = .Active, kind = domain.CHAIN_KIND_MIXED_WORK, defaults_json = "{}", published_at = START_TEST_NOW, execution_mode = domain.EXECUTION_MODE_SANDBOX, created_at = START_TEST_NOW, updated_at = START_TEST_NOW}
	_, saved, serr := iface.taskchain_save_chain(&h.tr, chain)
	if !testing.expect(t, saved, serr.message) do return

	freeze :: proc(t: ^testing.T, h: ^Start_Test, override := "") -> string {
		inst := start_test_row(t, h)
		inst.runtime_transport_override = override
		testing.expect_value(t, freeze_runtime_transport(&h.service, &inst).code, domain.Error_Code.None)
		return inst.runtime_transport
	}
	testing.expect_value(t, freeze(t, h), "pty")
	testing.expect_value(t, freeze(t, h, "acp"), "acp")

	// A real launch of the sandboxed instance freezes PTY too.
	ticket, berr := start_begin(&h.service, start_test_auth(), "inst", {reason = .User_Start, ref = "sbx"})
	if testing.expect(t, berr.code == .None, berr.message) {
		testing.expect_value(t, ticket.instance.runtime_transport, "pty")
		start_ticket_destroy(&ticket)
	}

	chain.execution_mode = domain.EXECUTION_MODE_HOST
	_, saved, serr = iface.taskchain_save_chain(&h.tr, chain)
	testing.expect(t, saved, serr.message)
	testing.expect_value(t, freeze(t, h), "acp")
	chain.execution_mode = domain.EXECUTION_MODE_SANDBOX
	chain.coordinator_agent_instance_id = "inst"
	_, saved, serr = iface.taskchain_save_chain(&h.tr, chain)
	testing.expect(t, saved, serr.message)
	testing.expect_value(t, freeze(t, h), "acp")
}

@(test)
test_sandboxed_launch_keeps_pty_when_acp_is_only_the_default :: proc(t: ^testing.T) {start_test_run(t, sandbox_transport_scenario)}
