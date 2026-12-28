package http

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import "core:time"
import domain "odin_test:hub/domain"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

// work.start and work.finish (docs/plans/mcp-work-recording.md), scope mcp:claims.
// work.start request_id, kind, label, conversation_url, and task_id [take_over, agent_instance_id] or title and goal [agent_id, user_review, chain_id or project_id].
// chains.create with runner external: request_id, kind, label, conversation_url, title [description, project_id].
// work.finish request_id, task_id, agent_instance_id, outcome, summary [checked, not_checked, links, requirements_revision].
// The plaintext is checked here, then sealed by the device or hosted keyring
// before the Hub stores it; a reused request_id replays first.
mcp_work_arguments :: proc(tool: string, value: json.Value) -> (mcp.Control_Arguments, bool) {
	obj, typed := mcp_arguments_object(value);if !typed do return mcp_not_object()
	args: mcp.Control_Arguments;a := &args.work
	allowed, required: []string
	_, existing := obj["task_id"]
	if tool == "work.finish" {
		allowed = []string{"request_id", "task_id", "outcome", "summary", "checked", "not_checked", "links", "requirements_revision", "agent_instance_id"}
		// One connection serves many conversations, so the connection alone
		// cannot say which of its sessions is finishing (N3): it names the session.
		required = []string{"request_id", "task_id", "agent_instance_id", "outcome", "summary"}
	} else if tool == mcp.WORK_CHAIN_CREATE {
		allowed = []string{"request_id", "kind", "label", "conversation_url", "title", "description", "project_id"}
		required = []string{"title", "request_id", "kind", "label", "conversation_url"}
	} else {
		allowed = []string{"request_id", "kind", "label", "conversation_url", "task_id", "title", "goal", "agent_id", "user_review", "agent_instance_id", "take_over", "chain_id", "project_id"}
		required = []string{"request_id", "kind", "label", "conversation_url", "title", "goal"}
		if existing do required = []string{"request_id", "kind", "label", "conversation_url", "task_id"}
	}
	a.fields = make(json.Object, context.temp_allocator)
	summary, checked, not_checked: string
	links := make([dynamic]string, context.temp_allocator)
	for key, v in obj {
		known := false;for k in allowed do if k == key do known = true
		if !known do return mcp_extra_field(key)
		if key == "user_review" {
			b, ok := v.(json.Boolean);if !ok do return mcp_bad_field(key)
			a.user_review = bool(b);continue
		}
		if key == "take_over" {
			b, ok := v.(json.Boolean);if !ok do return mcp_bad_field(key)
			a.take_over = bool(b);continue
		}
		if key == "requirements_revision" {
			n, ok := v.(json.Integer);if !ok || n < 1 || n > 2147483647 do return mcp_bad_field(key)
			a.requirements_revision = i64(n);continue
		}
		if key == "links" {
			rows, ok := v.(json.Array);if !ok || len(rows) > mcp.WORK_LINKS_MAX do return mcp_bad_field(key)
			for row in rows {
				link, is_text := row.(json.String)
				if !is_text || len(link) > mcp.WORK_LINK_BYTES_MAX || !domain.external_url_valid(string(link)) do return mcp_bad_field(key)
				append(&links, string(link))
			}
			continue
		}
		text, ok := v.(json.String);if !ok do return mcp_bad_field(key)
		s := string(text);filled := strings.trim_space(s) != ""
		switch key {
		case "request_id": if len(s) < 1 || len(s) > 128 || !vault.valid_id_value(s) do return mcp_bad_field(key);a.request_id = s
		case "task_id": if !mcp_runtime_id(s, "task_") do return mcp_bad_field(key);a.task_id = s
		case "chain_id": if !mcp.control_id_ok(s) do return mcp_bad_field(key);a.chain_id = s
		case "project_id": if !mcp_runtime_id(s, "proj_") do return mcp_bad_field(key);a.project_id = s
		// Sealed as the goal: that is the long text field of this seal.
		case "description": if len(s) > 20000 do return mcp_bad_field(key);if filled do a.fields["goal"] = json.String(s)
		case "agent_id": if !mcp_runtime_id(s, "agt_") do return mcp_bad_field(key);a.agent_id = s
		case "agent_instance_id": if !mcp_runtime_id(s, "inst_") do return mcp_bad_field(key);a.agent_instance_id = s
		case "kind": if !domain.external_kind_valid(s) do return mcp_bad_field(key);a.kind = s
		case "outcome": if s != mcp.WORK_DONE && s != mcp.WORK_STOPPED && s != mcp.WORK_FAILED && s != mcp.WORK_HANDOFF do return mcp_bad_field(key);a.outcome = s
		case "label": if !domain.external_label_valid(s) do return mcp_bad_field(key);a.fields[key] = json.String(s)
		case "conversation_url": if !domain.external_url_valid(s) do return mcp_bad_field(key);a.fields[key] = json.String(s)
		case "title": if !filled || len(s) > 500 do return mcp_bad_field(key);a.fields[key] = json.String(s)
		case "goal": if !filled || len(s) > 4000 do return mcp_bad_field(key);a.fields[key] = json.String(s)
		case "summary": if !filled || len(s) > mcp.WORK_SUMMARY_MAX do return mcp_bad_field(key);summary = s
		case "checked": if len(s) > mcp.WORK_CHECK_MAX do return mcp_bad_field(key);checked = s
		case "not_checked": if len(s) > mcp.WORK_CHECK_MAX do return mcp_bad_field(key);not_checked = s
		}
	}
	for field in required do if _, present := obj[field]; !present do return mcp_need_field(obj, field)
	if a.agent_instance_id != "" && !existing do return mcp_need_field(obj, "task_id")
	if a.take_over && !existing do return mcp_need_field(obj, "task_id")
	// Resuming a session and taking over from one are different requests.
	if a.take_over && a.agent_instance_id != "" do return mcp_extra_field("agent_instance_id")
	// An existing task keeps its own title, goal, assignee and reviewers.
	if tool == "work.start" && existing do for key in ([]string{"title", "goal", "agent_id", "user_review", "chain_id", "project_id"}) do if _, sent := obj[key]; sent do return mcp_extra_field(key)
	// The chain already has its project.
	if a.chain_id != "" && a.project_id != "" do return mcp_extra_field("project_id")
	if tool == "work.finish" do a.fields["summary"] = json.String(mcp.work_report(a.outcome, summary, checked, not_checked, links[:]))
	return args, true
}

