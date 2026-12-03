package app

import "core:encoding/json"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import apps "odin_test:hub/service/apps"
import mcp "odin_test:hub/service/mcp"
import http "odin_test:hub/transport/http"

// MCP apps.create, apps.update and apps.configure (docs/mcp-capabilities.md
// "Apps"). Every change goes through the apps service as the owner
// (mcp.control_auth), so app_authorize decides access. The receipt of a
// request_id is stored in the same transaction as the change, and a reused
// request_id replays it. apps.control is in mcp_apps_control.odin. Grants,
// secret values, volumes and deletion are not reachable from here: they stay
// owner-only in the UI.

// mcp_app_write_error is a fixed code for a refusal of the apps service: never
// its message, which may name an app or a bridge.
mcp_app_write_error :: proc(err:domain.Domain_Error)->string {
	#partial switch err.code {
	case .None:return ""
	case .Not_Found,.Forbidden:return "not_found"
	case .Validation_Failed,.Unprocessable_Entity:return "invalid_arguments"
	case .Conflict:if mcp_app_code_ok(err.cause) do return err.cause;return "conflict"
	case .Bridge_Offline:return "bridge_offline"
	case .Vault_Locked:return "vault_locked"
	}
	return "request_failed"
}

// A reason a bridge or the service gave is passed on only as a short code.
mcp_app_code_ok :: proc(code:string)->bool {
	if len(code)<1 || len(code)>64 do return false
	for c in transmute([]byte)code do if !(c>='a' && c<='z' || c>='0' && c<='9' || c=='_') do return false
	return true
}

mcp_app_revision :: proc(a:domain.App)->string {
	return mcp.apps_revision(string(a.app_id),a.name,a.description,a.manifest_path,domain.APP_RELEASE_KIND_NAMES[a.release_kind],a.release_ref,a.updated_at)
}

// mcp_apps_receipt answers a request_id already used: its stored result when
// the arguments are the same, idempotency_conflict when they are not.
@(private)
mcp_apps_receipt :: proc(g:^App_Graph,view:mcp.Access_View,command:mcp.Apps_Command)->(result,code:string,found:bool) {
	digest,_,seen,err:=sqlite.mcp_receipt_get(&g.db,view.owner,view.grant,command.tool,command.args.request_id)
	if err.code!=.None do return "","request_failed",true
	if !seen do return "","",false
	if digest!=command.digest do return "","idempotency_conflict",true
	stored,ok:=sqlite.mcp_receipt_result(&g.db,view.owner,view.grant,command.tool,command.args.request_id)
	if !ok || stored=="" do return "","request_failed",true
	return mcp_replay(command.tool,stored),"",true
}

