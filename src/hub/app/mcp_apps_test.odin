#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import apps_service "odin_test:hub/service/apps"
import mcp "odin_test:hub/service/mcp"
import shells "odin_test:hub/service/shell_session"
import http "odin_test:hub/transport/http"

// MCP apps.list, apps.get and apps.runs against a real database, with a grant
// that holds mcp:apps:read and not mcp:apps:write. The app name and description
// are vault-sealed and come back opened through the hosted read relay.
@(test)
test_mcp_apps_reads_status_secrets_and_runs :: proc(t:^testing.T) {
	mcp_task_test_fixture(t,#load("../../../tests/fixtures/mcp_apps_v2.json",string),true,apps=true)
}

mcp_apps_test_error :: proc(t:^testing.T,response:http.Response)->string {
	outer:struct {result:struct {content:[]struct {text:string},isError:bool}}
	if !testing.expectf(t,json.unmarshal_string(response.body,&outer,.JSON,context.temp_allocator)==nil && outer.result.isError && len(outer.result.content)==1,"expected a tool error: %s",response.body) do return ""
	return outer.result.content[0].text
}
mcp_apps_test_seal :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,view:mcp.Access_View,raw,text:string)->string {
	op:=mcp.Control_Transform{tool="tasks.comment",body=text}
	sealed:=mcp.hosted_with_access(&g.mcp_delegation,h.delegation.grant_directory,raw,view.client,mcp.control_hosted_transform,&op)
	out:struct {body:string}
	if !testing.expect(t,sealed.error=="" && json.unmarshal_string(sealed.response,&out,.JSON,context.temp_allocator)==nil && strings.has_prefix(out.body,"vault:v2:")) do return ""
	return out.body
}

