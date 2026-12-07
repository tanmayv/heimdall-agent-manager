package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import mcp "odin_test:hub/service/mcp"

// REQ-PG-5 over MCP: instances.create/reconfigure, chains.create and
// chains.configure take provider_group_id (+ strategy) in place of
// provider/provider_profile/model; the plain shape keeps working unchanged.

@(private = "file")
pga_obj :: proc(pairs: ..string) -> json.Object {
	o := make(json.Object, context.temp_allocator)
	for i := 0; i + 1 < len(pairs); i += 2 do o[pairs[i]] = json.String(pairs[i + 1])
	return o
}

@(private = "file")
REV :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

@(test)
test_mcp_runtime_arguments_accept_provider_groups :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	grouped := pga_obj("request_id", "r1", "expected_revision", REV, "agent_id", "agt_a", "chain_id", "chain_a", "bridge_id", "brg_a", "project_id", "", "provider_group_id", "pg_a", "provider_group_strategy", "lru")
	a, ok := mcp_arguments("instances.create", grouped)
	testing.expectf(t, ok, "grouped create: %s", a.refusal)
	testing.expect_value(t, a.runtime.provider_group_id, "pg_a")
	testing.expect_value(t, a.runtime.provider_group_strategy, "lru")
	testing.expect(t, a.runtime.has_provider_group)
	plain := pga_obj("request_id", "r1", "expected_revision", REV, "agent_id", "agt_a", "chain_id", "chain_a", "bridge_id", "brg_a", "project_id", "", "provider", "codex", "provider_profile", "codex", "model", "m")
	p, plain_ok := mcp_arguments("instances.create", plain)
	testing.expectf(t, plain_ok && !p.runtime.has_provider_group, "plain create: %s", p.refusal)
	// Without a group, provider/provider_profile/model stay required.
	no_runtime := pga_obj("request_id", "r1", "expected_revision", REV, "agent_id", "agt_a", "chain_id", "chain_a", "bridge_id", "brg_a", "project_id", "")
	_, refused := mcp_arguments("instances.create", no_runtime)
	testing.expect(t, !refused)
	for bad in ([][2]string{{"provider_group_id", "grp_a"}, {"provider_group_strategy", "random"}}) {
		o := pga_obj("request_id", "r1", "expected_revision", REV, "agent_id", "agt_a", "chain_id", "chain_a", "bridge_id", "brg_a", "project_id", "", "provider_group_id", "pg_a")
		o[bad[0]] = json.String(bad[1])
		r, accepted := mcp_arguments("instances.create", o)
		testing.expectf(t, !accepted && r.refusal == strings.concatenate({"invalid_arguments: ", bad[0], " is invalid"}, context.temp_allocator), "%s: %s", bad[0], r.refusal)
	}
	strategy_only := pga_obj("request_id", "r1", "expected_revision", REV, "agent_id", "agt_a", "chain_id", "chain_a", "bridge_id", "brg_a", "project_id", "", "provider", "codex", "provider_profile", "codex", "model", "m", "provider_group_strategy", "lru")
	r, accepted := mcp_arguments("instances.create", strategy_only)
	testing.expectf(t, !accepted && r.refusal == "invalid_arguments: provider_group_id is required", "strategy only: %s", r.refusal)
	// Reconfigure: "" is accepted and means "move off the group".
	off := pga_obj("request_id", "r2", "expected_revision", REV, "agent_instance_id", "inst_a", "bridge_id", "brg_a", "project_id", "", "provider", "codex", "provider_profile", "codex", "model", "m", "provider_group_id", "")
	o2, off_ok := mcp_arguments("instances.reconfigure", off)
	testing.expectf(t, off_ok && o2.runtime.has_provider_group && o2.runtime.provider_group_id == "", "off: %s", o2.refusal)
	onto := pga_obj("request_id", "r2", "expected_revision", REV, "agent_instance_id", "inst_a", "bridge_id", "brg_a", "project_id", "", "provider_group_id", "pg_b")
	o3, onto_ok := mcp_arguments("instances.reconfigure", onto)
	testing.expectf(t, onto_ok && o3.runtime.provider_group_id == "pg_b", "onto: %s", o3.refusal)
	// The group changes the idempotency digest; the plain call's is unchanged.
	testing.expect(t, mcp.runtime_write_digest(a.runtime) != mcp.runtime_write_digest(p.runtime))
}

@(test)
test_mcp_chain_arguments_accept_provider_groups :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	create := pga_obj("title", "T", "coordinator_agent_id", "agt_a", "bridge_id", "brg_a", "provider_group_id", "pg_a", "provider_group_strategy", "ordered")
	c, ok := mcp_arguments("chains.create", create)
	testing.expectf(t, ok && c.provider_group_id == "pg_a" && c.provider_group_strategy == "ordered", "chains.create: %s", c.refusal)
	create["provider_group_id"] = json.String("nope")
	_, bad_ok := mcp_arguments("chains.create", create)
	testing.expect(t, !bad_ok)
	configure := pga_obj("chain_id", "chain_a", "request_id", "r3", "expected_revision", REV, "action", "fleet", "agent_id", "agt_a", "bridge_id", "brg_a", "provider_group_id", "pg_a", "provider_group_strategy", "mru")
	f, fok := mcp_arguments("chains.configure", configure)
	testing.expectf(t, fok, "chains.configure: %s", f.refusal)
	testing.expect_value(t, f.task_write.provider_group_id, "pg_a")
	testing.expect_value(t, f.task_write.provider_group_strategy, "mru")
	testing.expect(t, mcp.task_argument_present(f.task_write, "provider_group_id"))
}
