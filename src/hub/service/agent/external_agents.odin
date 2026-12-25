package agent

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import ownership "odin_test:hub/service/ownership"

// External instances (docs/plans/external-agents.md section 6.1). An external
// agent runs outside Heimdall; this file is the only place that creates one.
// Everything else that touches instances asks domain.agent_instance_is_external
// and refuses or stays inert (section 6.2).

Attach_External_Input :: struct {
	agent_id:          string,
	chain_id:          string,
	kind:              string,
	label:             string,
	conversation_url:  string,
	// "worker" (default), "reviewer" or "coordinator". The coordinator role is
	// free only when the chain has no coordinator, or its coordinator is an
	// external instance that was detached; a live one is never displaced here.
	member_role:       string,
	// The project the session works in; "" for none. The caller checked it.
	project_id:        domain.Project_ID,
	// The MCP connection that attached it; "" for the UI.
	mcp_connection_id: string,
}

Update_External_Input :: struct {
	expected_revision: int,
	label:             string,
	conversation_url:  string,
}

External_Instance :: struct {
	instance: domain.Agent_Instance,
	external: domain.Agent_Instance_External,
}

// external_changed_by names who changed a link, for the history (X6).
@(private = "file")
external_changed_by :: proc(auth: contracts.Auth_Context, mcp_connection_id: string) -> string {
	if mcp_connection_id != "" do return strings.concatenate({"mcp:", mcp_connection_id}, context.temp_allocator)
	_ = auth
	return "user"
}

@(private = "file")
external_repo :: proc(service: ^Agent_Service) -> (^iface.External_Agent_Repository, domain.Domain_Error) {
	if service == nil || service.externals == nil || service.agents == nil do return nil, domain.domain_error(.Internal_Error, "external agents are not configured")
	return service.externals, {}
}

