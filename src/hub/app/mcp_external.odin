package app

import "core:encoding/json"
import "core:fmt"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent "odin_test:hub/service/agent"
import mcp "odin_test:hub/service/mcp"
import taskv2 "odin_test:hub/service/taskv2"
import http "odin_test:hub/transport/http"

// MCP instances.attach_external, instances.update_external and
// instances.detach_external (docs/plans/external-agents.md 6.3, scope
// mcp:claims). Every change goes through the agent service as the owner, in
// one unit of work with the request_id receipt: an attach writes the instance,
// its side row, its inbox conversation and its chain membership together or
// not at all, and a reused request_id replays its stored result.

// mcp_external_error is a fixed code for a refusal: never the service's
// message, which may name an agent or chain.
mcp_external_error :: proc(err: domain.Domain_Error) -> string {
	switch err.details_json {
	case domain.EXTERNAL_ERR_ALREADY_ATTACHED: return "conflict: external_already_attached"
	case domain.EXTERNAL_ERR_DETACHED: return "conflict: external_detached"
	case domain.EXTERNAL_ERR_HOLDS_TASK: return "conflict: external_holds_task: close the task with work.finish, which detaches this agent"
	case domain.EXTERNAL_ERR_REVISION: return "revision_conflict"
	case domain.EXTERNAL_ERR_COORDINATOR: return "conflict: coordinator_present: this chain already has a coordinator; an external one must be detached first, by the user or its own session"
	case domain.EXTERNAL_ERR_REF_INVALID: return "invalid_arguments"
	}
	#partial switch err.code {
	case .None: return ""
	case .Not_Found, .Forbidden: return "not_found"
	case .Validation_Failed, .Unprocessable_Entity: return "invalid_arguments"
	case .Conflict: return "conflict"
	}
	return "request_failed"
}

@(private = "file")
mcp_external_receipt :: proc(g: ^App_Graph, view: mcp.Access_View, command: mcp.External_Command) -> (result, code: string, found: bool) {
	digest, _, seen, err := sqlite.mcp_receipt_get(&g.db, view.owner, view.grant, command.tool, command.args.request_id)
	if err.code != .None do return "", "request_failed", true
	if !seen do return "", "", false
	if digest != command.digest do return "", "idempotency_conflict", true
	stored, ok := sqlite.mcp_receipt_result(&g.db, view.owner, view.grant, command.tool, command.args.request_id)
	if !ok || stored == "" do return "", "request_failed", true
	return mcp_replay(command.tool, stored), "", true
}

@(private = "file")
mcp_external_sealed :: proc(sealed: json.Object, key: string) -> string {
	text, _ := sealed[key].(json.String)
	return string(text)
}

@(private = "file")
mcp_external_result :: proc(out: agent.External_Instance) -> mcp.External_Write_Result {
	return {
		agent_instance_id = out.instance.agent_instance_id, agent_id = out.instance.agent_id, chain_id = out.instance.chain_id,
		conversation_id = out.instance.conversation_id, kind = out.external.kind, state = out.external.state,
		detached_reason = out.external.detached_reason, revision = out.external.revision,
		last_seen_at = out.external.last_seen_at, updated_at = out.external.updated_at,
	}
}

// instances.get_external: plain fields only, so nothing needs a decrypting party.
@(private = "file")
mcp_external_read :: proc(g: ^App_Graph, view: mcp.Access_View, instance_id: string) -> (string, string) {
	out, found, err := agent.get_external_instance(&g.agents, mcp.control_auth(view.owner), instance_id)
	if !found {
		if err.code == .None || err.code == .Not_Found || err.code == .Forbidden do return "", "not_found"
		return "", "request_failed"
	}
	defer domain.agent_instance_destroy(&out.instance)
	result := mcp_external_result(out)
	// The role is the chain membership's, not the side row's.
	if members, merr := iface.taskchain_list_members_by_chain(&g.repos.taskchains, domain.Task_Chain_ID(out.instance.chain_id), domain.User_ID(view.owner)); merr.code == .None {
		for m in members do if m.agent_instance_id == instance_id do result.member_role = m.role
	}
	encoded, merr := json.marshal(result, allocator = context.temp_allocator);if merr != nil do return "", "request_failed"
	return string(encoded), ""
}

