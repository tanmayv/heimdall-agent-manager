package http

import "core:encoding/json"
import contracts "odin_test:contracts"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

// skills.list [source status installed cursor limit]; skills.get slug [revision];
// skills.usage [slug agent_id provider from to group_by] or events with
// [slug agent_id cursor limit]; skills.install slug scope_kind [scope_id enabled
// pinned_revision]. Refusals name the field, never the value sent.
mcp_skills_arguments :: proc(tool:string,value:json.Value)->(mcp.Control_Arguments,bool) {
	obj,typed:=mcp_arguments_object(value);if !typed do return mcp_not_object()
	args:mcp.Control_Arguments;a:=&args.skills
	allowed:[]string
	switch tool {
	case "skills.list":allowed=[]string{"source","status","installed","cursor","limit"}
	case "skills.get":allowed=[]string{"slug","revision"}
	case "skills.usage":allowed=[]string{"slug","agent_id","provider","from","to","group_by","events","cursor","limit"}
	case "skills.install":allowed=[]string{"slug","scope_kind","scope_id","enabled","pinned_revision"}
	case:return {refusal="unknown_tool"},false
	}
	for key,v in obj {
		known:=false;for k in allowed do if k==key do known=true
		if !known do return mcp_extra_field(key)
		switch key {
		case "slug":s,ok:=v.(json.String);if !ok || !contracts.skill_slug_valid(string(s)) do return mcp_bad_field(key);a.slug=string(s)
		case "source":s,ok:=v.(json.String);if !ok do return mcp_bad_field(key);if _,known_source:=contracts.skill_source_parse(string(s));!known_source do return mcp_bad_field(key);a.source=string(s)
		case "status":s,ok:=v.(json.String);if !ok do return mcp_bad_field(key);if _,known_status:=contracts.skill_status_parse(string(s));!known_status do return mcp_bad_field(key);a.status=string(s)
		case "scope_kind":s,ok:=v.(json.String);if !ok do return mcp_bad_field(key);if _,known_scope:=contracts.skill_install_scope_parse(string(s));!known_scope do return mcp_bad_field(key);a.scope_kind=string(s)
		case "group_by":s,ok:=v.(json.String);if !ok do return mcp_bad_field(key);if _,known_group:=contracts.skill_usage_group_parse(string(s));!known_group do return mcp_bad_field(key);a.group_by=string(s)
		case "scope_id":s,ok:=v.(json.String);if !ok || len(s)>256 || s!="" && !vault.valid_id_value(string(s)) do return mcp_bad_field(key);a.scope_id=string(s)
		case "agent_id":s,ok:=v.(json.String);if !ok || !mcp_runtime_id(string(s),"agt_") do return mcp_bad_field(key);a.agent_id=string(s)
		case "provider":s,ok:=v.(json.String);if !ok || len(s)==0 || len(s)>64 || !vault.valid_id_value(string(s)) do return mcp_bad_field(key);a.provider=string(s)
		// Dates are checked by the usage query (YYYY-MM-DD or RFC 3339 UTC).
		case "from","to":
			s,ok:=v.(json.String);if !ok || len(s)==0 || len(s)>40 || !vault.valid_id_value(string(s)) do return mcp_bad_field(key)
			if key=="from" {a.from=string(s)} else {a.to=string(s)}
		case "cursor":s,ok:=v.(json.String);if !ok || len(s)==0 || len(s)>256 || !vault.valid_id_value(string(s)) do return mcp_bad_field(key);a.cursor=string(s)
		case "limit":
			n,ok:=v.(json.Integer);max:=mcp.SKILLS_LIST_MAX if tool=="skills.list" else mcp.SKILLS_USAGE_EVENTS_MAX
			if !ok || n<1 || int(n)>max do return mcp_bad_field(key);a.limit=int(n)
		case "revision":n,ok:=v.(json.Integer);if !ok || n<1 do return mcp_bad_field(key);a.revision=i64(n)
		case "pinned_revision":n,ok:=v.(json.Integer);if !ok || n<0 do return mcp_bad_field(key);a.pinned_revision=i64(n)
		case "installed":b,ok:=v.(json.Boolean);if !ok do return mcp_bad_field(key);a.installed=bool(b)
		case "events":b,ok:=v.(json.Boolean);if !ok do return mcp_bad_field(key);a.events=bool(b)
		case "enabled":b,ok:=v.(json.Boolean);if !ok do return mcp_bad_field(key);a.enabled=bool(b);a.has_enabled=true
		}
	}
	switch tool {
	case "skills.get":if field,missing:=mcp_missing_field(obj,"slug");missing do return mcp_need_field(obj,field)
	case "skills.install":
		if field,missing:=mcp_missing_field(obj,"slug","scope_kind");missing do return mcp_need_field(obj,field)
		// A global install takes no scope_id; every other scope names one.
		if a.scope_kind=="global" {
			if a.scope_id!="" do return mcp_extra_field("scope_id")
		} else if a.scope_id=="" do return mcp_need_field(obj,"scope_id")
	case "skills.usage":
		// Raw events page by cursor; the grouped report takes a window and grouping.
		if a.events {
			for key in ([]string{"provider","from","to","group_by"}) do if _,present:=obj[key];present do return mcp_extra_field(key)
		} else {
			for key in ([]string{"cursor","limit"}) do if _,present:=obj[key];present do return mcp_extra_field(key)
		}
	}
	return args,true
}
