package content

import "core:strings"
import "core:slice"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import ownership "odin_test:hub/service/ownership"
import taskseal "odin_test:lib/taskseal"

Topic_Viewer :: struct {
	owner: domain.User_ID,
	project, role: string,
	agent: bool,
	// Only the automatic enrichment pilot is held to one project. Agents may
	// use every topic their owner has; project and role are routing defaults.
	confined: bool,
}

topic_viewer :: proc(s: ^Content_Service, auth: contracts.Auth_Context) -> (Topic_Viewer, domain.Domain_Error) {
	context.allocator = context.temp_allocator
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, err
	if contracts.is_user_auth(auth) || recall_completion_bridge_auth(auth) do return {owner = owner}, {}
	if auth.kind != .Instance_Token || s.agents == nil do return {}, domain.domain_error(.Forbidden, "knowledge topics require a user or agent instance")
	inst, found, _ := iface.agent_get_instance(s.agents, auth.agent_instance_id)
	if !found do return {}, topic_not_found()
	defer domain.agent_instance_destroy(&inst)
	if inst.owner_user_id != owner do return {}, topic_not_found()
	a, found_agent, _ := iface.agent_get(s.agents, inst.agent_id)
	if !found_agent || a.owner_user_id != owner do return {}, topic_not_found()
	return {
		owner = owner, agent = true,
		project = strings.clone(string(inst.project_id), context.temp_allocator),
		role = strings.clone(a.template_id, context.temp_allocator),
	}, {}
}

topic_not_found :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Not_Found, "knowledge topic not found")
}

topic_applies :: proc(viewer: Topic_Viewer, row: contracts.Topic_Sealed) -> bool {
	return !viewer.confined ||
		((row.project_id == "" || row.project_id == viewer.project) &&
		 (row.template_id == "" || row.template_id == viewer.role))
}

// The same paged, sealed read is available to Bridge consumers like K2. Without
// a project, an agent gets the topics meant for it (its project and role, plus
// global), which is also what bootstrap loads. Naming any owned project lists
// all of that project's topics plus global ones, whatever their role.
list_topics :: proc(s: ^Content_Service, auth: contracts.Auth_Context, project, after: string, include_archived := false) -> (contracts.Topic_Page, domain.Domain_Error) {
	viewer, err := topic_viewer(s, auth)
	if err.code != .None do return {}, err
	if project != "" && !project_owned(s, viewer.owner, domain.Project_ID(project)) {
		return {}, topic_not_found()
	}
	for_agent := viewer.agent && project == ""
	effective := viewer.project if for_agent else project
	page, list_err := s.content.list_topics(s.content.ctx, viewer.owner, effective, viewer.role, after, for_agent, include_archived)
	page.project_id = effective
	return page, list_err
}

get_topic :: proc(s: ^Content_Service, auth: contracts.Auth_Context, id: string, include_archived := false) -> (contracts.Topic_Sealed, domain.Domain_Error) {
	viewer, err := topic_viewer(s, auth)
	if err.code != .None do return {}, err
	row, read_err := topic_read(s.content, viewer, id)
	if read_err.code == .None && row.archived && !include_archived do return {}, topic_not_found()
	return row, read_err
}

topic_read :: proc(repo: ^iface.Content_Repository, viewer: Topic_Viewer, id: string) -> (contracts.Topic_Sealed, domain.Domain_Error) {
	if !contracts.topic_id_valid(id) do return {}, topic_not_found()
	row, err := repo.get_topic(repo.ctx, viewer.owner, id)
	if err.code != .None do return {}, err
	if !topic_applies(viewer, row) do return {}, topic_not_found()
	return row, {}
}

topic_validate_sealed :: proc(header: string, sections: []string) -> domain.Domain_Error {
	if len(header) > contracts.TOPIC_HEADER_LIMIT || !taskseal.is_sealed(header) {
		return domain.domain_error(.Validation_Failed, "knowledge topic header must be a complete vault envelope")
	}
	return topic_validate_sections(sections)
}

topic_validate_sections :: proc(sections: []string) -> domain.Domain_Error {
	total := 0
	if len(sections) > contracts.TOPIC_SECTIONS_LIMIT do return domain.domain_error(.Validation_Failed, "too many knowledge topic sections")
	for sealed in sections {
		total += len(sealed)
		if len(sealed) > contracts.TOPIC_SECTION_LIMIT || total > contracts.TOPIC_CONTENT_LIMIT || !taskseal.is_sealed(sealed) {
			return domain.domain_error(.Validation_Failed, "knowledge topic sections must be complete vault envelopes within the content limit")
		}
	}
	return {}
}

