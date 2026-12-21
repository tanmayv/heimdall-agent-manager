#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import sqlite "odin_test:hub/repository/sqlite"
import mcp "odin_test:hub/service/mcp"
import skill_service "odin_test:hub/service/skill"
import http "odin_test:hub/transport/http"

// MCP skills.list, skills.get and skills.usage against a real database with a
// grant that holds mcp:skills:read and not mcp:skills:write. Sealed title,
// description and body come back opened through the hosted read relay; another
// owner's skills and usage stay invisible; skills.install is refused.
@(test)
test_mcp_skills_read_catalog_detail_and_usage :: proc(t:^testing.T) {
	mcp_task_test_fixture(t,#load("../../../tests/fixtures/mcp_skills_v2.json",string),true,skills=true)
}

// skills.install with mcp:skills:write: upsert per scope, read-only built-ins,
// owner-checked targets, and the install shows up in skills.get.
@(test)
test_mcp_skills_install_within_scope_rules :: proc(t:^testing.T) {
	mcp_task_test_fixture(t,#load("../../../tests/fixtures/mcp_skills_write_v2.json",string),true,skills_write=true)
}

MCP_SKILLS_TEST_DAY :: "2026-10-30"

mcp_skills_test_setup :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,view:mcp.Access_View,raw:string)->bool {
	g.repos.skills=sqlite.new_skill_repository(&g.sqlite_skills,&g.db)
	g.skill_usage_repo=sqlite.new_skill_usage_repository(&g.sqlite_skill_usage,&g.db)
	g.skills=skill_service.new_skill_service(&g.repos.skills,&g.repos.content,nil,&g.clock,&g.ids)
	g.skills.agents=&g.repos.agents;g.skills.projects=&g.repos.projects;g.skills.usage=&g.skill_usage_repo
	h.skills=mcp_skills_call;h.mutate_skills=mcp_skills_write
	owner:=view.owner
	title:=mcp_apps_test_seal(t,g,h,view,raw,"Release notes")
	description:=mcp_apps_test_seal(t,g,h,view,raw,"How to write release notes")
	body:=mcp_apps_test_seal(t,g,h,view,raw,"Private skill body text")
	if title=="" || description=="" || body=="" do return false
	hash:=strings.concatenate({"sha256:",strings.repeat("a",64,context.temp_allocator)},context.temp_allocator)
	seed:=strings.concatenate({`
		INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,created_at,updated_at) VALUES ('proj_skills','`,owner,`','P','p-skills','/p','t','t'),('proj_skills_other','usr_other','O','o-skills','/o','t','t');
		INSERT INTO skills(skill_id,owner_user_id,slug,source,title,description,current_revision,status,created_at,updated_at) VALUES
			('skl_mine','`,owner,`','release-notes','user','`,title,`','`,description,`',1,'active','2026-10-01T00:00:00Z','2026-10-01T00:00:00Z'),
			('skl_other','usr_other','foreign-skill','user','Other secret title','','1','active','2026-10-01T00:00:00Z','2026-10-01T00:00:00Z');
		INSERT INTO skill_revisions(skill_id,revision,title,description,body,files,blob_hash,created_at) VALUES
			('skl_mine',1,'`,title,`','`,description,`','`,body,`','','`,hash,`','2026-10-01T00:00:00Z'),
			('skl_other',1,'Other secret title','','Other secret body','','`,hash,`','2026-10-01T00:00:00Z');
		INSERT INTO skill_usage_daily(owner_user_id,day,skill_kind,skill_ref,agent_id,provider,loads,delivered) VALUES
			('`,owner,`','`,MCP_SKILLS_TEST_DAY,`','catalog','skl_mine','agt_placement','claude',2,1),
			('usr_other','`,MCP_SKILLS_TEST_DAY,`','catalog','skl_other','agt_other','claude',9,1);
		INSERT INTO skill_usage_events(event_id,owner_user_id,skill_kind,skill_ref,skill_revision,agent_id,instance_id,chain_id,task_id,project_id,bridge_id,provider,signal,occurred_at) VALUES
			('ev_1','`,owner,`','catalog','skl_mine',1,'agt_placement','inst_p','chain_comment','task_comment','','brg_placement_a','claude','skill_tool','2026-10-30T10:00:00Z'),
			('ev_2','`,owner,`','catalog','skl_mine',1,'agt_placement','inst_p','chain_comment','task_comment','','brg_placement_a','claude','file_read','2026-10-30T11:00:00Z'),
			('ev_other','usr_other','catalog','skl_other',1,'agt_other','inst_o','','','','brg_x','claude','skill_tool','2026-10-30T12:00:00Z');`},context.temp_allocator)
	return testing.expect(t,sqlite.exec(&g.db,seed),"seed skills")
}

mcp_skills_test_listed :: proc(t:^testing.T,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header)->string {
	listed:=http.mcp_control_handler(h,{method="POST",path="/api/v1/mcp",headers=headers,body=strings.clone(`{"jsonrpc":"2.0","id":70,"method":"tools/list"}`,context.temp_allocator)})
	return listed.body
}

mcp_skills_test :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,view:mcp.Access_View,raw:string) {
	if !mcp_skills_test_setup(t,g,h,view,raw) do return
	// The catalog shows the read tools; without mcp:skills:write the install
	// tool is hidden and refused before any work.
	listed:=mcp_skills_test_listed(t,h,headers)
	for tool in ([]string{"skills.list","skills.get","skills.usage"}) do testing.expect(t,strings.contains(listed,strings.concatenate({`"`,tool,`"`},context.temp_allocator)),tool)
	testing.expect(t,!strings.contains(listed,`"skills.install"`))
	hidden:=mcp_apps_test_error(t,mcp_task_test_call(h,headers,"skills.install",json.Object{"slug"=json.String("release-notes"),"scope_kind"=json.String("global")}))
	testing.expect_value(t,hidden,"scope_missing")

	// skills.list: built-ins plus the owner's catalog skill with opened text.
	all:=mcp_task_test_call(h,headers,"skills.list",json.Object{"limit"=json.Integer(100)})
	testing.expectf(t,!strings.contains(all.body,"vault:v2:") && !strings.contains(all.body,"foreign-skill") && !strings.contains(all.body,"Other secret"),"no sealed text, no other owner: %s",all.body)
	page:=mcp_task_test_output(t,all);if page==nil do return
	rows,_:=page["skills"].(json.Array)
	testing.expect(t,len(rows)==len(contracts.AGENT_SCAFFOLD_SKILLS)+1,"built-ins plus one catalog skill")
	mine:json.Object
	for item in rows {row,_:=item.(json.Object);if row["slug"].(json.String)=="release-notes" do mine=row}
	if !testing.expect(t,mine!=nil) do return
	testing.expect(t,mine["title"].(json.String)=="Release notes" && mine["description"].(json.String)=="How to write release notes" && mine["source"].(json.String)=="user")
	testing.expect_value(t,mine["loads_30d"].(json.Integer),2)
	_,list_body:=mine["body"];testing.expect(t,!list_body,"the list never carries a body")
	// Filters and keyset paging on the slug.
	users:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"skills.list",json.Object{"source"=json.String("user")}))
	if users!=nil {urows,_:=users["skills"].(json.Array);testing.expect_value(t,len(urows),1)}
	first:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"skills.list",json.Object{"limit"=json.Integer(1)}))
	if first!=nil {
		frows,_:=first["skills"].(json.Array);testing.expect_value(t,len(frows),1)
		cursor,_:=first["next_cursor"].(json.String);more,_:=first["has_more"].(json.Boolean)
		testing.expect(t,more && cursor!="")
		second:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"skills.list",json.Object{"limit"=json.Integer(1),"cursor"=json.String(string(cursor))}))
		if second!=nil {
			srows,_:=second["skills"].(json.Array)
			if testing.expect_value(t,len(srows),1) {a,_:=frows[0].(json.Object);b,_:=srows[0].(json.Object);testing.expect(t,a["slug"].(json.String)<b["slug"].(json.String))}
		}
	}

	// skills.get: the opened body of a catalog skill; a built-in's compiled text.
	got:=mcp_task_test_call(h,headers,"skills.get",json.Object{"slug"=json.String("release-notes")})
	testing.expectf(t,!strings.contains(got.body,"vault:v2:"),"no sealed text: %s",got.body)
	detail:=mcp_task_test_output(t,got);if detail==nil do return
	skill,_:=detail["skill"].(json.Object)
	testing.expect(t,skill["body"].(json.String)=="Private skill body text" && skill["title"].(json.String)=="Release notes")
	testing.expect(t,!skill["read_only"].(json.Boolean) && skill["revision"].(json.Integer)==1 && !skill["files_omitted"].(json.Boolean))
	builtin:=contracts.AGENT_SCAFFOLD_SKILLS[0]
	bdetail:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"skills.get",json.Object{"slug"=json.String(builtin.slug)}))
	if bdetail!=nil {
		b,_:=bdetail["skill"].(json.Object)
		testing.expect(t,b["read_only"].(json.Boolean) && b["source"].(json.String)=="builtin" && b["body"].(json.String)==builtin.content)
	}
	// Another owner's skill and a missing one give the same fixed refusal.
	for slug in ([]string{"foreign-skill","missing-skill"}) {
		text:=mcp_apps_test_error(t,mcp_task_test_call(h,headers,"skills.get",json.Object{"slug"=json.String(slug)}))
		testing.expectf(t,strings.has_prefix(text,"not_found: check slug") && !strings.contains(text,slug) && !strings.contains(text,"Other secret"),"%s: %s",slug,text)
	}

	// skills.usage: grouped by skill for this owner only, with provider quality.
	report:=mcp_task_test_call(h,headers,"skills.usage",json.Object{"group_by"=json.String("skill")})
	testing.expectf(t,!strings.contains(report.body,"foreign-skill") && !strings.contains(report.body,"skl_other"),"other owner's usage: %s",report.body)
	usage:=mcp_task_test_output(t,report)
	if usage!=nil {
		urows,_:=usage["rows"].(json.Array)
		if testing.expect_value(t,len(urows),1) {r,_:=urows[0].(json.Object);testing.expect(t,r["key"].(json.String)=="release-notes" && r["loads"].(json.Integer)==2)}
		quality,_:=usage["quality"].(json.Array);testing.expect(t,len(quality)>0)
	}
	events:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"skills.usage",json.Object{"events"=json.Boolean(true),"slug"=json.String("release-notes"),"limit"=json.Integer(1)}))
	if events!=nil {
		erows,_:=events["events"].(json.Array);more,_:=events["has_more"].(json.Boolean)
		if testing.expect(t,len(erows)==1 && more) {e,_:=erows[0].(json.Object);testing.expect(t,e["signal"].(json.String)=="file_read" && e["slug"].(json.String)=="release-notes")}
	}
	foreign_usage:=mcp_apps_test_error(t,mcp_task_test_call(h,headers,"skills.usage",json.Object{"slug"=json.String("foreign-skill")}))
	testing.expect(t,strings.has_prefix(foreign_usage,"not_found: check "),foreign_usage)
}

