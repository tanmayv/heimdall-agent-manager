package app

import "core:encoding/json"
import "core:strings"
import "core:sync"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import apps "odin_test:hub/service/apps"
import mcp "odin_test:hub/service/mcp"

// MCP apps.control (docs/mcp-capabilities.md "Apps"): start, stop, restart,
// rollback, run_script and stop_run of one environment, through the apps
// service as the owner with the AI connection recorded as the acting principal
// (mcp.delegated_auth, App_Actor_Kind.Mcp). A start may ask a bridge for the
// newest version, so the action runs with no transaction open: one call at a
// time holds mcp_apps_control_mutex, and the receipt is stored afterwards. A
// run_script takes plain inputs only; file and secret inputs stay in the UI.

MCP_Apps_Control_Result :: struct {
	app_id, env, env_id, action, status: string,
	changed: bool,
	// The run started, or the one asked to stop. None when stop finds nothing to stop.
	run:     Maybe(MCP_App_Run_Wire),
	// Why the newest version could not be looked up, when an older known one is used.
	note:    string `json:"note,omitempty"`,
}

@(private)
mcp_apps_control_write :: proc(g:^App_Graph,raw:string,view:mcp.Access_View,command:mcp.Apps_Command)->(string,string) {
	if !command.replay_only {
		if !sync.mutex_try_lock(&g.mcp_apps_control_mutex) do return "",mcp.APPS_CONTROL_BUSY
	}
	defer if !command.replay_only do sync.mutex_unlock(&g.mcp_apps_control_mutex)
	// The grant and an earlier receipt, then no transaction while the action runs.
	if stored,code,found,ok:=mcp_apps_control_probe(g,raw,view,command);!ok || found do return stored,code
	if command.replay_only do return "","receipt_missing"
	result,code:=mcp_apps_control(g,view,command.args)
	if code!="" do return "",code
	encoded,eerr:=json.marshal(result,allocator=context.temp_allocator);if eerr!=nil do return "","request_failed"
	uow,begun,err:=iface.unit_of_work_begin(&g.uow_factory);if !begun || err.code!=.None do return "","request_failed"
	finished:=false;defer if !finished do iface.unit_of_work_rollback(&uow)
	if wcode:=mcp_task_write_check(g,raw,view,command.tool);wcode!="" do return "",wcode
	if stored,again,found:=mcp_apps_receipt(g,view,command);found do return stored,again
	if perr:=sqlite.mcp_receipt_put(&g.db,view.owner,view.grant,command.tool,command.args.request_id,command.digest,result.app_id,string(encoded));perr.code!=.None do return "","request_failed"
	committed,commit_err:=iface.unit_of_work_commit(&uow);finished=true
	if !committed || commit_err.code!=.None do return "","request_failed"
	return string(encoded),""
}

// ok false: stored/code is the answer (a refusal). found: a receipt answers it.
@(private="file")
mcp_apps_control_probe :: proc(g:^App_Graph,raw:string,view:mcp.Access_View,command:mcp.Apps_Command)->(stored,code:string,found,ok:bool) {
	uow,begun,err:=iface.unit_of_work_begin(&g.uow_factory);if !begun || err.code!=.None do return "","request_failed",false,false
	defer iface.unit_of_work_rollback(&uow)
	if wcode:=mcp_task_write_check(g,raw,view,command.tool);wcode!="" do return "",wcode,false,false
	stored,code,found=mcp_apps_receipt(g,view,command)
	return stored,code,found,true
}