attach_external_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, input: Attach_External_Input) -> (External_Instance, bool, domain.Domain_Error) {
	repo, rerr := external_repo(service)
	if rerr.code != .None do return {}, false, rerr
	owner, owner_ok, owner_err := ownership.owner_from_auth(auth)
	if !owner_ok do return {}, false, owner_err
	// An agent's own instance token never attaches another runtime.
	if auth.kind == .Instance_Token do return {}, false, domain.domain_error(.Forbidden, "an agent cannot attach an external instance")

	label := strings.trim_space(input.label)
	url := strings.trim_space(input.conversation_url)
	if e := domain.external_ref_validate(input.kind, label, url); e.code != .None do return {}, false, e
	role := input.member_role
	if role == "" do role = "worker"
	if role != "worker" && role != "reviewer" && role != "coordinator" do return {}, false, domain.domain_error(.Validation_Failed, "member_role must be worker, reviewer or coordinator")

	agent, agent_ok, agent_err := get_agent(service, auth, input.agent_id)
	if !agent_ok do return {}, false, agent_err
	if agent.state != .Active do return {}, false, domain.domain_error(.Conflict, "archived agents cannot be attached")

	chain_id := strings.trim_space(input.chain_id)
	if chain_id == "" do return {}, false, domain.domain_error(.Validation_Failed, "chain_id is required")
	if service.taskchains == nil do return {}, false, domain.domain_error(.Internal_Error, "task chains are not configured")
	chain, chain_ok, chain_err := iface.taskchain_get_chain(service.taskchains, domain.Task_Chain_ID(chain_id))
	if !chain_ok {
		if chain_err.code == .None || chain_err.code == .Not_Found do return {}, false, domain.domain_error(.Not_Found, "chain not found")
		return {}, false, chain_err
	}
	if chain.owner_user_id != owner do return {}, false, domain.domain_error(.Not_Found, "chain not found")
	if chain.status != .Active do return {}, false, domain.domain_error(.Conflict, "the chain is not active")
	if role == "coordinator" do if e := external_coordinator_free(service, repo, chain); e.code != .None do return {}, false, e

	now := platform.clock_now(service.clock)
	instance_id := platform.generate_id(service.ids, "inst_")
	conversation_id := platform.generate_id(service.ids, "chat_")
	inst := domain.Agent_Instance{
		agent_instance_id = instance_id, owner_user_id = owner, agent_id = agent.agent_id, bridge_id = "",
		display_name = label, project_id = input.project_id, chain_id = chain_id, conversation_id = conversation_id,
		runtime_status = domain.RUNTIME_STATUS_EXTERNAL, startup_status = domain.RUNTIME_STATUS_EXTERNAL,
		activity_status = "unknown", created_at = now, updated_at = now, last_seen_at = now, kind = "agent",
	}
	ext := domain.Agent_Instance_External{
		agent_instance_id = instance_id, owner_user_id = string(owner), agent_id = agent.agent_id, chain_id = chain_id,
		kind = input.kind, label = label, conversation_url = url, mcp_connection_id = input.mcp_connection_id,
		last_seen_at = now, created_at = now, updated_at = now,
	}
	saved_ext, cerr := repo.create(repo.ctx, inst, ext, external_changed_by(auth, input.mcp_connection_id))
	if cerr.code != .None do return {}, false, cerr

	saved, found, gerr := iface.agent_get_instance(service.agents, instance_id)
	if !found {
		if gerr.code == .None do gerr = domain.domain_error(.Internal_Error, "external instance vanished after create")
		return {}, false, gerr
	}
	// The inbox: the same conversation every agent instance has. The side row
	// is already committed, so a failure here detaches it again: a retry must
	// not meet an attached instance with no inbox or membership (X4).
	if _, conv_ok, conv_err := ensure_instance_conversation(service, saved, label); !conv_ok {
		external_attach_rollback(service, repo, &saved, saved_ext)
		return {}, false, conv_err
	}
	member := domain.Task_Chain_Member{chain_id = domain.Task_Chain_ID(chain_id), agent_instance_id = instance_id, agent_id = agent.agent_id, owner_user_id = owner, role = role, created_at = now}
	if _, member_ok, member_err := iface.taskchain_save_member(service.taskchains, member); !member_ok {
		external_attach_rollback(service, repo, &saved, saved_ext)
		return {}, false, member_err
	}
	if role == "coordinator" {
		if e := external_coordinator_take(service, chain, instance_id, now); e.code != .None {
			external_attach_rollback(service, repo, &saved, saved_ext)
			return {}, false, e
		}
	}
	return External_Instance{instance = saved, external = saved_ext}, true, {}
}

// external_coordinator_free refuses while the chain has a coordinator that can
// still act: any bridge instance, or an external one that is attached.
@(private = "file")
external_coordinator_free :: proc(service: ^Agent_Service, repo: ^iface.External_Agent_Repository, chain: domain.Task_Chain) -> domain.Domain_Error {
	members, err := iface.taskchain_list_members_by_chain(service.taskchains, chain.chain_id, chain.owner_user_id)
	if err.code != .None do return err
	check :: proc(repo: ^iface.External_Agent_Repository, owner: domain.User_ID, instance_id: string) -> domain.Domain_Error {
		ext, found, err := repo.get(repo.ctx, string(owner), instance_id)
		if err.code != .None && err.code != .Not_Found do return err
		if found && ext.state == domain.EXTERNAL_STATE_DETACHED do return {}
		return domain.domain_error(.Conflict, "the chain already has a coordinator", domain.EXTERNAL_ERR_COORDINATOR)
	}
	if id := chain.coordinator_agent_instance_id; id != "" do if e := check(repo, chain.owner_user_id, id); e.code != .None do return e
	for m in members do if m.role == "coordinator" && m.agent_instance_id != chain.coordinator_agent_instance_id {
		if e := check(repo, chain.owner_user_id, m.agent_instance_id); e.code != .None do return e
	}
	return {}
}

