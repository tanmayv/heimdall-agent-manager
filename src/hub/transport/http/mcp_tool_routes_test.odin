#+feature dynamic-literals
package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import mcp "odin_test:hub/service/mcp"

// Every operation a group tool names is a real operation with its own
// permission, still callable by its own name, and no longer listed twice.
@(test)
test_mcp_tool_groups_route_to_their_operations :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	listed := make(map[string]bool)
	for tool in mcp_argument_tools(t) do listed[tool.name] = true
	everything := mcp.supported_scope_string()
	for group in mcp.TOOL_GROUPS {
		testing.expectf(t, listed[group.name], "%s is listed", group.name)
		for operation in group.operations {
			args := json.Object{group.selector = json.String(operation.value), "request_id" = json.String("r")}
			if operation.id_field != "" {
				args["id"] = json.String(strings.concatenate({operation.id_prefix, "a"}))
			}
			tool, arguments, refusal := mcp_tool_route(group.name, args)
			testing.expect_value(t, refusal, "")
			testing.expect_value(t, tool, operation.tool)
			obj, _ := arguments.(json.Object)
			_, selector_left := obj[group.selector];testing.expectf(t, !selector_left, "%s keeps %s", tool, group.selector)
			if operation.id_field != "" {_, renamed := obj[operation.id_field];testing.expectf(t, renamed, "%s gets %s", tool, operation.id_field)}
			testing.expectf(t, !listed[operation.tool], "%s is listed under its group only", operation.tool)
			testing.expectf(t, mcp.scope_allows_tool(everything, operation.tool), "%s has a permission", operation.tool)
			same, _, _ := mcp_tool_route(operation.tool, args)
			testing.expect_value(t, same, operation.tool)
		}
	}
	tool, _, _ := mcp_tool_route("fleet.read", json.Object{"bridge_id" = json.String("brg_a"), "application_id" = json.String("fleet_apply_a")})
	testing.expect_value(t, tool, "fleet.status")
	tool, _, _ = mcp_tool_route("chains.create", json.Object{"title" = json.String("t"), "runner" = json.String("external")})
	testing.expect_value(t, tool, mcp.WORK_CHAIN_CREATE)
	tool, _, _ = mcp_tool_route("chains.create", json.Object{"title" = json.String("t")})
	testing.expect_value(t, tool, "chains.create")
}

// A group is listed for a connection that may do any of it; chains.create needs
// runtime control for a bridge coordinator, claims and task write for oneself.
@(test)
test_mcp_group_listing_follows_permissions :: proc(t: ^testing.T) {
	testing.expect(t, mcp.scope_lists_tool("mcp:chains mcp:projects:write", "records.archive"))
	testing.expect(t, !mcp.scope_lists_tool("mcp:chains mcp:projects:write", "records.delete"))
	testing.expect(t, !mcp.scope_allows_tool("mcp:chains mcp:projects:write", "agents.archive"), "listing the group grants no other operation")
	external := "mcp:chains mcp:tasks:write mcp:claims"
	testing.expect(t, mcp.scope_lists_tool(external, "chains.create") && mcp.scope_allows_tool(external, mcp.WORK_CHAIN_CREATE))
	testing.expect(t, !mcp.scope_allows_tool(external, "chains.create"), "a bridge coordinator still needs runtime control")
	testing.expect(t, !mcp.scope_lists_tool("mcp:chains mcp:claims", "chains.create"))
}