mcp_apps_write :: proc(ctx:rawptr,raw:string,view:mcp.Access_View,command:mcp.Apps_Command)->(string,string) {
	g:=(^App_Graph)(ctx);a:=command.args
	if gate:=http.experiment_gate_error(&g.experiment_repo,view.owner,domain.APPS_EXPERIMENT_KEY);gate.code!=.None {
		if gate.code==.Forbidden do return "",mcp.APPS_EXPERIMENT_DISABLED
		return "","request_failed"
	}
	if command.tool=="apps.control" do return mcp_apps_control_write(g,raw,view,command)
	uow,begun,err:=iface.unit_of_work_begin(&g.uow_factory);if !begun || err.code!=.None do return "","request_failed"
	finished:=false;defer if !finished do iface.unit_of_work_rollback(&uow)
	if code:=mcp_task_write_check(g,raw,view,command.tool);code!="" do return "",code
	if stored,code,found:=mcp_apps_receipt(g,view,command);found do return stored,code
	if command.replay_only do return "","receipt_missing"
	result:mcp.Apps_Write_Result;code:string
	if command.tool=="apps.configure" && a.action=="check" {
		// A look asks a bridge: no transaction stays open while it waits. The
		// receipt is taken afterwards, and a concurrent twin's receipt wins.
		iface.unit_of_work_rollback(&uow);finished=true
		result,code=mcp_apps_check(g,view,a)
		if code!="" do return "",code
		uow,begun,err=iface.unit_of_work_begin(&g.uow_factory);if !begun || err.code!=.None do return "","request_failed"
		finished=false
		code=mcp_task_write_check(g,raw,view,command.tool);if code!="" do return "",code
		if stored,again,found:=mcp_apps_receipt(g,view,command);found do return stored,again
	} else {
		switch command.tool {
		case "apps.create":result,code=mcp_apps_create(g,view,command)
		case "apps.update":result,code=mcp_apps_update(g,view,command)
		case "apps.configure":result,code=mcp_apps_bind(g,view,a)
		case:return "","invalid_arguments"
		}
		if code!="" do return "",code
	}
	encoded,eerr:=json.marshal(result,allocator=context.temp_allocator);if eerr!=nil do return "","request_failed"
	if perr:=sqlite.mcp_receipt_put(&g.db,view.owner,view.grant,command.tool,a.request_id,command.digest,result.app_id,string(encoded));perr.code!=.None do return "","request_failed"
	ok,commit_err:=iface.unit_of_work_commit(&uow);finished=true
	if !ok || commit_err.code!=.None do return "","request_failed"
	return string(encoded),""
}

@(private="file")
mcp_apps_create :: proc(g:^App_Graph,view:mcp.Access_View,c:mcp.Apps_Command)->(mcp.Apps_Write_Result,string) {
	a:=c.args;auth:=mcp.control_auth(view.owner)
	p,found,err:=iface.project_get(&g.repos.projects,domain.Project_ID(a.project_id))
	if err.code!=.None && err.code!=.Not_Found do return {},"request_failed"
	if !found || string(p.owner_user_id)!=view.owner do return {},mcp.not_found("project_id","projects.list")
	name:=mcp.resource_text(c.sealed,"name")
	// The name was sent and sealed; a plaintext one never reaches the store.
	if !domain.is_vault_armored(name) do return {},"request_failed"
	app,cerr:=apps.create_app(&g.apps,auth,{project_id=domain.Project_ID(a.project_id),name=name,description=mcp.resource_text(c.sealed,"description"),manifest_path=a.manifest_path,release_kind=a.release_kind,release_ref=a.release_ref})
	if cerr.code!=.None do return {},mcp_app_write_error(cerr)
	return {app_id=string(app.app_id),slug=app.slug,revision=mcp_app_revision(app),status="completed",changed=true},""
}

@(private="file")
mcp_apps_update :: proc(g:^App_Graph,view:mcp.Access_View,c:mcp.Apps_Command)->(mcp.Apps_Write_Result,string) {
	a:=c.args;auth:=mcp.control_auth(view.owner)
	current,err:=apps.get_app(&g.apps,auth,a.app_id);if err.code!=.None do return {},mcp_app_write_error(err)
	// Stale-write guard: the revision apps.get or a write returned.
	if mcp_app_revision(current.app)!=a.expected_revision do return {},"revision_conflict"
	input:apps.Update_App
	if name,sent:=c.sealed["name"].(json.String);sent do input.name=string(name)
	if description,sent:=c.sealed["description"].(json.String);sent do input.description=string(description)
	rule_changed:=false
	if a.has_release {
		input.release_kind,input.release_ref=a.release_kind,a.release_ref
		rule_changed=domain.APP_RELEASE_KIND_NAMES[current.app.release_kind]!=a.release_kind || current.app.release_ref!=a.release_ref
	}
	_,has_name:=input.name.?;_,has_description:=input.description.?
	if !has_name && !has_description && !rule_changed {
		// The same publish rule again changes nothing.
		return {app_id=a.app_id,slug=current.app.slug,revision=a.expected_revision,status="noop",changed=false},""
	}
	app,uerr:=apps.update_app(&g.apps,auth,a.app_id,input);if uerr.code!=.None do return {},mcp_app_write_error(uerr)
	return {app_id=string(app.app_id),slug=app.slug,revision=mcp_app_revision(app),status="completed",changed=true,regrant_required=rule_changed},""
}

