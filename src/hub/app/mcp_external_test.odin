#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import mcp "odin_test:hub/service/mcp"
import http "odin_test:hub/transport/http"

// MCP instances.attach_external / update_external / detach_external against a
// real database, with a grant holding mcp:claims (docs/plans/external-agents.md
// 6.3). Label and link are sealed through the hosted relay before storage;
// request_ids replay; refusals are fixed codes.
@(test)
test_mcp_external_attach_update_detach :: proc(t: ^testing.T) {
	mcp_task_test_fixture(t, #load("../../../tests/fixtures/mcp_external_v2.json", string), true, external = true)
}

mcp_external_test :: proc(t: ^testing.T, g: ^App_Graph, h: ^http.MCP_Control_Handlers, headers: []contracts.HTTP_Header, view: mcp.Access_View, raw: string) {
	owner := view.owner
	g.repos.external_agents = sqlite.new_external_agent_repository(&g.db)
	g.agents.externals = &g.repos.external_agents
	h.mutate_external = mcp_external_write
	call :: proc(h: ^http.MCP_Control_Handlers, headers: []contracts.HTTP_Header, tool: string, args: json.Object) -> http.Response {return mcp_task_test_call(h, headers, tool, args)}

	listed := http.mcp_control_handler(h, {method = "POST", path = "/api/v1/mcp", headers = headers, body = strings.clone(`{"jsonrpc":"2.0","id":71,"method":"tools/list"}`, context.temp_allocator)})
	for tool in ([]string{"instances.attach_external", "instances.update_external", "instances.detach_external"}) do testing.expect(t, strings.contains(listed.body, strings.concatenate({`"`, tool, `"`}, context.temp_allocator)), tool)

	attach := json.Object{"request_id" = json.String("attach_1"), "agent_id" = json.String("agt_placement"), "chain_id" = json.String("chain_comment"),
		"kind" = json.String("claude_cloud"), "label" = json.String("Private cloud label"), "conversation_url" = json.String("https://claude.ai/code/session_private")}
	// Arguments are checked before anything is sealed.
	bad := json.Object{}
	for k, v in attach do bad[k] = v
	bad["conversation_url"] = json.String("http://claude.ai/x")
	refused := call(h, headers, "instances.attach_external", bad)
	testing.expectf(t, strings.contains(refused.body, "conversation_url"), "bad link refused: %s", refused.body)
	bad["conversation_url"] = attach["conversation_url"];bad["member_role"] = json.String("coordinator")
	refused = call(h, headers, "instances.attach_external", bad)
	testing.expectf(t, strings.contains(refused.body, "member_role"), "coordinator refused: %s", refused.body)

	created := call(h, headers, "instances.attach_external", attach)
	testing.expectf(t, !strings.contains(created.body, "Private cloud label") && !strings.contains(created.body, "session_private"), "nothing sealed is echoed: %s", created.body)
	first := mcp_task_test_output(t, created);if first == nil do return
	instance_id := string(first["agent_instance_id"].(json.String))
	testing.expect(t, strings.has_prefix(instance_id, "inst_"))
	testing.expect_value(t, first["state"].(json.String), json.String(domain.EXTERNAL_STATE_ATTACHED))
	testing.expect_value(t, first["member_role"].(json.String), json.String("worker"))
	testing.expect_value(t, first["revision"].(json.Integer), json.Integer(1))

	// Stored sealed; bound to this connection; inbox and membership in the same commit.
	row, found, _ := g.repos.external_agents.get(g.repos.external_agents.ctx, owner, instance_id)
	testing.expect(t, found && domain.is_vault_armored(row.label) && domain.is_vault_armored(row.conversation_url))
	testing.expect_value(t, row.mcp_connection_id, view.grant)
	inst, _, _ := iface.agent_get_instance(&g.repos.agents, instance_id)
	testing.expect(t, domain.agent_instance_is_external(inst) && domain.is_vault_armored(inst.display_name))
	_, conv_found, _ := iface.content_conversation_by_instance(&g.repos.content, domain.User_ID(owner), instance_id)
	testing.expect(t, conv_found, "inbox conversation")
	members, _ := iface.taskchain_list_members_by_chain(&g.repos.taskchains, "chain_comment", domain.User_ID(owner))
	member := false;for m in members do if m.agent_instance_id == instance_id && m.role == "worker" do member = true
	testing.expect(t, member, "chain member")

	// Replay and idempotency.
	replay := mcp_task_test_output(t, call(h, headers, "instances.attach_external", attach))
	if replay != nil do testing.expect_value(t, replay["agent_instance_id"].(json.String), json.String(instance_id))
	changed := json.Object{}
	for k, v in attach do changed[k] = v
	changed["label"] = json.String("Other label")
	testing.expect(t, strings.contains(mcp_apps_test_error(t, call(h, headers, "instances.attach_external", changed)), "idempotency_conflict"))
	// One attached instance per agent and chain.
	changed["request_id"] = json.String("attach_2")
	testing.expect(t, strings.contains(mcp_apps_test_error(t, call(h, headers, "instances.attach_external", changed)), "external_already_attached"))

	// Update with a stale revision names the current one; the right one applies.
	update := json.Object{"request_id" = json.String("update_1"), "agent_instance_id" = json.String(instance_id), "expected_revision" = json.Integer(7),
		"label" = json.String("Day two"), "conversation_url" = json.String("https://claude.ai/code/session_two")}
	stale := mcp_apps_test_error(t, call(h, headers, "instances.update_external", update))
	testing.expectf(t, strings.contains(stale, "revision_conflict") && strings.contains(stale, "expected_revision is 1"), "stale: %s", stale)
	update["request_id"] = json.String("update_2");update["expected_revision"] = json.Integer(1)
	updated := mcp_task_test_output(t, call(h, headers, "instances.update_external", update));if updated == nil do return
	testing.expect_value(t, updated["revision"].(json.Integer), json.Integer(2))
	links, _ := g.repos.external_agents.list_links(g.repos.external_agents.ctx, owner, instance_id)
	testing.expect_value(t, len(links), 2)
	if len(links) == 2 do testing.expect_value(t, links[0].changed_by, fmt.tprintf("mcp:%s", view.grant))

	// The plain read carries the revision for the next write, and no sealed text.
	read := call(h, headers, "instances.get_external", json.Object{"agent_instance_id" = json.String(instance_id)})
	testing.expectf(t, !strings.contains(read.body, "vault:v2:") && !strings.contains(read.body, "Day two"), "read seals nothing: %s", read.body)
	got := mcp_task_test_output(t, read)
	if got != nil {
		testing.expect_value(t, got["revision"].(json.Integer), json.Integer(2))
		testing.expect_value(t, got["member_role"].(json.String), json.String("worker"))
	}
	testing.expect(t, strings.contains(mcp_apps_test_error(t, call(h, headers, "instances.get_external", json.Object{"agent_instance_id" = json.String("inst_nobody")})), "not_found"))

	// Lifecycle tools still refuse it; another owner's id is not found.
	missing := json.Object{"request_id" = json.String("update_3"), "agent_instance_id" = json.String("inst_nobody"), "expected_revision" = json.Integer(1),
		"label" = json.String("x"), "conversation_url" = json.String("https://claude.ai/x")}
	testing.expect(t, strings.contains(mcp_apps_test_error(t, call(h, headers, "instances.update_external", missing)), "not_found"))

	// Detach: the Hub's own reasons cannot be claimed; client is the default.
	detach := json.Object{"request_id" = json.String("detach_1"), "agent_instance_id" = json.String(instance_id), "expected_revision" = json.Integer(2), "reason" = json.String("takeover")}
	refused = call(h, headers, "instances.detach_external", detach)
	testing.expectf(t, strings.contains(refused.body, "reason"), "takeover reason refused: %s", refused.body)
	delete_key(&detach, "reason")
	gone := mcp_task_test_output(t, call(h, headers, "instances.detach_external", detach));if gone == nil do return
	testing.expect_value(t, gone["state"].(json.String), json.String(domain.EXTERNAL_STATE_DETACHED))
	testing.expect_value(t, gone["detached_reason"].(json.String), json.String(domain.EXTERNAL_DETACH_CLIENT))
	update["request_id"] = json.String("update_4");update["expected_revision"] = json.Integer(3)
	testing.expect(t, strings.contains(mcp_apps_test_error(t, call(h, headers, "instances.update_external", update)), "external_detached"))
}
