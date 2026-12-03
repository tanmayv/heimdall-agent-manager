package app

import "core:encoding/json"
import "core:slice"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import apps "odin_test:hub/service/apps"
import mcp "odin_test:hub/service/mcp"
import http "odin_test:hub/transport/http"
import jsonx "odin_test:lib/jsonx"

// MCP apps.list, apps.get and apps.runs (docs/mcp-capabilities.md "Apps"). Every
// read goes through the apps service as the owner (mcp.control_auth), so
// app_authorize decides access exactly as for the owner's own HTTP calls.
// Replies never hold a secret value or ciphertext, and a refusal is a fixed code.

MCP_App_Wire :: struct {
	app_id, project_id, slug, name, description, state, manifest_path: string,
	deleting:       bool,
	// apps.update's expected_revision.
	revision:       string,
	release:        struct {kind, ref: string},
	newest_version: Maybe(MCP_App_Version_Wire),
	checked_at, check_error: string,
	envs:           []MCP_App_Env_Wire,
	created_at, updated_at: string,
	// apps.get only.
	versions:           Maybe([]MCP_App_Version_Wire) `json:"versions,omitempty"`,
	versions_truncated: bool `json:"versions_truncated,omitempty"`,
}
MCP_App_Version_Wire :: struct {
	version_id: string,
	number:     int,
	commit, source_ref, manifest_hash, created_at: string,
	newest:     bool,
}
MCP_App_Env_Wire :: struct {
	env_id, name, url_label, url, desired, status: string,
	update_available: bool,
	run:              Maybe(MCP_App_Run_Wire),
	bindings:         []struct {role, bridge_id: string},
	granted_on:       []string,
	// apps.get only: per bridge grant state, and secret status without values.
	grants:          Maybe([]MCP_App_Grant_Wire) `json:"grants,omitempty"`,
	secrets:         Maybe([]MCP_App_Secret_Wire) `json:"secrets,omitempty"`,
	secrets_missing: Maybe([]string) `json:"secrets_missing,omitempty"`,
	package_known:   Maybe(bool) `json:"package_known,omitempty"`,
}
MCP_App_Grant_Wire :: struct {bridge_id, granted_at, state: string}
MCP_App_Secret_Wire :: struct {
	name:       string,
	set:        bool,
	version:    int,
	from:       Maybe(struct {app_id, env_id, name: string}),
	changed_at: string,
}
MCP_App_Actor_Wire :: struct {kind, id: string}
MCP_App_Run_Wire :: struct {
	run_id, app_id, env_id, version_id, script, source, commit, status, desired, reason, reason_detail, bridge_id: string,
	dirty:      bool,
	inputs:     json.Value,
	exit_code:  Maybe(int),
	started_by: MCP_App_Actor_Wire,
	stopped_by: Maybe(MCP_App_Actor_Wire),
	created_at, started_at, finished_at: string,
	processes:  Maybe([]MCP_App_Process_Wire) `json:"processes,omitempty"`,
}
MCP_App_Process_Wire :: struct {
	name, role, bridge_id, session_id, status: string,
	restart_count: int,
	exit_code:     Maybe(int),
	started_at, finished_at: string,
}

