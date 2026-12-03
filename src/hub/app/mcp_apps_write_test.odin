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

// MCP apps.create, apps.update, apps.configure (and apps.control) against a real database, with
// a grant that holds mcp:apps:read and mcp:apps:write. Name and description are
// sealed through the hosted relay; request_ids replay; refusals are fixed codes.
@(test)
test_mcp_apps_create_update_configure :: proc(t:^testing.T) {
	mcp_task_test_fixture(t,#load("../../../tests/fixtures/mcp_apps_write_v2.json",string),true,apps_write=true)
}

MCP_APPS_TEST_COMMIT :: "dddddddddddddddddddddddddddddddddddddddd"

mcp_apps_write_test :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,view:mcp.Access_View,raw:string) {
	owner:=view.owner
	g.repos.apps=sqlite.new_app_repository(&g.sqlite_apps,&g.db)
	g.experiment_repo=sqlite.new_experiment_repository(&g.sqlite_experiments,&g.db)
	g.apps=apps_service.Service{factory=&g.uow_factory,clock=&g.clock,ids=&g.ids}
	g.apps.machine.prepare_status=proc(ctx:rawptr,target:shells.App_Target,commit:string)->(apps_service.Prepare_Status,domain.Domain_Error) {return {},{}}
	g.apps.machine.release=proc(ctx:rawptr,target:shells.App_Target,wanted:shells.App_Release_Wanted)->(apps_service.Release,domain.Domain_Error) {
		if target.bridge_id!="brg_apps_mine" do return {},{code=.Conflict,cause="grant_missing",message="no grant for brg_apps_mine's secret rule"}
		processes:=make([]apps_service.Package_Process,1,context.temp_allocator);processes[0]={name="web",role="web"}
		return {commit=MCP_APPS_TEST_COMMIT,ref="main",manifest_hash="h9",reported={processes=processes}},{}
	}
	h.apps=mcp_apps_call
	h.mutate_apps=mcp_apps_write
	call:=proc(h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,tool:string,args:json.Object)->http.Response {return mcp_task_test_call(h,headers,tool,args)}

	listed:=http.mcp_control_handler(h,{method="POST",path="/api/v1/mcp",headers=headers,body=strings.clone(`{"jsonrpc":"2.0","id":61,"method":"tools/list"}`,context.temp_allocator)})
	for tool in ([]string{"apps.create","apps.update","apps.configure"}) do testing.expect(t,strings.contains(listed.body,strings.concatenate({`"`,tool,`"`},context.temp_allocator)),tool)

	create_args:=json.Object{"request_id"=json.String("create_1"),"project_id"=json.String("proj_apps"),"name"=json.String("Private app name"),"description"=json.String("Private description"),"manifest_path"=json.String(".ninjy/apps/web.json"),"release"=json.Object{"kind"=json.String("branch"),"ref"=json.String("main")}}
	off:=mcp_apps_test_error(t,call(h,headers,"apps.create",create_args))
	testing.expect_value(t,off,mcp.APPS_EXPERIMENT_DISABLED)
	set_ok,_:=iface.experiment_set(&g.experiment_repo,{owner_user_id=owner,key=domain.APPS_EXPERIMENT_KEY,enabled=true,updated_at="2026-12-03T00:00:00Z"})
	if !testing.expect(t,set_ok) do return
	seed:=strings.concatenate({`
		INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,created_at,updated_at) VALUES ('proj_apps','`,owner,`','P','p-apps','/p','t','t'),('proj_other','usr_other','O','o','/o','t','t');
		INSERT INTO bridges(bridge_id,owner_user_id,created_at,updated_at) VALUES ('brg_apps_mine','`,owner,`','t','t'),('brg_apps_other','usr_other','t','t');`},context.temp_allocator)
	if !testing.expect(t,sqlite.exec(&g.db,seed),"seed") do return

	// apps.create: sealed text stored, ids returned, the name never echoed.
	created:=call(h,headers,"apps.create",create_args)
	testing.expectf(t,!strings.contains(created.body,"Private app name"),"no name in the result: %s",created.body)
	first:=mcp_task_test_output(t,created);if first==nil do return
	app_id:=string(first["app_id"].(json.String))
	testing.expect(t,strings.has_prefix(app_id,"app_") && first["slug"].(json.String)=="web" && first["changed"].(json.Boolean))
	stored,serr:=apps_service.get_app(&g.apps,mcp.control_auth(owner),app_id)
	testing.expect(t,serr.code==.None && domain.is_vault_armored(stored.app.name) && domain.is_vault_armored(stored.app.description) && len(stored.envs)==2)
	got:=mcp_task_test_output(t,call(h,headers,"apps.get",json.Object{"app_id"=json.String(app_id)}));if got==nil do return
	app,_:=got["app"].(json.Object)
	testing.expect(t,app["name"].(json.String)=="Private app name" && app["description"].(json.String)=="Private description")
	revision:=string(app["revision"].(json.String))
	testing.expect_value(t,revision,string(first["revision"].(json.String)))

	// Replay: same request_id and arguments give the stored result; changed ones conflict.
	replay:=mcp_task_test_output(t,call(h,headers,"apps.create",create_args))
	if replay!=nil do testing.expect(t,replay["app_id"].(json.String)==json.String(app_id) && replay["replayed"].(json.Boolean))
	changed_args:=json.Object{};for k,v in create_args do changed_args[k]=v;changed_args["name"]=json.String("Another name")
	testing.expect_value(t,mcp_apps_test_error(t,call(h,headers,"apps.create",changed_args)),"idempotency_conflict")
	// Another app with this slug, and another owner's project.
	again:=json.Object{};for k,v in create_args do again[k]=v;again["request_id"]=json.String("create_2")
	testing.expect_value(t,mcp_apps_test_error(t,call(h,headers,"apps.create",again)),"app_exists")
	foreign_args:=json.Object{};for k,v in create_args do foreign_args[k]=v;foreign_args["request_id"]=json.String("create_3");foreign_args["project_id"]=json.String("proj_other")
	text:=mcp_apps_test_error(t,call(h,headers,"apps.create",foreign_args))
	testing.expect(t,strings.has_prefix(text,"not_found: check project_id") && !strings.contains(text,"proj_other"))

	// apps.update: the revision guards, a new rule asks for grants again.
	stale:=mcp_apps_test_error(t,call(h,headers,"apps.update",json.Object{"request_id"=json.String("update_0"),"app_id"=json.String(app_id),"expected_revision"=json.String(strings.repeat("0",64,context.temp_allocator)),"name"=json.String("Renamed")}))
	testing.expectf(t,strings.has_prefix(stale,"revision_conflict: read apps.get again"),"%s",stale)
	updated:=mcp_task_test_output(t,call(h,headers,"apps.update",json.Object{"request_id"=json.String("update_1"),"app_id"=json.String(app_id),"expected_revision"=json.String(revision),"name"=json.String("Renamed app"),"release"=json.Object{"kind"=json.String("tag"),"ref"=json.String("v*")}}))
	if updated==nil do return
	testing.expect(t,updated["changed"].(json.Boolean) && updated["regrant_required"].(json.Boolean) && updated["revision"].(json.String)!=json.String(revision))
	revision=string(updated["revision"].(json.String))
	same:=mcp_task_test_output(t,call(h,headers,"apps.update",json.Object{"request_id"=json.String("update_2"),"app_id"=json.String(app_id),"expected_revision"=json.String(revision),"release"=json.Object{"kind"=json.String("tag"),"ref"=json.String("v*")}}))
	if same!=nil do testing.expect(t,same["status"].(json.String)=="noop" && !same["changed"].(json.Boolean) && same["revision"].(json.String)==json.String(revision))
	got=mcp_task_test_output(t,call(h,headers,"apps.get",json.Object{"app_id"=json.String(app_id)}))
	if got!=nil {app,_=got["app"].(json.Object);rule,_:=app["release"].(json.Object);testing.expect(t,app["name"].(json.String)=="Renamed app" && rule["kind"].(json.String)=="tag" && app["revision"].(json.String)==json.String(revision))}

	// apps.configure bind/unbind: own bridges only, noop when unchanged.
	configure:=proc(request,app_id,env,action,role,bridge:string)->json.Object {
		args:=json.Object{"request_id"=json.String(request),"app_id"=json.String(app_id),"env"=json.String(env),"action"=json.String(action)}
		if role!="" do args["role"]=json.String(role)
		if bridge!="" do args["bridge_id"]=json.String(bridge)
		return args
	}
	bound:=mcp_task_test_output(t,call(h,headers,"apps.configure",configure("bind_1",app_id,"prod","bind","web","brg_apps_mine")))
	if bound!=nil do testing.expect(t,bound["status"].(json.String)=="completed" && bound["changed"].(json.Boolean) && bound["bridge_id"].(json.String)=="brg_apps_mine")
	noop:=mcp_task_test_output(t,call(h,headers,"apps.configure",configure("bind_2",app_id,"prod","bind","web","brg_apps_mine")))
	if noop!=nil do testing.expect(t,noop["status"].(json.String)=="noop")
	foreign_bridge:=mcp_apps_test_error(t,call(h,headers,"apps.configure",configure("bind_3",app_id,"prod","bind","web","brg_apps_other")))
	testing.expectf(t,strings.has_prefix(foreign_bridge,"not_found: check bridge_id") && !strings.contains(foreign_bridge,"brg_apps_other"),"%s",foreign_bridge)
	other_app:=mcp_apps_test_error(t,call(h,headers,"apps.configure",configure("bind_4","app_missing","prod","bind","web","brg_apps_mine")))
	testing.expectf(t,strings.has_prefix(other_app,"not_found: check app_id") && !strings.contains(other_app,"app_missing"),"%s",other_app)
	dev_bound:=mcp_task_test_output(t,call(h,headers,"apps.configure",configure("bind_dev",app_id,"dev","bind","web","brg_apps_mine")))
	if dev_bound!=nil do testing.expect(t,dev_bound["changed"].(json.Boolean))
	unbound:=mcp_task_test_output(t,call(h,headers,"apps.configure",configure("unbind_1",app_id,"dev","unbind","web","")))
	if unbound!=nil do testing.expect(t,unbound["status"].(json.String)=="completed")
	unbound_again:=mcp_task_test_output(t,call(h,headers,"apps.configure",configure("unbind_2",app_id,"dev","unbind","web","")))
	if unbound_again!=nil do testing.expect(t,unbound_again["status"].(json.String)=="noop")

	// check: the look runs through the bound bridge and records the version.
	checked:=mcp_task_test_output(t,call(h,headers,"apps.configure",configure("check_1",app_id,"prod","check","","")))
	if checked!=nil do testing.expect(t,checked["found"].(json.Boolean) && checked["commit"].(json.String)==MCP_APPS_TEST_COMMIT && strings.has_prefix(string(checked["version_id"].(json.String)),"appver_"))
	replayed_check:=mcp_task_test_output(t,call(h,headers,"apps.configure",configure("check_1",app_id,"prod","check","","")))
	if replayed_check!=nil && checked!=nil do testing.expect(t,replayed_check["version_id"].(json.String)==checked["version_id"].(json.String))
	// Now the package is known: an undeclared role is refused with a fixed code.
	testing.expect_value(t,mcp_apps_test_error(t,call(h,headers,"apps.configure",configure("bind_5",app_id,"prod","bind","gpu","brg_apps_mine"))),MCP_APPS_ROLE_UNKNOWN)
	// A failed look is a result with a reason code, never the bridge's message.
	if !testing.expect(t,sqlite.exec(&g.db,`INSERT INTO bridges(bridge_id,owner_user_id,created_at,updated_at) SELECT 'brg_apps_x',owner_user_id,'t','t' FROM bridges WHERE bridge_id='brg_apps_mine';UPDATE app_bindings SET bridge_id='brg_apps_x' WHERE role='web';`),"rebind") do return
	failed:=call(h,headers,"apps.configure",configure("check_2",app_id,"prod","check","",""))
	testing.expectf(t,!strings.contains(failed.body,"secret rule"),"no bridge message: %s",failed.body)
	failed_out:=mcp_task_test_output(t,failed)
	if failed_out!=nil do testing.expect(t,!failed_out["found"].(json.Boolean) && failed_out["reason"].(json.String)=="grant_missing")

	// Argument shapes.
	for bad in ([]struct {tool:string,args:json.Object}{
		{"apps.configure",configure("x",app_id,"staging","check","","")},
		{"apps.configure",configure("x",app_id,"prod","bind","web","")},
		{"apps.configure",configure("x",app_id,"prod","unbind","web","brg_apps_mine")},
		{"apps.configure",configure("x",app_id,"prod","check","web","")},
		{"apps.configure",configure("x",app_id,"prod","grant","web","brg_apps_mine")},
		{"apps.configure",configure("x",app_id,"prod","bind","bad role","brg_apps_mine")},
		{"apps.update",json.Object{"request_id"=json.String("x"),"app_id"=json.String(app_id),"expected_revision"=json.String(revision)}},
		{"apps.update",json.Object{"request_id"=json.String("x"),"app_id"=json.String(app_id),"expected_revision"=json.String(revision),"manifest_path"=json.String(".ninjy/apps/web.json")}},
		{"apps.create",json.Object{"request_id"=json.String("x"),"project_id"=json.String("proj_apps"),"name"=json.String("n"),"manifest_path"=json.String("apps/web.json"),"release"=json.Object{"kind"=json.String("branch"),"ref"=json.String("main")}}},
		{"apps.create",json.Object{"request_id"=json.String("x"),"project_id"=json.String("proj_apps"),"name"=json.String("n"),"manifest_path"=json.String(".ninjy/apps/web.json"),"release"=json.Object{"kind"=json.String("commit"),"ref"=json.String("main")}}},
		{"apps.create",json.Object{"request_id"=json.String("x"),"project_id"=json.String("proj_apps"),"name"=json.String("   "),"manifest_path"=json.String(".ninjy/apps/web.json"),"release"=json.Object{"kind"=json.String("branch"),"ref"=json.String("main")}}},
		{"apps.create",json.Object{"request_id"=json.String("x"),"project_id"=json.String("proj_apps"),"name"=json.String("n"),"manifest_path"=json.String(".ninjy/apps/web.json"),"release"=json.Object{"kind"=json.String("branch"),"ref"=json.String("main")},"secrets"=json.Object{}}},
	}) {_,valid:=http.mcp_arguments(bad.tool,bad.args);testing.expect(t,!valid,bad.tool)}

	mcp_apps_control_test(t,g,h,headers,view,app_id)
}