mcp_skills_write_test :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,view:mcp.Access_View,raw:string) {
	if !mcp_skills_test_setup(t,g,h,view,raw) do return
	testing.expect(t,strings.contains(mcp_skills_test_listed(t,h,headers),`"skills.install"`))
	install:=json.Object{"slug"=json.String("release-notes"),"scope_kind"=json.String("global")}
	first:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"skills.install",install));if first==nil do return
	created,_:=first["created"].(json.Boolean);row,_:=first["install"].(json.Object)
	testing.expect(t,created && row["scope_kind"].(json.String)=="global" && row["enabled"].(json.Boolean))
	// One install per skill and scope: a repeat updates the same row.
	again:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"skills.install",install))
	if again!=nil {
		created_again,_:=again["created"].(json.Boolean);row_again,_:=again["install"].(json.Object)
		testing.expect(t,!created_again && row_again["install_id"].(json.String)==row["install_id"].(json.String))
	}
	// A disabled agent install excludes the skill for that agent.
	excluded:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"skills.install",json.Object{"slug"=json.String("release-notes"),"scope_kind"=json.String("agent"),"scope_id"=json.String("agt_placement"),"enabled"=json.Boolean(false)}))
	if excluded!=nil {erow,_:=excluded["install"].(json.Object);testing.expect(t,!erow["enabled"].(json.Boolean) && erow["scope_id"].(json.String)=="agt_placement")}
	detail:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"skills.get",json.Object{"slug"=json.String("release-notes")}))
	if detail!=nil {skill,_:=detail["skill"].(json.Object);installs,_:=skill["installs"].(json.Array);testing.expect_value(t,len(installs),2)}

	// Built-in skills are always installed: read-only, nothing written.
	builtin:=mcp_apps_test_error(t,mcp_task_test_call(h,headers,"skills.install",json.Object{"slug"=json.String(contracts.AGENT_SCAFFOLD_SKILLS[0].slug),"scope_kind"=json.String("global")}))
	testing.expect(t,strings.has_prefix(builtin,"skill_read_only"),builtin)
	// Another owner's skill or target, a missing pin and a missing target fail
	// with fixed text that never repeats the input.
	for call in ([]struct {args:json.Object,prefix:string}{
		{json.Object{"slug"=json.String("foreign-skill"),"scope_kind"=json.String("global")},"not_found: check "},
		{json.Object{"slug"=json.String("release-notes"),"scope_kind"=json.String("project"),"scope_id"=json.String("proj_skills_other")},"not_found: check "},
		{json.Object{"slug"=json.String("release-notes"),"scope_kind"=json.String("agent"),"scope_id"=json.String("agt_missing")},"not_found: check "},
		{json.Object{"slug"=json.String("release-notes"),"scope_kind"=json.String("project"),"scope_id"=json.String("proj_skills"),"pinned_revision"=json.Integer(5)},"invalid_arguments: pinned_revision"},
	}) {
		text:=mcp_apps_test_error(t,mcp_task_test_call(h,headers,"skills.install",call.args))
		testing.expectf(t,strings.has_prefix(text,call.prefix) && !strings.contains(text,"foreign") && !strings.contains(text,"proj_skills_other") && !strings.contains(text,"agt_missing"),"%v: %s",call.args,text)
	}
	project:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"skills.install",json.Object{"slug"=json.String("release-notes"),"scope_kind"=json.String("project"),"scope_id"=json.String("proj_skills"),"pinned_revision"=json.Integer(1)}))
	if project!=nil {prow,_:=project["install"].(json.Object);testing.expect(t,prow["pinned_revision"].(json.Integer)==1)}
	// Three installs for the caller (global, agent, project); the other owner's
	// catalog gained nothing.
	installs,ierr:=skill_service.list_skill_installs(&g.skills,mcp.control_auth(view.owner),"release-notes","","")
	testing.expect(t,ierr.code==.None && len(installs)==3)
	others,oerr:=skill_service.list_skill_installs(&g.skills,mcp.control_auth("usr_other"),"","","")
	testing.expect(t,oerr.code==.None && len(others)==0)
}
