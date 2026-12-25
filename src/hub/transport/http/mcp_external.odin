package http

import "core:crypto"
import "core:encoding/json"
import "core:time"
import domain "odin_test:hub/domain"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

// External agents (docs/plans/external-agents.md 6.3), scope mcp:claims.
// instances.attach_external request_id, agent_id, chain_id, kind, label, conversation_url [member_role, project_id];
// member_role coordinator takes no agent_id.
// instances.update_external request_id, agent_instance_id, expected_revision, label, conversation_url.
// instances.detach_external request_id, agent_instance_id, expected_revision [reason].
// The plaintext label and link are checked here, then sealed by the device or
// hosted keyring before the Hub stores them; a reused request_id replays first.
mcp_external_arguments :: proc(tool: string, value: json.Value) -> (mcp.Control_Arguments, bool) {
	obj, typed := mcp_arguments_object(value);if !typed do return mcp_not_object()
	args: mcp.Control_Arguments;a := &args.external
	allowed, required: []string
	switch tool {
	case "instances.attach_external":
		allowed = []string{"request_id", "agent_id", "chain_id", "kind", "label", "conversation_url", "member_role", "project_id"}
		required = []string{"request_id", "agent_id", "chain_id", "kind", "label", "conversation_url"}
	case "instances.update_external":
		allowed = []string{"request_id", "agent_instance_id", "expected_revision", "label", "conversation_url"}
		required = allowed
	case "instances.detach_external":
		allowed = []string{"request_id", "agent_instance_id", "expected_revision", "reason"}
		required = []string{"request_id", "agent_instance_id", "expected_revision"}
	case "instances.get_external":
		allowed = []string{"agent_instance_id"}
		required = allowed
	case: return {refusal = "unknown_tool"}, false
	}
	for key, v in obj {
		known := false;for k in allowed do if k == key do known = true
		if !known do return mcp_extra_field(key)
		if key == "expected_revision" {
			n, ok := v.(json.Integer);if !ok || n < 1 || n > 2147483647 do return mcp_bad_field(key)
			a.expected_revision = int(n);continue
		}
		text, ok := v.(json.String);if !ok do return mcp_bad_field(key)
		s := string(text)
		switch key {
		case "request_id": if len(s) < 1 || len(s) > 128 || !vault.valid_id_value(s) do return mcp_bad_field(key);a.request_id = s
		case "agent_id": if !mcp_runtime_id(s, "agt_") do return mcp_bad_field(key);a.agent_id = s
		case "agent_instance_id": if !mcp_runtime_id(s, "inst_") do return mcp_bad_field(key);a.agent_instance_id = s
		case "chain_id": if !mcp.control_id_ok(s) do return mcp_bad_field(key);a.chain_id = s
		case "project_id": if !mcp_runtime_id(s, "proj_") do return mcp_bad_field(key);a.project_id = s
		case "kind": if !domain.external_kind_valid(s) do return mcp_bad_field(key);a.kind = s
		case "member_role": if s != "worker" && s != "reviewer" && s != "coordinator" do return mcp_bad_field(key);a.member_role = s
		// A caller detaches only for itself; takeover and revocation are the Hub's.
		case "reason": if s != domain.EXTERNAL_DETACH_CLIENT && s != domain.EXTERNAL_DETACH_USER do return mcp_bad_field(key);a.reason = s
		case "label":
			if !domain.external_label_valid(s) do return mcp_bad_field(key)
			if a.fields == nil do a.fields = make(json.Object, context.temp_allocator)
			a.fields[key] = json.String(s)
		case "conversation_url":
			if !domain.external_url_valid(s) do return mcp_bad_field(key)
			if a.fields == nil do a.fields = make(json.Object, context.temp_allocator)
			a.fields[key] = json.String(s)
		}
	}
	// A coordinator session is always the owner's "External coordinator".
	if a.member_role == "coordinator" && a.agent_id != "" do return mcp_extra_field("agent_id")
	for field in required do if _, present := obj[field]; !present && !(field == "agent_id" && a.member_role == "coordinator") do return mcp_need_field(obj, field)
	if tool == "instances.detach_external" && a.reason == "" do a.reason = domain.EXTERNAL_DETACH_CLIENT
	return args, true
}

mcp_external_call :: proc(h: ^MCP_Control_Handlers, id: json.Value, raw: string, view: mcp.Access_View, tool: string, a: mcp.External_Arguments, handle: mcp.Request_Handle, started: time.Tick) -> Response {
	if h.mutate_external == nil do return mcp_tool_result(id, "request_failed", true)
	if !mcp.external_write(tool) {
		result, code := h.mutate_external(h.create_ctx, raw, view, {tool = tool, args = a})
		if code == "invalid_token" do return mcp_unauthorized(h)
		if code != "" do return mcp_tool_error(id, tool, code)
		return mcp_tool_result(id, result, false)
	}
	digest := mcp.external_write_digest(tool, a);args := a;args.fields = nil
	prior, prior_code := h.mutate_external(h.create_ctx, raw, view, {tool = tool, digest = digest, args = args, replay_only = true})
	if prior_code == "invalid_token" do return mcp_unauthorized(h)
	if prior_code == "" do return mcp_tool_result(id, prior, false)
	if prior_code != "receipt_missing" do return mcp_tool_error(id, tool, prior_code)
	sealed: json.Object
	if len(a.fields) > 0 {
		op := mcp.Control_Transform{tool = tool, resource_fields = a.fields};result: mcp.Delegation_Result
		if view.mode == "hosted" {result = mcp.hosted_with_access(h.delegation.service, h.delegation.grant_directory, raw, view.client, mcp.control_hosted_transform, &op)} else {result = mcp_device_transform(h, view, &op, handle, started)}
		defer if result.response != "" do crypto.zero_explicit(raw_data(result.response), len(result.response))
		if result.error == "invalid_token" do return mcp_unauthorized(h)
		if result.error != "" do return mcp_tool_result(id, result.error, true)
		value, err := json.parse_string(result.response, parse_integers = true, allocator = context.temp_allocator)
		// Exactly the sent fields, each a vault envelope of this grant's vault and epoch.
		obj, typed := value.(json.Object);if err != nil || !typed || !mcp_task_sealed_fields(view, a.fields, obj) do return mcp_tool_result(id, "decryption_unavailable", true)
		sealed = obj
	}
	if time.tick_since(started) >= 30 * time.Second || mcp.request_cancelled(&h.requests, handle) do return mcp_tool_result(id, "cancelled", true)
	result, code := h.mutate_external(h.create_ctx, raw, view, {tool = tool, digest = digest, args = args, sealed = sealed})
	if code == "invalid_token" do return mcp_unauthorized(h)
	if code != "" do return mcp_tool_error(id, tool, code)
	return mcp_tool_result(id, result, false)
}
