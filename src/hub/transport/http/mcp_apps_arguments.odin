package http

import "core:encoding/json"
import "core:strings"
import "core:unicode/utf8"
import domain "odin_test:hub/domain"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

// apps.list [project_id]; apps.get app_id; apps.runs app_id+env [limit] or run_id.
// apps.create request_id, project_id, name, [description], manifest_path, release.
// apps.update request_id, app_id, expected_revision and at least one of name, description, release.
// apps.configure request_id, app_id, env, action bind (role, bridge_id), unbind (role) or check.
// apps.control request_id, app_id, env, action start|restart [version|commit], stop,
// rollback [version], run_script (script [inputs] [version|commit]) or stop_run (run_id).
mcp_apps_arguments :: proc(tool:string,value:json.Value)->(mcp.Control_Arguments,bool) {
	obj,typed:=mcp_arguments_object(value);if !typed do return mcp_not_object()
	args:mcp.Control_Arguments;a:=&args.apps
	allowed:[]string
	switch tool {
	case "apps.list":allowed=[]string{"project_id"}
	case "apps.get":allowed=[]string{"app_id"}
	case "apps.runs":allowed=[]string{"app_id","env","run_id","limit"}
	case "apps.create":allowed=[]string{"request_id","project_id","name","description","manifest_path","release"}
	case "apps.update":allowed=[]string{"request_id","app_id","expected_revision","name","description","release"}
	case "apps.configure":allowed=[]string{"request_id","app_id","env","action","role","bridge_id"}
	case "apps.control":allowed=[]string{"request_id","app_id","env","action","version","commit","script","inputs","run_id"}
	case:return {refusal="unknown_tool"},false
	}
	for key,v in obj {
		known:=false;for k in allowed do if k==key do known=true
		if !known do return mcp_extra_field(key)
		switch key {
		case "project_id":s,ok:=v.(json.String);if !ok || !mcp_runtime_id(string(s),"proj_") do return mcp_bad_field(key);a.project_id=string(s)
		case "app_id":s,ok:=v.(json.String);if !ok || !mcp_runtime_id(string(s),"app_") do return mcp_bad_field(key);a.app_id=string(s)
		case "run_id":s,ok:=v.(json.String);if !ok || !mcp_runtime_id(string(s),"apprun_") do return mcp_bad_field(key);a.run_id=string(s)
		case "bridge_id":s,ok:=v.(json.String);if !ok || !mcp_runtime_id(string(s),"brg_") do return mcp_bad_field(key);a.bridge_id=string(s)
		case "env":s,ok:=v.(json.String);if !ok || s!="prod" && s!="dev" do return mcp_bad_field(key);a.env=string(s)
		case "limit":n,ok:=v.(json.Integer);if !ok || n<1 || n>mcp.APPS_RUNS_MAX do return mcp_bad_field(key);a.limit=int(n)
		case "request_id":s,ok:=v.(json.String);if !ok || len(s)<1 || len(s)>128 || !vault.valid_id_value(string(s)) do return mcp_bad_field(key);a.request_id=string(s)
		case "expected_revision":
			s,ok:=v.(json.String);if !ok || len(s)!=64 do return mcp_bad_field(key)
			for c in string(s) do if !(c>='a' && c<='f' || c>='0' && c<='9') do return mcp_bad_field(key)
			a.expected_revision=string(s)
		case "action":
			s,ok:=v.(json.String);if !ok || !mcp_apps_action_ok(tool,string(s)) do return mcp_bad_field(key)
			a.action=string(s)
		case "version":n,ok:=v.(json.Integer);if !ok || n<1 || n>1<<31 do return mcp_bad_field(key);a.version=int(n)
		case "commit":s,ok:=v.(json.String);if !ok || !domain.app_commit_valid(string(s)) do return mcp_bad_field(key);a.commit=string(s)
		case "script":s,ok:=v.(json.String);if !ok || !domain.app_name_valid(string(s)) do return mcp_bad_field(key);a.script=string(s)
		case "inputs":
			// Plain values only; keys sorted, so the same object hashes alike.
			obj,ok:=v.(json.Object);if !ok do return mcp_bad_field(key)
			encoded,err:=json.marshal(obj,{sort_maps_by_key=true},context.temp_allocator)
			if err!=nil || !domain.app_inputs_valid(string(encoded)) do return mcp_bad_field(key)
			a.inputs=string(encoded)
		// A manifest identifier (process, script, role): letters, digits, '-' and '_'.
		case "role":s,ok:=v.(json.String);if !ok || !domain.app_name_valid(string(s)) do return mcp_bad_field(key);a.role=string(s)
		case "manifest_path":
			s,ok:=v.(json.String);if !ok do return mcp_bad_field(key)
			if _,valid:=domain.app_manifest_slug(string(s));!valid do return mcp_bad_field(key)
			a.manifest_path=string(s)
		case "name","description":
			// Plaintext here; sealed through the relay before the apps service sees it.
			s,ok:=v.(json.String);if !ok do return mcp_bad_field(key)
			limit:=domain.APP_NAME_MAX_BYTES if key=="name" else domain.APP_DESCRIPTION_MAX_BYTES
			if !utf8.valid_string(string(s)) || strings.contains(string(s),"\x00") || len(s)>limit || key=="name" && strings.trim_space(string(s))=="" do return mcp_bad_field(key)
			if a.fields==nil do a.fields=make(json.Object,context.temp_allocator)
			a.fields[key]=s
		case "release":
			// {kind: branch|tag, ref}: a branch name or a tag pattern.
			rule,ok:=v.(json.Object);if !ok || len(rule)!=2 do return mcp_bad_field(key)
			kind,kind_ok:=rule["kind"].(json.String);ref,ref_ok:=rule["ref"].(json.String)
			if !kind_ok || !ref_ok || kind!="branch" && kind!="tag" || len(ref)<1 || len(ref)>domain.APP_REF_MAX_BYTES || !mcp_apps_ref_ok(string(ref)) do return mcp_bad_field(key)
			a.release_kind,a.release_ref,a.has_release=string(kind),string(ref),true
		}
	}
	switch tool {
	case "apps.get":if field,missing:=mcp_missing_field(obj,"app_id");missing do return mcp_need_field(obj,field)
	case "apps.runs":
		// Either one run, or the history of one environment.
		if a.run_id!="" {
			for key in ([]string{"app_id","env","limit"}) do if _,present:=obj[key];present do return mcp_extra_field(key)
		} else if field,missing:=mcp_missing_field(obj,"app_id","env");missing do return mcp_need_field(obj,field)
	case "apps.create":if field,missing:=mcp_missing_field(obj,"request_id","project_id","name","manifest_path","release");missing do return mcp_need_field(obj,field)
	case "apps.update":
		if field,missing:=mcp_missing_field(obj,"request_id","app_id","expected_revision");missing do return mcp_need_field(obj,field)
		if len(obj)<=3 do return mcp_no_change()
	case "apps.configure":
		if field,missing:=mcp_missing_field(obj,"request_id","app_id","env","action");missing do return mcp_need_field(obj,field)
		switch a.action {
		case "bind":if field,missing:=mcp_missing_field(obj,"role","bridge_id");missing do return mcp_need_field(obj,field)
		case "unbind":
			if field,missing:=mcp_missing_field(obj,"role");missing do return mcp_need_field(obj,field)
			if a.bridge_id!="" do return mcp_extra_field("bridge_id")
		case "check":
			if a.role!="" do return mcp_extra_field("role")
			if a.bridge_id!="" do return mcp_extra_field("bridge_id")
		}
	case "apps.control":
		if field,missing:=mcp_missing_field(obj,"request_id","app_id","env","action");missing do return mcp_need_field(obj,field)
		// The fields each action takes besides the four required ones.
		takes:[]string
		switch a.action {
		case "start","restart":takes=[]string{"version","commit"}
		case "stop":
		case "rollback":takes=[]string{"version"}
		case "run_script":takes=[]string{"script","inputs","version","commit"}
		case "stop_run":takes=[]string{"run_id"}
		}
		for key in obj {
			switch key {case "request_id","app_id","env","action":continue}
			taken:=false;for k in takes do if k==key do taken=true
			if !taken do return mcp_extra_field(key)
		}
		if a.version!=0 && a.commit!="" do return mcp_extra_field("commit")
		// Versions run in prod, commits in dev.
		if a.version!=0 && a.env!="prod" && a.action!="rollback" do return mcp_bad_field("version")
		if a.commit!="" && a.env!="dev" do return mcp_bad_field("commit")
		if a.action=="rollback" && a.env!="prod" do return mcp_bad_field("env")
		switch a.action {
		case "run_script":if field,missing:=mcp_missing_field(obj,"script");missing do return mcp_need_field(obj,field)
		case "stop_run":if field,missing:=mcp_missing_field(obj,"run_id");missing do return mcp_need_field(obj,field)
		}
	}
	return args,true
}

@(private="file")
mcp_apps_action_ok :: proc(tool,action:string)->bool {
	if tool=="apps.configure" do switch action {case "bind","unbind","check":return true}
	if tool=="apps.control" do switch action {case "start","stop","restart","rollback","run_script","stop_run":return true}
	return false
}

// A release ref is printable ASCII without spaces (a branch name or a tag
// pattern such as v*); git decides the rest when the bridge looks.
@(private="file")
mcp_apps_ref_ok :: proc(ref:string)->bool {
	for c in transmute([]byte)ref do if c<=' ' || c>=0x7f do return false
	return true
}
