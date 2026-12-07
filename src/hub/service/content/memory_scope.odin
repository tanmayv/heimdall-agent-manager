package content

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"

// These are the only targeting dimensions accepted for new memory scopes:
// project or global, optionally narrowed to one role template and/or one
// agent. Ownership of the ids is checked later by validate_memory_targets.
// The existing storage and matching rules also understand older, broader shapes.
memory_scope_targets :: proc(input: contracts.Memory_Scope_Input, current_project: domain.Project_ID = "") -> (projects: []domain.Project_ID, templates: []string, agents: []string, err: domain.Domain_Error) {
	switch input.scope {
	case "", contracts.MEMORY_SCOPE_PROJECT:
		project := domain.Project_ID(input.project_id)
		if project == "" do project = current_project
		if project == "" do return nil, nil, nil, domain.domain_error(.Validation_Failed, "No current project. Choose an explicit project (--project <id>) or global (--global).")
		projects = make([]domain.Project_ID, 1, context.temp_allocator)
		projects[0] = project
	case contracts.MEMORY_SCOPE_GLOBAL:
		if input.project_id != "" do return nil, nil, nil, domain.domain_error(.Validation_Failed, "global scope cannot specify a project")
	case:
		return nil, nil, nil, domain.domain_error(.Validation_Failed, "memory scope must be project or global")
	}
	if input.template_id != "" {
		templates = make([]string, 1, context.temp_allocator)
		templates[0] = input.template_id
	}
	if input.agent_id != "" {
		agents = make([]string, 1, context.temp_allocator)
		agents[0] = input.agent_id
	}
	return
}

// A memory is legacy when the simplified scope (one project or global, at most
// one role, at most one agent) cannot express it: several agents, projects or
// roles, or any bridge. Such memories need an owner-approved migration before
// a simplified scope edit.
memory_scope_is_legacy :: proc(m: domain.Memory) -> bool {
	return len(m.agent_ids) > 1 || len(m.bridge_ids) > 0 || len(m.project_ids) > 1 || len(m.template_ids) > 1
}

memory_scope_instance_project :: proc(s: ^Content_Service, auth: contracts.Auth_Context) -> domain.Project_ID {
	if auth.kind != .Instance_Token || s.agents == nil do return ""
	inst, ok, _ := iface.agent_get_instance(s.agents, auth.agent_instance_id)
	if !ok do return ""
	defer domain.agent_instance_destroy(&inst)
	if inst.owner_user_id != domain.User_ID(auth.user_id) do return ""
	return domain.Project_ID(strings.clone(string(inst.project_id), context.temp_allocator))
}

// A legacy scope may be replaced only by an owner-approved migration. The
// caller executes this inside the action card's unit of work.
migrate_memory_scope :: proc(s: ^Content_Service, auth: contracts.Auth_Context, id, expected_updated_at: string, scope: contracts.Memory_Scope_Input) -> (domain.Memory, bool, domain.Domain_Error) {
	if !contracts.is_user_auth(auth) do return {}, false, domain.domain_error(.Forbidden, "only the owner can approve a memory scope migration")
	m, found, err := get_memory(s, auth, id)
	if !found do return {}, false, err
	if m.owner_user_id == "system" do return {}, false, domain.domain_error(.Forbidden, "system memories are read-only")
	if expected_updated_at == "" || m.updated_at != expected_updated_at || !memory_scope_is_legacy(m) || (m.status != "active" && m.status != "pending") {
		return {}, false, domain.domain_error(.Conflict, "memory scope migration is stale")
	}
	projects, templates, agents, scope_err := memory_scope_targets(scope)
	if scope_err.code != .None do return {}, false, scope_err
	if target_err := validate_memory_targets(s, m.owner_user_id, agents, projects, templates, nil); target_err.code != .None do return {}, false, target_err
	m.agent_ids = agents
	m.bridge_ids = nil
	m.project_ids = projects
	m.template_ids = templates
	m.updated_at = platform.clock_now(s.clock)
	return save_memory(s, m, auth, expected_status = m.status)
}