mcp_external_write :: proc(ctx: rawptr, raw: string, view: mcp.Access_View, command: mcp.External_Command) -> (string, string) {
	g := (^App_Graph)(ctx);a := command.args
	uow, begun, err := iface.unit_of_work_begin(&g.uow_factory);if !begun || err.code != .None do return "", "request_failed"
	finished := false;defer if !finished do iface.unit_of_work_rollback(&uow)
	if code := mcp_task_write_check(g, raw, view, command.tool);code != "" do return "", code
	if command.tool == "instances.get_external" do return mcp_external_read(g, view, a.agent_instance_id)
	if stored, code, found := mcp_external_receipt(g, view, command);found do return stored, code
	if command.replay_only do return "", "receipt_missing"
	principal := mcp.control_auth(view.owner)
	out: agent.External_Instance
	ok: bool
	werr: domain.Domain_Error
	member_role := a.member_role
	switch command.tool {
	case "instances.attach_external":
		if member_role == "" do member_role = "worker"
		if code := mcp_external_project(g, view.owner, a.project_id);code != "" do return "", code
		agent_id := a.agent_id
		if member_role == "coordinator" {
			code: string
			agent_id, code = mcp_coordinator_agent(g, principal);if code != "" do return "", code
		}
		out, ok, werr = agent.attach_external_instance(&g.agents, principal, {
			agent_id = agent_id, chain_id = a.chain_id, project_id = domain.Project_ID(a.project_id), kind = a.kind, member_role = member_role,
			label = mcp_external_sealed(command.sealed, "label"), conversation_url = mcp_external_sealed(command.sealed, "conversation_url"),
			mcp_connection_id = view.grant,
		})
	case "instances.update_external":
		out, ok, werr = agent.update_external_instance(&g.agents, principal, a.agent_instance_id, {
			expected_revision = a.expected_revision,
			label = mcp_external_sealed(command.sealed, "label"), conversation_url = mcp_external_sealed(command.sealed, "conversation_url"),
		}, view.grant)
	case "instances.detach_external":
		out, ok, werr = agent.detach_external_instance(&g.agents, principal, a.agent_instance_id, a.expected_revision, a.reason)
	case:
		return "", "unknown_tool"
	}
	if !ok {
		code := mcp_external_error(werr)
		// Name the current revision so the caller can retry without a read
		// tool that would have to open the sealed link.
		if code == "revision_conflict" {
			if current, found, _ := agent.get_external_instance(&g.agents, principal, a.agent_instance_id); found {
				code = fmt.tprintf("revision_conflict: the external agent changed; its current expected_revision is %d", current.external.revision)
				domain.agent_instance_destroy(&current.instance)
			}
		}
		return "", code
	}
	defer domain.agent_instance_destroy(&out.instance)
	result := mcp_external_result(out)
	result.member_role = member_role
	encoded, merr := json.marshal(result, allocator = context.temp_allocator);if merr != nil do return "", "request_failed"
	if perr := sqlite.mcp_receipt_put(&g.db, view.owner, view.grant, command.tool, a.request_id, command.digest, out.instance.agent_instance_id, string(encoded));perr.code != .None do return "", "request_failed"
	committed, commit_err := iface.unit_of_work_commit(&uow);finished = true
	if !committed || commit_err.code != .None do return "", "request_failed"
	return string(encoded), ""
}

// mcp_connection_revoked (plan F3): the external sessions a revoked MCP
// connection attached can never call again. Their claims are released as a
// user stop would (non-counting; waiting rework is offered to other sessions,
// R8) and they are detached with reason connection_revoked, so the agent's one
// attachment per chain (X4) is free for the next session.
mcp_connection_revoked :: proc(ctx: rawptr, owner, grant: string) {
	g := (^App_Graph)(ctx)
	repo := g.agents.externals
	if repo == nil || repo.list_attached_by_connection == nil do return
	// Pages of at most 500; stop when a page frees nothing (each detached row
	// leaves the list, so a page that detaches some is followed by the next).
	for {
		rows, err := repo.list_attached_by_connection(repo.ctx, owner, grant)
		if err.code != .None {
			fmt.eprintfln("hub: revoked connection: could not list its external sessions: %s", err.message)
			return
		}
		detached := 0
		for row in rows {
			taskv2.on_instance_user_stopped(&g.task_engine, row.agent_instance_id, domain.EXTERNAL_DETACH_CONNECTION_REVOKED)
			// Detach only once nothing is held: a claim whose holder is gone could
			// be neither finished nor taken over.
			if _, holds, _ := iface.taskchain_get_lease_by_holder(&g.repos.taskchains, row.agent_instance_id); holds {
				fmt.eprintfln("hub: revoked connection: %s still holds a task; left attached", row.agent_instance_id)
				continue
			}
			if out, ok, derr := agent.detach_revoked_connection_instance(&g.agents, domain.User_ID(owner), row.agent_instance_id, row.revision); ok {
				http.publish_instance_changed(&g.event_bus, out.instance, "status_changed")
				domain.agent_instance_destroy(&out.instance)
				detached += 1
			} else {
				fmt.eprintfln("hub: revoked connection: could not detach %s: %s", row.agent_instance_id, derr.message)
			}
		}
		if len(rows) < 500 || detached == 0 do return
	}
}