mcp_app_error :: proc(err:domain.Domain_Error)->string {
	#partial switch err.code {
	case .None:return ""
	case .Not_Found,.Forbidden:return "not_found"
	case .Validation_Failed,.Unprocessable_Entity:return "invalid_arguments"
	}
	return "request_failed"
}
mcp_app_version_wire :: proc(v:domain.App_Version,newest:domain.App_Version_ID)->MCP_App_Version_Wire {
	return {string(v.version_id),v.number,v.commit_sha,v.source_ref,v.manifest_hash,v.created_at,v.version_id==newest}
}
mcp_app_actor_wire :: proc(a:domain.App_Actor)->MCP_App_Actor_Wire {return {domain.APP_ACTOR_KIND_NAMES[a.kind],a.id}}
mcp_app_run_wire :: proc(r:domain.App_Run)->(w:MCP_App_Run_Wire) {
	w={
		run_id=string(r.run_id),app_id=string(r.app_id),env_id=string(r.env_id),version_id=string(r.version_id),script=r.script,
		source=domain.APP_RUN_SOURCE_NAMES[r.source],commit=r.commit_sha,status=domain.APP_RUN_STATUS_NAMES[r.status],
		desired=domain.APP_DESIRED_STATE_NAMES[r.desired],reason=r.reason,reason_detail=r.reason_detail,bridge_id=string(r.bridge_id),
		dirty=r.dirty,exit_code=r.exit_code,started_by=mcp_app_actor_wire(r.started_by),
		created_at=r.created_at,started_at=r.started_at,finished_at=r.finished_at,
	}
	if r.stopped_by.id!="" do w.stopped_by=mcp_app_actor_wire(r.stopped_by)
	// Stored inputs never hold a secret (docs/app-runs.md).
	w.inputs,_=jsonx.parse_body(r.inputs_json if r.inputs_json!="" else "{}",context.temp_allocator)
	return
}
mcp_app_run_detail :: proc(r:domain.App_Run,processes:[]domain.App_Process)->(w:MCP_App_Run_Wire) {
	w=mcp_app_run_wire(r)
	items:=make([]MCP_App_Process_Wire,len(processes),context.temp_allocator)
	for p,i in processes do items[i]={p.name,p.role,string(p.bridge_id),p.session_id,domain.APP_PROCESS_STATUS_NAMES[p.status],p.restart_count,p.exit_code,p.started_at,p.finished_at}
	w.processes=items
	return
}
mcp_app_wire :: proc(hosts:domain.App_Hosts,view:apps.App_View)->(w:MCP_App_Wire) {
	a:=view.app
	w={
		app_id=string(a.app_id),project_id=string(a.project_id),slug=a.slug,name=a.name,description=a.description,
		state=domain.APP_STATE_NAMES[a.state],deleting=a.deleting,manifest_path=a.manifest_path,
		release={domain.APP_RELEASE_KIND_NAMES[a.release_kind],a.release_ref},
		checked_at=a.checked_at,check_error=a.check_error,created_at=a.created_at,updated_at=a.updated_at,
		revision=mcp_app_revision(a),
	}
	if newest,known:=view.newest.?;known do w.newest_version=mcp_app_version_wire(newest,newest.version_id)
	w.envs=make([]MCP_App_Env_Wire,len(view.envs),context.temp_allocator)
	for e,i in view.envs {
		out:=&w.envs[i]
		out^={env_id=string(e.env.env_id),name=domain.APP_ENV_NAMES[e.env.name],url_label=e.env.url_label,desired=domain.APP_DESIRED_STATE_NAMES[e.env.desired_state],status=domain.APP_RUN_STATUS_NAMES[.Stopped],update_available=e.update_available}
		if origin:=domain.app_origin(hosts,e.env.url_label);origin!="" do out.url=strings.concatenate({origin,"/"},context.temp_allocator)
		if run,ran:=e.run.?;ran {out.run=mcp_app_run_wire(run);out.status=domain.APP_RUN_STATUS_NAMES[run.status]}
		out.bindings=make([]struct {role,bridge_id:string},len(e.bindings),context.temp_allocator)
		for b,j in e.bindings do out.bindings[j]={b.role,string(b.bridge_id)}
		out.granted_on=make([]string,len(e.granted_on),context.temp_allocator)
		for g,j in e.granted_on do out.granted_on[j]=string(g.bridge_id)
	}
	return
}

// mcp_app_env_detail adds grant state per bridge and secret status to one env of apps.get.
mcp_app_env_detail :: proc(g:^App_Graph,owner:string,env:^MCP_App_Env_Wire)->string {
	auth:=mcp.control_auth(owner);env_id:=domain.App_Env_ID(env.env_id)
	grants,gerr:=apps.grant_status(&g.apps,auth,env_id);if gerr.code!=.None do return mcp_app_error(gerr)
	grant_items:=make([]MCP_App_Grant_Wire,len(grants),context.temp_allocator)
	for v,i in grants do grant_items[i]={string(v.bridge_id),v.granted_at,v.state}
	env.grants=grant_items
	secrets,serr:=apps.list_secrets(&g.apps,auth,env_id);if serr.code!=.None do return mcp_app_error(serr)
	secret_items:=make([]MCP_App_Secret_Wire,len(secrets),context.temp_allocator)
	for s,i in secrets {
		secret_items[i]={name=s.name,set=s.set,version=s.version,changed_at=s.changed_at}
		if s.from_env_id!="" do secret_items[i].from=struct {app_id,env_id,name:string}{string(s.from_app_id),string(s.from_env_id),s.from_name}
	}
	env.secrets=secret_items
	// Names the package (its processes and scripts) declares that have no value.
	p,_,known,perr:=apps.get_package(&g.apps,auth,env_id);if perr.code!=.None do return mcp_app_error(perr)
	env.package_known=known
	required:=make([dynamic]string,context.temp_allocator)
	for process in p.processes do append(&required,..process.secrets)
	for script in p.scripts do append(&required,..script.secrets)
	slice.sort(required[:])
	missing:=make([dynamic]string,context.temp_allocator)
	next: for name,i in required {
		if i>0 && required[i-1]==name do continue
		for s in secrets do if s.name==name && s.set do continue next
		append(&missing,name)
	}
	env.secrets_missing=missing[:]
	return ""
}