// external_coordinator_take leaves instance_id as the chain's one coordinator
// member and stamps the chain's derived mirror of it.
@(private = "file")
external_coordinator_take :: proc(service: ^Agent_Service, chain: domain.Task_Chain, instance_id, now: string) -> domain.Domain_Error {
	members, err := iface.taskchain_list_members_by_chain(service.taskchains, chain.chain_id, chain.owner_user_id)
	if err.code != .None do return err
	for m in members do if m.role == "coordinator" && m.agent_instance_id != instance_id {
		demoted := m;demoted.role = "member"
		if _, ok, derr := iface.taskchain_save_member(service.taskchains, demoted); !ok do return derr
	}
	updated := chain
	updated.coordinator_agent_instance_id = instance_id;updated.updated_at = now
	_, ok, serr := iface.taskchain_save_chain(service.taskchains, updated)
	return {} if ok else serr
}

@(private = "file")
external_attach_rollback :: proc(service: ^Agent_Service, repo: ^iface.External_Agent_Repository, saved: ^domain.Agent_Instance, ext: domain.Agent_Instance_External) {
	_, _ = repo.detach(repo.ctx, ext.owner_user_id, ext.agent_instance_id, ext.revision, domain.EXTERNAL_DETACH_CLIENT, platform.clock_now(service.clock))
	domain.agent_instance_destroy(saved)
}

// get_external_instance reads an external instance and its side row.
// A bridge instance answers Not_Found: callers ask about external agents only.
get_external_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string) -> (External_Instance, bool, domain.Domain_Error) {
	repo, rerr := external_repo(service)
	if rerr.code != .None do return {}, false, rerr
	inst, ok, err := get_instance(service, auth, instance_id)
	if !ok do return {}, false, err
	if !domain.agent_instance_is_external(inst) do return {}, false, domain.domain_error(.Not_Found, "external agent not found")
	ext, found, xerr := repo.get(repo.ctx, string(inst.owner_user_id), instance_id)
	if xerr.code != .None do return {}, false, xerr
	if !found do return {}, false, domain.domain_error(.Not_Found, "external agent not found")
	return External_Instance{instance = inst, external = ext}, true, {}
}

update_external_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, input: Update_External_Input, mcp_connection_id := "") -> (External_Instance, bool, domain.Domain_Error) {
	current, ok, err := get_external_instance(service, auth, instance_id)
	if !ok do return {}, false, err
	defer domain.agent_instance_destroy(&current.instance)
	if auth.kind == .Instance_Token do return {}, false, domain.domain_error(.Forbidden, "an agent cannot edit an external instance")
	label := strings.trim_space(input.label)
	url := strings.trim_space(input.conversation_url)
	now := platform.clock_now(service.clock)
	saved, uerr := service.externals.update_link(service.externals.ctx, current.external.owner_user_id, instance_id, input.expected_revision, label, url, external_changed_by(auth, mcp_connection_id), now)
	if uerr.code != .None do return {}, false, uerr
	inst, found, gerr := iface.agent_get_instance(service.agents, instance_id)
	if !found {
		if gerr.code == .None do gerr = domain.domain_error(.Internal_Error, "external instance vanished")
		return {}, false, gerr
	}
	return External_Instance{instance = inst, external = saved}, true, {}
}

// detach_external_instance ends an external instance for good (X5). It is
// refused while the instance holds a task: detach never revokes a claim (X7),
// and a claim whose holder is gone could be neither finished nor taken over.
detach_external_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, expected_revision: int, reason: string) -> (External_Instance, bool, domain.Domain_Error) {
	// Callers detach for themselves; takeover and connection revocation are
	// recorded by the hub's own paths, never claimed by a caller.
	if reason != domain.EXTERNAL_DETACH_USER && reason != domain.EXTERNAL_DETACH_CLIENT do return {}, false, domain.domain_error(.Validation_Failed, "detach reason must be user or client")
	return detach_external_with_reason(service, auth, instance_id, expected_revision, reason)
}

