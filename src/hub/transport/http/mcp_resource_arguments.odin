package http

import "core:encoding/json"
import "core:crypto"
import "core:strings"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"
import hb "odin_test:lib/html_bundle"

mcp_resource_allowed :: proc(tool,key:string)->bool {
	allowed:string
	switch tool {
	case "artifacts.list":allowed="|project_id|chain_id|task_id|agent_id|agent_instance_id|cursor|limit|"
	case "artifacts.get":allowed="|artifact_id|include_content|"
	case "artifacts.create":allowed="|request_id|name|description|content|content_type|entry|files|project_id|chain_id|task_id|agent_id|agent_instance_id|"
	case "artifacts.update":allowed="|artifact_id|request_id|expected_revision|name|description|content|base_version|change_summary|"
	case "artifacts.versions":allowed="|artifact_id|cursor|limit|"
	case "artifacts.comments.list":allowed="|artifact_id|status|version|limit|"
	case "artifacts.comments.create":allowed="|artifact_id|request_id|body|thread_id|artifact_version|anchor_kind|anchor|text_quote|prefix|suffix|mentions|"
	case "artifacts.comments.resolve":allowed="|artifact_id|request_id|thread_id|resolved_in_version|reopen|"
	case "artifacts.delete":allowed="|artifact_id|request_id|expected_revision|"
	case "memories.list":allowed="|status|type|agent_id|project_id|bridge_id|template_id|cursor|limit|"
	case "memories.get":allowed="|memory_id|"
	case "memories.create":allowed="|request_id|title|description|body|evidence|type|expires_at|scope|project_id|template_id|agent_id|supersedes|"
	case "memories.update":allowed="|memory_id|request_id|expected_revision|title|description|body|evidence|type|expires_at|scope|project_id|template_id|agent_id|"
	case "memories.archive":allowed="|memory_id|request_id|expected_revision|"
	case "projects.list":allowed="|state|cursor|limit|"
	case "projects.get":allowed="|project_id|"
	case "projects.create":allowed="|request_id|name|description|slug|repo_url|vcs_kind|default_path|bridge_paths|"
	case "projects.update":allowed="|project_id|request_id|expected_revision|name|description|slug|repo_url|vcs_kind|default_path|bridge_paths|"
	case "projects.archive":allowed="|project_id|request_id|expected_revision|"
	case "issues.list":allowed="|status|scope_type|target_id|chain_id|cursor|limit|"
	case "issues.get":allowed="|issue_id|include_comments|comment_limit|comment_cursor|"
	case "issues.create":allowed="|request_id|title|description|scope_type|target_id|chain_id|"
	case "issues.update":allowed="|issue_id|request_id|expected_revision|title|description|status|scope_type|target_id|chain_id|"
	case "issues.delete":allowed="|issue_id|request_id|expected_revision|"
	case "issues.comment":allowed="|issue_id|request_id|expected_revision|body|"
	case:return false
	}
	return strings.contains(allowed,strings.concatenate({"|",key,"|"},context.temp_allocator))
}
mcp_resource_arguments :: proc(tool:string,value:json.Value)->(mcp.Control_Arguments,bool) {
	obj,typed:=mcp_arguments_object(value);if !typed do return mcp_not_object()
	a:=mcp.Resource_Arguments{fields=make(json.Object,context.temp_allocator),include_content=tool=="artifacts.get"}
	for key,value in obj {
		if !mcp_resource_allowed(tool,key) do return mcp_extra_field(key)
		for known,i in mcp.RESOURCE_KEYS do if known==key do a.present|=u64(1)<<u64(i)
		switch key {
		case "limit","comment_limit":n,ok:=value.(json.Integer);if !ok || n<1 || n>100 do return mcp_bad_field(key);if key=="limit" {a.limit=int(n)} else {a.comment_limit=int(n)}
		case "include_content":v,ok:=value.(json.Boolean);if !ok do return mcp_bad_field(key);a.include_content=bool(v)
		case "include_comments":v,ok:=value.(json.Boolean);if !ok do return mcp_bad_field(key);a.include_comments=bool(v)
		case "reopen":v,ok:=value.(json.Boolean);if !ok do return mcp_bad_field(key);a.reopen=bool(v)
		case "base_version","artifact_version","resolved_in_version","version":
			n,ok:=value.(json.Integer);if !ok || n<1 || n>1<<31 do return mcp_bad_field(key)
			switch key {case "base_version":a.base_version=int(n);case "artifact_version":a.artifact_version=int(n);case "resolved_in_version":a.resolved_in_version=int(n);case:a.version=int(n)}
		case "anchor":
			// Plaintext structure only; the sealed quotes are the top-level
			// text_quote/prefix/suffix. content.artifact_anchor_normalize checks values.
			anchor,ok:=value.(json.Object);if !ok do return mcp_bad_field(key)
			for field in anchor do if !mcp_artifact_anchor_field(field) do return mcp_bad_field(key)
			a.anchor=anchor
		case "mentions":
			items,ok:=value.(json.Array);if !ok || len(items)>32 do return mcp_bad_field(key)
			mentions:=make([dynamic]mcp.Resource_Mention,0,len(items),context.temp_allocator)
			for item in items {
				text,typed:=item.(json.String);if !typed do return mcp_bad_field(key)
				m,valid:=mcp_artifact_mention(string(text));if !valid do return mcp_bad_field(key)
				append(&mentions,m)
			}
			a.mentions=mentions[:]
		case "files":
			// Shape only here; hb.html_bundle_from_entry_files validates members and
			// reports a specific reason from the write call.
			files,ok:=value.(json.Object);if !ok || len(files)<1 || len(files)>=hb.HTML_BUNDLE_MAX_ENTRIES do return mcp_bad_field(key);a.files=files
		case "entry":
			text,ok:=value.(json.String);if !ok || len(text)<1 || len(text)>hb.HTML_BUNDLE_MAX_PATH do return mcp_bad_field(key);a.entry=string(text)
		case "bridge_paths":
			items,ok:=value.(json.Array);if !ok || len(items)>20 do return mcp_bad_field(key)
			paths:=make([dynamic]mcp.Resource_Bridge_Path,context.temp_allocator);seen:=make(map[string]bool,context.temp_allocator)
			for item in items {row,ok:=item.(json.Object);if !ok || len(row)!=2 do return mcp_bad_field(key);id,id_ok:=row["bridge_id"].(json.String);path,path_ok:=row["path"].(json.String);if !id_ok || !path_ok || !mcp_runtime_id(string(id),"brg_") || len(path)>4096 || seen[string(id)] do return mcp_bad_field(key);seen[string(id)]=true;append(&paths,mcp.Resource_Bridge_Path{string(id),string(path)})};a.bridge_paths=paths[:]
		case:
			text,ok:=value.(json.String);if !ok do return mcp_bad_field(key);s:=string(text)
			switch key {
			case "name","title","description","body","evidence","content","change_summary","text_quote","prefix","suffix":
				limit:=20000;if key=="name" || key=="title" do limit=500;if key=="body" && mcp.resource_kind(tool)=="memory" do limit=65536
				if key=="content" do limit=65536
				if key=="body" && mcp.resource_kind(tool)=="artifact" do limit=65536
				if key=="change_summary" do limit=16384
				if key=="text_quote" || key=="prefix" || key=="suffix" do limit=8192
				if !utf8.valid_string(s) || strings.contains(s,"\x00") || len(s)>limit || (key=="name" || key=="title" || key=="body" || key=="text_quote") && strings.trim_space(s)=="" do return mcp_bad_field(key)
				// An empty quote context or change summary carries nothing to seal.
				if s=="" && (key=="prefix" || key=="suffix" || key=="change_summary") do break
				a.fields[key]=text
			case "thread_id":if !mcp_runtime_id(s,"ath_") do return mcp_bad_field(key);a.thread_id=s
			case "anchor_kind":if s!="general" && s!="text" && s!="image_bbox" && s!="video_bbox" && s!="html_node" do return mcp_bad_field(key);a.anchor_kind=s
			case "artifact_id":if !mcp_runtime_id(s,"art_") do return mcp_bad_field(key);a.id=s
			case "task_id":if !mcp_runtime_id(s,"task_") do return mcp_bad_field(key);a.task_id=s
			case "agent_instance_id":if !mcp_runtime_id(s,"inst_") do return mcp_bad_field(key);a.agent_instance_id=s
			case "content_type":if s!="text/plain" && s!="text/markdown" && s!="application/json" && s!=hb.HTML_BUNDLE_CONTENT_TYPE do return mcp_bad_field(key);a.content_type=s
			case "supersedes":if !mcp_runtime_id(s,"mem_") do return mcp_bad_field(key);a.supersedes=s
			case "memory_id":if !mcp_runtime_id(s,"mem_") do return mcp_bad_field(key);a.id=s
			case "issue_id":if !mcp_runtime_id(s,"iss_") do return mcp_bad_field(key);a.id=s
			case "project_id":if !mcp_runtime_id(s,"proj_") do return mcp_bad_field(key);if mcp.resource_kind(tool)=="project" {a.id=s} else {a.project_id=s}
			case "agent_id","bridge_id","template_id":prefix:="agt_";if key=="bridge_id" do prefix="brg_";if key=="template_id" do prefix="tmpl_";if !mcp_runtime_id(s,prefix) do return mcp_bad_field(key);if key=="agent_id" {a.agent_id=s} else if key=="bridge_id" {a.bridge_id=s} else {a.template_id=s}
			case "request_id":if len(s)<1 || len(s)>128 || !vault.valid_id_value(s) do return mcp_bad_field(key);a.request_id=s
			case "expected_revision":if len(s)!=64 do return mcp_bad_field(key);for c in s do if !(c>='a' && c<='f' || c>='0' && c<='9') do return mcp_bad_field(key);a.expected_revision=s
			case "cursor","comment_cursor":if len(s)>2048 do return mcp_bad_field(key);if key=="cursor" {a.cursor=s} else {a.comment_cursor=s}
			case "status","state":
				valid:=false;kind:=mcp.resource_kind(tool)
				if kind=="memory" do valid=s=="pending" || s=="active" || s=="archived" || s=="rejected" || s=="superseded"
				if kind=="project" do valid=s=="active" || s=="archived"
				if kind=="issue" do valid=s=="new" || s=="fixed" || s=="obsolete"
				if kind=="artifact" do valid=s=="open" || s=="resolved"
				if !valid do return mcp_bad_field(key);a.status=s
			case "type":t:=domain.memory_type_from_string(s);if t==.Unknown || domain.memory_type_string(t)!=s do return mcp_bad_field(key);a.type=s
			case "expires_at":if len(s)>64 do return mcp_bad_field(key);if s!="" {_,valid:=platform.parse_rfc3339_utc(s);if !valid do return mcp_bad_field(key)};a.expires_at=s
			case "slug":if len(s)<1 || len(s)>500 || strings.trim_space(s)=="" do return mcp_bad_field(key);a.slug=s
			case "repo_url","default_path":if len(s)>4096 || key=="default_path" && strings.trim_space(s)=="" do return mcp_bad_field(key);if key=="repo_url" {a.repo_url=s} else {a.default_path=s}
			case "vcs_kind":if s!="" && s!="git" && s!="jj" && s!="none" do return mcp_bad_field(key);a.vcs_kind=s
			case "scope":if !contracts.memory_scope_valid(s) do return mcp_bad_field(key);a.memory_scope=s
			case "scope_type":if s!="global" && s!="project" && s!="agent_id" && s!="bridge_id" do return mcp_bad_field(key);a.scope_type=s
			case "target_id":if s!="" && (len(s)>256 || !vault.valid_id_value(s)) do return mcp_bad_field(key);a.target_id=s
			case "chain_id":if s!="" && !mcp.control_id_ok(s) do return mcp_bad_field(key);a.chain_id=s
			case:return mcp_bad_field(key)
			}
		}
	}
	if tool=="artifacts.versions" || tool=="artifacts.comments.list" {
		if a.id=="" do return mcp_need_field(obj,"artifact_id")
		return mcp.Control_Arguments{resource=a},true
	}
	if strings.has_suffix(tool,".list") do return mcp.Control_Arguments{resource=a},true
	id_field:=strings.concatenate({mcp.resource_kind(tool),"_id"},context.temp_allocator)
	switch tool {
	case "artifacts.update":
		// New version (content + base_version) or rename (expected_revision), never both.
		if mcp.resource_present(a,"content") || mcp.resource_present(a,"base_version") || mcp.resource_present(a,"change_summary") {
			for field in ([]string{"name","description","expected_revision"}) do if mcp.resource_present(a,field) do return mcp_extra_field(field)
			if !mcp.resource_present(a,"content") do return mcp_need_field(obj,"content")
			if a.base_version==0 do return mcp_need_field(obj,"base_version")
		}
	case "artifacts.comments.create":
		// Its .create suffix skips the generic id check below.
		if a.id=="" do return mcp_need_field(obj,"artifact_id")
		if mcp.resource_text(a.fields,"body")=="" do return mcp_need_field(obj,"body")
		if a.thread_id!="" {
			// A reply belongs to its thread's anchor.
			for field in ([]string{"anchor_kind","anchor","text_quote","prefix","suffix"}) do if mcp.resource_present(a,field) do return mcp_extra_field(field)
		} else if a.anchor_kind=="" {
			for field in ([]string{"anchor","text_quote","prefix","suffix"}) do if mcp.resource_present(a,field) do return mcp_need_field(obj,"anchor_kind")
		}
	case "artifacts.comments.resolve":
		if a.thread_id=="" do return mcp_need_field(obj,"thread_id")
		if a.reopen && mcp.resource_present(a,"resolved_in_version") do return mcp_extra_field("resolved_in_version")
	}
	if strings.has_suffix(tool,".get") {
		if a.id=="" do return mcp_need_field(obj,id_field)
		if !a.include_comments && a.comment_limit!=0 do return mcp_extra_field("comment_limit")
		if !a.include_comments && a.comment_cursor!="" do return mcp_extra_field("comment_cursor")
		return mcp.Control_Arguments{resource=a},true
	}
	if tool=="artifacts.create" {
		if mcp.resource_text(a.fields,"name")=="" do return mcp_need_field(obj,"name")
		if mcp.resource_present(a,"files") || mcp.resource_present(a,"entry") {
			// html-bundle: entry+files replace content; content_type is implied.
			if mcp.resource_present(a,"content") do return mcp_extra_field("content")
			if a.files==nil do return mcp_need_field(obj,"files")
			if a.entry=="" do return mcp_need_field(obj,"entry")
			if a.content_type!="" && a.content_type!=hb.HTML_BUNDLE_CONTENT_TYPE do return mcp_extra_field("content_type")
			a.content_type=hb.HTML_BUNDLE_CONTENT_TYPE
		} else {
			if !mcp.resource_present(a,"content") do return mcp_need_field(obj,"content")
			if a.content_type=="" || a.content_type==hb.HTML_BUNDLE_CONTENT_TYPE do return mcp_need_field(obj,"content_type")
		}
		if a.content_type=="application/json" {
			candidate:=strings.clone(mcp.resource_text(a.fields,"content"),context.temp_allocator)
			defer if len(candidate)>0 do crypto.zero_explicit(raw_data(candidate),len(candidate))
			parser:=json.make_parser_from_string(candidate,.JSON,true,context.temp_allocator);value,e:=json.parse_value(&parser);defer vault.control_wipe_value(value)
			if e!=nil || parser.curr_token.kind!=.EOF do return mcp_bad_field("content")
		}
	}
	if a.request_id=="" do return mcp_need_field(obj,"request_id")
	if !strings.has_suffix(tool,".create") {
		if a.id=="" do return mcp_need_field(obj,id_field)
		if a.expected_revision=="" && mcp.resource_revision_guarded(tool,a) do return mcp_need_field(obj,"expected_revision")
		if a.expected_revision!="" && !mcp.resource_revision_guarded(tool,a) do return mcp_extra_field("expected_revision")
	}
	if strings.has_suffix(tool,".update") && len(obj)<=3 do return mcp_no_change()
	switch tool {
	case "memories.create","issues.comment":if mcp.resource_text(a.fields,"body")=="" do return mcp_need_field(obj,"body")
	case "issues.create":if mcp.resource_text(a.fields,"title")=="" do return mcp_need_field(obj,"title")
	case "projects.create":
		if mcp.resource_text(a.fields,"name")=="" do return mcp_need_field(obj,"name")
		if a.default_path=="" do return mcp_need_field(obj,"default_path")
	}
	return mcp.Control_Arguments{resource=a},true
}
// Plaintext anchor structure keys (content.artifact_anchor_normalize); the
// quote fields travel sealed as top-level arguments instead.
mcp_artifact_anchor_field :: proc(key:string)->bool {
	switch key {case "line_start","line_end","page_path","selector","bbox","timestamp_ms","viewport_width":return true}
	return false
}
// A mention target: inst_... (instance), agt_... (agent) or kind:id with kind
// instance, agent or user. Ids use content.artifact_mention_id_valid's charset.
mcp_artifact_mention :: proc(text:string)->(mcp.Resource_Mention,bool) {
	m:mcp.Resource_Mention
	if strings.has_prefix(text,"inst_") {m={"instance",text}} else if strings.has_prefix(text,"agt_") {m={"agent",text}} else {
		i:=strings.index_byte(text,':');if i<=0 do return {},false
		m={text[:i],text[i+1:]}
		if m.kind!="instance" && m.kind!="agent" && m.kind!="user" do return {},false
	}
	if len(m.id)<1 || len(m.id)>128 do return {},false
	for c in transmute([]byte)m.id do if !(c>='a' && c<='z' || c>='A' && c<='Z' || c>='0' && c<='9' || c=='_' || c=='-' || c==':' || c=='@') do return {},false
	return m,true
}