mcp_apps_call :: proc(ctx:rawptr,view:mcp.Access_View,tool:string,a:mcp.Apps_Arguments)->(read:mcp.Apps_Read,code:string) {
	g:=(^App_Graph)(ctx);auth:=mcp.control_auth(view.owner)
	if gate:=http.experiment_gate_error(&g.experiment_repo,view.owner,domain.APPS_EXPERIMENT_KEY);gate.code!=.None {
		if gate.code==.Forbidden do return {},mcp.APPS_EXPERIMENT_DISABLED
		return {},"request_failed"
	}
	hosts:=g.app_handlers.hosts
	read.names.records_kind="app"
	encoded:[]byte;merr:json.Marshal_Error
	// Marshal inside each case: a struct literal does not outlive its block.
	switch tool {
	case "apps.list":
		if a.project_id!="" {
			p,found,err:=iface.project_get(&g.repos.projects,domain.Project_ID(a.project_id))
			if err.code!=.None && err.code!=.Not_Found do return {},"request_failed"
			if !found || string(p.owner_user_id)!=view.owner do return {},mcp.not_found("project_id","projects.list")
		}
		views,err:=apps.list_apps(&g.apps,auth,domain.Project_ID(a.project_id));if err.code!=.None do return {},mcp_app_error(err)
		out:=make([]MCP_App_Wire,len(views),context.temp_allocator)
		records:=make([]json.Object,len(views),context.temp_allocator)
		for v,i in views {out[i]=mcp_app_wire(hosts,v);records[i]=mcp.apps_name_record(view.owner,string(v.app.app_id),v.app.name,v.app.description)}
		read.names.records=records
		encoded,merr=json.marshal(struct {apps:[]MCP_App_Wire,count:int}{out,len(out)},allocator=context.temp_allocator)
	case "apps.get":
		v,err:=apps.get_app(&g.apps,auth,a.app_id);if err.code!=.None do return {},mcp_app_error(err)
		w:=mcp_app_wire(hosts,v)
		versions,newest,verr:=apps.list_versions(&g.apps,auth,a.app_id);if verr.code!=.None do return {},mcp_app_error(verr)
		// The repository lists newest number first.
		shown:=min(len(versions),mcp.APPS_VERSIONS_MAX)
		shown_versions:=make([]MCP_App_Version_Wire,shown,context.temp_allocator)
		for version,i in versions[:shown] do shown_versions[i]=mcp_app_version_wire(version,newest)
		w.versions=shown_versions
		w.versions_truncated=len(versions)>shown
		for &env in w.envs do if c:=mcp_app_env_detail(g,view.owner,&env);c!="" do return {},c
		read.names.records=make([]json.Object,1,context.temp_allocator)
		read.names.records[0]=mcp.apps_name_record(view.owner,string(v.app.app_id),v.app.name,v.app.description)
		encoded,merr=json.marshal(struct {app:MCP_App_Wire}{w},allocator=context.temp_allocator)
	case "apps.runs":
		if a.run_id!="" {
			run,processes,err:=apps.get_run(&g.apps,auth,domain.App_Run_ID(a.run_id));if err.code!=.None do return {},mcp_app_error(err)
			encoded,merr=json.marshal(struct {run:MCP_App_Run_Wire}{mcp_app_run_detail(run,processes)},allocator=context.temp_allocator)
		} else {
			_,env,err:=apps.find_env(&g.apps,auth,a.app_id,a.env);if err.code!=.None do return {},mcp_app_error(err)
			limit:=a.limit;if limit==0 do limit=mcp.APPS_RUNS_DEFAULT
			runs,rerr:=apps.list_runs(&g.apps,auth,env.env_id,min(limit,mcp.APPS_RUNS_MAX));if rerr.code!=.None do return {},mcp_app_error(rerr)
			out:=make([]MCP_App_Run_Wire,len(runs),context.temp_allocator)
			for run,i in runs do out[i]=mcp_app_run_wire(run)
			encoded,merr=json.marshal(struct {app_id,env,env_id:string,runs:[]MCP_App_Run_Wire,count:int}{a.app_id,a.env,string(env.env_id),out,len(out)},allocator=context.temp_allocator)
		}
	case:return {},"invalid_arguments"
	}
	if merr!=nil do return {},"request_failed"
	parsed,perr:=json.parse_string(string(encoded),parse_integers=true,allocator=context.temp_allocator);if perr!=nil do return {},"request_failed"
	read.body=parsed
	return read,""
}
