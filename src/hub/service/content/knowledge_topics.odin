package content

import "core:strings"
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
}

topic_viewer :: proc(s: ^Content_Service, auth: contracts.Auth_Context) -> (Topic_Viewer, domain.Domain_Error) {
	context.allocator = context.temp_allocator
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, err
	if contracts.is_user_auth(auth) do return {owner = owner}, {}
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
	return !viewer.agent ||
		((row.project_id == "" || row.project_id == viewer.project) &&
		 (row.template_id == "" || row.template_id == viewer.role))
}

// The same paged, sealed read is available to Bridge consumers like K2.
list_topics :: proc(s: ^Content_Service, auth: contracts.Auth_Context, project, after: string) -> (contracts.Topic_Page, domain.Domain_Error) {
	viewer, err := topic_viewer(s, auth)
	if err.code != .None do return {}, err
	if project != "" && ((viewer.agent && project != viewer.project) || !project_owned(s, viewer.owner, domain.Project_ID(project))) {
		return {}, topic_not_found()
	}
	effective := viewer.project if viewer.agent else project
	page, list_err := s.content.list_topics(s.content.ctx, viewer.owner, effective, viewer.role, after, viewer.agent)
	page.project_id = effective
	return page, list_err
}

get_topic :: proc(s: ^Content_Service, auth: contracts.Auth_Context, id: string) -> (contracts.Topic_Sealed, domain.Domain_Error) {
	viewer, err := topic_viewer(s, auth)
	if err.code != .None do return {}, err
	return topic_read(s.content, viewer, id)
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
	if w.topic_id != "" || w.expected_revision != 0 || !contracts.topic_key_tag_valid(w.key_tag) || len(w.sealed_key)>1024 || !taskseal.is_sealed(w.sealed_key) || w.freshness!="" {
		return {}, domain.domain_error(.Validation_Failed, "invalid topic creation")
	}
	row := contracts.Topic_Sealed{
		topic_id = platform.generate_id(s.ids, "ktop_"), project_id = w.project_id,
		template_id = w.template_id, header = w.header, sealed_key=w.sealed_key, sections = w.sections, revision = 1,
	}
	if !topic_applies(viewer, row) do return {}, topic_not_found()
	if row.project_id != "" && !project_owned(s, viewer.owner, domain.Project_ID(row.project_id)) do return {}, topic_not_found()
	if row.template_id != "" && !template_available(s, viewer.owner, row.template_id) do return {}, topic_not_found()
	if e := topic_validate_sealed(row.header, row.sections); e.code != .None do return {}, e
	if e := s.content.create_topic(s.content.ctx, viewer.owner, row, w.key_tag); e.code != .None do return {}, e
	return {topic_id=row.topic_id, revision=row.revision}, {}
}

// This authorization check lives at the mutation boundary, not just in a UI.
// Agent writers can only append, regardless of what their sealed bytes contain.
topic_apply :: proc(s: ^Content_Service, auth: contracts.Auth_Context, w: contracts.Topic_Write) -> (contracts.Topic_Write_Result, domain.Domain_Error) {
	viewer, err := topic_viewer(s, auth)
	if err.code != .None do return {}, err
	if w.action != "append" && (!contracts.is_user_auth(auth) || auth.mcp_grant_id != "") do return {}, domain.domain_error(.Forbidden, "existing topic content requires user approval")
	if w.project_id != "" || w.template_id != "" || w.key_tag != "" || w.sealed_key != "" {
		return {}, domain.domain_error(.Validation_Failed, "topic updates cannot change scope")
	}
	row, lookup_err := topic_read(s.content, viewer, w.topic_id)
	if lookup_err.code != .None do return {}, lookup_err
	if row.revision != w.expected_revision do return {}, domain.domain_error(.Conflict, "knowledge topic changed; reload and try again")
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
