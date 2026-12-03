package http

import "core:encoding/json"
import mcp "odin_test:hub/service/mcp"

// apps.list [project_id]; apps.get app_id; apps.runs app_id+env [limit] or run_id.
mcp_apps_arguments :: proc(tool:string,value:json.Value)->(mcp.Control_Arguments,bool) {
	obj,typed:=mcp_arguments_object(value);if !typed do return mcp_not_object()
	args:mcp.Control_Arguments;a:=&args.apps
	allowed:[]string
	switch tool {
	case "apps.list":allowed=[]string{"project_id"}
	case "apps.get":allowed=[]string{"app_id"}
	case "apps.runs":allowed=[]string{"app_id","env","run_id","limit"}
	case:return {refusal="unknown_tool"},false
	}
	for key,v in obj {
		known:=false;for k in allowed do if k==key do known=true
		if !known do return mcp_extra_field(key)
		switch key {
		case "project_id":s,ok:=v.(json.String);if !ok || !mcp_runtime_id(string(s),"proj_") do return mcp_bad_field(key);a.project_id=string(s)
		case "app_id":s,ok:=v.(json.String);if !ok || !mcp_runtime_id(string(s),"app_") do return mcp_bad_field(key);a.app_id=string(s)
		case "run_id":s,ok:=v.(json.String);if !ok || !mcp_runtime_id(string(s),"apprun_") do return mcp_bad_field(key);a.run_id=string(s)
		case "env":s,ok:=v.(json.String);if !ok || s!="prod" && s!="dev" do return mcp_bad_field(key);a.env=string(s)
		case "limit":n,ok:=v.(json.Integer);if !ok || n<1 || n>mcp.APPS_RUNS_MAX do return mcp_bad_field(key);a.limit=int(n)
		}
	}
	switch tool {
	case "apps.get":if field,missing:=mcp_missing_field(obj,"app_id");missing do return mcp_need_field(obj,field)
	case "apps.runs":
		// Either one run, or the history of one environment.
		if a.run_id!="" {
			for key in ([]string{"app_id","env","limit"}) do if _,present:=obj[key];present do return mcp_extra_field(key)
		} else if field,missing:=mcp_missing_field(obj,"app_id","env");missing do return mcp_need_field(obj,field)
	}
	return args,true
}
