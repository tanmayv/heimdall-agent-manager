package app

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import mcp "odin_test:hub/service/mcp"
import skill_service "odin_test:hub/service/skill"

// MCP skills.list, skills.get, skills.usage and skills.install
// (docs/reference/skills-catalog.md "MCP"). Every call goes through the skill
// service as the owner (mcp.control_auth), so ownership, the read-only rules
// for built-in and memory skills and the install target checks are exactly the
// owner's REST rules. Sealed title, description and body are relayed for
// opening (mcp.skills_text_record); slugs, installs and usage are plaintext.

MCP_Skill_Detail_Wire :: struct {
	slug, skill_id, source, source_ref, status, title, description, body: string,
	revision, current_revision: i64,
	blob_hash: string,
	// Built-in and memory skills cannot be installed or edited here.
	read_only: bool,
	// Extra files are sealed JSON and stay out of MCP replies.
	files_omitted: bool,
	installs: []contracts.Skill_Install,
	deliveries: []contracts.Skill_Bridge_Delivery,
	created_at, updated_at: string,
}

// mcp_skill_error maps a skill service error to a fixed MCP code. Service
// messages for validation are fixed text that never echoes a caller value.
mcp_skill_error :: proc(err:domain.Domain_Error)->string {
	if strings.contains(err.details_json,domain.SKILL_ERROR_READ_ONLY) do return "skill_read_only: built-in skills are always installed and memory skills are targeted in Memory"
	#partial switch err.code {
	case .None:return ""
	case .Not_Found,.Forbidden:return "not_found"
	case .Validation_Failed,.Unprocessable_Entity:return strings.concatenate({"invalid_arguments: ",err.message},context.temp_allocator)
	}
	return "request_failed"
}

mcp_skills_call :: proc(ctx:rawptr,view:mcp.Access_View,tool:string,a:mcp.Skills_Arguments)->(read:mcp.Apps_Read,code:string) {
	g:=(^App_Graph)(ctx);auth:=mcp.control_auth(view.owner)
	read.names.records_kind="skill"
	records:=make([dynamic]json.Object,context.temp_allocator)
	encoded:[]byte;merr:json.Marshal_Error
	// Marshal inside each case: a struct literal does not outlive its block.
	switch tool {
	case "skills.list":
		limit:=a.limit;if limit==0 do limit=mcp.SKILLS_LIST_DEFAULT
		page,err:=skill_service.list_skills(&g.skills,auth,{source=a.source,status=a.status,installed=a.installed,cursor=a.cursor,limit=limit})
		if err.code!=.None do return {},mcp_skill_error(err)
		for row in page.rows do if record,sealed:=mcp.skills_text_record(view.owner,row.slug,row.title,row.description,"",false);sealed do append(&records,record)
		encoded,merr=json.marshal(struct {skills:[]contracts.Skill_Summary,count:int,next_cursor:string,has_more:bool}{page.rows,len(page.rows),page.next_cursor,page.has_more},allocator=context.temp_allocator)
	case "skills.get":
		d,found,err:=skill_service.get_skill(&g.skills,auth,a.slug,a.revision)
		if !found || err.code!=.None {if err.code==.None do err.code=.Not_Found;return {},mcp_skill_error(err)}
		builtin:=d.source==contracts.SKILL_SOURCE_WIRE[.Builtin]
		w:=MCP_Skill_Detail_Wire{
			slug=d.slug,skill_id=d.skill_id,source=d.source,source_ref=d.source_ref,status=d.status,
			title=d.title,description=d.description,body=d.content if builtin else d.body,
			revision=d.revision,current_revision=d.current_revision,blob_hash=d.blob_hash,
			read_only=builtin || d.skill_id=="",files_omitted=d.files!="" && d.files!="[]",
			installs=d.installs,deliveries=d.deliveries,created_at=d.created_at,updated_at=d.updated_at,
		}
		if record,sealed:=mcp.skills_text_record(view.owner,d.slug,d.title,d.description,w.body,true);sealed do append(&records,record)
		encoded,merr=json.marshal(struct {skill:MCP_Skill_Detail_Wire}{w},allocator=context.temp_allocator)
	case "skills.usage":
		if a.events {
			page,err:=skill_service.skill_usage_events(&g.skills,auth,{skill=a.slug,agent_id=a.agent_id,cursor=a.cursor,limit=a.limit if a.limit>0 else mcp.SKILLS_USAGE_EVENTS_DEFAULT})
			if err.code!=.None do return {},mcp_skill_error(err)
			encoded,merr=json.marshal(struct {events:[]contracts.Skill_Usage_Event_View,next_cursor:string,has_more:bool}{page.rows,page.next_cursor,page.has_more},allocator=context.temp_allocator)
		} else {
			report,err:=skill_service.skill_usage_report(&g.skills,auth,{skill=a.slug,agent_id=a.agent_id,provider=a.provider,from=a.from,to=a.to,group_by=a.group_by})
			if err.code!=.None do return {},mcp_skill_error(err)
			encoded,merr=json.marshal(report,allocator=context.temp_allocator)
		}
	case:return {},"invalid_arguments"
	}
	if merr!=nil do return {},"request_failed"
	parsed,perr:=json.parse_string(string(encoded),parse_integers=true,allocator=context.temp_allocator);if perr!=nil do return {},"request_failed"
	read.body=parsed
	read.names.records=records[:]
	return read,""
}

// mcp_skills_write installs (or updates the install of) a catalog skill at one
// scope. The grant is re-checked first; the skill repository runs its own
// write transaction, so the check's transaction ends before the write starts.
// The upsert is keyed by (skill, scope), so an identical retry converges.
mcp_skills_write :: proc(ctx:rawptr,raw:string,view:mcp.Access_View,tool:string,a:mcp.Skills_Arguments)->(string,string) {
	g:=(^App_Graph)(ctx)
	if tool!="skills.install" do return "","invalid_arguments"
	{
		uow,begun,err:=iface.unit_of_work_begin(&g.uow_factory);if !begun || err.code!=.None do return "","request_failed"
		code:=mcp_task_write_check(g,raw,view,tool)
		iface.unit_of_work_rollback(&uow)
		if code!="" do return "",code
	}
	install,created,err:=skill_service.put_skill_install(&g.skills,mcp.control_auth(view.owner),{slug=a.slug,scope_kind=a.scope_kind,scope_id=a.scope_id,enabled=a.enabled,has_enabled=a.has_enabled,pinned_revision=a.pinned_revision})
	if err.code!=.None do return "",mcp_skill_error(err)
	encoded,merr:=json.marshal(struct {install:contracts.Skill_Install,created:bool,status:string}{install,created,"completed"},allocator=context.temp_allocator)
	if merr!=nil do return "","request_failed"
	return string(encoded),""
}
