package app

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import mcp "odin_test:hub/service/mcp"
import content "odin_test:hub/service/content"
import http "odin_test:hub/transport/http"
import hb "odin_test:lib/html_bundle"

// MCP_Artifact_Event is the resource_changed an artifact write owes open
// viewers (REQ-ART-C4/U1), published only after the MCP unit of work commits,
// exactly as the REST and agent-action paths do. ids and numbers only.
MCP_Artifact_Event :: struct {
	artifact:  domain.Artifact,         // version events: the new head
	version:   domain.Artifact_Version,
	thread_id: string,                  // thread events
	change:    string,                  // "" = nothing to publish
	status:    string,                  // thread status when already known ("" = re-read after commit)
}

// mcp_artifact_event_publish runs after the commit. A thread event re-reads
// the thread for its status, as the REST writer does.
mcp_artifact_event_publish :: proc(g:^App_Graph,owner,artifact_id:string,ev:MCP_Artifact_Event) {
	context.allocator=context.temp_allocator
	if ev.change=="" do return
	if ev.thread_id=="" {http.publish_artifact_version_event(&g.event_bus,owner,ev.artifact,ev.version,ev.change);return}
	status:=ev.status
	if status=="" {
		th,err:=content.get_artifact_thread(&g.content,mcp.control_auth(owner),artifact_id,ev.thread_id)
		if err.code==.None {status=th.status}
	}
	http.publish_artifact_thread_event(&g.event_bus,owner,artifact_id,ev.thread_id,ev.change,status,"")
}