mcp_work_call :: proc(h: ^MCP_Control_Handlers, id: json.Value, raw: string, view: mcp.Access_View, tool: string, a: mcp.Work_Arguments, handle: mcp.Request_Handle, started: time.Tick) -> Response {
	if h.work == nil do return mcp_tool_result(id, "request_failed", true)
	digest := mcp.work_digest(tool, a);args := a;args.fields = nil
	prior, prior_code := h.work(h.create_ctx, raw, view, {tool = tool, digest = digest, args = args, replay_only = true})
	if prior_code == "invalid_token" do return mcp_unauthorized(h)
	if prior_code == "" do return mcp_tool_result(id, prior, false)
	if prior_code != "receipt_missing" do return mcp_tool_error(id, tool, prior_code)
	op := mcp.Control_Transform{tool = mcp.work_seal_tool(tool), resource_fields = a.fields};sealing: mcp.Delegation_Result
	if view.mode == "hosted" {sealing = mcp.hosted_with_access(h.delegation.service, h.delegation.grant_directory, raw, view.client, mcp.control_hosted_transform, &op)} else {sealing = mcp_device_transform(h, view, &op, handle, started)}
	defer if sealing.response != "" do crypto.zero_explicit(raw_data(sealing.response), len(sealing.response))
	if sealing.error == "invalid_token" do return mcp_unauthorized(h)
	if sealing.error != "" do return mcp_tool_result(id, sealing.error, true)
	value, err := json.parse_string(sealing.response, parse_integers = true, allocator = context.temp_allocator)
	// Exactly the sent fields, each a vault envelope of this grant's vault and epoch.
	sealed, typed := value.(json.Object);if err != nil || !typed || !mcp_task_sealed_fields(view, a.fields, sealed) do return mcp_tool_result(id, "decryption_unavailable", true)
	if time.tick_since(started) >= 30 * time.Second || mcp.request_cancelled(&h.requests, handle) do return mcp_tool_result(id, "cancelled", true)
	result, code := h.work(h.create_ctx, raw, view, {tool = tool, digest = digest, args = args, sealed = sealed})
	if code == "invalid_token" do return mcp_unauthorized(h)
	if code != "" do return mcp_tool_error(id, tool, code)
	return mcp_tool_result(id, result, false)
}