mcp_apps_test :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,view:mcp.Access_View,raw:string) {
	owner:=view.owner
	g.repos.apps=sqlite.new_app_repository(&g.sqlite_apps,&g.db)
	g.experiment_repo=sqlite.new_experiment_repository(&g.sqlite_experiments,&g.db)
	g.apps=apps_service.Service{factory=&g.uow_factory,clock=&g.clock,ids=&g.ids}
	g.apps.machine.prepare_status=proc(ctx:rawptr,target:shells.App_Target,commit:string)->(apps_service.Prepare_Status,domain.Domain_Error) {
		if target.bridge_id=="brg_apps_off" do return {},domain.domain_error(.Bridge_Offline,"offline")
		return {},{}
	}
	h.apps=mcp_apps_call

	// The catalog shows the read tools for this grant; write never implies read.
	listed:=http.mcp_control_handler(h,{method="POST",path="/api/v1/mcp",headers=headers,body=strings.clone(`{"jsonrpc":"2.0","id":60,"method":"tools/list"}`,context.temp_allocator)})
	for tool in ([]string{"apps.list","apps.get","apps.runs"}) do testing.expect(t,strings.contains(listed.body,strings.concatenate({`"`,tool,`"`},context.temp_allocator)),tool)
	testing.expect(t,!mcp.scope_allows_tool("mcp:chains mcp:apps:write","apps.list") && !mcp.scope_allows_tool("mcp:chains mcp:apps:write","apps.runs"))
	// Without mcp:apps:write the write tools are hidden and refused before any work.
	for tool in ([]string{"apps.create","apps.update","apps.configure"}) do testing.expect(t,!strings.contains(listed.body,strings.concatenate({`"`,tool,`"`},context.temp_allocator)),tool)
	h.mutate_apps=mcp_apps_write
	hidden:=mcp_apps_test_error(t,mcp_task_test_call(h,headers,"apps.configure",json.Object{"request_id"=json.String("r1"),"app_id"=json.String("app_mine"),"env"=json.String("prod"),"action"=json.String("check")}))
	testing.expect_value(t,hidden,"scope_missing")

	// The experiment is off by default: one fixed code, nothing of the input echoed.
	off:=mcp_apps_test_error(t,mcp_task_test_call(h,headers,"apps.get",json.Object{"app_id"=json.String("app_secret_probe")}))
	testing.expect_value(t,off,mcp.APPS_EXPERIMENT_DISABLED)
	set_ok,_:=iface.experiment_set(&g.experiment_repo,{owner_user_id=owner,key=domain.APPS_EXPERIMENT_KEY,enabled=true,updated_at="2026-12-03T00:00:00Z"})
	if !testing.expect(t,set_ok) do return

	name:=mcp_apps_test_seal(t,g,h,view,raw,"Private app name");description:=mcp_apps_test_seal(t,g,h,view,raw,"Private app description")
	if name=="" || description=="" do return
	head:=strings.repeat("c",40,context.temp_allocator);published:=strings.repeat("a",40,context.temp_allocator)
	seed:=strings.concatenate({`
		INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,created_at,updated_at) VALUES ('proj_apps','`,owner,`','P','p-apps','/p','t','t'),('proj_other','usr_other','O','o','/o','t','t');
		INSERT INTO apps(app_id,owner_user_id,project_id,slug,name,description,manifest_path,release_kind,release_ref,created_at,updated_at) VALUES
			('app_mine','`,owner,`','proj_apps','mine','`,name,`','`,description,`','.ninjy/apps/mine.json','branch','main','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z'),
			('app_other','usr_other','proj_other','other','Other secret title','','.ninjy/apps/other.json','branch','main','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z');
		INSERT INTO app_envs(env_id,app_id,owner_user_id,name,url_label,desired_state,desired_changed_by_kind,desired_changed_by_id,desired_changed_at,created_at) VALUES
			('appenv_prod','app_mine','`,owner,`','prod','mine-prod','stopped','user','`,owner,`','t','t'),
			('appenv_dev','app_mine','`,owner,`','dev','mine-dev','running','user','`,owner,`','t','t'),
			('appenv_other','app_other','usr_other','prod','other-prod','stopped','user','usr_other','t','t');
		INSERT INTO app_versions(version_id,app_id,owner_user_id,number,source_ref,commit_sha,manifest_hash,created_at) VALUES
			('appver_1','app_mine','`,owner,`',1,'main','`,published,`','h1','2026-12-01T01:00:00Z'),
			('appver_2','app_mine','`,owner,`',2,'main','`,published,`','h2','2026-12-01T02:00:00Z');
		UPDATE apps SET newest_version_id='appver_2',checked_at='2026-12-01T03:00:00Z',check_error='' WHERE app_id='app_mine';
		INSERT INTO app_runs(run_id,app_id,env_id,owner_user_id,version_id,source,commit_sha,status,inputs_json,started_by_kind,started_by_id,created_at,bridge_id,finished_at,desired) VALUES
			('apprun_old','app_mine','appenv_dev','`,owner,`',NULL,'dev','`,head,`','stopped','{}','internal','`,owner,`','2026-12-02T00:00:00Z','brg_apps_on','2026-12-02T00:30:00Z','stopped'),
			('apprun_new','app_mine','appenv_dev','`,owner,`',NULL,'dev','`,head,`','running','{"rows":3}','internal','`,owner,`','2026-12-02T01:00:00Z','brg_apps_on','','running'),
			('apprun_other','app_other','appenv_other','usr_other',NULL,'dev','`,head,`','running','{}','user','usr_other','2026-12-02T01:00:00Z','brg_x','','running');
		INSERT INTO app_processes(process_id,run_id,owner_user_id,name,role,bridge_id,status) VALUES ('appproc_web','apprun_new','`,owner,`','web','app','brg_apps_on','running');
		INSERT INTO app_packages(app_id,owner_user_id,commit_sha,manifest_hash,package_json,updated_at) VALUES
			('app_mine','`,owner,`','`,head,`','h3','{"processes":[{"name":"web","role":"app","secrets":["API_KEY","DB_URL"]}],"scripts":[{"name":"migrate","role":"app","secrets":["DB_URL","MIGRATE_TOKEN"]}]}','t');
		INSERT INTO app_secrets(secret_id,env_id,owner_user_id,name,version,sealed,changed_by_kind,changed_by_id,created_at,changed_at) VALUES
			('appsec_api','appenv_dev','`,owner,`','API_KEY',2,'`,name,`','user','`,owner,`','t','2026-12-02T00:00:00Z'),
			('appsec_db','appenv_dev','`,owner,`','DB_URL',3,'','user','`,owner,`','t','2026-12-02T00:00:00Z');
		INSERT INTO app_bindings(env_id,owner_user_id,role,bridge_id,updated_at) VALUES ('appenv_dev','`,owner,`','app','brg_apps_off','t');
		INSERT INTO app_grants(env_id,owner_user_id,bridge_id,updated_at) VALUES ('appenv_dev','`,owner,`','brg_apps_on','2026-12-02T00:00:00Z');`},context.temp_allocator)
	if !testing.expect(t,sqlite.exec(&g.db,seed),"seed apps") do return

	// apps.list: plaintext name and description, both environments, other owners invisible.
	list:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"apps.list",json.Object{}));if list==nil do return
	rows,_:=list["apps"].(json.Array)
	if !testing.expect_value(t,len(rows),1) do return
	row,_:=rows[0].(json.Object)
	testing.expect(t,row["app_id"].(json.String)=="app_mine" && row["name"].(json.String)=="Private app name" && row["description"].(json.String)=="Private app description")
	envs,_:=row["envs"].(json.Array);testing.expect_value(t,len(envs),2)
	scoped:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"apps.list",json.Object{"project_id"=json.String("proj_apps")}))
	if scoped!=nil {srows,_:=scoped["apps"].(json.Array);testing.expect_value(t,len(srows),1)}
	foreign_project:=mcp_apps_test_error(t,mcp_task_test_call(h,headers,"apps.list",json.Object{"project_id"=json.String("proj_other")}))
	testing.expect(t,strings.has_prefix(foreign_project,"not_found: check project_id") && !strings.contains(foreign_project,"proj_other"))

	// apps.get: versions newest first, grant state per bridge, secret status without values.
	got:=mcp_task_test_call(h,headers,"apps.get",json.Object{"app_id"=json.String("app_mine")})
	testing.expectf(t,!strings.contains(got.body,"vault:v2:"),"no sealed value or ciphertext: %s",got.body)
	detail:=mcp_task_test_output(t,got);if detail==nil do return
	app,_:=detail["app"].(json.Object)
	testing.expect(t,app["name"].(json.String)=="Private app name")
	versions,_:=app["versions"].(json.Array)
	if testing.expect_value(t,len(versions),2) {first,_:=versions[0].(json.Object);testing.expect(t,first["number"].(json.Integer)==2 && first["newest"].(json.Boolean))}
	envs,_=app["envs"].(json.Array)
	dev:json.Object
	for item in envs {env,_:=item.(json.Object);if env["name"].(json.String)=="dev" do dev=env}
	if !testing.expect(t,dev!=nil) do return
	testing.expect(t,dev["status"].(json.String)=="running")
	grants,_:=dev["grants"].(json.Array);states:=make(map[string]string,context.temp_allocator)
	for item in grants {grant,_:=item.(json.Object);states[string(grant["bridge_id"].(json.String))]=string(grant["state"].(json.String))}
	testing.expect(t,states["brg_apps_on"]=="granted" && states["brg_apps_off"]=="bridge_offline")
	secrets,_:=dev["secrets"].(json.Array);set:=make(map[string]bool,context.temp_allocator)
	for item in secrets {secret,_:=item.(json.Object);set[string(secret["name"].(json.String))]=bool(secret["set"].(json.Boolean));_,has_value:=secret["sealed"];testing.expect(t,!has_value)}
	testing.expect(t,len(set)==2 && set["API_KEY"] && !set["DB_URL"])
	missing,_:=dev["secrets_missing"].(json.Array)
	if testing.expect_value(t,len(missing),2) {testing.expect(t,missing[0].(json.String)=="DB_URL" && missing[1].(json.String)=="MIGRATE_TOKEN")}
	testing.expect(t,dev["package_known"].(json.Boolean))

	// apps.runs: history newest first with a limit, and one run with its processes.
	history:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"apps.runs",json.Object{"app_id"=json.String("app_mine"),"env"=json.String("dev"),"limit"=json.Integer(1)}))
	if history!=nil {runs,_:=history["runs"].(json.Array);if testing.expect_value(t,len(runs),1) {first,_:=runs[0].(json.Object);testing.expect(t,first["run_id"].(json.String)=="apprun_new")}}
	one:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"apps.runs",json.Object{"run_id"=json.String("apprun_new")}))
	if one!=nil {
		run,_:=one["run"].(json.Object);processes,_:=run["processes"].(json.Array)
		testing.expect(t,run["bridge_id"].(json.String)=="brg_apps_on" && len(processes)==1)
		inputs,_:=run["inputs"].(json.Object);testing.expect(t,inputs["rows"].(json.Integer)==3)
	}

	// Another owner's app or run, and a missing one, give the same fixed refusal.
	for call in ([]struct {tool:string,args:json.Object}{
		{"apps.get",json.Object{"app_id"=json.String("app_other")}},
		{"apps.get",json.Object{"app_id"=json.String("app_missing")}},
		{"apps.runs",json.Object{"run_id"=json.String("apprun_other")}},
		{"apps.runs",json.Object{"app_id"=json.String("app_other"),"env"=json.String("prod")}},
	}) {
		text:=mcp_apps_test_error(t,mcp_task_test_call(h,headers,call.tool,call.args))
		testing.expectf(t,strings.has_prefix(text,"not_found: check ") && !strings.contains(text,"other") && !strings.contains(text,"missing") && !strings.contains(text,"Other secret title"),"%s: %s",call.tool,text)
	}
	// Argument shape: run_id excludes app_id/env/limit; app_id+env are required otherwise.
	for bad in ([]struct {tool:string,args:json.Object}{
		{"apps.runs",json.Object{"run_id"=json.String("apprun_new"),"env"=json.String("dev")}},
		{"apps.runs",json.Object{"app_id"=json.String("app_mine")}},
		{"apps.runs",json.Object{"app_id"=json.String("app_mine"),"env"=json.String("staging")}},
		{"apps.runs",json.Object{"app_id"=json.String("app_mine"),"env"=json.String("dev"),"limit"=json.Integer(201)}},
		{"apps.get",json.Object{}},
		{"apps.get",json.Object{"app_id"=json.String("proj_apps")}},
		{"apps.list",json.Object{"app_id"=json.String("app_mine")}},
	}) {_,valid:=http.mcp_arguments(bad.tool,bad.args);testing.expect(t,!valid,bad.tool)}
}