// mcp_apps_env finds one environment of an owned app in its view.
@(private)
mcp_apps_env :: proc(g:^App_Graph,view:mcp.Access_View,app_id,env:string)->(apps.Env_View,string) {
	v,err:=apps.get_app(&g.apps,mcp.control_auth(view.owner),app_id);if err.code!=.None do return {},mcp_app_write_error(err)
	for e in v.envs do if domain.APP_ENV_NAMES[e.env.name]==env do return e,""
	return {},mcp.not_found("app_id and env","apps.list")
}

@(private="file")
mcp_apps_bind :: proc(g:^App_Graph,view:mcp.Access_View,a:mcp.Apps_Arguments)->(mcp.Apps_Write_Result,string) {
	auth:=mcp.control_auth(view.owner)
	e,code:=mcp_apps_env(g,view,a.app_id,a.env);if code!="" do return {},code
	result:=mcp.Apps_Write_Result{app_id=a.app_id,env=a.env,env_id=string(e.env.env_id),action=a.action,role=a.role,status="completed",changed=true}
	bound:domain.Bridge_ID
	for b in e.bindings do if b.role==a.role do bound=b.bridge_id
	if a.action=="unbind" {
		if bound=="" {result.status,result.changed="noop",false;return result,""}
		if err:=apps.bind(&g.apps,auth,e.env.env_id,a.role,"");err.code!=.None do return {},mcp_app_write_error(err)
		return result,""
	}
	result.bridge_id=a.bridge_id
	// Only the owner's own bridges; another owner's and a missing one read alike.
	bridge,found,err:=iface.bridge_get_bridge(&g.repos.bridges,a.bridge_id)
	if err.code!=.None && err.code!=.Not_Found do return {},"request_failed"
	if !found || string(bridge.owner_user_id)!=view.owner do return {},mcp.not_found("bridge_id","bridges.list")
	// Once the package is known, a role must be one it declares.
	p,_,known,perr:=apps.get_package(&g.apps,auth,e.env.env_id);if perr.code!=.None do return {},mcp_app_write_error(perr)
	if known {
		declared:=false
		for process in p.processes do if process.role==a.role do declared=true
		for script in p.scripts do if script.role==a.role do declared=true
		if !declared do return {},MCP_APPS_ROLE_UNKNOWN
	}
	if string(bound)==a.bridge_id {result.status,result.changed="noop",false;return result,""}
	if berr:=apps.bind(&g.apps,auth,e.env.env_id,a.role,domain.Bridge_ID(a.bridge_id));berr.code!=.None do return {},mcp_app_write_error(berr)
	return result,""
}
MCP_APPS_ROLE_UNKNOWN :: "role_unknown: the role must be one the app's manifest declares for a process or script"

// mcp_apps_check looks for a new version now, as the UI's Check button does.
// A failed look is a result (found false, reason code), not a tool error.
@(private="file")
mcp_apps_check :: proc(g:^App_Graph,view:mcp.Access_View,a:mcp.Apps_Arguments)->(mcp.Apps_Write_Result,string) {
	e,code:=mcp_apps_env(g,view,a.app_id,a.env);if code!="" do return {},code
	look,err:=apps.check_now(&g.apps,mcp.control_auth(view.owner),e.env.env_id);if err.code!=.None do return {},mcp_app_write_error(err)
	result:=mcp.Apps_Write_Result{app_id=a.app_id,env=a.env,env_id=string(e.env.env_id),action="check",status="completed",changed=look.reason=="",found=look.reason=="",version_id=string(look.version_id),commit=look.commit_sha}
	if look.reason!="" do result.reason=look.reason if mcp_app_code_ok(look.reason) else "bridge_unavailable"
	return result,""
}
