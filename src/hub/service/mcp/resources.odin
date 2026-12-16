package mcp

import "core:encoding/json"
import "core:strings"
import "core:crypto"
import auth "odin_test:hub/service/auth"

// Append-only: persisted write digests bind these field-presence bit positions.
RESOURCE_KEYS :: [?]string{"memory_id","project_id","issue_id","request_id","expected_revision","title","description","body","evidence","type","expires_at","agent_ids","project_ids","bridge_ids","template_ids","name","slug","repo_url","vcs_kind","default_path","bridge_paths","status","state","scope_type","target_id","chain_id","agent_id","bridge_id","template_id","cursor","limit","include_comments","comment_limit","comment_cursor","artifact_id","content","content_type","task_id","agent_instance_id","include_content","entry","files","supersedes","scope","base_version","change_summary","thread_id","artifact_version","anchor_kind","anchor","mentions","resolved_in_version","reopen","text_quote","prefix","suffix","version"}
// present is a u64 bit set over RESOURCE_KEYS.
#assert(len(RESOURCE_KEYS)<=64)
Resource_Bridge_Path :: struct {bridge_id,path:string}
// One plaintext @mention routing target of artifacts.comments.create.
Resource_Mention :: struct {kind,id:string}
Resource_Arguments :: struct {
	content_type,task_id,agent_instance_id:string,
	id,request_id,expected_revision,status,type,expires_at,slug,repo_url,vcs_kind,default_path,scope_type,target_id,chain_id,agent_id,project_id,bridge_id,template_id,cursor,comment_cursor:string,
	agent_ids,project_ids,bridge_ids,template_ids:[]string,
	bridge_paths:[]Resource_Bridge_Path,
	fields:json.Object,
	// artifacts.create html-bundle input: entry page + {path:{text|base64,type?}}.
	entry:string,
	files:json.Object,
	supersedes,memory_scope:string,
	// Artifact versions and comment threads (REQ-ART-P5). Sealed prose
	// (content, change_summary, body, text_quote/prefix/suffix) lives in fields;
	// anchor holds only plaintext structure.
	thread_id,anchor_kind:string,
	anchor:json.Object,
	mentions:[]Resource_Mention,
	base_version,artifact_version,resolved_in_version,version:int,
	reopen:bool,
	present:u64,
	limit,comment_limit:int,
	include_comments:bool,
	include_content:bool,
}
resource_present :: proc(a:Resource_Arguments,key:string)->bool {for k,i in RESOURCE_KEYS do if k==key do return a.present & (u64(1)<<u64(i))!=0;return false}
resource_kind :: proc(tool:string)->string {if strings.has_prefix(tool,"artifacts.") do return "artifact";if strings.has_prefix(tool,"memories.") do return "memory";if strings.has_prefix(tool,"projects.") do return "project";if strings.has_prefix(tool,"issues.") do return "issue";return ""}
resource_tool :: proc(tool:string)->bool {switch tool {case "artifacts.list","artifacts.get","artifacts.create","artifacts.update","artifacts.delete","artifacts.versions","artifacts.comments.list","artifacts.comments.create","artifacts.comments.resolve","memories.list","memories.get","memories.create","memories.update","memories.archive","projects.list","projects.get","projects.create","projects.update","projects.archive","issues.list","issues.get","issues.create","issues.update","issues.delete","issues.comment":return true};return false}
resource_write :: proc(tool:string)->bool {return resource_tool(tool) && tool!="artifacts.versions" && !strings.has_suffix(tool,".list") && !strings.has_suffix(tool,".get")}
// Writes guarded by expected_revision. A new artifact version is guarded by
// base_version instead, and comment threads never change the artifact revision.
resource_revision_guarded :: proc(tool:string,a:Resource_Arguments)->bool {
    if strings.has_prefix(tool,"artifacts.comments.") do return false
    if tool=="artifacts.update" && resource_present(a,"base_version") do return false
    return true
}
Resource_Command :: struct {tool,digest:string,args:Resource_Arguments,sealed:json.Object,replay_only:bool}
Resource_Mutate_Proc :: proc(ctx:rawptr,raw:string,view:Access_View,command:Resource_Command)->(string,string)
Resource_Result :: struct {resource_id,kind,status,state,revision,comment_id:string,changed:bool,link:string `json:"link,omitempty"`,thread_id:string `json:"thread_id,omitempty"`,version:int `json:"version,omitempty"`}
Resource_Cursor :: struct {
	owner,tool,status,type,agent_id,project_id,bridge_id,template_id,scope_type,target_id,chain_id,parent_id,created_at,id:string,
	task_id:string `json:"task_id,omitempty"`,
	agent_instance_id:string `json:"agent_instance_id,omitempty"`,
}
resource_cursor :: proc(owner,tool:string,a:Resource_Arguments,text,parent:string)->(Resource_Cursor,bool) {
	c:=Resource_Cursor{owner=owner,tool=tool,status=a.status,type=a.type,agent_id=a.agent_id,project_id=a.project_id,bridge_id=a.bridge_id,template_id=a.template_id,scope_type=a.scope_type,target_id=a.target_id,chain_id=a.chain_id,parent_id=parent,task_id=a.task_id,agent_instance_id=a.agent_instance_id}
	if text=="" do return c,true
	p:Resource_Cursor;if json.unmarshal_string(text,&p,.JSON,context.temp_allocator)!=nil do return {},false
	created,id:=p.created_at,p.id;p.created_at="";p.id=""
	if p!=c || id=="" || len(id)>256 || created=="" || len(created)>64 do return {},false
	p.created_at=created;p.id=id;encoded,_:=json.marshal(p,allocator=context.temp_allocator)
	return p,string(encoded)==text
}
resource_next :: proc(c:Resource_Cursor,created,id:string)->string {next:=c;next.created_at=created;next.id=id;encoded,_:=json.marshal(next,allocator=context.temp_allocator);return string(encoded)}
resource_digest :: proc(value:$T)->string {encoded,_:=json.marshal(value,allocator=context.temp_allocator);defer if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded));return auth.sha256_hex(string(encoded))}
resource_write_digest :: proc(a:Resource_Arguments)->string {
	// Artifact versions (v3) and comment threads (v4) have their own encodings,
	// checked first so the established v1/v2 digests below stay byte-identical.
	if resource_present(a,"base_version") || resource_present(a,"change_summary") {
		return resource_digest(struct {v:int,id,request_id,content,change_summary:string,base_version:int,present:u64}{3,a.id,a.request_id,resource_text(a.fields,"content"),resource_text(a.fields,"change_summary"),a.base_version,a.present})
	}
	if resource_present(a,"thread_id") || resource_present(a,"artifact_id") && resource_present(a,"body") {
		anchor,err:=json.marshal(a.anchor,{sort_maps_by_key=true},allocator=context.temp_allocator)
		if err!=nil do return ""
		return resource_digest(struct {v:int,id,request_id,thread_id,anchor_kind,anchor,body,text_quote,prefix,suffix:string,mentions:[]Resource_Mention,artifact_version,resolved_in_version:int,reopen:bool,present:u64}{4,a.id,a.request_id,a.thread_id,a.anchor_kind,string(anchor),resource_text(a.fields,"body"),resource_text(a.fields,"text_quote"),resource_text(a.fields,"prefix"),resource_text(a.fields,"suffix"),a.mentions,a.artifact_version,a.resolved_in_version,a.reopen,a.present})
	}
	// html-bundle creates bind the exact entry/files input; text artifact digests
	// (below) keep their established v1 encoding so existing replays still match.
	if resource_present(a,"files") {
		files,err:=json.marshal(a.files,{sort_maps_by_key=true},allocator=context.temp_allocator)
		if err!=nil do return ""
		defer if len(files)>0 do crypto.zero_explicit(raw_data(files),len(files))
		return resource_digest(struct {v:int,request_id,content_type,task_id,chain_id,project_id,agent_id,agent_instance_id,name,description,entry,files_sha256:string,present:u64}{2,a.request_id,a.content_type,a.task_id,a.chain_id,a.project_id,a.agent_id,a.agent_instance_id,resource_text(a.fields,"name"),resource_text(a.fields,"description"),a.entry,auth.sha256_hex(string(files)),a.present})
	}
	// Artifact digests are independent of the established resource v1 encoding.
	if resource_present(a,"artifact_id") || resource_present(a,"content") || resource_present(a,"content_type") {
		return resource_digest(struct {v:int,id,request_id,expected_revision,content_type,task_id,chain_id,project_id,agent_id,agent_instance_id,name,description,content:string,present:u64}{1,a.id,a.request_id,a.expected_revision,a.content_type,a.task_id,a.chain_id,a.project_id,a.agent_id,a.agent_instance_id,resource_text(a.fields,"name"),resource_text(a.fields,"description"),resource_text(a.fields,"content"),a.present})
	}
	if a.supersedes != "" {
		legacy := a; legacy.supersedes = ""
		return resource_digest(struct {base, supersedes:string}{resource_write_digest(legacy), a.supersedes})
	}
	if a.memory_scope != "" || a.project_id != "" || a.template_id != "" || a.agent_id != "" {
		base := a
		base.memory_scope = ""
		base.project_id = ""
		base.template_id = ""
		base.agent_id = ""
		scoped := resource_digest(struct {base, scope, project_id, template_id: string}{resource_write_digest(base), a.memory_scope, a.project_id, a.template_id})
		// Memory agent scope wraps the established scope digest, so writes
		// without agent_id keep replaying against their stored digests.
		if a.agent_id == "" do return scoped
		return resource_digest(struct {scope_digest, agent_id: string}{scoped, a.agent_id})
	}
	// Keep read/filter additions outside the versioned write digest.
	text:=struct {title,description,body,evidence,name:string}{resource_text(a.fields,"title"),resource_text(a.fields,"description"),resource_text(a.fields,"body"),resource_text(a.fields,"evidence"),resource_text(a.fields,"name")}
	return resource_digest(struct {v:int,id,request_id,expected_revision,status,type,expires_at,slug,repo_url,vcs_kind,default_path,scope_type,target_id,chain_id:string,agent_ids,project_ids,bridge_ids,template_ids:[]string,bridge_paths:[]Resource_Bridge_Path,fields:type_of(text),present:u64}{1,a.id,a.request_id,a.expected_revision,a.status,a.type,a.expires_at,a.slug,a.repo_url,a.vcs_kind,a.default_path,a.scope_type,a.target_id,a.chain_id,a.agent_ids,a.project_ids,a.bridge_ids,a.template_ids,a.bridge_paths,text,a.present})
}
resource_text :: proc(fields:json.Object,key:string)->string {value,_:=fields[key].(json.String);return string(value)}