// extra receives what an artifact write adds to the common result: the new
// version number, or the thread and comment ids of a comment write. ev receives
// the resource_changed to publish once the caller has committed.
mcp_resource_artifact :: proc(g:^App_Graph,view:mcp.Access_View,c:mcp.Resource_Command,extra:^mcp.Resource_Result,ev:^MCP_Artifact_Event)->(string,string,string) {
	context.allocator=context.temp_allocator
	a:=c.args;auth:=mcp.control_auth(view.owner)
	row:domain.Artifact;ok:bool;err:domain.Domain_Error
	switch c.tool {
	case "artifacts.create":
		if a.task_id!="" && a.chain_id=="" {task,found,e:=iface.taskchain_get_task(&g.repos.taskchains,domain.Task_ID(a.task_id));if !found || e.code!=.None || string(task.owner_user_id)!=view.owner do return "","",mcp.not_found("task_id","tasks.list");a.chain_id=string(task.chain_id)}
		ext:="txt";if a.content_type=="text/markdown" do ext="md";if a.content_type=="application/json" do ext="json"
		kind:="file";body:=mcp.resource_text(c.sealed,"content")
		// entry/files creates: the sealed archive token, stored exactly like a
		// ham-ctl/UI html-bundle upload so every authorized device's viewer opens it.
		if bundle:=mcp.resource_text(c.sealed,"content_base64");bundle!="" {
			if a.content_type!=hb.HTML_BUNDLE_CONTENT_TYPE || body!="" do return "","","invalid_arguments"
			kind=hb.HTML_BUNDLE_KIND;ext="zip";body=bundle
		}
		row,ok,err=content.create_artifact(&g.content,auth,{kind=kind,name=mcp.resource_text(c.sealed,"name"),description=mcp.resource_text(c.sealed,"description"),content=body,content_type=a.content_type,mime=a.content_type,ext=ext,project_id=domain.Project_ID(a.project_id),chain_id=a.chain_id,task_id=a.task_id,agent_id=a.agent_id,agent_instance_id=a.agent_instance_id})
	case "artifacts.update":
		if !mcp.resource_present(a,"base_version") {row,ok,err=content.update_artifact_bounded(&g.content,auth,a.id,mcp.resource_text(c.sealed,"name"),mcp.resource_text(c.sealed,"description"));break}
		// A new head version (REQ-ART-V2/P5). The type is the artifact's own (an
		// upload naming none keeps it); the transport refused html-bundles.
		version:domain.Artifact_Version
		row,version,err=content.create_artifact_version(&g.content,auth,a.id,{base_version=a.base_version,content=mcp.resource_text(c.sealed,"content"),change_summary=mcp.resource_text(c.sealed,"change_summary")},content.artifact_author_user(auth))
		if err.code==.Version_Conflict do return "","",mcp_artifact_version_conflict(err.details_json)
		ok=err.code==.None;extra.version=version.version_no
		if ok do ev^={artifact=row,version=version,change=http.ARTIFACT_CHANGE_VERSION_CREATED}
	case "artifacts.delete":ok,err=content.delete_artifact_bounded(&g.content,auth,a.id);if ok && err.code==.None do return a.id,"deleted",""
	case "artifacts.comments.create":
		comment:=content.Artifact_Comment_Input{body=mcp.resource_text(c.sealed,"body"),mentions=make([]domain.Artifact_Mention,len(a.mentions))}
		for m,i in a.mentions do comment.mentions[i]={kind=m.kind,id=m.id}
		result:content.Artifact_Comment_Result
		if a.thread_id!="" {
			result,err=content.reply_artifact_thread(&g.content,auth,a.id,{thread_id=a.thread_id,artifact_version=a.artifact_version,comment=comment},content.artifact_author_user(auth))
		} else {
			anchor_json,anchor_ok:=mcp_artifact_anchor_json(a,c.sealed);if !anchor_ok do return "","","request_failed"
			result,err=content.create_artifact_thread(&g.content,auth,a.id,{artifact_version=a.artifact_version,anchor_kind=a.anchor_kind,anchor_json=anchor_json,comment=comment},content.artifact_author_user(auth))
		}
		if err.code==.Validation_Failed do return "","","invalid_arguments: check artifact_version, anchor_kind, anchor, text_quote and mentions"
		if err.code!=.None do return "","",mcp_resource_error(err)
		if len(result.thread_ids)!=1 || len(result.comment_ids)!=1 do return "","","request_failed"
		extra.thread_id=result.thread_ids[0];extra.comment_id=result.comment_ids[0]
		ev^={thread_id=extra.thread_id,change="replied" if a.thread_id!="" else "created"}
		return a.id,"available",""
	case "artifacts.comments.resolve":
		status:=domain.ARTIFACT_THREAD_STATUS_OPEN if a.reopen else domain.ARTIFACT_THREAD_STATUS_RESOLVED
		err=content.set_artifact_thread_status(&g.content,auth,a.id,a.thread_id,status,a.resolved_in_version,content.artifact_author_user(auth))
		if err.code==.Validation_Failed do return "","","invalid_arguments: resolved_in_version is not a version of this artifact"
		if err.code!=.None do return "","",mcp_resource_error(err)
		extra.thread_id=a.thread_id
		ev^={thread_id=a.thread_id,change="status_changed",status=status}
		return a.id,status,""
	}
	if !ok || err.code!=.None do return "","",mcp_resource_error(err)
	return row.artifact_id,"available",""
}

// The stored anchor: plaintext structure plus the sealed quote fields, in the
// shape content.artifact_anchor_normalize validates ("" = a general anchor).
mcp_artifact_anchor_json :: proc(a:mcp.Resource_Arguments,sealed:json.Object)->(string,bool) {
	anchor:=make(json.Object,context.temp_allocator)
	for key,value in a.anchor do anchor[key]=value
	for key in ([]string{"text_quote","prefix","suffix"}) do if text:=mcp.resource_text(sealed,key);text!="" do anchor[key]=json.String(text)
	if len(anchor)==0 do return "",true
	encoded,err:=json.marshal(anchor,{sort_maps_by_key=true},allocator=context.temp_allocator)
	return string(encoded),err==nil
}

// version_conflict names only the artifact's current version number, so the
// caller can re-read and rebase (REQ-ART-V2).
mcp_artifact_version_conflict :: proc(details:string)->string {
	parsed:struct {current_version:int}
	if json.unmarshal_string(details,&parsed,.JSON,context.temp_allocator)!=nil || parsed.current_version<1 do return "version_conflict: read artifacts.get again and rebase on its current_version"
	return strings.concatenate({"version_conflict: current_version is ",fmt.tprint(parsed.current_version),"; read it with artifacts.get, rebase your edit and send it as base_version"},context.temp_allocator)
}