create_topic :: proc(s: ^Content_Service, auth: contracts.Auth_Context, w: contracts.Topic_Write) -> (contracts.Topic_Write_Result, domain.Domain_Error) {
	viewer, err := topic_viewer(s, auth)
	if err.code != .None do return {}, err
	row, validate_err := topic_prepare_create(s, viewer, w)
	if validate_err.code != .None do return {}, validate_err
	row.topic_id = platform.generate_id(s.ids, "ktop_")
	if e := s.content.create_topic(s.content.ctx, viewer.owner, row, w.key_tag); e.code != .None do return {}, e
	return {topic_id=row.topic_id, revision=row.revision}, {}
}

@(private="package")
topic_prepare_create :: proc(s: ^Content_Service, viewer: Topic_Viewer, w: contracts.Topic_Write) -> (contracts.Topic_Sealed, domain.Domain_Error) {
	if len(w.topic_ids) != 0 || w.sealed_reason != "" || w.topic_id != "" || w.expected_revision != 0 || !contracts.topic_key_tag_valid(w.key_tag) || len(w.sealed_key)>1024 || !taskseal.is_sealed(w.sealed_key) || w.freshness!="" {
		return {}, domain.domain_error(.Validation_Failed, "invalid topic creation")
	}
	row := contracts.Topic_Sealed{
		project_id = w.project_id,
		template_id = w.template_id, header = w.header, sealed_key=w.sealed_key, sections = w.sections, revision = 1,
	}
	if !topic_applies(viewer, row) do return {}, topic_not_found()
	if row.project_id != "" && !project_owned(s, viewer.owner, domain.Project_ID(row.project_id)) do return {}, topic_not_found()
	if row.template_id != "" && !template_available(s, viewer.owner, row.template_id) do return {}, topic_not_found()
	if e := topic_validate_sealed(row.header, row.sections); e.code != .None do return {}, e
	return row, {}
}

// This authorization check lives at the mutation boundary, not just in a UI.
// Agent writers can only append, regardless of what their sealed bytes contain.
topic_apply :: proc(s: ^Content_Service, auth: contracts.Auth_Context, w: contracts.Topic_Write) -> (contracts.Topic_Write_Result, domain.Domain_Error) {
	viewer, err := topic_viewer(s, auth)
	if err.code != .None do return {}, err
	if w.action != "append" && (!contracts.is_user_auth(auth) || auth.mcp_grant_id != "") do return {}, domain.domain_error(.Forbidden, "existing topic content requires user approval")
	if len(w.topic_ids) != 0 || w.sealed_reason != "" || w.project_id != "" || w.template_id != "" || w.key_tag != "" || w.sealed_key != "" {
		return {}, domain.domain_error(.Validation_Failed, "topic updates cannot change scope")
	}
	row, lookup_err := topic_read(s.content, viewer, w.topic_id)
	if lookup_err.code != .None do return {}, lookup_err
	if row.archived || row.revision != w.expected_revision do return {}, domain.domain_error(.Conflict, "knowledge topic archived or changed; reload and try again")
	if w.action != "append" && w.freshness != "" do return {}, domain.domain_error(.Validation_Failed, "freshness is only valid for a section append")
	switch w.action {
	case "append":
		if w.header != "" || len(w.sections) == 0 || len(w.freshness)>1024 || !taskseal.is_sealed(w.freshness) do return {}, domain.domain_error(.Validation_Failed, "an append can only add sections")
		sections := make([]string, len(row.sections)+len(w.sections), context.temp_allocator)
		copy(sections, row.sections)
		copy(sections[len(row.sections):], w.sections)
		row.sections = sections
		row.freshness = w.freshness
	case "replace":
		row.header = w.header
		row.sections = w.sections
		row.freshness = ""
	case "pin", "metadata":
		if len(w.sections) != 0 do return {}, domain.domain_error(.Validation_Failed, "a metadata update cannot replace sections")
		row.header = w.header
		row.freshness = ""
	case:
		return {}, domain.domain_error(.Validation_Failed, "unknown knowledge topic update")
	}
	if e := topic_validate_sealed(row.header, row.sections); e.code != .None do return {}, e
	if e := s.content.update_topic(s.content.ctx, viewer.owner, row); e.code != .None do return {}, e
	return {topic_id=row.topic_id, revision=row.revision+1}, {}
}