@(private="file")
mcp_apps_control :: proc(g:^App_Graph,view:mcp.Access_View,a:mcp.Apps_Arguments)->(MCP_Apps_Control_Result,string) {
	e,code:=mcp_apps_env(g,view,a.app_id,a.env);if code!="" do return {},code
	auth:=mcp.delegated_auth(view.owner,view.grant)
	env_id:=e.env.env_id
	result:=MCP_Apps_Control_Result{app_id=a.app_id,env=a.env,env_id=string(env_id),action=a.action,status="completed",changed=true}
	before,had_run:=e.run.?
	choice:=apps.Choice{env_id=env_id,version=a.version,commit_sha=a.commit}
	run:domain.App_Run;note:string;err:domain.Domain_Error
	switch a.action {
	case "start","restart":
		run,note,err=apps.run_app(&g.apps,auth,choice,replace=a.action=="restart")
		// Asking again for what already runs leaves it as it is.
		if err.code==.None && a.action=="start" && had_run && before.run_id==run.run_id do result.status,result.changed="noop",false
	case "rollback":
		run,err=apps.rollback(&g.apps,auth,env_id,a.version)
	case "run_script":
		run,note,err=apps.run_script(&g.apps,auth,choice,a.script,a.inputs if a.inputs!="" else "{}",plain_only=true)
	case "stop":
		// Already asked to stop: nothing to change.
		if e.env.desired_state==.Stopped && (!had_run || !domain.app_run_is_open(before) || before.desired==.Stopped) {
			result.status,result.changed="noop",false
			if had_run do result.run=mcp_app_run_wire(before)
			return result,""
		}
		if err=apps.stop_app(&g.apps,auth,env_id);err.code!=.None do break
		after,acode:=mcp_apps_env(g,view,a.app_id,a.env);if acode!="" do return {},acode
		if r,has:=after.run.?;has do result.run=mcp_app_run_wire(r)
		return result,""
	case "stop_run":
		// Only a run of this app and environment; another one reads as missing.
		current,_,gerr:=apps.get_run(&g.apps,auth,domain.App_Run_ID(a.run_id))
		if gerr.code!=.None do return {},mcp_apps_control_error(gerr)
		if current.env_id!=env_id do return {},"not_found"
		if !domain.app_run_is_open(current) || current.desired==.Stopped {
			result.status,result.changed="noop",false
			result.run=mcp_app_run_wire(current)
			return result,""
		}
		if err=apps.stop_run(&g.apps,auth,current.run_id);err.code!=.None do break
		run,_,err=apps.get_run(&g.apps,auth,current.run_id)
	case:
		return {},"invalid_arguments"
	}
	if err.code!=.None do return {},mcp_apps_control_error(err)
	result.run=mcp_app_run_wire(run)
	// A note is the service's look reason: passed on only as a code.
	if note!="" do result.note=note if mcp_app_code_ok(note) else "bridge_unavailable"
	return result,""
}

// mcp_apps_control_error is a fixed code. secret_missing adds the names of the
// app's own missing secrets (never a value) so the owner can be asked to set them.
@(private="file")
mcp_apps_control_error :: proc(err:domain.Domain_Error)->string {
	if err.code==.Conflict do switch err.cause {
	case apps.REASON_INPUTS_NEED_UI:return mcp.APPS_INPUTS_NEED_UI
	case apps.REASON_SECRET_MISSING:
		names:=mcp_apps_secret_names(err.details_json)
		if len(names)==0 do return mcp.APPS_SECRET_MISSING
		return strings.concatenate({mcp.APPS_SECRET_MISSING,": ",strings.join(names,", ",context.temp_allocator)},context.temp_allocator)
	}
	if err.code==.Validation_Failed && err.cause=="inputs_invalid" do return MCP_APPS_INPUTS_INVALID
	return mcp_app_write_error(err)
}
MCP_APPS_INPUTS_INVALID :: "inputs_invalid: the inputs do not match the script's inputs; read them with apps.get"

// The names in a secret_missing refusal's details, each a manifest identifier.
@(private="file")
mcp_apps_secret_names :: proc(details:string)->[]string {
	if details=="" do return nil
	parsed:struct {secrets:[]string}
	if json.unmarshal_string(details,&parsed,allocator=context.temp_allocator)!=nil do return nil
	names:=make([dynamic]string,0,len(parsed.secrets),context.temp_allocator)
	for name in parsed.secrets do if mcp_apps_secret_name_ok(name) do append(&names,name)
	return names[:]
}

@(private="file")
mcp_apps_secret_name_ok :: proc(name:string)->bool {
	if len(name)<1 || len(name)>128 do return false
	for c in transmute([]byte)name do if !(c>='a' && c<='z' || c>='A' && c<='Z' || c>='0' && c<='9' || c=='_' || c=='-' || c=='.') do return false
	return true
}