// detach_revoked_connection_instance is the hub's own detach when the MCP
// connection that attached the instance is revoked (plan F3). The caller
// releases the instance's claims first; a claim still held is refused.
detach_revoked_connection_instance :: proc(service: ^Agent_Service, owner: domain.User_ID, instance_id: string, expected_revision: int) -> (External_Instance, bool, domain.Domain_Error) {
	auth := contracts.Auth_Context{kind = .Internal_User, user_id = string(owner)}
	return detach_external_with_reason(service, auth, instance_id, expected_revision, domain.EXTERNAL_DETACH_CONNECTION_REVOKED)
}

// detach_taken_over_instance is the hub's own detach when another session
// continues the instance's task (work.start take_over). As above, the caller
// releases the claim first.
detach_taken_over_instance :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, expected_revision: int) -> (External_Instance, bool, domain.Domain_Error) {
	return detach_external_with_reason(service, auth, instance_id, expected_revision, domain.EXTERNAL_DETACH_TAKEOVER)
}

@(private = "file")
detach_external_with_reason :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, instance_id: string, expected_revision: int, reason: string) -> (External_Instance, bool, domain.Domain_Error) {
	current, ok, err := get_external_instance(service, auth, instance_id)
	if !ok do return {}, false, err
	defer domain.agent_instance_destroy(&current.instance)
	if auth.kind == .Instance_Token do return {}, false, domain.domain_error(.Forbidden, "an agent cannot detach an external instance")
	if service.taskchains != nil {
		if _, holds, _ := iface.taskchain_get_lease_by_holder(service.taskchains, instance_id); holds {
			return {}, false, domain.domain_error(.Conflict, "this external agent still holds a task; the agent finishes it with work.finish, or cancel the task first", domain.EXTERNAL_ERR_HOLDS_TASK)
		}
	}
	now := platform.clock_now(service.clock)
	saved, derr := service.externals.detach(service.externals.ctx, current.external.owner_user_id, instance_id, expected_revision, reason, now)
	if derr.code != .None do return {}, false, derr
	inst, found, gerr := iface.agent_get_instance(service.agents, instance_id)
	if !found {
		if gerr.code == .None do gerr = domain.domain_error(.Internal_Error, "external instance vanished")
		return {}, false, gerr
	}
	return External_Instance{instance = inst, external = saved}, true, {}
}

// touch_external_instance records that the agent called in. It never fails a
// caller's request on its own: a touch is bookkeeping, not authority (X7).
touch_external_instance :: proc(service: ^Agent_Service, owner: domain.User_ID, instance_id: string) {
	if service == nil || service.externals == nil do return
	_ = service.externals.touch(service.externals.ctx, string(owner), instance_id, platform.clock_now(service.clock))
}

// refuse_external is the guard every lifecycle entry point calls first (X2).
refuse_external :: proc(inst: domain.Agent_Instance) -> domain.Domain_Error {
	if domain.agent_instance_is_external(inst) do return domain.external_runtime_error()
	return {}
}

// refuse_external_id reads the instance and refuses an external one. A
// missing instance is left to the caller's own lookup and error.
refuse_external_id :: proc(service: ^Agent_Service, instance_id: string) -> domain.Domain_Error {
	if service == nil || service.agents == nil do return {}
	inst, ok, _ := iface.agent_get_instance(service.agents, instance_id)
	if !ok do return {}
	defer domain.agent_instance_destroy(&inst)
	return refuse_external(inst)
}

// instance_is_external reports whether the instance runs outside Heimdall.
// Message paths use it to skip the restart-before-send step: an external
// agent is never started, it pulls its inbox (X5).
instance_is_external :: proc(service: ^Agent_Service, instance_id: string) -> bool {
	return refuse_external_id(service, instance_id).code != .None
}