topic_automation_project :: proc(s: ^Content_Service, auth: contracts.Auth_Context) -> (string, domain.Domain_Error) {
	context.allocator = context.temp_allocator
	if !recall_completion_bridge_auth(auth) || s.projects == nil do return "", topic_not_found()
	owner := domain.User_ID(auth.user_id)
	// This pilot runs only on the named checkout. Resolve the possibly
	// Bridge-specific path from owner-scoped project configuration.
	projects, err := iface.project_list_by_owner(s.projects, owner, 10000)
	if err.code != .None do return "", err
	if len(projects) >= 10000 do return "", topic_not_found()
	id := ""
	for project in projects {
		if project.state != .Active || project.owner_user_id != owner do continue
		path := project.default_path
		mapping, mapped, map_err := iface.project_get_bridge_path(s.projects, project.project_id, auth.bridge_id)
		if map_err.code != .None && map_err.code != .Not_Found do return "", map_err
		if mapped {
			if mapping.owner_user_id != owner || !mapping.is_validated do continue
			path = mapping.path
		}
		if path != contracts.Topic_Automation_Root do continue
		if id != "" do return "", topic_not_found()
		id = string(project.project_id)
	}
	if id == "" do return "", topic_not_found()
	return id, {}
}

topic_automation_list :: proc(s: ^Content_Service, auth: contracts.Auth_Context, project, cursor: string) -> (contracts.Topic_Page, domain.Domain_Error) {
	page, err := s.content.list_topics(s.content.ctx, domain.User_ID(auth.user_id), project, "", cursor, true, false)
	page.project_id = project
	return page, err
}

topic_automation_find :: proc(s: ^Content_Service, auth: contracts.Auth_Context, project, id: string) -> (contracts.Topic_Sealed, domain.Domain_Error) {
	row, err := topic_read(s.content, {owner=domain.User_ID(auth.user_id), project=project, agent=true, confined=true}, id)
	if err.code == .None && row.archived do return {}, topic_not_found()
	return row, err
}

topic_automation_health :: proc(s: ^Content_Service, auth: contracts.Auth_Context, row: contracts.Topic_Sealed, revision: i64, sealed: string) -> domain.Domain_Error {
	if !recall_completion_bridge_auth(auth) || len(sealed) > 1024 || !taskseal.is_sealed(sealed) || s.content.set_topic_health == nil {
		return domain.domain_error(.Validation_Failed, "invalid sealed knowledge topic status")
	}
	return s.content.set_topic_health(s.content.ctx, domain.User_ID(auth.user_id), row.topic_id, revision, sealed)
}

topic_automation_memories :: proc(s: ^Content_Service, auth: contracts.Auth_Context, project, after: string) -> (contracts.Topic_Automation_Memories, domain.Domain_Error) {
	context.allocator = context.temp_allocator
	if !recall_completion_bridge_auth(auth) do return {}, topic_not_found()
	owner := domain.User_ID(auth.user_id)
	rows, err := s.content.list_memories(s.content.ctx, owner)
	if err.code != .None do return {}, err
	eligible := make([dynamic]contracts.Topic_Automation_Memory, context.temp_allocator)
	slice.sort_by(rows,proc(a,b: domain.Memory) -> bool { return a.memory_id < b.memory_id })
	next_id := ""
	for m in rows {
		if m.memory_id <= after do continue
		if m.owner_user_id != owner || m.status != "active" || m.expires_at != "" ||
		   (len(m.project_ids) > 0 && (len(m.project_ids) != 1 || string(m.project_ids[0]) != project)) ||
		   len(m.agent_ids)+len(m.template_ids)+len(m.bridge_ids) != 0 ||
		   !taskseal.is_sealed(m.body) || (m.title != "" && !taskseal.is_sealed(m.title)) { continue }
		if len(eligible) == 32 {
			next_id = eligible[len(eligible)-1].id
			break
		}
		append(&eligible, contracts.Topic_Automation_Memory{m.memory_id,m.title,m.body})
	}
	return {rows=eligible[:],next_id=next_id}, {}
}

topic_automation_digests :: proc(s: ^Content_Service, auth: contracts.Auth_Context, project: string, after: i64) -> (contracts.Topic_Automation_Digests, domain.Domain_Error) {
	if !recall_completion_bridge_auth(auth) || s.content.list_topic_digests == nil do return {}, topic_not_found()
	rows, err := s.content.list_topic_digests(s.content.ctx, domain.User_ID(auth.user_id), project, after)
	return {rows}, err
}

topic_automation_chat :: proc(s: ^Content_Service, auth: contracts.Auth_Context, project, from_time, before_id: string) -> (contracts.Topic_Automation_Chat_Page,domain.Domain_Error) {
	if !recall_completion_bridge_auth(auth) || s.content.list_topic_chat == nil do return {}, topic_not_found()
	rows, err := s.content.list_topic_chat(s.content.ctx, domain.User_ID(auth.user_id), project, from_time, before_id)
	return {rows},err
}
