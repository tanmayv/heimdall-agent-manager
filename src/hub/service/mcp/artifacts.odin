#+feature dynamic-literals
package mcp

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import domain "odin_test:hub/domain"
import content "odin_test:hub/service/content"
import vault "odin_test:lib/vault"

resource_artifact_mime :: proc(content_type,mime:string)->string {
	value:=mime;if value=="" do value=content_type
	if i:=strings.index(value,";");i>=0 do value=value[:i]
	return strings.to_lower(strings.trim_space(value),context.temp_allocator)
}
resource_artifact_get :: proc(s:^Control_Service,owner,id:string,detail:bool)->(json.Object,string,string) {
	context.allocator=context.temp_allocator
	cap:=0;if detail do cap=128*1024
	a,stored,found,err:=content.get_artifact_bounded(s.content,control_auth(owner),id,cap)
	if !found || err.code!=.None {if err.code==.Validation_Failed do return nil,"","result_too_large";if err.code==.Internal_Error do return nil,"","request_failed";return nil,"","not_found"}
	// Content cannot be replaced by the native lifecycle. Revision deliberately
	// binds metadata/associations and stored length, not a public plaintext hash.
	metadata:=a;metadata.content=""
	revision:=resource_digest(struct {artifact:domain.Artifact,stored_bytes:int}{metadata,stored})
	row:=json.Object{"owner_user_id"=json.String(a.owner_user_id),"artifact_id"=json.String(a.artifact_id),"name"=json.String(a.name),"description"=json.String(a.description),"kind"=json.String(a.kind),"content_type"=json.String(a.content_type),"mime"=json.String(a.mime),"ext"=json.String(a.ext),"size_bytes"=json.Integer(a.size_bytes),"stored_bytes"=json.Integer(stored),"agent_id"=json.String(a.agent_id),"agent_instance_id"=json.String(a.agent_instance_id),"chain_id"=json.String(a.chain_id),"task_id"=json.String(a.task_id),"project_id"=json.String(a.project_id),"link"=json.String(strings.concatenate({"artifact://",a.artifact_id},context.temp_allocator)),"created_at"=json.String(a.created_at),"updated_at"=json.String(a.updated_at),"revision"=json.String(revision)}
	// The head's version number is the base_version of the next content update.
	if a.current_version>0 do row["current_version"]=json.Integer(a.current_version)
	mime:=resource_artifact_mime(a.content_type,a.mime)
	// Older native CLI uploads declare their textual kind but omit MIME. Honor
	// only those explicit native text declarations; never infer from a path/name.
	if mime=="" {
		switch a.kind {case "markdown":mime="text/markdown";case "text":mime="text/plain";case "json":mime="application/json"}
		if mime!="" do row["content_type"]=json.String(mime)
	}
	if detail && resource_artifact_is_bundle(a.kind,mime) {
		// Complete html-bundle download: the stored vault token is relayed to the
		// decrypting device/hosted keyring under content_base64, which returns the
		// exact archive bytes as canonical base64 (never the text content path).
		if a.blob_ref!="" && stored==0 {row["content_error"]=json.String("content_unavailable")} else if stored>content.ARTIFACT_BOUNDED_BUNDLE_READ_MAX {row["content_error"]=json.String("content_too_large")} else {
			if stored>len(a.content) {
				full,full_stored,full_found,full_err:=content.get_artifact_bounded(s.content,control_auth(owner),id,content.ARTIFACT_BOUNDED_BUNDLE_READ_MAX)
				if !full_found || full_err.code!=.None || full_stored!=stored || len(full.content)!=stored do return nil,"","request_failed"
				a.content=full.content
			}
			if !vault.is_armored(a.content) {row["content_error"]=json.String("content_not_encrypted")} else {row["content_base64"]=json.String(a.content)}
		}
	} else if detail {
		if mime!="text/plain" && mime!="text/markdown" && mime!="application/json" {row["content_error"]=json.String("unsupported_content_type")} else if stored>128*1024 {row["content_error"]=json.String("content_too_large")} else if a.blob_ref!="" && stored==0 {row["content_error"]=json.String("content_unavailable")} else {row["content"]=json.String(a.content)}
	}
	return row,revision,""
}
// artifacts.versions: one artifact_version record per version, newest first.
// change_summary is sealed and opened by the decrypting party; next_cursor is
// the decimal version number to pass back as cursor (the `before` bound).
resource_artifact_versions :: proc(s:^Control_Service,owner:string,a:Resource_Arguments)->(Control_Data,string) {
	context.allocator=context.temp_allocator
	before:=0
	if a.cursor!="" {
		n,ok:=strconv.parse_int(a.cursor,10)
		if !ok || n<2 || n>1<<40 || fmt.tprint(n)!=a.cursor do return {},"invalid_arguments: cursor is invalid"
		before=n
	}
	limit:=a.limit;if limit==0 do limit=20
	rows,err:=content.list_artifact_versions(s.content,control_auth(owner),a.id,before,limit)
	if err.code!=.None {if err.code==.Not_Found || err.code==.Forbidden do return {},not_found("artifact_id","artifacts.list");return {},"request_failed"}
	out:=Control_Data{records_kind=RESOURCE_KIND_ARTIFACT_VERSION}
	records:=make([dynamic]json.Object,0,min(limit,len(rows)))
	for v,i in rows {
		if i==limit {out.next_cursor=fmt.tprint(rows[i-1].version_no);break}
		row:=json.Object{"owner_user_id"=json.String(v.owner_user_id),"artifact_id"=json.String(v.artifact_id),"version_no"=json.Integer(v.version_no),"size_bytes"=json.Integer(v.size_bytes),"content_type"=json.String(v.content_type),"mime"=json.String(v.mime),"ext"=json.String(v.ext),"author_kind"=json.String(v.author_kind),"author_id"=json.String(v.author_id),"author_instance_id"=json.String(v.author_instance_id),"rollback_of"=json.Integer(v.rollback_of),"created_at"=json.String(v.created_at)}
		if v.change_summary!="" do row["change_summary"]=json.String(v.change_summary)
		append(&records,row)
	}
	out.records=records[:]
	return out,""
}
RESOURCE_KIND_ARTIFACT_VERSION :: "artifact_version"
RESOURCE_KIND_ARTIFACT_THREAD :: "artifact_thread"
// artifacts.comments.list: one artifact_thread record per thread (oldest first)
// with its comments nested. The stored anchor is split so the sealed quote
// fields are top-level text fields and anchor keeps only plaintext structure.
resource_artifact_threads :: proc(s:^Control_Service,owner:string,a:Resource_Arguments)->(Control_Data,string) {
	context.allocator=context.temp_allocator
	limit:=a.limit;if limit==0 do limit=50
	threads,err:=content.list_artifact_threads(s.content,control_auth(owner),a.id,{status=a.status,version=a.version,limit=limit})
	if err.code!=.None {if err.code==.Not_Found || err.code==.Forbidden do return {},not_found("artifact_id","artifacts.list");if err.code==.Validation_Failed do return {},"invalid_arguments";return {},"request_failed"}
	out:=Control_Data{records_kind=RESOURCE_KIND_ARTIFACT_THREAD}
	records:=make([dynamic]json.Object,0,len(threads))
	for t in threads {
		row:=json.Object{"owner_user_id"=json.String(t.owner_user_id),"thread_id"=json.String(t.thread_id),"artifact_id"=json.String(t.artifact_id),"artifact_version"=json.Integer(t.artifact_version),"status"=json.String(t.status),"anchor_kind"=json.String(t.anchor_kind),"resolved_in_version"=json.Integer(t.resolved_in_version),"resolved_by"=json.String(t.resolved_by),"resolved_at"=json.String(t.resolved_at),"created_by_kind"=json.String(t.created_by_kind),"created_by_id"=json.String(t.created_by_id),"created_by_instance_id"=json.String(t.created_by_instance_id),"created_at"=json.String(t.created_at),"updated_at"=json.String(t.updated_at),"comment_count"=json.Integer(t.comment_count)}
		anchor:=make(json.Object)
		if t.anchor_json!="" {
			parsed,perr:=json.parse_string(t.anchor_json,parse_integers=true)
			obj,typed:=parsed.(json.Object)
			if perr!=nil || !typed do return {},"request_failed"
			for key,value in obj {
				if key=="text_quote" || key=="prefix" || key=="suffix" {
					if _,text:=value.(json.String);!text do return {},"request_failed"
					row[key]=value
				} else do anchor[key]=value
			}
		}
		row["anchor"]=anchor
		comments:=make(json.Array,0,len(t.comments))
		for c in t.comments {
			mentions:=make(json.Array,0,len(c.mentions))
			for m in c.mentions do append(&mentions,json.Object{"kind"=json.String(m.kind),"id"=json.String(m.id)})
			append(&comments,json.Object{"owner_user_id"=json.String(c.owner_user_id),"comment_id"=json.String(c.comment_id),"artifact_version"=json.Integer(c.artifact_version),"body"=json.String(c.body),"author_kind"=json.String(c.author_kind),"author_id"=json.String(c.author_id),"author_instance_id"=json.String(c.author_instance_id),"mentions"=mentions,"created_at"=json.String(c.created_at),"updated_at"=json.String(c.updated_at)})
		}
		row["comments"]=comments
		append(&records,row)
	}
	out.records=records[:]
	return out,""
}
// html-bundle artifacts as stored by ham-ctl, the UI and MCP entry/files creates.
resource_artifact_is_bundle :: proc(kind,mime:string)->bool {return kind=="html-bundle" && (mime=="application/zip" || mime=="")}
