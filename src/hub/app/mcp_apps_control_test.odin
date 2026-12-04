#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"
import apps_service "odin_test:hub/service/apps"
import mcp "odin_test:hub/service/mcp"
import http "odin_test:hub/transport/http"

// MCP apps.control, run from test_mcp_apps_create_update_configure once the app
// exists with prod version 1 (web on brg_apps_mine). Runs record the AI
// connection; request_ids replay; scripts take plain inputs only; a start
// without its secrets names them and nothing else.
mcp_apps_control_test :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,view:mcp.Access_View,app_id:string) {
	control:=proc(request,app_id,env,action:string,extra:json.Object=nil)->json.Object {
		args:=json.Object{"request_id"=json.String(request),"app_id"=json.String(app_id),"env"=json.String(env),"action"=json.String(action)}
		for k,v in extra do args[k]=v
		return args
	}
	call:=proc(h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,args:json.Object)->http.Response {return mcp_task_test_call(h,headers,"apps.control",args)}
	run_of:=proc(out:json.Object)->json.Object {run,_:=out["run"].(json.Object);return run}
	actor_is_mcp:=proc(run:json.Object,field,grant:string)->bool {
		by,_:=run[field].(json.Object)
		return by["kind"].(json.String)=="mcp" && by["id"].(json.String)==json.String(grant)
	}
	finish_all:=proc(g:^App_Graph)->bool {return sqlite.exec(&g.db,`UPDATE app_runs SET finished_at='t',status='stopped' WHERE finished_at='';`)}
	if !testing.expect(t,sqlite.exec(&g.db,`UPDATE app_bindings SET bridge_id='brg_apps_mine' WHERE role='web';`),"rebind") do return

	listed:=http.mcp_control_handler(h,{method="POST",path="/api/v1/mcp",headers=headers,body=strings.clone(`{"jsonrpc":"2.0","id":62,"method":"tools/list"}`,context.temp_allocator)})
	testing.expect(t,strings.contains(listed.body,`"apps.control"`),"apps.control listed")

	// start: the newest version, started by this AI connection.
	started:=mcp_task_test_output(t,call(h,headers,control("start_1",app_id,"prod","start")));if started==nil do return
	run:=run_of(started)
	run_id:=string(run["run_id"].(json.String))
	testing.expectf(t,started["status"].(json.String)=="completed" && started["changed"].(json.Boolean) && started["action"].(json.String)=="start","%v",started)
	testing.expectf(t,actor_is_mcp(run,"started_by",view.grant) && run["desired"].(json.String)=="running","%v",run)
	// The same request_id replays; changed arguments conflict; asking again for what runs is noop.
	replayed:=mcp_task_test_output(t,call(h,headers,control("start_1",app_id,"prod","start")))
	if replayed!=nil do testing.expect(t,run_of(replayed)["run_id"].(json.String)==json.String(run_id))
	testing.expect_value(t,mcp_apps_test_error(t,call(h,headers,control("start_1",app_id,"prod","start",{"version"=json.Integer(1)}))),"idempotency_conflict")
	again:=mcp_task_test_output(t,call(h,headers,control("start_2",app_id,"prod","start")))
	if again!=nil do testing.expect(t,again["status"].(json.String)=="noop" && !again["changed"].(json.Boolean) && run_of(again)["run_id"].(json.String)==json.String(run_id))

	// restart replaces the run; stop records who stopped it; a second stop is noop.
	restarted:=mcp_task_test_output(t,call(h,headers,control("restart_1",app_id,"prod","restart")));if restarted==nil do return
	new_id:=string(run_of(restarted)["run_id"].(json.String))
	testing.expect(t,new_id!=run_id && actor_is_mcp(run_of(restarted),"started_by",view.grant))
	stopped:=mcp_task_test_output(t,call(h,headers,control("stop_1",app_id,"prod","stop")));if stopped==nil do return
	testing.expectf(t,stopped["changed"].(json.Boolean) && run_of(stopped)["run_id"].(json.String)==json.String(new_id) && run_of(stopped)["desired"].(json.String)=="stopped" && actor_is_mcp(run_of(stopped),"stopped_by",view.grant),"%v",stopped)
	stopped_again:=mcp_task_test_output(t,call(h,headers,control("stop_2",app_id,"prod","stop")))
	if stopped_again!=nil do testing.expect(t,stopped_again["status"].(json.String)=="noop")
	// The environment records the AI connection as the one that last changed it.
	got:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"apps.get",json.Object{"app_id"=json.String(app_id)}))
	if got!=nil {
		app,_:=got["app"].(json.Object);envs,_:=app["envs"].(json.Array)
		for e in envs {env,_:=e.(json.Object);if env["name"].(json.String)=="prod" do testing.expect(t,env["desired"].(json.String)=="stopped")}
	}
	row_kind,row_id:=mcp_apps_control_test_desired_by(g,view.owner,app_id)
	testing.expect(t,row_kind=="mcp" && row_id==view.grant,row_kind)
	if !testing.expect(t,finish_all(g)) do return

	// rollback with nothing before version 1 is refused with its code.
	testing.expect_value(t,mcp_apps_test_error(t,call(h,headers,control("rollback_1",app_id,"prod","rollback"))),"no_previous_version")
	rolled:=mcp_task_test_output(t,call(h,headers,control("rollback_2",app_id,"prod","rollback",{"version"=json.Integer(1)})))
	if rolled!=nil do testing.expect(t,actor_is_mcp(run_of(rolled),"started_by",view.grant))
	missing_version:=mcp_apps_test_error(t,call(h,headers,control("start_9",app_id,"prod","start",{"version"=json.Integer(7)})))
	testing.expectf(t,strings.has_prefix(missing_version,"not_found: check app_id, env, version and run_id"),"%s",missing_version)
	if !testing.expect(t,finish_all(g)) do return

	// stop_run: only a run of this app and environment; an ended run is noop.
	// A run of the same app's dev environment is not one of prod.
	other_env:=strings.concatenate({`INSERT INTO app_runs(run_id,app_id,env_id,owner_user_id,version_id,source,commit_sha,status,inputs_json,started_by_kind,started_by_id,created_at,bridge_id,finished_at,desired)
		SELECT 'apprun_alien',app_id,env_id,owner_user_id,NULL,'dev','`,MCP_APPS_TEST_COMMIT,`','running','{}','user',owner_user_id,'t','brg_apps_mine','','running' FROM app_envs WHERE app_id='`,app_id,`' AND name='dev';`},context.temp_allocator)
	if !testing.expect(t,sqlite.exec(&g.db,other_env),"dev run") do return
	alien:=mcp_apps_test_error(t,call(h,headers,control("stop_run_1",app_id,"prod","stop_run",{"run_id"=json.String("apprun_alien")})))
	testing.expectf(t,strings.has_prefix(alien,"not_found:") && !strings.contains(alien,"apprun_alien"),"%s",alien)
	ended_run:=mcp_task_test_output(t,call(h,headers,control("stop_run_2",app_id,"prod","stop_run",{"run_id"=json.String(new_id)})))
	if ended_run!=nil do testing.expect(t,ended_run["status"].(json.String)=="noop")

	// run_script (version 1: no look, which would store the bridge's package again):
	// plain inputs run and are stored; a secret input is refused with the fixed code.
	SCRIPTS :: `UPDATE app_packages SET package_json=json_set(package_json,'$.scripts',json('[{"name":"load","role":"web","inputs":"[{\"name\":\"title\",\"type\":\"text\",\"label\":\"Title\",\"required\":true},{\"name\":\"token\",\"type\":\"secret\",\"label\":\"Token\"}]"},{"name":"upload","role":"web","inputs":"[{\"name\":\"photo\",\"type\":\"file\",\"label\":\"Photo\",\"required\":true}]"}]'));`
	if !testing.expect(t,sqlite.exec(&g.db,SCRIPTS),"scripts") do return
	script:=mcp_task_test_output(t,call(h,headers,control("script_1",app_id,"prod","run_script",{"script"=json.String("load"),"version"=json.Integer(1),"inputs"=json.Object{"title"=json.String("hi")}})))
	if script!=nil {
		sr:=run_of(script);inputs,_:=sr["inputs"].(json.Object)
		testing.expectf(t,sr["script"].(json.String)=="load" && inputs["title"].(json.String)=="hi" && actor_is_mcp(sr,"started_by",view.grant),"%v",sr)
		stop_script:=mcp_task_test_output(t,call(h,headers,control("stop_run_3",app_id,"prod","stop_run",{"run_id"=sr["run_id"]})))
		if stop_script!=nil do testing.expect(t,stop_script["changed"].(json.Boolean) && actor_is_mcp(run_of(stop_script),"stopped_by",view.grant))
	}
	secret_input:=call(h,headers,control("script_2",app_id,"prod","run_script",{"script"=json.String("load"),"version"=json.Integer(1),"inputs"=json.Object{"title"=json.String("hi"),"token"=json.String("hunter2")}}))
	testing.expectf(t,!strings.contains(secret_input.body,"hunter2"),"no value echoed: %s",secret_input.body)
	testing.expect_value(t,mcp_apps_test_error(t,secret_input),mcp.APPS_INPUTS_NEED_UI)
	testing.expect_value(t,mcp_apps_test_error(t,call(h,headers,control("script_3",app_id,"prod","run_script",{"script"=json.String("upload"),"version"=json.Integer(1)}))),mcp.APPS_INPUTS_NEED_UI)
	bad_inputs:=mcp_apps_test_error(t,call(h,headers,control("script_4",app_id,"prod","run_script",{"script"=json.String("load"),"version"=json.Integer(1),"inputs"=json.Object{"other"=json.String("x")}})))
	testing.expect_value(t,bad_inputs,MCP_APPS_INPUTS_INVALID)
	if !testing.expect(t,finish_all(g)) do return

	// start without the secrets the package declares: their names, never a value.
	if !testing.expect(t,sqlite.exec(&g.db,`UPDATE app_packages SET package_json=json_set(package_json,'$.processes[0].secrets',json('["API_KEY","DB_URL"]'));`),"secrets") do return
	refused:=call(h,headers,control("start_3",app_id,"prod","start",{"version"=json.Integer(1)}))
	testing.expect_value(t,mcp_apps_test_error(t,refused),strings.concatenate({mcp.APPS_SECRET_MISSING,": API_KEY, DB_URL"},context.temp_allocator))

	// Argument shapes.
	for bad in ([]json.Object{
		control("x",app_id,"staging","start"),
		control("x",app_id,"prod","deploy"),
		control("x",app_id,"prod","start",{"commit"=json.String(MCP_APPS_TEST_COMMIT)}),
		control("x",app_id,"dev","start",{"version"=json.Integer(1)}),
		control("x",app_id,"dev","rollback"),
		control("x",app_id,"prod","stop",{"version"=json.Integer(1)}),
		control("x",app_id,"prod","run_script"),
		control("x",app_id,"prod","run_script",{"script"=json.String("bad name")}),
		control("x",app_id,"prod","run_script",{"script"=json.String("load"),"inputs"=json.String("{}")}),
		control("x",app_id,"prod","stop_run"),
		control("x",app_id,"prod","start",{"run_id"=json.String(run_id)}),
		control("x",app_id,"dev","start",{"commit"=json.String("main")}),
	}) {_,valid:=http.mcp_arguments("apps.control",bad);testing.expectf(t,!valid,"%v",bad)}
}

mcp_apps_control_test_desired_by :: proc(g:^App_Graph,owner,app_id:string)->(kind,id:string) {
	view,err:=apps_service.get_app(&g.apps,mcp.control_auth(owner),app_id);if err.code!=.None do return
	for e in view.envs do if e.env.name==.Prod do return domain.APP_ACTOR_KIND_NAMES[e.env.desired_changed_by.kind],e.env.desired_changed_by.id
	return
}
